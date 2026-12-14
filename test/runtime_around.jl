# These fixtures execute their complete enclosing lexical bodies at top level.
complete_runtime_weave(ex, aspects; kwargs...) =
    public_weave(ex, aspects; call_scope = :complete, kwargs...)

@testset "Runtime Around call continuations" begin
    pc = @PointcutCallFunction(:work)
    fixture = (
        init = :(events = Any[]),
        body = quote
            work(x; k = 1) = (push!(events, (:body, x, k)); x+k)
            work((push!(events, :arg); 3); k = (push!(events, :kw); 4))
        end,
        observe = :(copy(events))
    )
    for (advice, value, events) in (
        (@AdviceAround(jp -> :(p -> 99)), 99, [:arg, :kw]),
        (@ADAround(jp -> :(p -> p()+1)), 8, [:arg, :kw, (:body, 3, 4)]),
        (
            @AdviceAround(jp -> :(p -> p()+p())),
            14,
            [:arg, :kw, (:body, 3, 4), (:body, 3, 4)]
        ),
        (@AdviceAround(jp -> :(p -> p((9,), (k = 2,)))), 11, [:arg, :kw, (:body, 9, 2)])
    )
        result = run_fixture(
            fixture;
            transform = ex -> complete_runtime_weave(ex, [Aspect(pc, advice)])
        )
        @test result.exception === nothing
        @test result.value == value
        @test result.observation == events
        @test result.input_unchanged
    end
    inner = @AdviceAroundWithArgs(
        jp -> :(
            (p, refs, info) -> begin
                push!(events, (:inner, info.args, info.kargs, refs isa Tuple))
                p()
            end
        )
    )
    outer = @ADAroundArgs(jp -> :((p, refs, info) -> p((8,), (k = 5,))))
    result = run_fixture(
        fixture;
        transform = ex ->
            complete_runtime_weave(ex, [Aspect(pc, outer), Aspect(pc, inner)])
    )
    @test result.exception === nothing
    @test result.value == 13
    @test result.observation == [:arg, :kw, (:inner, (8,), (k = 5,), true), (:body, 8, 5)]
    mutable = @AdviceAroundWithArgs(
        :mutable,
        jp -> :(
            (p, refs, info) -> begin
                push!(events, (refs isa Vector, info.args isa Vector, info.kargs isa Dict))
                info.args[1] = 100
                p()
            end
        )
    )
    result = run_fixture(
        fixture;
        transform = ex -> complete_runtime_weave(ex, [Aspect(pc, mutable)])
    )
    @test result.exception === nothing
    @test result.value == 7
    @test result.observation == [:arg, :kw, (true, true, true), (:body, 3, 4)]
    empty = (init = :(nothing), body = quote
        work(x = 7; k = 2) = x+k
        work(1; k = 4)
    end, observe = :(nothing))
    result = run_fixture(
        empty;
        transform = ex -> complete_runtime_weave(
            ex,
            [Aspect(pc, @AdviceAround(jp -> :(p -> p((), NamedTuple()))))]
        )
    )
    @test result.exception === nothing
    @test result.value == 9
    for generated in (:(p -> p(1)), :(p -> p(; k = 2)))
        result = run_fixture(
            fixture;
            transform = ex -> complete_runtime_weave(
                ex,
                [Aspect(pc, @AdviceAround(jp -> generated))]
            )
        )
        @test result.exception isa ArgumentError
        @test occursin("Call proceed expects", sprint(showerror, result.exception))
    end
    docall = (
        init = :(events = Symbol[]),
        body = quote
            function work(f, x)
                push!(events, :call)
                f(x)
            end
            work(3) do x
                push!(events, :callback)
                x+1
            end
        end,
        observe = :(copy(events))
    )
    result = run_fixture(
        docall;
        transform = ex -> complete_runtime_weave(
            ex,
            [Aspect(pc, @AdviceAround(jp -> :(p -> p()+p())))]
        )
    )
    @test result.exception === nothing
    @test result.value == 8
    @test result.observation == [:call, :callback, :call, :callback]
end

@testset "Runtime Around nesting, legacy composition and exits" begin
    pc = @PointcutExecutionFunction(:work)
    fixture = (
        init = :(events = Symbol[]),
        body = quote
            work() = (push!(events, :body); 4)
            work()
        end,
        observe = :(copy(events))
    )
    inner = @AdviceAround(jp -> :(p -> begin
        push!(events, :inner)
        p()
    end))
    outer = @AdviceAround(jp -> :(p -> begin
        push!(events, :outer)
        p()+p()
    end))
    callbacks =
        @AdviceBefore(jp -> :(() -> push!(events, :before))) &
        @AdviceAfterReturning(jp -> :(x -> push!(events, :running))) &
        @AdviceAfter(jp -> :(() -> push!(events, :after)))
    result = run_fixture(
        fixture;
        transform = ex -> complete_runtime_weave(
            ex,
            [Aspect(pc, outer & callbacks), Aspect(pc, inner)]
        )
    )
    @test result.exception === nothing
    @test result.value == 8
    @test result.observation ==
          [:before, :outer, :inner, :body, :inner, :body, :running, :after]
    # A lower layer, including its Before/After advice, runs once per proceed.
    result = run_fixture(
        fixture;
        transform = ex -> complete_runtime_weave(
            ex,
            [Aspect(pc, outer), Aspect(pc, inner & callbacks)]
        )
    )
    @test result.exception === nothing
    @test result.value == 8
    @test result.observation == [
        :outer,
        :before,
        :inner,
        :body,
        :running,
        :after,
        :before,
        :inner,
        :body,
        :running,
        :after
    ]
    for aspects in (
        [Aspect(pc, @AdviceRewrite((jp, ex) -> :($ex+1))), Aspect(pc, outer)],
        [Aspect(pc, outer), Aspect(pc, @AdviceRewrite((jp, ex) -> :($ex+1)))]
    )
        result = run_fixture(fixture; transform = ex -> complete_runtime_weave(ex, aspects))
        @test result.exception === nothing
        @test result.value ==
              (aspects[1].advices.around isa AspectWeaver.Weaving.AdviceRewrite ? 9 : 10)
    end
    result = run_fixture(
        fixture;
        transform = ex -> complete_runtime_weave(
            ex,
            [
                Aspect(pc, outer),
                Aspect(pc, @AdviceAppendFront(jp -> :(push!(events, :append))))
            ]
        )
    )
    @test result.exception === nothing
    @test result.observation == [:outer, :append, :body, :append, :body]
    skipped = @AdviceAround(jp -> :(p -> 12))
    result = run_fixture(
        fixture;
        transform = ex -> complete_runtime_weave(ex, [Aspect(pc, skipped & callbacks)])
    )
    @test result.value == 12
    @test result.observation == [:before, :running, :after]
end

@testset "Runtime Around execution has fresh frames" begin
    fixture = (
        init = :(events = Any[]),
        body = quote
            work(x = (push!(events, :default); 3); k = 2, rest...) = begin
                x += 1
                local counter = 0
                for _ = 1:2
                    counter += 1
                end
                push!(events, (x, counter, k, rest))
                try
                    return x+k
                finally
                    push!(events, :finally)
                end
            end
            work(; k = 5, extra = 7)
        end,
        observe = :(copy(events))
    )
    advice = @AdviceAroundWithArgs(
        jp -> :((p, info) -> begin
            push!(events, (:context, info.args, info.kargs.k))
            p()+p()
        end)
    )
    result = run_fixture(
        fixture;
        transform = ex -> complete_runtime_weave(
            ex,
            [Aspect(@PointcutExecutionFunction(:work), advice)]
        )
    )
    @test result.exception === nothing
    @test result.value == 18
    @test result.observation[1:2] == [:default, (:context, (3,), 5)]
    @test result.observation[3] == result.observation[5]
    @test result.observation[3][1:3] == (4, 2, 5)
    @test result.observation[4] === result.observation[6] === :finally
    varargs = (
        init = :(nothing),
        body = :(
            begin
                work(x...; k = 1) = sum(x)+k
                work(2, 3; k = 4)
            end
        ),
        observe = :(nothing)
    )
    result = run_fixture(
        varargs;
        transform = ex -> complete_runtime_weave(
            ex,
            [Aspect(@PCExecFunc(:work), @ADAround(jp -> :(p -> p()+p())))]
        )
    )
    @test result.exception === nothing
    @test result.value == 18
    for (body, pointcut) in (
        (:(
            begin
                f = x -> (x += 1; x)
                f(3)
            end
        ), @PointcutExecutionArrow()),
        (:(
            begin
                f = function (x)
                    x += 1
                    return x
                end
                f(3)
            end
        ), @PointcutExecutionAnonymousFunction()),
        (:(map([3]) do x
            ;x += 1;
            x
        end), @PointcutExecutionDoBlock()),
        (:(
            begin
                function work(::Int)
                    4
                end
                work(3)
            end
        ), @PointcutExecutionFunction(:work))
    )
        result = run_fixture(
            (init = :(nothing), body = body, observe = :(nothing));
            transform = ex -> complete_runtime_weave(
                ex,
                [Aspect(pointcut, @AdviceAround(jp -> :(p -> p()+p())))]
            )
        )
        @test result.exception === nothing
        @test result.value == (
            pointcut isa AspectWeaver.Weaving.PointcutExecutionSyntax &&
            pointcut.syntax == "do" ? [8] : 8
        )
    end
    result = run_fixture(
        varargs;
        transform = ex -> complete_runtime_weave(
            ex,
            [Aspect(@PCExecFunc(:work), @AdviceAround(jp -> :(p -> p((), NamedTuple()))))]
        )
    )
    @test result.exception isa ArgumentError
    # `x...` is one positional binding; replacement supplies every binding.
    @test occursin(
        "expects 1 positional bindings; got 0",
        sprint(showerror, result.exception)
    )
end

@testset "Runtime Around execution replaces bindings" begin
    pc = @PointcutExecutionFunction(:work)
    run(body, aspects) = run_fixture(
        (init = :(events = Any[]), body, observe = :(copy(events)));
        transform = ex -> complete_runtime_weave(ex, aspects)
    )
    # Replacement re-runs the selected body without re-dispatch: annotations are not
    # re-applied and the original where binding is kept.
    result = run(
        quote
            work(x::T; k::Int = 1) where {T} = (T, x, k)
            work(3)
        end,
        [Aspect(pc, @AdviceAround(jp -> :(p -> (p(), p(("s",), (k = "kw",))))))]
    )
    @test result.value == ((Int, 3, 1), (Int, "s", "kw"))
    # Defaults are evaluated once at entry; inner layers observe replaced values.
    result = run(
        quote
            work(x = (push!(events, :default); 1); k = 2) = x+k
            work()
        end,
        [
            Aspect(pc, @AdviceAround(jp -> :(p -> p((10,), (k = 20,))))),
            Aspect(
                pc,
                @AdviceBeforeWithArgs(
                    jp -> :(info -> push!(events, (info.args, info.kargs)))
                )
            )
        ]
    )
    @test result.value == 30
    @test result.observation == [:default, ((10,), (k = 20,))]
    # proceed(info.args, info.kargs) is the identity replacement.
    identity_around = @AdviceAroundWithArgs(jp -> :((p, info) -> p(info.args, info.kargs)))
    result = run(
        quote
            work(x, ys...; k = 2, rest...) = (x, ys, k, values(rest))
            work(1, 2, 3; k = 4, z = 5)
        end,
        [Aspect(pc, identity_around)]
    )
    @test result.value == (1, (2, 3), 4, (z = 5,))
    # Destructuring runs inside every proceed on current values, and not at all
    # when the body is skipped.
    result = run(
        quote
            work((a, b)) = (push!(events, (a, b)); a+b)
            work((1, 2))
        end,
        [Aspect(pc, @AdviceAround(jp -> :(p -> p()+p(((5, 6),), NamedTuple()))))]
    )
    @test result.value == 14
    @test result.observation == [(1, 2), (5, 6)]
    result = run(quote
        work((a, b)) = a+b
        work(1)
    end, [Aspect(pc, @AdviceAround(jp -> :(p -> 0)))])
    @test result.exception === nothing && result.value == 0
    result = run(
        quote
            work((a, b)) = a+b
            work((1, 2))
        end,
        [Aspect(pc, @AdviceAround(jp -> :(p -> p((1,), NamedTuple()))))]
    )
    @test result.exception isa BoundsError
    # Return conversion applies to each proceed and to the layer result.
    result = run(
        quote
            work(x)::Float64 = x
            work(1)
        end,
        [Aspect(pc, @AdviceAround(jp -> :(p -> p((2,), NamedTuple())+1)))]
    )
    @test result.value === 3.0
    # Anonymous and do-block executions use the same binding layout.
    double = @AdviceAround(jp -> :(p -> p((10,), NamedTuple())))
    for (body, selector, expected) in (
        (:((x -> x+1)(3)), @PointcutExecutionArrow(), 11),
        (:(map([3]) do x
            x+1
        end), @PointcutExecutionDoBlock(), [11]),
        (:((function (x)
            x += 1
            x
        end)(3)), @PointcutExecutionAnonymousFunction(), 11)
    )
        result = run(body, [Aspect(selector, double)])
        @test result.exception === nothing
        @test result.value == expected
    end
    for (generated, message) in (
        (:(p -> p((1, 2), NamedTuple())), "expects 1 positional bindings; got 2"),
        (:(p -> p((1,), (z = 1,))), "expects keyword bindings (); got (:z,)"),
        (:(p -> p(1)), "Execution proceed expects ()")
    )
        result = run(quote
            work(x) = x
            work(1)
        end, [Aspect(pc, @AdviceAround(jp -> generated))])
        @test result.exception isa ArgumentError
        @test occursin(message, sprint(showerror, result.exception))
    end
end

@testset "Runtime Around typed return and exception identity" begin
    typed = (
        init = quote
            events = Symbol[]
            struct Converted
                n::Int
            end
            Base.convert(::Type{Int}, x::Converted) = (push!(events, :convert); x.n)
            rettype() = (push!(events, :type); Int)
        end,
        body = quote
            function work(x)::rettype()
                push!(events, :body)
                try
                    return Converted(x)
                finally
                    push!(events, :finally)
                end
            end
            work(3)
        end,
        observe = :(copy(events))
    )
    advice = @AdviceAround(
        jp -> :(p -> begin
            push!(events, :around)
            a, b = p(), p()
            push!(events, a isa Int && b isa Int ? :typed : :untyped)
            Converted(a+b)
        end)
    )
    result = run_fixture(
        typed;
        transform = ex ->
            complete_runtime_weave(ex, [Aspect(@PCExecFunc(:work), advice)])
    )
    @test result.exception === nothing
    @test result.value === 6
    @test result.observation == [
        :type,
        :around,
        :body,
        :finally,
        :convert,
        :body,
        :finally,
        :convert,
        :typed,
        :convert
    ]
    fixture = (
        init = :(
            begin
                events = Any[]
                sentinel = ErrorException("same")
            end
        ),
        body = quote
            work() = throw(sentinel)
            work()
        end,
        observe = :((copy(events), sentinel))
    )
    for pc in (@PointcutCallFunction(:work), @PointcutExecutionFunction(:work))
        caught = @AdviceAround(jp -> :(p -> try
            p()
        catch err
            ;push!(events, err === sentinel);
            17
        end))
        result = run_fixture(
            fixture;
            transform = ex -> complete_runtime_weave(ex, [Aspect(pc, caught)])
        )
        @test result.value == 17
        @test result.observation[1] == [true]
        throwing = @AdviceAfterThrowing(jp -> :(err -> push!(events, err === sentinel)))
        result = run_fixture(
            fixture;
            transform = ex -> complete_runtime_weave(
                ex,
                [Aspect(pc, @AdviceAround(jp -> :(p -> p())) & throwing)]
            )
        )
        @test result.exception === result.observation[2]
        @test result.observation[1] == [true]
    end
end

@testset "Runtime Around operands retain caller semantics" begin
    repeat = @AdviceAround(jp -> :(p -> p()+p()))
    fixture = (
        init = :(events = Any[]),
        body = quote
            work(xs...; k = 0) = (push!(events, (:body, xs, k)); sum(xs)+k)
            getcallee() = (push!(events, :callee); [work])
            index() = (push!(events, :index); 1)
            positional() = (push!(events, :splat); (2, 3))
            keywords() = (push!(events, :keywords); (k = 4,))
            getcallee()[index()](positional()...; keywords()...)
        end,
        observe = :(copy(events))
    )
    pc = @PointcutXPath("//call[@ref='%[]']")
    indexed = @AdviceAroundWithArgs(
        jp -> :(
            (p, refs, info) -> begin
                push!(events, (:ref, refs[1].type, refs[1].value, info.args, info.kargs))
                p()+p()
            end
        )
    )
    result = run_fixture(
        fixture;
        transform = ex -> complete_runtime_weave(ex, [Aspect(pc, indexed)])
    )
    @test result.exception === nothing
    @test result.value == 18
    @test result.observation == [
        :callee,
        :index,
        :splat,
        :keywords,
        (:ref, :index, 1, (2, 3), (k = 4,)),
        (:body, (2, 3), 4),
        (:body, (2, 3), 4)
    ]
    for body in (
        :(
            begin
                function caller()
                    work(x) = x
                    work(return 17)
                    99
                end
                caller()
            end
        ),
        :(
            begin
                function caller()
                    work(x) = x
                    x=0
                    work(x = 3)
                    x
                end
                caller()
            end
        ),
        :(
            begin
                function caller()
                    work(x) = x
                    n=0
                    for i = 1:3
                        work(i==2 ? break : (n+=1))
                    end
                    n
                end
                caller()
            end
        ),
        :(
            begin
                function caller()
                    work(x) = x
                    n=0
                    for i = 1:3
                        work(i==2 ? continue : (n+=1))
                    end
                    n
                end
                caller()
            end
        )
    )
        lexical = (init = :(nothing), body = body, observe = :(nothing))
        compare_fixture(
            lexical;
            transform = ex ->
                complete_runtime_weave(ex, [Aspect(@PCCallFunc(:work), repeat)])
        )
    end
end

@testset "Runtime Around XML prerequisites preserve node selection" begin
    for (body, qualified) in ((:(@time work(1)), false), (:(Base.@time work(1)), true))
        index = AspectWeaver.Weaving.structure_index(body)
        nodes = [
            type for (_, type) in values(index.occurrences) if
            type isa AspectWeaver.Weaving.MacroCallNode
        ]
        @test length(nodes) == 1
        @test (only(nodes).name isa Expr) == qualified
        @test length(AspectWeaver.Weaving.findpath(body, "//macrocall")) == 1
        @test length(AspectWeaver.Weaving.findpath(body, "//call[@name='work']")) == 1
    end
    for body in (:(work[1](2)), :(getcallee()[1](2)), :(getobject().work(2)))
        refs = AspectWeaver.Weaving.findpath(body, "//call[@ref]")
        @test length(refs) == 1
    end
end

@testset "Runtime Around rejects unsafe syntax before emission" begin
    advice = @AdviceAround(jp -> :(p -> p()))
    for (body, pc) in (
        (:(x=1), @PointcutAssignment(:x)),
        (:(
            for i = 1:2
                ;i
            end
        ), @PointcutFor()),
        (:(module UnsafeModule end), @PointcutModule(:UnsafeModule)),
        (:(work.([1, 2])), @PointcutCallFunction(:work)),
        (:(1 |> work), @PointcutCallFunction(:work)),
        (:(@generated work(x) = :x), @PointcutExecutionFunction(:work)),
        (:(function work()
            ;@goto endlabel;
            @label endlabel;
            1
        end), @PointcutExecutionFunction(:work)),
        (:(function work()
            ;Base.@goto endlabel;
            Base.@label endlabel;
            1
        end), @PointcutExecutionFunction(:work)),
        (
            Expr(
                :function,
                :(work()),
                Expr(
                    :block,
                    Expr(
                        :macrocall,
                        GlobalRef(Base, Symbol("@goto")),
                        LineNumberNode(1),
                        :endlabel
                    ),
                    Expr(
                        :macrocall,
                        GlobalRef(Base, Symbol("@label")),
                        LineNumberNode(1),
                        :endlabel
                    ),
                    1
                )
            ),
            @PointcutExecutionFunction(:work)
        ),
        (:(struct Box
            x
            Box() = new(1)
        end), @PointcutExecutionFunction(:Box)),
        (:(struct Box
            x
            Box() = :($(new(1)))
        end), @PointcutExecutionFunction(:Box)),
        (:(struct Box
            x
            Box() = :(:($$(new(1))))
        end), @PointcutExecutionFunction(:Box)),
        (:(function work()
            ;:(f($(
                begin
                    @goto endlabel
                    @label endlabel
                    1
                end
            )))
        end), @PointcutExecutionFunction(:work)),
        (:(macro work()
            ;1
        end), @PointcutXPath("//macro")),
        (:(@some_macro 1), @PointcutXPath("//macrocall"))
    )
        diagnostics = WeaveDiagnostic[]
        @test_throws ArgumentError weave(
            body,
            [Aspect(pc, advice)];
            strict = true,
            diagnostics
        )
        @test any(d -> d.kind == :unsupported, diagnostics)
        empty!(diagnostics)
        output = weave(body, [Aspect(pc, advice)]; strict = false, diagnostics)
        @test output isa Expr
        @test any(d -> d.kind == :unsupported, diagnostics)
        @test all(d -> d.kind != :matched || d.applied_count == 0, diagnostics)
        @test_throws ArgumentError AspectWeaver.Weaving.emit(
            AspectWeaver.Weaving.weaver([Aspect(pc, advice)])(body)
        )
    end
    @test_throws ArgumentError complete_runtime_weave(
        :(work(1)),
        [Aspect(@PCCallFunc(:work), @AdviceAround(jp -> 1))]
    )
    sentinel = ErrorException("generator")
    err = try
        complete_runtime_weave(
            :(work(1)),
            [Aspect(@PCCallFunc(:work), @AdviceAround(jp -> throw(sentinel)))]
        )
        nothing
    catch err
        err
    end
    @test err === sentinel
end

@testset "Runtime Around execution admits jumps closed inside a nested function" begin
    loop = quote
        i = 0
        @label top
        i += 1
        push!(events, (:loop, i))
        i < 3 && @goto top
        i
    end
    helpers = (
        function_form = Expr(:block, :(function helper()
            $loop
        end), :(helper())),
        arrow = Expr(:block, :(helper = () -> $loop), :(helper())),
        short = Expr(:block, :(helper() = $loop), :(helper())),
        do_block = Expr(
            :block,
            :(apply(f) = f()),
            Expr(:do, :(apply()), Expr(:->, Expr(:tuple), loop))
        ),
        nested_twice = Expr(:block, :(function helper()
            inner = () -> $loop
            inner()
        end), :(helper()))
    )
    advice = @AdviceAround(jp -> :(p -> (push!(events, :around); p())))
    twice = @AdviceAround(jp -> :(p -> (push!(events, :around); p() + p())))
    pc = @PointcutExecutionFunction("target")
    for (name, helper) in pairs(helpers), (around, runs) in ((advice, 1), (twice, 2))
        fixture = (
            init = :(events = Any[]),
            body = Expr(:block, :(function target()
                push!(events, :enter)
                value = $helper
                push!(events, :leave)
                value
            end), :(target())),
            observe = :(copy(events))
        )
        transform = ex -> complete_runtime_weave(ex, [Aspect(pc, around)])
        native = run_fixture(fixture)
        woven = run_fixture(fixture; transform)
        @test native.exception === nothing
        @test native.value == 3
        @test woven.exception === nothing
        @test woven.value == 3 * runs
        @test woven.observation[1] == :around
        @test count(==(:enter), woven.observation) == runs
        @test count(==(:leave), woven.observation) == runs
        @test count(e -> e isa Tuple, woven.observation) == 3 * runs
        @test filter(e -> e isa Tuple, woven.observation) ==
              repeat(filter(e -> e isa Tuple, native.observation), runs)
    end
    # An exception thrown after the nested jump keeps its type and event order.
    fixture = (
        init = :(events = Any[]),
        body = quote
            function target()
                helper() = begin
                    i = 0
                    @label top
                    i += 1
                    push!(events, (:loop, i))
                    i < 2 && @goto top
                    error("after jump")
                end
                helper()
            end
            target()
        end,
        observe = :(copy(events))
    )
    native = run_fixture(fixture)
    woven = run_fixture(
        fixture;
        transform = ex -> complete_runtime_weave(ex, [Aspect(pc, advice)])
    )
    @test native.exception isa ErrorException
    @test woven.exception isa ErrorException
    @test woven.exception.msg == native.exception.msg
    @test woven.observation == [:around; native.observation]
    # The scan itself: closed jumps in a nested frame pass; everything else is rejected.
    hazard = AspectWeaver.Weaving.runtime_execution_hazard
    closed = :(function h()
        ;@label l;
        @goto l
    end)
    @test isnothing(hazard(closed))
    @test isnothing(hazard(:(() -> (Base.@label l; Base.@goto l))))
    @test isnothing(hazard(:(h() = (@label l; @goto l))))
    @test isnothing(hazard(:(apply() do
        ;@label l;
        @goto l
    end)))
    @test !isnothing(hazard(:(@goto l)))
    globalref_goto =
        Expr(:macrocall, GlobalRef(Base, Symbol("@goto")), LineNumberNode(1), :l)
    globalref_label =
        Expr(:macrocall, GlobalRef(Base, Symbol("@label")), LineNumberNode(1), :l)
    @test !isnothing(hazard(globalref_goto))
    @test !isnothing(hazard(globalref_label))
    @test isnothing(hazard(Expr(:->, :(), Expr(:block, globalref_goto, globalref_label))))
    other_goto = Expr(:macrocall, GlobalRef(Main, Symbol("@goto")), LineNumberNode(1), :l)
    @test isnothing(hazard(other_goto))
    @test !isnothing(hazard(Expr(:block, closed, :(@label l))))
    @test !isnothing(hazard(Expr(:block, closed, :(@goto l))))
    constructor = Expr(:new, 1)
    @test !isnothing(hazard(Expr(:function, :(h()), Expr(:block, constructor))))
    @test !isnothing(hazard(Expr(:->, Expr(:tuple), Expr(:block, constructor))))
    @test !isnothing(
        hazard(
            Expr(:quote, Expr(:call, :f, Expr(:$, Expr(:->, Expr(:tuple), constructor))))
        )
    )
    @test !isnothing(hazard(:(:(f($(
        begin
            @goto l
            1
        end
    ))))))
    # A hazard in the body itself still rejects a body that also holds a closed jump.
    mixed = :(function work()
        ;helper() = (@label l; @goto l);
        @goto outer;
        @label outer;
        1
    end)
    diagnostics = WeaveDiagnostic[]
    pcw = @PointcutExecutionFunction(:work)
    @test_throws ArgumentError weave(
        mixed,
        [Aspect(pcw, advice)];
        strict = true,
        diagnostics
    )
    empty!(diagnostics)
    @test weave(mixed, [Aspect(pcw, advice)]; strict = false, diagnostics) isa Expr
    @test any(d -> d.kind == :unsupported, diagnostics)
    @test all(d -> d.kind != :matched || d.applied_count == 0, diagnostics)
    # A closed nested jump alone weaves in strict mode without a diagnostic.
    diagnostics = WeaveDiagnostic[]
    clean = :(function work()
        ;helper() = (@label l; @goto l);
        1
    end)
    @test weave(clean, [Aspect(pcw, advice)]; strict = true, diagnostics) isa Expr
    @test all(d -> d.kind != :unsupported, diagnostics)
end

@testset "Runtime Around execution treats quoted syntax as data" begin
    fixture = (
        init = :(events = Any[]),
        body = quote
            target1() = :(new(1))
            target2() = :(
                begin
                    @goto endlabel
                    @label endlabel
                end
            )
            target3() = :(:($(new(1))))
            target4(x) = :(f($x, new(2)))
            target5() = (QuoteNode(:new), Expr(:new, 1))
            target6() = Meta.quot(:(Base.@label l))
            (target1(), target2(), target3(), target4(:y), target5(), target6())
        end,
        observe = :(copy(events))
    )
    advice = @AdviceAround(jp -> :(p -> (push!(events, :around); p())))
    pc = @PointcutExecutionFunction("target")
    native = run_fixture(fixture)
    woven = run_fixture(
        fixture;
        transform = ex -> complete_runtime_weave(ex, [Aspect(pc, advice)])
    )
    @test native.exception === nothing
    @test woven.exception === nothing
    @test isequal(woven.value, native.value)
    @test native.value[1] == :(new(1))
    @test woven.value[4] == :(f(y, new(2)))
    @test woven.observation == fill(:around, 6)
    @test woven.input_unchanged
end

@testset "Around return conversion skips values of the declared type" begin
    fixture = (
        init = quote
            events = Any[]
            abstract type A end
            struct B <: A end
            struct C end
            struct D <: A end
            struct E end
            Base.convert(::Type{A}, x::B) = (push!(events, (:convert, :B)); x)
            Base.convert(::Type{A}, x::C) = (push!(events, (:convert, :C)); D())
            Base.convert(::Type{A}, x::E) = (push!(events, (:convert, :E)); x)
        end,
        body = quote
            f3(x)::A = x
            map(v -> try
                nameof(typeof(f3(v)))
            catch err
                typeof(err)
            end, (B(), C(), E()))
        end,
        observe = :(copy(events))
    )
    pc = PC(:execution_function; pattern = :f3)
    noop = @AdviceAround(jp -> :(p -> p()))
    for aspects in (
        [Aspect(pc, noop)],
        [Aspect(pc, @AdviceRewrite((jp, ex) -> ex))],
        [Aspect(pc, noop), Aspect(pc, noop)],
        [Aspect(pc, @AdviceRewrite((jp, ex) -> ex)), Aspect(pc, noop)]
    )
        compared = compare_fixture(fixture; transform = ex -> weave(ex, aspects))
        @test compared.original.observation == [(:convert, :C), (:convert, :E)]
    end
    # A value returned by the Around function itself is converted only when needed.
    replacing = @AdviceAround(jp -> :(p -> (p(); C())))
    result = run_fixture(fixture; transform = ex -> weave(ex, [Aspect(pc, replacing)]))
    @test result.exception === nothing
    @test result.observation ==
          [(:convert, :C), (:convert, :C), (:convert, :C), (:convert, :E)]
end

@testset "Around distinguishes ordinary new from allocation syntax" begin
    source = quote
        new(x) = x + 1
        work(x) = new(x)
        work(1)
    end
    advice = Aspect(
        PC(:execution_function; pattern = :work),
        @AdviceAround(_ -> :(proceed -> proceed()))
    )
    @test Core.eval(Module(), weave(source, [advice])) == 2
    source = quote
        struct Box{T}
            x::T
            Box(x::T) where T = new{T}(x)
        end
        Box(1).x
    end
    advice = Aspect(
        PC(:execution_function; pattern = :Box),
        @AdviceAround(_ -> :(proceed -> proceed()))
    )
    @test_throws ArgumentError weave(source, [advice])
end

@testset "Around hazard validation creates no unused argument symbols" begin
    W = AspectWeaver.Weaving
    function generated_symbols(f)
        f()
        number(s) = parse(Int, match(r"(\d+)$", String(s)).captures[1])
        before = number(gensym(:validation_boundary))
        value = f()
        after = number(gensym(:validation_boundary))
        (value, after - before - 1)
    end
    for n in (0, 1, 8, 64)
        args = [:(::Int) for _ = 1:n]
        definition = Expr(:function, Expr(:call, :work, args...), Expr(:block, 7))
        param =
            W.JoinPointParamExecutionFunction(definition, :work, args, definition.args[2])
        result, symbols = generated_symbols(() -> W.validate_runtime_around(param))
        @test result === nothing
        @test symbols == 0
    end
    advice = Aspect(
        PC(:execution_function; pattern = :work),
        @AdviceAround(_ -> :(proceed -> proceed()))
    )
    for (definition, call) in (
        (:(work(::Int) = 7), :(work(1))),
        (:(work(_, __) = 8), :(work(1, 2))),
        (:(work((a, b)) = a + b), :(work((2, 3)))),
        (:(work((; a, b)) = a + b), :(work((a = 2, b = 4)))),
        (:(work(::Int; x = 2, kw...) = x + length(kw)), :(work(1; x = 3, z = 4))),
        (:(work(; _ = 1, x = 2) = x), :(work(; x = 4))),
        (:(work(@nospecialize(x)) = x), :(work(7))),
        (:(work(@nospecialize(::Int)) = 9), :(work(1)))
    )
        source = Expr(:toplevel, definition, call)
        native = Core.eval(Module(gensym(:NativeArguments)), source)
        woven = Core.eval(Module(gensym(:WovenArguments)), weave(source, [advice]))
        @test woven == native
    end
    body = :(@goto missing)
    param = W.JoinPointParamExecutionFunction(:(work(::Int) = 1), :work, [:(::Int)], body)
    rejection, symbols = generated_symbols(() -> W.validate_runtime_around(param))
    @test rejection isa ArgumentError
    @test occursin("goto", rejection.msg)
    @test symbols == 0
end
