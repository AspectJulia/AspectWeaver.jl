@testset "Reference layouts preserve native evaluation and selection" begin
    init=quote
        events=Any[]
        mutable struct Box
            value
        end
        A=[10 20; 30 40]
        chain=[Box([10, 20])]
        box=Box(7)
        i=1
        mark(k, v) = (push!(events, k); v)
        positions() = (push!(events, :positions); (1,))
    end
    for layout in (:mutable, :typed),
        expression in (
            :(A[mark(:i, 1), mark(:j, 2)]),
            :(A[begin, end]),
            :(A[begin:end]),
            :(A[1:2, :]),
            :(A[:, 2]),
            :(A[positions()..., end]),
            :(chain[mark(:i, 1)].value[end]),
            :(box.value),
            :(A[(i=2; i), 2])
        )

        advice=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(jp->:(refs->nothing), layout)
        )
        fixture=(; init, body = Expr(:block, expression), observe = :((copy(events), i)))
        result=compare_fixture(
            fixture;
            transform = ex->begin
                diagnostics=WeaveDiagnostic[]
                out=weave(
                    ex,
                    [Aspect(@PointcutXPath("//ref[not(ancestor::ref)]"), advice)];
                    diagnostics
                )
                @test sum(d.selected_count for d in diagnostics)==1
                out
            end
        )
        @test result.transformed.exception===nothing
        @test result.transformed.input_unchanged
    end
end

@testset "Reference computed bases are one occurrence each" begin
    for layout in (:mutable, :typed)
        advice=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(jp->:(refs->nothing), layout)
        )
        aspect=Aspect(@PointcutXPath("//ref"), advice)
        for ex in (:((a, a)[1]), :(factory().value), :(factory()[end]))
            diagnostics=WeaveDiagnostic[]
            weave(ex, [aspect]; diagnostics)
            matched=only(diagnostics)
            @test matched.kind==:matched
            @test matched.selected_count==matched.applied_count==1
        end
    end
end

@testset "Reference mixed layouts retain snapshots and mutable identity" begin
    for fail in (false, true)
        init=quote
            events=Any[]
            a=[7]
            problem=ErrorException("running")
        end
        before=@AdviceBeforeWithArgs(
            :mutable,
            jp->:(refs->begin
                push!(events, (:before, refs))
                push!(refs, (type = :index, value = 99))
            end)
        )
        running=@AdviceAfterReturningWithArgs(
            :mutable,
            jp->:((v, refs)->begin
                push!(events, (:running, refs))
                $(fail) && throw(problem)
            end)
        )
        throwing=@AdviceAfterThrowingWithArgs(
            :mutable,
            jp->:((e, refs)->push!(events, (:throwing, refs)))
        )
        after=@AdviceAfterWithArgs(:mutable, jp->:(refs->push!(events, (:after, refs))))
        typed=@AdviceBeforeWithArgs :typed (jp->:(refs->push!(events, (:typed, refs))))
        typedafter=@AdviceAfterWithArgs :typed (
            jp->:(refs->push!(events, (:typedafter, refs)))
        )
        result=run_fixture(
            (; init, body = Expr(:block, :(a[1])), observe = :(copy(events)));
            transform = ex->public_weave(
                ex,
                [
                    Aspect(@PointcutXPath("//ref"), typed & typedafter),
                    Aspect(@PointcutXPath("//ref"), before & running & throwing & after)
                ]
            )
        )
        @test result.exception===(fail ? Core.eval(result.scope, :problem) : nothing)
        records=Dict(result.observation)
        @test records[:before]!==records[:running]
        @test length(records[:before])==2
        @test length(records[:running])==1
        @test records[:after]!==records[:before]
        fail && @test records[:throwing]===records[:after]
        @test records[:typed]===((type = :index, value = 1),)
        @test records[:typedafter]===records[:typed]
    end
    fixture=(
        init = quote
            events=Any[]
            a=[10, 20]
            indices=[1]
        end,
        body = Expr(:block, :(a[indices])),
        observe = :((indices, copy(events)))
    )
    advice=@AdviceBeforeWithArgs :typed (jp->:(refs->begin
        push!(events, refs)
        refs[1].value[1]=2
    end))
    result=run_fixture(
        fixture;
        transform = ex->public_weave(ex, [Aspect(@PointcutXPath("//ref"), advice)])
    )
    @test result.value==[20]
    @test result.observation[2][1][1].value===result.observation[1]
end

@testset "Typed reference metadata holds resolved axes and intermediate values" begin
    for (expression, expected) in (
        (:(a[begin, end]), ((type = :index, value = (1, 2)),)),
        (:(a[1:2, :]), ((type = :index, value = (1:2, Colon())),)),
        (:(a[(1,)..., end]), ((type = :index, value = (1, 2)),)),
        (
            :(chain[1].value[end]),
            (
                (type = :index, value = 1),
                (type = :field, value = :value),
                (type = :index, value = 2)
            )
        )
    )
        fixture=(
            init = quote
                events=Any[]
                a=[10 20; 30 40]
                struct Box
                    value
                end
                chain=[Box([10, 20])]
            end,
            body = Expr(:block, expression),
            observe = :(copy(events))
        )
        advice=@AdviceBeforeWithArgs :typed (jp->:(refs->push!(events, refs)))
        result=run_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [Aspect(@PointcutXPath("//ref[not(ancestor::ref)]"), advice)]
            )
        )
        @test result.exception===nothing
        @test result.observation==[expected]
    end
    # Index-side rebinding must not replace the saved object or change caller scope.
    fixture=(
        init = :(events=Any[]),
        body = quote
            function caller()
                a=[7]
                other=[9]
                i=0
                capture=()->i
                value=a[(a = other; i = 1; i)]
                (value, a[1], capture())
            end
            caller()
        end,
        observe = :(copy(events))
    )
    advice=@AdviceBeforeWithArgs :typed (jp->:(refs->nothing))
    result=compare_fixture(
        fixture;
        transform = ex->public_weave(ex, [Aspect(@PointcutXPath("//ref"), advice)])
    )
    @test result.transformed.value==(7, 9, 1)
    # A failing intermediate getter leaves completion metadata unresolved.
    fixture=(
        init = quote
            events=Any[]
            a=Vector{Vector{Int}}()
            problem=nothing
        end,
        body = Expr(:block, :(a[1][1])),
        observe = :(copy(events))
    )
    after=@AdviceAfterWithArgs :typed (jp->:(refs->push!(events, refs)))
    result=run_fixture(
        fixture;
        transform = ex->public_weave(
            ex,
            [Aspect(@PointcutXPath("//ref[not(ancestor::ref)]"), after)]
        )
    )
    @test result.exception isa BoundsError
    @test result.observation==[nothing]
end

@testset "Reference monitors preserve resolution and exception priority" begin
    for layout in (:mutable, :typed),
        fail in (:none, :index, :get, :before, :running, :throwing, :after, :both)

        fixture=(
            init = quote
                events=Any[]
                failat=$(QuoteNode(fail))
                problems=Dict(
                    k=>ErrorException(string(k)) for
                    k in (:index, :get, :before, :running, :throwing, :after)
                )
                step(k) = begin
                    push!(events, k)
                    (
                        failat==k ||
                        (failat in (:throwing, :both) && k==:get) ||
                        (failat==:both && k in (:throwing, :after))
                    ) && throw(problems[k])
                end
                struct Target end
                Base.getindex(::Target, i) = (step(:get); 7)
                a=Target()
                index() = (step(:index); 1)
            end,
            body = Expr(:block, :(a[index()])),
            observe = :(copy(events))
        )
        # Exercise each public macro, then select the requested layout.
        before=@AdviceBeforeWithArgs :typed (jp->:(refs->step(:before)))
        running=@AdviceAfterReturningWithArgs :typed (jp->:((v, refs)->step(:running)))
        throwing=@AdviceAfterThrowingWithArgs :typed (
            jp->:((e, refs)->begin
                push!(events, (:throwing, e, refs))
                step(:throwing)
            end)
        )
        after=@AdviceAfterWithArgs :typed (jp->:(refs->begin
            push!(events, (:after, refs))
            step(:after)
        end))
        advice=before & running & throwing & after
        if layout==:mutable
            advice=AspectWeaver.Advices(;
                (
                    k=>AspectWeaver.Weaving.AdviceWithArgs(
                        getfield(advice, k).generator,
                        :mutable
                    ) for k in (:before, :after_returning, :after_throwing, :after)
                )...
            )
        end
        result=run_fixture(
            fixture;
            transform = ex->public_weave(ex, [Aspect(@PointcutXPath("//ref"), advice)])
        )
        expected=fail==:both ? :after : fail
        @test result.exception===(
            fail==:none ? nothing :
            Core.eval(result.scope, :(problems[$(QuoteNode(expected))]))
        )
        records=filter(x->x isa Tuple, result.observation)
        @test first.(records)==(fail in (:none, :after) ? [:after] : [:throwing, :after])
        for record in records
            @test record[end]==(
                fail==:index ? nothing :
                layout==:typed ? ((type = :index, value = 1),) :
                [(type = :index, value = 1)]
            )
            record[1]==:throwing && @test record[2]===Core.eval(
                result.scope,
                :(problems[$(QuoteNode(fail in (:throwing, :both) ? :get : fail))])
            )
        end
        @test count(==(:index), result.observation)==1
        fail==:none && @test result.observation[1:4]==[:index, :before, :get, :running]
    end
    for layout in (:mutable, :typed), transfer in (:return, :break)
        escape=transfer==:return ? :(return 7) : :(break)
        fixture=(
            init = :(events=Any[]),
            body = quote
                function caller()
                    a=[0]
                    i=0
                    capture=()->i
                    for k = 1:2
                        a[(i = 1; $escape)]
                    end
                    capture()
                end
                caller()
            end,
            observe = :(copy(events))
        )
        advice=AspectWeaver.Advices(
            after = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:(refs->push!(events, refs)),
                layout
            )
        )
        result=run_fixture(
            fixture;
            transform = ex->public_weave(ex, [Aspect(@PointcutXPath("//ref"), advice)])
        )
        @test result.exception===nothing
        @test result.value==(transfer==:return ? 7 : 1)
        @test result.observation==[nothing]
    end
end

@testset "Reference generator occurrences retain original ordering" begin
    for layout in (:mutable, :typed), failure in (false, true)
        generated=Symbol[]
        function insertion(kind, label)
            generator=jp->begin
                push!(generated, label)
                token=length(generated)
                :((args...)->push!(events, ($(QuoteNode(label)), $token)))
            end
            AspectWeaver.Advices(;
                kind=>AspectWeaver.Weaving.AdviceWithArgs(generator, layout)
            )
        end
        around=@AdviceRewrite((jp, ex)->begin
            push!(generated, :around)
            ex
        end)
        before=insertion(:before, :before)
        running=insertion(:after_returning, :running)
        throwing=insertion(:after_throwing, :throwing)
        after=insertion(:after, :after)
        mutablebefore=@AdviceBeforeWithArgs(
            :mutable,
            jp->begin
                push!(generated, :mutable)
                token=length(generated)
                :(refs->push!(events, (:mutable, $token)))
            end
        )
        fixture=(
            init = quote
                events=Any[]
                a=[7]
                index() = $(failure) ? error("index") : 1
            end,
            body = Expr(:block, :(a[index()])),
            observe = :(copy(events))
        )
        result=run_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [
                    Aspect(
                        @PointcutXPath("//ref"),
                        before & around & running & throwing & after
                    ),
                    Aspect(@PointcutXPath("//ref"), mutablebefore & after)
                ]
            )
        )
        # Generators run from the highest layer; a Rewrite needs its inner layers first.
        @test generated==[:before, :running, :throwing, :after, :mutable, :after, :around]
        # A failing index precedes every layer, so exit advice runs inner first.
        @test result.observation==(
            failure ? [(:after, 6), (:throwing, 3), (:after, 4)] :
            [(:before, 1), (:mutable, 5), (:after, 6), (:running, 2), (:after, 4)]
        )
    end
end

@testset "Tagged reference targets keep assertions and splats in the lowered code" begin
    run(ex) = begin
        scope = Module(gensym(:TaggedReference))
        Core.eval(scope, :(using AspectWeaver))
        failure = nothing
        value = try
            Core.eval(scope, ex)
        catch err
            failure = typeof(err)
        end
        (; failure, value)
    end
    before(layout) =
        layout == :typed ? @AdviceBeforeWithArgs(:typed, _ -> :((args...) -> nothing)) :
        @AdviceBeforeWithArgs(_ -> :((args...) -> nothing))
    for layout in (:typed, :mutable), target in ("Vector{String}", "Vector{Int}")
        asserted = Meta.parse("(@attr checked (a::$target))[1]")
        write = quote
            a = [1]
            $(Expr(:(=), asserted, 7))
            a
        end
        update = quote
            a = [1]
            $(Expr(:(+=), asserted, 7))
            a
        end
        read = quote
            a = [1]
            $asserted
        end
        for (source, pc) in (
            (write, :assignment_array),
            (update, :update_assignment),
            (read, :reference_array)
        )
            native = run(deepcopy(source))
            woven =
                run(weave(deepcopy(source), [Aspect(PC(pc; pattern = :a), before(layout))]))
            @test woven.failure == native.failure
            @test woven.value == native.value
        end
    end
    for layout in (:typed, :mutable)
        splatted = :(a[@attr(checked, indices...)])
        read = quote
            a = [7]
            indices = (1,)
            $splatted
        end
        write = quote
            a = [7]
            indices = (1,)
            $(Expr(:(=), splatted, 8))
            a
        end
        update = quote
            a = [7]
            indices = (1,)
            $(Expr(:(+=), splatted, 8))
            a
        end
        for (source, pc, expected) in (
            (read, :reference_array, 7),
            (write, :assignment_array, [8]),
            (update, :update_assignment, [15])
        )
            aspect = Aspect(PC(pc; pattern = :a), before(layout))
            @test run(deepcopy(source)).value == expected
            @test run(weave(deepcopy(source), [aspect])).value == expected
        end
    end
end

@testset "Top-level WithArgs references keep per-evaluation temporaries" begin
    owner = Module(gensym(:ReferenceReentry))
    Core.eval(owner, quote
        count = Ref(0)
        nested = Ref(false)
        output = Ref{Any}()
        nested_results = Int[]
        target() = [count[] += 1]
        function callback(refs)
            if !nested[]
                nested[] = true
                push!(nested_results, Core.eval(@__MODULE__, output[]))
            end
            nothing
        end
    end)
    aspect = Aspect(
        PC(:reference_array),
        @AdviceBeforeWithArgs(:typed, _ -> :(refs -> callback(refs)))
    )
    output = weave(:(target()[1]), [aspect]; call_scope = :complete)
    Base.invokelatest(getfield, owner, :output)[] = output
    @test Core.eval(owner, output) == 1
    @test Base.invokelatest(getfield, owner, :nested_results) == [2]
    quiet =
        Aspect(PC(:reference_array), @AdviceBeforeWithArgs(:typed, _ -> :(refs -> nothing)))
    lifetime = Module(gensym(:ReferenceLifetime))
    Core.eval(lifetime, quote
        references = WeakRef[]
        function target()
            value = zeros(UInt8, 4096)
            push!(references, WeakRef(value))
            value
        end
    end)
    for _ = 1:3
        Core.eval(lifetime, weave(:(target()[1]; nothing), [quiet]))
    end
    GC.gc(true)
    GC.gc(true)
    @test all(
        ref -> ref.value === nothing,
        Base.invokelatest(getfield, lifetime, :references)
    )
end
