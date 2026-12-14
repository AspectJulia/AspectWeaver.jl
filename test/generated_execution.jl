using REPL # Installs Base.Docs.doc display methods for standalone test execution.
# Runtime callbacks below use explicit bindings; ordinary Before is unchanged.
const GENERATED_TEST_EVENTS = Any[]
const GENERATED_TEST_FACTORY = Ref(0)
generated_test_callable() = push!(GENERATED_TEST_EVENTS, :callable)
generated_test_factory() = (GENERATED_TEST_FACTORY[] += 1; generated_test_callable)
function generated_test_callback(tag = :before)
    Expr(
        :(->),
        Expr(:tuple),
        Expr(
            :call,
            GlobalRef(Base, :push!),
            GlobalRef(@__MODULE__, :GENERATED_TEST_EVENTS),
            QuoteNode(tag)
        )
    )
end
function generated_test_scope(source, aspects; kwargs...)
    scope=Module(gensym(:GeneratedExecution))
    Core.eval(scope, weave(source, aspects; kwargs...))
    scope
end
function generated_test_attempt(scope, ex)
    try
        (value = Core.eval(scope, ex), exception = nothing)
    catch err
        (value = nothing, exception = typeof(err))
    end
end

@testset "Generated execution preserves native specialization" begin
    source=:(@generated function target(x::T, ys::Vararg{Any, N}) where {T, N}
        :(($T, $N, x, ys))
    end)
    pc=AspectWeaver.PointcutExecutionFunction(nothing)
    aspects=[Aspect(pc, @AdviceBefore(jp->generated_test_callback()))]
    original=deepcopy(source)
    @test length(select_joinpoints(source, pc).occurrences)==1
    @test length(select_joinpoints(source, @PointcutXPath("//function")).occurrences)==1
    @test isempty(select_joinpoints(source, @PointcutCallFunction(:tuple)).occurrences)
    for preserve in (true, false)
        empty!(GENERATED_TEST_EVENTS)
        config=AspConfig(preserve_linenumbernodes = preserve)
        native=generated_test_scope(source, Aspect[]; config)
        woven=generated_test_scope(source, aspects; config)
        @test Core.eval(woven, :(Base.precompile(target, (Int, Int))))
        @test !isempty(
            Core.eval(woven, :(Base.return_types(target, Tuple{Float64, Float64})))
        )
        @test isempty(GENERATED_TEST_EVENTS)
        for ex in (
            :(target(1, 2)),
            :(target(3, 4)),
            :(target(1.5, 2.5)),
            :(invoke(target, Tuple{Real, Real}, 1, 2)),
            :(invoke(target, Tuple{Int, Int}, 5, 6))
        )
            n=generated_test_attempt(native, ex)
            w=generated_test_attempt(woven, ex)
            @test n.exception===nothing && w.exception===nothing
            @test n==w
        end
        @test GENERATED_TEST_EVENTS==fill(:before, 5)
    end
    @test isequal(source, original)
    context=prepare_inspection_context(source)
    preview=preview_weave(context, aspects)
    @test preview.summary.selected_count==1 && preview.summary.applied_count==1
    @test length(only(preview.selections).occurrences)==1
    @test length(select_joinpoints(context, pc).occurrences)==1
    preview2=preview_weave(source, aspects)
    @test preview.summary==preview2.summary
    @test weave(source, Aspect[])==weave(
        source,
        [Aspect(@PointcutExecutionFunction(:missing), only(aspects).advices)]
    )
end

@testset "Generated construction/runtime and callback boundaries" begin
    pc=AspectWeaver.PointcutExecutionFunction(nothing)
    before=@AdviceBefore(jp->generated_test_callback())
    forms=:(@generated function target(x)
        x <: Integer && return :x
        x <: AbstractString && return QuoteNode(:quoted)
        :(x+x)
    end)
    scope=generated_test_scope(forms, [Aspect(pc, before)])
    empty!(GENERATED_TEST_EVENTS)
    for (ex, value) in (
        (:(target(1)), 1),
        (:(target(2)), 2),
        (:(target("s")), :quoted),
        (:(target(1.5)), 3.0)
    )
        @test Core.eval(scope, ex)==value
    end
    @test GENERATED_TEST_EVENTS==fill(:before, 4)
    recursive=:(@generated function target(x)
        ;:(x<=zero(x) ? x : target(x-one(x)));
    end)
    n=generated_test_scope(recursive, Aspect[])
    w=generated_test_scope(recursive, [Aspect(pc, before)])
    empty!(GENERATED_TEST_EVENTS)
    for (ex, total) in ((:(target(3)), 4), (:(target(3)), 8), (:(target(Int32(2))), 11))
        nr=generated_test_attempt(n, ex)
        wr=generated_test_attempt(w, ex)
        @test nr.exception===nothing && wr.exception===nothing && nr==wr
        @test wr.value==0
        @test length(GENERATED_TEST_EVENTS)==total
    end
    for body in (:(
        begin
            local x
            x
        end
    ), :(
        begin
            global x
            x
        end
    ))
        source=Expr(
            :macrocall,
            Symbol("@generated"),
            LineNumberNode(1, :returned_declaration),
            Expr(
                :function,
                Expr(:call, :target, :x),
                Expr(:block, LineNumberNode(1, :generator), QuoteNode(body))
            )
        )
        n=generated_test_scope(source, Aspect[])
        w=generated_test_scope(source, [Aspect(pc, before)])
        @test generated_test_attempt(n, :(target(1)))==generated_test_attempt(
            w,
            :(target(1))
        )
    end
    source=:(@generated function target(x)
        ;:(x+x);
    end)
    early=Expr(
        :(->),
        Expr(:tuple),
        Expr(
            :block,
            Expr(
                :return,
                Expr(
                    :call,
                    GlobalRef(Base, :push!),
                    GlobalRef(@__MODULE__, :GENERATED_TEST_EVENTS),
                    QuoteNode(:early)
                )
            ),
            Expr(
                :call,
                GlobalRef(Base, :push!),
                GlobalRef(@__MODULE__, :GENERATED_TEST_EVENTS),
                QuoteNode(:unreachable)
            )
        )
    )
    w=generated_test_scope(
        source,
        [Aspect(pc, @AdviceBefore(jp->deepcopy(early))), Aspect(pc, before)]
    )
    empty!(GENERATED_TEST_EVENTS)
    @test Core.eval(w, :(target(2)))==4
    @test GENERATED_TEST_EVENTS==[:early, :before]
    factory=Expr(:call, GlobalRef(@__MODULE__, :generated_test_factory))
    w=generated_test_scope(source, [Aspect(pc, @AdviceBefore(jp->deepcopy(factory)))])
    GENERATED_TEST_FACTORY[]=0
    empty!(GENERATED_TEST_EVENTS)
    @test Core.eval(w, :(target(2)))==4
    @test GENERATED_TEST_FACTORY[]==1 && GENERATED_TEST_EVENTS==[:callable]
    throwing=Expr(
        :(->),
        Expr(:tuple),
        Expr(
            :call,
            GlobalRef(Base, :throw),
            Expr(:call, GlobalRef(Base, :ArgumentError), "callback")
        )
    )
    w=generated_test_scope(source, [Aspect(pc, @AdviceBefore(jp->deepcopy(throwing)))])
    @test generated_test_attempt(w, :(target(1))).exception===ArgumentError
    bodythrow=:(@generated function target(x)
        ;:(throw(ArgumentError("body")));
    end)
    w=generated_test_scope(bodythrow, [Aspect(pc, before)])
    empty!(GENERATED_TEST_EVENTS)
    @test generated_test_attempt(w, :(target(1))).exception===ArgumentError
    @test GENERATED_TEST_EVENTS==[:before]
end

@testset "Generated unsupported outputs are atomic and observable" begin
    source=:(@generated function target(x::T) where T
        ;:x;
    end)
    pc=AspectWeaver.PointcutExecutionFunction(nothing)
    bad=Any[
        :(() -> x),
        :(() -> (x=0)),
        :(() -> T),
        :(() -> (() -> 1)),
        :(() -> (function nested()
            ;1
        end)),
        :(() -> [i for i = 1:2]),
        :(() -> (@time 1)),
        Expr(:return, 1),
        :(
            () ->
                (Main.V02_COUNTS["CSV"]["site"] = get(Main.V02_COUNTS["CSV"], "site", 0)+1)
        )
    ]
    calls=Symbol[]
    for code in bad
        empty!(calls)
        aspects=[
            Aspect(pc, @AdviceBefore(jp->begin
                push!(calls, :first)
                generated_test_callback()
            end)),
            Aspect(pc, @AdviceBefore(jp->begin
                push!(calls, :second)
                deepcopy(code)
            end))
        ]
        records=WeaveDiagnostic[]
        output=weave(
            source,
            aspects;
            strict = false,
            diagnostics = records,
            preserve_source = true
        )
        @test calls==[:first, :second]
        @test output==weave(source, Aspect[]; preserve_source = true)
        matched=filter(d->d.kind==:matched, records)
        @test getproperty.(matched, :selected_count)==[1, 1]
        @test getproperty.(matched, :applied_count)==[0, 0]
        @test any(d->d.kind==:unsupported, records)
        empty!(calls)
        @test_throws ArgumentError weave(source, aspects; strict = true)
        @test calls==[:first, :second]
    end
    calls=Symbol[]
    mixed=quote
        function ordinary(x)
            x
        end
        @generated function target(x)
            :x
        end
    end
    good=Aspect(
        @PointcutExecutionFunction(:ordinary),
        @AdviceBefore(jp->begin
            push!(calls, :ordinary)
            generated_test_callback()
        end)
    )
    unsupported=Aspect(
        @PointcutExecutionFunction(:target),
        @AdviceAround(jp->begin
            push!(calls, :unsupported)
            :(proceed -> proceed())
        end)
    )
    @test_throws ArgumentError weave(mixed, [good, unsupported])
    @test isempty(calls)
    @test_throws ArgumentError AspectWeaver.Weaving.weaver([unsupported])(mixed)
    @test isempty(calls)
    direct=Aspect(pc, @AdviceBefore(jp->:(() -> x)))
    @test_throws ArgumentError AspectWeaver.Weaving.emit(
        AspectWeaver.Weaving.weaver([direct])(source)
    )
    # One rejected generated occurrence changes only one hit's applied count.
    calls=Symbol[]
    records=WeaveDiagnostic[]
    aspect=Aspect(
        pc,
        @AdviceBefore(jp->begin
            push!(calls, jp.name)
            jp.name==:target ? :(() -> x) : generated_test_callback()
        end)
    )
    output=weave(mixed, [aspect]; strict = false, diagnostics = records)
    report=only(filter(d->d.kind==:matched, records))
    @test report.selected_count==2 && report.applied_count==1
    @test calls==[:ordinary, :target]
    scope=Module(gensym(:MixedGenerated))
    Core.eval(scope, output)
    empty!(GENERATED_TEST_EVENTS)
    @test Core.eval(scope, :((ordinary(1), target(2))))==(1, 2)
    @test GENERATED_TEST_EVENTS==[:before]
    empty!(calls)
    # A later static rejection cancels earlier accepted advice at that same site.
    records=WeaveDiagnostic[]
    output=weave(
        source,
        [
            Aspect(pc, @AdviceBefore(jp->begin
                push!(calls, :unexpected)
                generated_test_callback()
            end)),
            Aspect(pc, @AdviceAround(jp->begin
                push!(calls, :unexpected)
                :(proceed -> proceed())
            end))
        ];
        strict = false,
        diagnostics = records,
        preserve_source = true
    )
    @test isempty(calls)
    @test output==weave(source, Aspect[]; preserve_source = true)
    @test all(d->d.applied_count==0, filter(d->d.kind==:matched, records))
end

generated_test_record(tag = :call; phase = :none) =
    push!(GENERATED_TEST_EVENTS, (tag, phase))
generated_test_keyed_factory(; phase) = () -> generated_test_record(:factory; phase)

@testset "Generated callbacks accept keyword calls" begin
    source=:(@generated function target(x)
        ;:(x+x);
    end)
    pc=AspectWeaver.PointcutExecutionFunction(nothing)
    record=GlobalRef(@__MODULE__, :generated_test_record)
    semicolon=Expr(
        :(->),
        Expr(:tuple),
        Expr(:call, record, Expr(:parameters, Expr(:kw, :phase, QuoteNode(:before))))
    )
    @test semicolon.args[2]==:($record(; phase = :before))
    direct=Expr(
        :(->),
        Expr(:tuple),
        Expr(:call, record, QuoteNode(:after), Expr(:kw, :phase, QuoteNode(:after)))
    )
    @test direct.args[2]==:($record(:after, phase = :after))
    # The keyword name is syntax, so it is not checked against the arrow's binding.
    returning=:(value -> $record(value; phase = value))
    @test AspectWeaver.Weaving.capturefree_generated_callback(
        :(phase -> $record(; phase)),
        1
    )
    callable=:($(GlobalRef(@__MODULE__, :generated_test_keyed_factory))(; phase = :made))
    aspects=[
        Aspect(pc, @AdviceBefore(jp->deepcopy(semicolon))),
        Aspect(pc, @AdviceAfter(jp->deepcopy(direct))),
        Aspect(pc, @AdviceAfterReturning(jp->deepcopy(returning)))
    ]
    w=generated_test_scope(source, aspects)
    empty!(GENERATED_TEST_EVENTS)
    @test Core.eval(w, :(Base.precompile(target, (Int,))))
    @test !isempty(Core.eval(w, :(Base.return_types(target, Tuple{Float64}))))
    @test isempty(GENERATED_TEST_EVENTS)
    @test Core.eval(w, :(target(2)))==4
    @test Core.eval(w, :(target(3)))==6
    @test GENERATED_TEST_EVENTS==[
        (:call, :before),
        (4, 4),
        (:after, :after),
        (:call, :before),
        (6, 6),
        (:after, :after)
    ]
    # A non-arrow callable may pass keywords to its factory call, which runs
    # with each execution of the target.
    w=generated_test_scope(source, [Aspect(pc, @AdviceBefore(jp->deepcopy(callable)))])
    empty!(GENERATED_TEST_EVENTS)
    @test Core.eval(w, :(Base.precompile(target, (Int,))))
    @test isempty(GENERATED_TEST_EVENTS)
    @test Core.eval(w, :((target(1), target(2))))==(2, 4)
    @test GENERATED_TEST_EVENTS==[(:factory, :made), (:factory, :made)]
    bad=Any[
        :(() -> $record(; phase = x)),
        :(() -> $record(phase = x)),
        :(value -> $record(; phase = other)),
        :(() -> $record(; phase)),
        :(() -> $record(; kws...)),
        :(() -> $record(kws...)),
        Expr(
            :(->),
            Expr(:tuple),
            Expr(:call, record, Expr(:kw, Expr(:(::), :phase, :Symbol), 1))
        ),
        Expr(:(->), Expr(:tuple), Expr(:call, record, Expr(:kw, :phase))),
        Expr(:(->), Expr(:tuple), Expr(:call, record, Expr(:kw, :phase, 1, 2))),
        Expr(:(->), Expr(:tuple), Expr(:call, record, Expr(:kw, GlobalRef(Base, :x), 1))),
        Expr(
            :(->),
            Expr(:tuple),
            Expr(:call, record, Expr(:parameters, Expr(:(=), :phase, 1)))
        ),
        Expr(
            :(->),
            Expr(:tuple),
            Expr(:call, record, 1, Expr(:parameters, Expr(:kw, :phase, 1)))
        ),
        Expr(
            :(->),
            Expr(:tuple),
            Expr(:call, record, Expr(:parameters, Expr(:parameters, Expr(:kw, :phase, 1))))
        ),
        Expr(:(->), Expr(:tuple), Expr(:call, Expr(:kw, :phase, 1))),
        Expr(:(->), Expr(:tuple), Expr(:call, Expr(:parameters), record)),
        Expr(:(->), Expr(:tuple), Expr(:tuple, Expr(:parameters, Expr(:kw, :phase, 1)))),
        Expr(:(->), Expr(:tuple), Expr(:vect, Expr(:kw, :phase, 1))),
        Expr(:(->), Expr(:tuple), Expr(:kw, :phase, 1)),
        Expr(:(->), Expr(:tuple), Expr(:parameters, Expr(:kw, :phase, 1)))
    ]
    for code in bad
        records=WeaveDiagnostic[]
        output=weave(
            source,
            [Aspect(pc, @AdviceBefore(jp->deepcopy(code)))];
            strict = false,
            diagnostics = records,
            preserve_source = true
        )
        @test output==weave(source, Aspect[]; preserve_source = true)
        @test any(d->d.kind==:unsupported, records)
    end
end

@testset "Generated static capability bounds and markers" begin
    pc=AspectWeaver.PointcutExecutionFunction(nothing)
    calls=Ref(0)
    advice=@AdviceBefore(jp->begin
        calls[]+=1
        generated_test_callback()
    end)
    unsupported=Any[
        :(@generated function target(::Int)
            ;:(1);
        end),
        :(@generated function target((a, b))
            ;:(1);
        end),
        :(@generated function target(_)
            ;:(1);
        end),
        :(@generated function target(__)
            ;:(1);
        end),
        :(@generated function target(___::Int)
            ;:(1);
        end),
        :(@generated function target(x, __...)
            ;:x;
        end),
        :(@generated function target(x; __)
            ;:x;
        end),
        :(@generated function target(x; __::Int = 1)
            ;:x;
        end),
        :(My.@inline @generated function target(x)
            ;:x;
        end),
        :(@inline @unknown @generated function target(x)
            ;:x;
        end),
        :(function target(x)
            ;if @generated
                :x
            else
                x
            end;
        end),
        :(struct GeneratedInnerConstructor
            @generated function GeneratedInnerConstructor(x)
                :(new(x))
            end
        end)
    ]
    for binding in (
        :(T=Int),
        :((T, x)=(Int, x)),
        :(T::Any=Int),
        :(T+=1),
        Expr(:local, :T),
        Expr(:global, :T),
        Expr(:quote, Expr(:$, :(T=Int))),
        Expr(:foreigncall, :x),
        :(ccall(:fake, Int, ())),
        Expr(:let, Expr(:block, :T), :x),
        :(local (alias, T)=(Int, Int)),
        :((; T)=(; T = Int)),
        :(
            for T in (Int,)
            end
        ),
        :(f(T) = T),
        :(T(y) = y)
    )
        push!(
            unsupported,
            Expr(
                :macrocall,
                Symbol("@generated"),
                LineNumberNode(1, :static_bound),
                Expr(
                    :function,
                    Expr(:where, Expr(:call, :target, Expr(:(::), :x, :T)), :T),
                    Expr(:block, LineNumberNode(1, :static_body), binding, QuoteNode(:x))
                )
            )
        )
    end
    for source in unsupported
        calls[]=0
        records=WeaveDiagnostic[]
        @test_throws ArgumentError weave(
            source,
            [Aspect(pc, advice)];
            diagnostics = records
        )
        @test calls[]==0
        @test any(d->d.kind==:unsupported, records)
        output=weave(
            source,
            [Aspect(pc, advice)];
            strict = false,
            diagnostics = WeaveDiagnostic[],
            preserve_source = true
        )
        @test output==weave(source, Aspect[]; preserve_source = true)
        @test calls[]==0
    end
    unnamed(source) =
        try
            weave(source, [Aspect(pc, advice)])
            nothing
        catch err
            err isa ArgumentError || rethrow()
            replace(err.msg, r" at .*?:\d+, " => " ")
        end
    expected=unnamed(:(@generated function target(_)
        ;:(1);
    end))
    @test occursin("named arguments only", expected)
    for (source, value) in (
        (:(@generated function target(__)
            ;:(1);
        end), 1),
        (:(@generated function target(x; ___ = 1)
            ;:x;
        end), 123)
    )
        @test Core.eval(generated_test_scope(source, Aspect[]), :(target(123)))==value
        @test unnamed(source)==expected
    end
    source=:(@generated function target(_x, x_; __x = 2)
        ;:((_x, x_, __x));
    end)
    empty!(GENERATED_TEST_EVENTS)
    scope=generated_test_scope(source, [Aspect(pc, advice)])
    @test Core.eval(scope, :(target(1, 3)))==(1, 3, 2)
    @test GENERATED_TEST_EVENTS==[:before]
    source=:(@generated function target(x)
        ;:x;
    end)
    for name in (
        Expr(:(.), :Base, QuoteNode(Symbol("@generated"))),
        GlobalRef(Base, Symbol("@generated"))
    )
        qualified=deepcopy(source)
        qualified.args[1]=name
        scope=generated_test_scope(qualified, [Aspect(pc, advice)])
        @test Core.eval(scope, :(target(1)))==1
    end
    custom=deepcopy(source)
    custom.args[1]=Expr(:(.), :My, QuoteNode(Symbol("@generated")))
    index=AspectWeaver.Weaving.structure_index(custom)
    types=[
        t for (_, t) in values(index.occurrences) if
        t isa AspectWeaver.Weaving.FunctionDefinitionNode
    ]
    @test length(types)==1 && isnothing(only(types).generated)
    @test isempty(select_joinpoints(Expr(:quote, source), pc).occurrences)
    @test isempty(select_joinpoints(Expr(:block, QuoteNode(source)), pc).occurrences)
    @test_throws ArgumentError weave(
        source,
        [Aspect(@PointcutXPath("//macrocall"), advice)]
    )
end

@testset "Generated construction may read where parameters" begin
    pc=AspectWeaver.PointcutExecutionFunction(nothing)
    bodies=(
        quote
            local alias=T
            :(x isa $alias)
        end,
        quote
            local value::Type{T}=T
            local declared::T
            :(x isa $value)
        end,
        quote
            table=Dict{Any, Any}()
            table[T]=:(x isa $T)
            table[T]
        end,
        quote
            boxes=Dict{Any, Any}(T=>Ref{Any}(nothing))
            boxes[T].x=:(x isa $T)
            boxes[T].x
        end
    )
    for body in bodies
        source=Expr(
            :macrocall,
            Symbol("@generated"),
            LineNumberNode(1, :reads_parameter),
            Expr(
                :function,
                Expr(:where, Expr(:call, :target, Expr(:(::), :x, :T)), :T),
                body
            )
        )
        n=generated_test_scope(source, Aspect[])
        w=generated_test_scope(
            source,
            [Aspect(pc, @AdviceBefore(jp->generated_test_callback()))]
        )
        for arg in (1, "s")
            empty!(GENERATED_TEST_EVENTS)
            wr=generated_test_attempt(w, :(target($arg)))
            @test wr==generated_test_attempt(n, :(target($arg)))
            @test wr.value===true
            @test GENERATED_TEST_EVENTS==[:before]
        end
    end
end

@testset "Generated execution accepts every where parameter bound form" begin
    pc = AspectWeaver.PointcutExecutionFunction(nothing)
    aspects = [
        Aspect(pc, @AdviceBefore(jp -> generated_test_callback(:before))),
        Aspect(pc, @AdviceAfter(jp -> generated_test_callback(:after)))
    ]
    lower_first = Expr(:comparison, :Number, :(>:), :T, :(>:), :Int)
    # Julia 1.10 rejects `U >: T >: L` in `where` natively; test it where it is accepted.
    native_lower_first = try
        Core.eval(Module(), :(probe(x::T) where {$lower_first} = x))
        true
    catch
        false
    end
    binders = Any[
        :T,
        :(T <: Number),
        :(T >: Int),
        Expr(:comparison, :Int, :(<:), :T, :(<:), :Number)
    ]
    native_lower_first && push!(binders, lower_first)
    for binder in binders
        source = Expr(
            :macrocall,
            Symbol("@generated"),
            LineNumberNode(1, :bounds),
            Expr(
                :function,
                Expr(:where, :(target(x::Vector{T})), binder),
                Expr(:block, :(:(($T, length(x)))))
            )
        )
        native = generated_test_scope(source, Aspect[])
        woven = generated_test_scope(source, aspects)
        # The public method keeps the declared bounds.
        bounds = :(
            let v = only(methods(target)).sig.var
                (v.lb, v.ub)
            end
        )
        @test Core.eval(woven, bounds) == Core.eval(native, bounds)
        empty!(GENERATED_TEST_EVENTS)
        # Building the generator runs no runtime callback.
        @test Core.eval(woven, :(Base.precompile(target, (Vector{Int},))))
        @test isempty(GENERATED_TEST_EVENTS)
        for ex in (:(target([1])), :(target([1, 2])), :(target(["s"])))
            n = generated_test_attempt(native, ex)
            empty!(GENERATED_TEST_EVENTS)
            w = generated_test_attempt(woven, ex)
            @test n == w
            @test GENERATED_TEST_EVENTS ==
                  (isnothing(n.exception) ? [:before, :after] : Symbol[])
        end
        @test generated_test_attempt(woven, :(target([1]))).value == (Int, 1)
    end
end

@testset "Generated and ordinary Advice generator order is unchanged" begin
    source=quote
        function first_target(x)
            x
        end
        @generated function middle_target(x)
            :x
        end
        function last_target(x)
            x
        end
    end
    calls=Any[]
    aspects=[
        Aspect(
            AspectWeaver.PointcutExecutionFunction(nothing),
            @AdviceBefore(jp->begin
                push!(calls, (tag, jp.name))
                generated_test_callback(tag)
            end)
        ) for tag in (:first, :second)
    ]
    weave(source, aspects)
    @test calls==[
        (tag, name) for name in (:first_target, :middle_target, :last_target) for
        tag in (:first, :second)
    ]
end

@testset "Generated module documentation preserves macro ancestors" begin
    pc=AspectWeaver.PointcutExecutionFunction(nothing)
    calls=Any[]
    aspects=[
        Aspect(pc, @AdviceBefore(jp->begin
            push!(calls, (tag, jp.name))
            generated_test_callback(tag)
        end)) for tag in (:first, :second)
    ]
    mktempdir() do dir
        file=joinpath(dir, "generated.jl")
        write(file, "@generated function target(x); :x; end\n")
        source=Meta.parseall(
            "\"Module documentation\"\nmodule GeneratedDocModule\ninclude(\"generated.jl\")\nend\n";
            filename = joinpath(dir, "entry.jl")
        )
        original=deepcopy(source)
        context=prepare_inspection_context(source; dir)
        selection=select_joinpoints(context, pc)
        occurrence=only(selection.occurrences)
        @test occurrence.location.file==file && occurrence.location.line==1
        @test isempty(calls)
        preview=preview_weave(context, aspects)
        @test preview.summary.selected_count==2 && preview.summary.applied_count==2
        @test calls==[(:first, :target), (:second, :target)]
        @test only(select_joinpoints(context, pc).occurrences).location.position==occurrence.location.position
        empty!(calls)
        records=WeaveDiagnostic[]
        output=weave(source, aspects; dir, diagnostics = records, preserve_source = true)
        @test calls==[(:first, :target), (:second, :target)]
        @test all(
            d->d.selected_count==1 && d.applied_count==1,
            filter(d->d.kind==:matched, records)
        )
        @test !any(d->d.kind==:unsupported, records)
        native=Module(gensym(:NativeDoc))
        woven=Module(gensym(:WovenDoc))
        Core.eval(native, weave(source, Aspect[]; dir))
        Core.eval(woven, output)
        empty!(GENERATED_TEST_EVENTS)
        for ex in (
            :(GeneratedDocModule.target(1)),
            :(GeneratedDocModule.target(2)),
            :(GeneratedDocModule.target(1.5))
        )
            @test Core.eval(native, ex)==Core.eval(woven, ex)
        end
        @test GENERATED_TEST_EVENTS==repeat([:first, :second], 3)
        for scope in (native, woven)
            @test occursin(
                "Module documentation",
                Core.eval(scope, :(string(Base.Docs.doc(GeneratedDocModule))))
            )
            @test Core.eval(scope, :(nameof(GeneratedDocModule)))==:GeneratedDocModule
        end
        @test isequal(source, original)
        # The known annotation removes its own edge only. Unknown ancestors
        # survive both documented and undocumented module boundaries.
        documented=only(filter(e->e isa Expr, source.args))
        module_expr=documented.args[4]
        unknown(e) = Expr(
            :macrocall,
            Symbol("@unknown"),
            LineNumberNode(7, :unknown_ancestor),
            deepcopy(e)
        )
        target=:(@generated function target(x)
            ;:x;
        end)
        negative=Any[
            unknown(documented),
            unknown(module_expr),
            unknown(target),
            unknown(:(@inline @generated function target(x)
                ;:x;
            end))
        ]
        for input in negative
            empty!(calls)
            records=WeaveDiagnostic[]
            @test length(select_joinpoints(input, pc; dir).occurrences)==1
            fallback=weave(
                input,
                aspects;
                dir,
                strict = false,
                diagnostics = records,
                preserve_source = true
            )
            @test isempty(calls)
            @test fallback==weave(input, Aspect[]; dir, preserve_source = true)
            matched=filter(d->d.kind==:matched, records)
            @test length(matched)==2 &&
                  all(d->d.selected_count==1 && d.applied_count==0, matched)
            issues=filter(d->d.kind==:unsupported, records)
            @test !isempty(issues) && all(d->!isempty(d.locations), issues)
            @test_throws ArgumentError weave(input, aspects; dir, strict = true)
            @test isempty(calls)
        end
    end
end

function generated_test_value_callback(tag)
    Expr(
        :(->),
        :value,
        Expr(
            :call,
            GlobalRef(Base, :push!),
            GlobalRef(@__MODULE__, :GENERATED_TEST_EVENTS),
            Expr(:tuple, QuoteNode(tag), :value)
        )
    )
end

@testset "Generated wrappers, short form, return annotations, defaults and keywords" begin
    pc = AspectWeaver.PointcutExecutionFunction(nothing)
    aspects = [Aspect(pc, @AdviceBefore(jp -> generated_test_callback()))]
    sources = Any[
        quote
            "doc"
            @generated function target(x)
                :(x + 1)
            end
        end,
        :(@doc "doc" @generated function target(x)
            :(x + 1)
        end),
        :(Base.@doc "doc" @generated function target(x)
            :(x + 1)
        end),
        :(@inline @generated function target(x)
            :(x + 1)
        end),
        :(Base.@inline @generated function target(x)
            :(x + 1)
        end),
        quote
            "doc"
            @inline @generated function target(x)
                :(x + 1)
            end
        end,
        :(@generated target(x) = :(x + 1)),
        :(@generated function target(x::T)::Float64 where {T}
            :(x + 1)
        end),
        :(@generated function target(x)::Any
            :(x + 1)
        end)
    ]
    for source in sources
        original = deepcopy(source)
        occurrence = only(select_joinpoints(source, pc).occurrences)
        native = generated_test_scope(source, Aspect[])
        woven = generated_test_scope(source, aspects)
        @test isequal(source, original)
        empty!(GENERATED_TEST_EVENTS)
        for ex in (:(target(1)), :(target(2.5)))
            @test generated_test_attempt(native, ex) == generated_test_attempt(woven, ex)
        end
        @test GENERATED_TEST_EVENTS == [:before, :before]
        documented =
            !isnothing(
                AspectWeaver.Weaving.generated_wrapped_marker(
                    Meta.isexpr(source, :block) ? source.args[end] : source
                )
            ) && occursin("doc", string(source))
        for scope in (native, woven)
            binding = Base.Docs.Binding(scope, :target)
            @test haskey(Base.Docs.meta(scope), binding) == documented
        end
        # The occurrence keeps the source position of the inner definition.
        @test occurrence.location.position ==
              only(select_joinpoints(source, @PointcutXPath("//function")).occurrences).location.position
    end
    # A parsed docstring keeps the definition's file and line.
    parsed = Meta.parseall(
        "x = 1\n\"doc\"\n@generated function target(x)\n    :(x + 1)\nend\n";
        filename = "documented.jl"
    )
    occurrence = only(select_joinpoints(parsed, pc).occurrences)
    @test occurrence.location.file == "documented.jl" && occurrence.location.line == 3
    records = WeaveDiagnostic[]
    weave(
        parsed,
        [Aspect(pc, @AdviceAround(jp -> :(proceed -> proceed())))];
        strict = false,
        diagnostics = records
    )
    issue = only(filter(d -> d.kind == :unsupported, records))
    @test only(issue.locations).position == occurrence.location.position
    @test occursin(
        "documented.jl:3, AST position $(occurrence.location.position)",
        issue.message
    )
    # Defaults delegate to the full method; Before runs once for every call.
    defaults = :(@generated function target(x, y = 2; k = 3)
        :(x + y + k)
    end)
    native = generated_test_scope(defaults, Aspect[])
    woven = generated_test_scope(defaults, aspects)
    for (ex, value) in (
        (:(target(1)), 6),
        (:(target(1, 5)), 9),
        (:(target(1; k = 10)), 13),
        (:(target(1, 5; k = 10)), 16),
        (:(target(1.5)), 6.5)
    )
        empty!(GENERATED_TEST_EVENTS)
        @test Core.eval(native, ex) == value
        @test Core.eval(woven, ex) == value
        @test GENERATED_TEST_EVENTS == [:before]
    end
    # The generator sees keyword arguments bound to their types, as natively.
    keyed = :(@generated function target(x; k = 1)
        k <: Integer ? :(x + k) : :(x)
    end)
    native = generated_test_scope(keyed, Aspect[])
    woven = generated_test_scope(keyed, aspects)
    for ex in (:(target(1)), :(target(1; k = 2)), :(target(1; k = 2.5)))
        @test Core.eval(native, ex) == Core.eval(woven, ex)
    end
    # Advice on a known wrapper is advice on the marker.
    wrapped = :(@inline @generated function target(x)
        :x
    end)
    @test_throws ArgumentError weave(
        wrapped,
        [Aspect(@PointcutXPath("//macrocall"), only(aspects).advices)]
    )
end

@testset "Generated exit advice wraps the returned code" begin
    pc = AspectWeaver.PointcutExecutionFunction(nothing)
    aspects = [
        Aspect(pc, @AdviceBefore(jp -> generated_test_callback(:before))),
        Aspect(pc, @AdviceAfter(jp -> generated_test_callback(:after))),
        Aspect(pc, @AdviceAfterReturning(jp -> generated_test_value_callback(:returning))),
        Aspect(pc, @AdviceAfterThrowing(jp -> generated_test_value_callback(:throwing))),
        Aspect(pc, @AdviceBefore(jp -> generated_test_callback(:inner)))
    ]
    function observe(source, ex)
        empty!(GENERATED_TEST_EVENTS)
        result = generated_test_attempt(generated_test_scope(source, aspects), ex)
        (result, copy(GENERATED_TEST_EVENTS))
    end
    for (body, call) in (
        (:(:(x + 1)), :(target(1))),
        (:(:(x isa Int ? x : throw(ArgumentError("body")))), :(target(1.5))),
        (:(:(
            begin
                y = x * 2
                y + 1
            end
        )), :(target(2)))
    )
        generated = Expr(
            :macrocall,
            Symbol("@generated"),
            LineNumberNode(1, :generated),
            Expr(:function, :(target(x)), Expr(:block, body))
        )
        ordinary = Expr(:function, :(target(x)), Expr(:block, Core.eval(Main, body)))
        @test observe(generated, call) == observe(ordinary, call)
    end
    # An explicit return in the returned code would skip AfterReturning.
    returning = :(@generated function target(x)
        :(return x)
    end)
    result, events = observe(returning, :(target(1)))
    @test result.exception === ArgumentError && isempty(events)
    message = try
        Core.eval(generated_test_scope(returning, aspects), :(target(1)))
    catch err
        sprint(showerror, err)
    end
    @test occursin("explicit `return`", message)
    # After and AfterThrowing observe explicit returns natively.
    exits = aspects[[1, 2, 4]]
    scope = generated_test_scope(returning, exits)
    empty!(GENERATED_TEST_EVENTS)
    @test Core.eval(scope, :(target(1))) == 1
    @test GENERATED_TEST_EVENTS == [:before, :after]
    # Callbacks stay capture-free; Around and WithArgs remain unsupported.
    for advice in (
        @AdviceAfterReturning(jp -> :(value -> x)),
        @AdviceAfterThrowing(jp -> :(() -> 1)),
        @AdviceAfter(jp -> :(value -> 1))
    )
        @test_throws ArgumentError weave(returning, [Aspect(pc, advice)])
    end
    for (advice, text) in (
        (@AdviceAround(jp -> :(proceed -> proceed())), "Around"),
        (@AdviceAfterWithArgs(jp -> :(info -> nothing)), "WithArgs")
    )
        message = try
            weave(returning, [Aspect(pc, advice)])
            ""
        catch err
            sprint(showerror, err)
        end
        @test occursin(text, message)
    end
end

@testset "Generated AfterReturning follows quote interpolation depth" begin
    pc = AspectWeaver.PointcutExecutionFunction(nothing)
    aspects = [
        Aspect(pc, @AdviceBefore(jp -> generated_test_callback(:before))),
        Aspect(pc, @AdviceAfterReturning(jp -> generated_test_value_callback(:returning)))
    ]
    generated(body) = Expr(
        :macrocall,
        Symbol("@generated"),
        LineNumberNode(1, :generated),
        Expr(:function, :(target(x)), Expr(:block, body))
    )
    ordinary(body) = Expr(:function, :(target(x)), Expr(:block, Core.eval(Main, body)))
    function observe(source)
        empty!(GENERATED_TEST_EVENTS)
        result = generated_test_attempt(generated_test_scope(source, aspects), :(target(1)))
        (result, copy(GENERATED_TEST_EVENTS))
    end
    # Returns run from interpolations back at the code level.
    for body in (
        :(Expr(:quote, Expr(:$, Expr(:return, 7)))),
        :(Expr(:quote, Expr(:call, :+, Expr(:$, Expr(:block, Expr(:return, 7))), 1))),
        :(Expr(:quote, Expr(:block, Expr(:quote, Expr(:$, Expr(:$, Expr(:return, 7))))))),
        :(Expr(:quote, Expr(:quote, Expr(:$, Expr(:$, Expr(:return, 7)))))),
        :(Expr(:quote, Expr(:$, Expr(:block, QuoteNode(1), Expr(:return, 7)))))
    )
        @test Core.eval(Module(), Expr(:block, ordinary(body), :(target(1)))) == 7
        result, events = observe(generated(body))
        @test result.exception === ArgumentError && isempty(events)
    end
    # Returns that stay quoted are data, so the result matches native code.
    for body in (
        :(Expr(:quote, Expr(:return, 7))),
        :(Expr(:quote, Expr(:quote, Expr(:$, Expr(:return, 7))))),
        :(Expr(
            :quote,
            Expr(:quote, Expr(:$, Expr(:block, Expr(:$, :x), Expr(:return, 7))))
        )),
        :(QuoteNode(Expr(:return, 7))),
        :(Expr(:quote, Expr(:$, QuoteNode(Expr(:return, 7))))),
        :(Expr(:inert, Expr(:return, 7)))
    )
        result, events = observe(generated(body))
        @test result.exception === nothing
        @test result == observe(ordinary(body))[1]
        @test events == [:before, (:returning, result.value)]
    end
end

@testset "Generated AfterReturning ignores returns of nested functions" begin
    W = AspectWeaver.Weaving
    layers = ((nothing, generated_test_value_callback(:returning), nothing, nothing),)
    method(body) = Expr(:function, :(target(x)), Expr(:block, body))
    call(body) = Core.eval(Module(), Expr(:block, method(body), :(target(2))))
    continues(code) = call(Expr(:block, code, QuoteNode(:after))) === :after

    # Each computes 3 from `x == 2`.
    nested = (
        :(
            begin
                function nested(y)
                    return y + 1
                end
                nested(x)
            end
        ),
        :(
            begin
                nested(y) = return y + 1
                nested(x)
            end
        ),
        :(
            begin
                nested(y)::Int = return y + 1
                nested(x)
            end
        ),
        :(
            begin
                nested(y::T) where {T} = return y + 1
                nested(x)
            end
        ),
        :((y -> return y + 1)(x)),
        :(only(map([x]) do y
            return y + 1
        end)),
        :(
            begin
                f = y -> return y + 1
                f(x)
            end
        ),
        :(
            let nested(y) = return y + 1
                nested(x)
            end
        ),
        :(x > 0 ? (y -> return y + 1)(x) : 0),
        :(
            begin
                function outer(y)
                    inner(z) = return z + 1
                    return inner(y)
                end
                outer(x)
            end
        ),
        :(
            begin
                nested(y) = @inbounds return y + 1
                nested(x)
            end
        ),
        # A default value and a return annotation run inside the nested function.
        :(
            begin
                nested(y = (return x + 1)) = y
                nested()
            end
        ),
        :(
            begin
                nested(y)::(return x + 1) = y
                nested(x)
            end
        )
    )
    for code in nested
        @test !W.generated_returns(code)
        @test continues(code)
        empty!(GENERATED_TEST_EVENTS)
        @test call(code) == 3
        @test call(W.generated_runtime_code(code, layers)) == 3
        @test GENERATED_TEST_EVENTS == [(:returning, 3)]
    end

    # Julia refuses a closure in the code a generator returns, so weaving has to leave
    # that verdict to Julia instead of reporting a `return` the outer code does not have.
    pc = AspectWeaver.PointcutExecutionFunction(nothing)
    aspects = [
        Aspect(pc, @AdviceBefore(jp -> generated_test_callback(:before))),
        Aspect(pc, @AdviceAfterReturning(jp -> generated_test_value_callback(:returning)))
    ]
    for code in nested
        source = Expr(
            :macrocall,
            Symbol("@generated"),
            LineNumberNode(1, :generated),
            method(Expr(:quote, code))
        )
        native = Module()
        Core.eval(native, source)
        expected = generated_test_attempt(native, :(target(2)))
        empty!(GENERATED_TEST_EVENTS)
        actual = generated_test_attempt(generated_test_scope(source, aspects), :(target(2)))
        @test actual == expected
        @test actual.exception !== ArgumentError
        @test GENERATED_TEST_EVENTS ==
              (isnothing(expected.exception) ? [:before, (:returning, expected.value)] : [])
    end

    # These leave the method natively, so they would skip the callback.
    leaving = (
        :(return x),
        :(y = return x),
        :(y = (z = return x)),
        :(y::Int = return x),
        :((a, b) = return x),
        :(
            begin
                a = [0]
                a[1] = return x
            end
        ),
        :(
            begin
                a = Ref(0)
                a.x = return x
            end
        ),
        :(
            begin
                nested(y) = y + 1
                return nested(x)
            end
        ),
        :(
            if x > 0
                f = y -> y
                return f(x)
            end
        ),
        :(
            let a = (return x)
                a
            end
        ),
        # Argument types and `where` bounds run where the function is defined. Julia
        # refuses a local there, so these return a literal.
        :(nested(y::(return 7)) = y),
        :(function nested(y::(return 7))
            y
        end),
        :((y::(return 7)) -> y),
        :(nested(y::T) where {T<:(return 7)} = y),
        :(nested(; k::(return 7) = 1) = k),
        :((y; k::(return 7) = 1) -> y)
    )
    for code in leaving
        @test !continues(code)
        @test W.generated_returns(code)
        @test_throws ArgumentError W.generated_runtime_code(code, layers)
    end

    # An unexpanded macro at the outer level stays opaque, whatever it wraps. Inside a
    # nested function its expansion can leave only that function.
    for code in (
        :(y = @leave x),
        :(@inline nested(y) = y),
        :(@wrap function nested(y)
            return y
        end),
        :(nested(y::@leave(x)) = y)
    )
        @test W.generated_returns(code)
    end
    for code in (
        :(nested(y) = @leave y),
        :(function nested(y)
            @leave y
        end),
        :(y -> @leave y),
        :(nested(y = @leave(x)) = y)
    )
        @test !W.generated_returns(code)
    end

    # A function boundary exists only in code: a quoted one is data, and an interpolation
    # in its body runs while the enclosing quote is built.
    plain = :(function nested(y)
        return y
    end)
    @test !W.generated_returns(Expr(:quote, plain))
    @test !W.generated_returns(Expr(:quote, Expr(:$, plain)))
    interpolated(leave) = Expr(:function, :(nested(y)), Expr(:block, leave))
    once = Expr(:$, Expr(:return, :x))
    @test call(Expr(:block, Expr(:quote, interpolated(once)), QuoteNode(:after))) == 2
    @test W.generated_returns(Expr(:quote, interpolated(once)))
    @test !W.generated_returns(Expr(:quote, Expr(:quote, interpolated(once))))
    @test W.generated_returns(Expr(:quote, Expr(:quote, interpolated(Expr(:$, once)))))
    @test !W.generated_returns(interpolated(Expr(:quote, once)))
end

@testset "Generated construction judges callees by origin" begin
    pc = PC(:execution_function; pattern = :target)
    aspects = [Aspect(pc, @AdviceBefore(jp -> generated_test_callback(:before)))]
    builder = Module(:Builder)
    Core.eval(builder, :(var"new"() = :(1 + 0)))
    Core.eval(builder, :(llvmcall() = :(2 + 0)))
    generated(call) = Expr(
        :macrocall,
        Symbol("@generated"),
        LineNumberNode(1, :generated),
        Expr(:function, :(target(x)), Expr(:block, call))
    )
    define_builder = :(module Builder
    var"new"() = :(1 + 0)
    llvmcall() = :(2 + 0)
    end)
    for (source, expected) in (
        (Expr(:toplevel, define_builder, generated(:(Builder.var"new"()))), 1),
        (Expr(:toplevel, define_builder, generated(:(Builder.llvmcall()))), 2),
        (generated(Expr(:call, GlobalRef(builder, :new))), 1),
        (generated(Expr(:call, GlobalRef(builder, :llvmcall))), 2)
    )
        @test Core.eval(Module(), Expr(:toplevel, source, :(target(1)))) == expected
        empty!(GENERATED_TEST_EVENTS)
        result = generated_test_attempt(generated_test_scope(source, aspects), :(target(1)))
        @test result == (value = expected, exception = nothing)
        @test GENERATED_TEST_EVENTS == [:before]
    end
    for call in (
        :(new(x)),
        :(new{Int}(x)),
        :(llvmcall("ret i64 1", Int, Tuple{})),
        :(Base.llvmcall("ret i64 1", Int, Tuple{})),
        :(Core.Intrinsics.llvmcall("ret i64 1", Int, Tuple{})),
        :(Base.Intrinsics.llvmcall("ret i64 1", Int, Tuple{})),
        Expr(:call, GlobalRef(Base, :llvmcall), "ret i64 1", Int, Tuple{}),
        Expr(:call, GlobalRef(Core.Intrinsics, :llvmcall), "ret i64 1", Int, Tuple{}),
        :(ccall(:fake, Int, ()))
    )
        empty!(GENERATED_TEST_EVENTS)
        @test_throws ArgumentError weave(generated(call), aspects)
        @test isempty(GENERATED_TEST_EVENTS)
    end
end

@testset "Generated bodies keep their first statement after line metadata" begin
    function source_with(heads...)
        source = :(@generated function probe(x; k = 1)
            k <: Integer ? :(x + k) : :x
        end)
        body = source.args[3].args[2]
        statements = filter(a -> !(a isa LineNumberNode), body.args)
        body.args = Any[heads..., statements...]
        source
    end
    # Julia rejects a file-less `Expr(:line, n)` in a method body, so its native
    # reference spells the same line as a `LineNumberNode`.
    fileless(x) = Meta.isexpr(x, :line, 1)
    spelled(x) = fileless(x) ? LineNumberNode(x.args[1]) : x
    function define(ex)
        scope = Module(gensym(:GeneratedLines))
        result = generated_test_attempt(scope, ex)
        (scope = scope, exception = result.exception)
    end
    heads = (
        (LineNumberNode(1, :generated),),
        (Expr(:line, 1),),
        (Expr(:line, 1, :generated),),
        (Expr(:line, 1, :generated), LineNumberNode(2, :generated)),
        (LineNumberNode(1, :generated), Expr(:line, 2, :generated)),
        (Expr(:line, 1), Expr(:line, 2, :generated))
    )
    for head in heads, preserve in (true, false)
        source = source_with(head...)
        config = AspConfig(preserve_linenumbernodes = preserve)
        output = weave(deepcopy(source), Aspect[]; config)
        woven = define(output)
        original = define(deepcopy(source))
        if any(fileless, head)
            @test original.exception === ErrorException
            if preserve
                @test woven.exception === original.exception
                continue
            end
            original = define(source_with(map(spelled, head)...))
        end
        @test original.exception === nothing
        @test woven.exception === nothing
        for call in (:(probe(4; k = 2)), :(probe(4; k = 2.5)), :(probe(4)))
            expected = generated_test_attempt(original.scope, call)
            actual = generated_test_attempt(woven.scope, call)
            @test expected.exception === nothing
            @test actual == expected
            @test typeof(actual.value) === typeof(expected.value)
        end
    end
end

@testset "Expanded generated definitions are rejected, not broken" begin
    # The expansion branches on `Expr(:generated)`; moved into a frame it is no longer
    # a method definition, so every Advice on it is unsupported.
    scope = Module(gensym(:ExpandedGenerated))
    expanded = macroexpand(scope, :(@generated function gen(x)
        :(x + 1)
    end))
    @test AspectWeaver.Weaving.is_expanded_generated_body(expanded.args[2])
    input = Expr(:block, expanded, :(gen(1)))
    aspects =
        [Aspect(@PointcutExecutionFunction(:gen), @AdviceBefore(jp -> :(() -> nothing)))]
    @test_throws ArgumentError weave(input, aspects)
    diagnostics = WeaveDiagnostic[]
    woven = weave(input, aspects; strict = false, diagnostics)
    @test any(d -> d.kind == :unsupported, diagnostics)
    @test Core.eval(scope, woven) == 2
end

@testset "Generated exit advice preserves native return annotation behavior" begin
    pc = AspectWeaver.PointcutExecutionFunction(nothing)
    aspects = [
        Aspect(
            pc,
            @AdviceAfterReturning(_ -> generated_test_value_callback(:returning)) &
            @AdviceAfterThrowing(_ -> generated_test_value_callback(:throwing)) &
            @AdviceAfter(_ -> generated_test_callback(:after))
        )
    ]
    for source in (:(@generated function target(x)::Int
        :x
    end), :(@generated function target(x)::Int
        :(convert(Int, x))
    end))
        native = Module()
        Core.eval(native, source)
        woven = generated_test_scope(source, aspects)
        for value in (1.0, 1.5)
            empty!(GENERATED_TEST_EVENTS)
            original = generated_test_attempt(native, :(target($value)))
            transformed = generated_test_attempt(woven, :(target($value)))
            @test isequal(original, transformed)
            if isnothing(original.exception)
                @test first(GENERATED_TEST_EVENTS) === (:returning, original.value)
            else
                @test first(GENERATED_TEST_EVENTS)[1] === :throwing
                @test typeof(first(GENERATED_TEST_EVENTS)[2]) === original.exception
            end
            @test last(GENERATED_TEST_EVENTS) === :after
        end
    end
end

@testset "Generated returning advice rejects executable macro returns" begin
    W = AspectWeaver.Weaving
    macrocall = :(@leave x)
    @test W.generated_returns(macrocall)
    @test !W.generated_returns(Expr(:quote, macrocall))
    @test !W.generated_returns(Expr(:inert, Expr(:$, macrocall)))
    @test W.generated_returns(Expr(:quote, Expr(:$, macrocall)))
    @test !W.generated_returns(Expr(:quote, Expr(:quote, Expr(:$, macrocall))))
    @test W.generated_returns(Expr(:quote, Expr(:quote, Expr(:$, Expr(:$, macrocall)))))
    source = :(@generated function target(x)
        ;:(@leave x);
    end)
    callback = Expr(
        :(->),
        :value,
        Expr(
            :call,
            GlobalRef(Base, :push!),
            GlobalRef(@__MODULE__, :GENERATED_TEST_EVENTS),
            :value
        )
    )
    for returning in (false, true)
        scope = Module(gensym(:GeneratedMacroReturn))
        Core.eval(scope, :(macro leave(value)
            ;esc(Expr(:return, value));
        end))
        advice =
            returning ? @AdviceAfterReturning(_ -> callback) :
            @AdviceBefore(_ -> generated_test_callback())
        Core.eval(
            scope,
            weave(source, [Aspect(PC(:execution_function; pattern = :target), advice)])
        )
        empty!(GENERATED_TEST_EVENTS)
        if returning
            @test_throws ArgumentError Core.eval(scope, :(target(3)))
            @test isempty(GENERATED_TEST_EVENTS)
        else
            @test Core.eval(scope, :(target(3))) == 3
            @test GENERATED_TEST_EVENTS == [:before]
        end
    end
end

@testset "Generated exit advice preserves terminal label values" begin
    pc = PC(:execution_function; pattern = :target)
    label() = Expr(:symboliclabel, :done)
    bodies = (
        label(),
        Expr(:block, label()),
        Expr(:block, label(), LineNumberNode(9)),
        Expr(:block, Expr(:block, label()), Expr(:meta, :inline)),
        Expr(:if, :flag, Expr(:block, label()), 7),
        Expr(:if, :flag, 7, Expr(:block, label())),
        Expr(:let, Expr(:block), Expr(:block, label())),
        Expr(:&&, :flag, Expr(:block, label())),
        Expr(:||, :flag, Expr(:block, label())),
        Expr(:block, label(), 7),
        Expr(:block, Expr(:symbolicgoto, :done), :(error("unreachable")), label())
    )
    before = @AdviceBefore(_ -> generated_test_callback(:before))
    returning = @AdviceAfterReturning(_ -> generated_test_value_callback(:returning))
    throwing = @AdviceAfterThrowing(_ -> generated_test_value_callback(:throwing))
    after = @AdviceAfter(_ -> generated_test_callback(:after))
    choices = (
        (before,),
        (returning,),
        (throwing,),
        (after,),
        (before, returning, throwing, after)
    )
    for body in bodies
        saved = deepcopy(body)
        source = Expr(
            :macrocall,
            Symbol("@generated"),
            LineNumberNode(1),
            Expr(:function, :(target(flag)), Expr(:block, QuoteNode(body)))
        )
        native = generated_test_scope(source, Aspect[])
        for advices in choices
            scope = generated_test_scope(source, [Aspect(pc, advice) for advice in advices])
            for flag in (true, false)
                call = :(target($flag))
                expected = generated_test_attempt(native, call)
                @test expected.exception === nothing
                empty!(GENERATED_TEST_EVENTS)
                @test generated_test_attempt(scope, call) == expected
                wanted = Any[]
                before in advices && push!(wanted, :before)
                after in advices && push!(wanted, :after)
                returning in advices && push!(wanted, (:returning, expected.value))
                @test GENERATED_TEST_EVENTS == wanted
            end
        end
        @test body == saved
    end
    normalize = AspectWeaver.Weaving.generated_value_tail
    for body in (
        QuoteNode(label()),
        Expr(:quote, label()),
        Expr(:->, Expr(:tuple), Expr(:block, label())),
        Expr(:function, :(nested()), Expr(:block, label())),
        Expr(:tryfinally, Expr(:block, label()), 0)
    )
        @test normalize(body) === body
    end
end

@testset "Generated construction validation keeps definition and Advice boundaries" begin
    W = AspectWeaver.Weaving
    pc = PC(:execution_function; pattern = :target)
    before = @AdviceBefore(_ -> generated_test_callback())
    good = :(@generated function target(x)
        ;:x;
    end)
    prepared(source) = W.pre_weave(pwd(), true; copy = true)(source)
    node(source) = only([
        type for (_, type) in values(W.structure_index(prepared(source)).occurrences) if
        type isa W.FunctionDefinitionNode && !isnothing(type.generated)
    ])
    cache = IdDict{Expr, Union{Nothing, String}}()
    good_node = node(good)
    @test W.validate_generated_selected(good_node, before; construction = cache) === nothing
    for advice in (
        @AdviceAround(_ -> :(p -> p())),
        @AdviceAfterCompletion(_ -> :(_ -> 0)),
        @AdviceBeforeWithArgs(_ -> :(_ -> 0))
    )
        uncached = W.validate_generated_selected(good_node, advice)
        cached = W.validate_generated_selected(good_node, advice; construction = cache)
        @test cached isa ArgumentError
        @test cached.msg == uncached.msg
    end
    definitions = (
        :(@generated function target(x) where {T}
            ;T = Int;
            :x;
        end),
        :(@generated function target(x) where {S}
            ;T = Int;
            :x;
        end)
    )
    nodes = node.(definitions)
    cache = IdDict{Expr, Union{Nothing, String}}()
    invalid = W.validate_generated_selected(nodes[1], before; construction = cache)
    @test invalid isa ArgumentError
    @test occursin("where parameter", invalid.msg)
    @test W.validate_generated_selected(nodes[2], before; construction = cache) === nothing
    # Reusing a transformation must revalidate the next input, even at the same path.
    transform = W.weaver([Aspect(pc, before), Aspect(pc, before)])
    @test transform(prepared(good)) isa Expr
    bad = :(@generated function target(x)
        ;new(1);
        :x;
    end)
    @test_throws ArgumentError transform(prepared(bad))
    @test transform(prepared(good)) isa Expr
    for source in (good, bad)
        diagnostics = WeaveDiagnostic[]
        output = weave(
            source,
            [Aspect(pc, before), Aspect(pc, before)];
            strict = false,
            diagnostics
        )
        context_records = WeaveDiagnostic[]
        context = W.DiagnosticContext(context_records, false, false, nothing)
        observer = (_, _, _, _) -> nothing
        selected = W.weaver(
            [Aspect(pc, before), Aspect(pc, before)];
            context,
            selection_observer = observer
        )(
            prepared(source)
        )
        issues = filter(d -> d.kind == :unsupported, diagnostics)
        observed = filter(d -> d.kind == :unsupported, context_records)
        @test [d.aspect_index for d in issues] == [d.aspect_index for d in observed]
        cached_records = WeaveDiagnostic[]
        cached_context = W.DiagnosticContext(cached_records, false, false, nothing)
        W.weaver([Aspect(pc, before), Aspect(pc, before)]; context = cached_context)(
            prepared(source)
        )
        locations(ds) =
            [[(p.position, p.file, p.line, p.attributes) for p in d.locations] for d in ds]
        @test [d.message for d in cached_records] == [d.message for d in context_records]
        @test locations(cached_records) == locations(context_records)
        @test [d.applied_count for d in cached_records] == [d.applied_count for d in context_records]
        if source === bad
            @test length(issues) == 2
            @test all(
                d -> d.applied_count == 0,
                filter(d -> d.kind == :matched, diagnostics)
            )
        else
            scope = Module(gensym(:RepeatedGenerated))
            Core.eval(scope, output)
            empty!(GENERATED_TEST_EVENTS)
            @test Core.eval(scope, :(target(4))) == 4
            @test GENERATED_TEST_EVENTS == [:before, :before]
        end
    end
    # Observers run between Aspects and can invalidate the previously checked body.
    records = WeaveDiagnostic[]
    context = W.DiagnosticContext(records, false, false, nothing)
    observer = function (index, aspect, _, _)
        if aspect == 2
            type = only([
                type for (_, type) in values(index.occurrences) if
                type isa W.FunctionDefinitionNode && !isnothing(type.generated)
            ])
            pushfirst!(type.body_expr.args, :(new(1)))
        end
        nothing
    end
    W.weaver(
        [Aspect(pc, before), Aspect(pc, before)];
        context,
        selection_observer = observer
    )(
        prepared(good)
    )
    issues = filter(d -> d.kind == :unsupported, records)
    @test length(issues) == 1
    @test only(issues).aspect_index == 2
    @test occursin("Compiler-only", only(issues).message)
    @test all(d -> d.applied_count == 0, filter(d -> d.kind == :matched, records))
end
