@testset "Execution destructuring retains whole arguments and original syntax" begin
    for layout in (:mutable, :typed)
        generated = Any[]
        advice = AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> begin
                    push!(generated, deepcopy(jp.original_arg_exprs))
                    :(info -> push!(events, (info.args[1] === input, info)))
                end,
                layout
            )
        )
        fixture = (
            init = quote
                events=Any[]
                input=Any[2, (3, 4)]
            end,
            body = quote
                function work((x, (y, z))::T, extra = 5; k = 6)::Int where T <: AbstractVector
                    x = 100 # Rebinding a decomposed local cannot replace the whole argument.
                    input[1] = 7
                    y+z+extra+k
                end
                (work(input), work(input, 8; k = 9))
            end,
            observe = :(copy(events))
        )
        result = run_fixture(
            fixture;
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutExecutionFunction(:work), advice)])
        )
        @test result.exception === nothing
        @test result.value == (18, 24)
        @test result.input_unchanged
        @test length(generated) == 1
        @test generated[1][2] == :((x, (y, z))::T)
        @test all(first, result.observation)
        @test all(e -> e[2].args[1] === Core.eval(result.scope, :input), result.observation)
        @test getindex.(getindex.(result.observation, 2), :args)[1][2] == 5
        @test layout == :typed ? result.observation[1][2].args isa Tuple :
              result.observation[1][2].args isa Vector
        @test layout == :typed ? result.observation[2][2].kargs.k == 9 :
              result.observation[2][2].kargs[:k] == 9
        mutation=(
            init = :(input=[2, 3]),
            body = quote
                work((x, y)) = (x, y, input[1])
                work(input)
            end,
            observe = :(copy(input))
        )
        mutate=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :(info -> (info.args[1][1]=99)),
                layout
            )
        )
        changed=run_fixture(
            mutation;
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutExecutionFunction(:work), mutate)])
        )
        @test changed.exception === nothing
        @test changed.value == (2, 3, 99)
        @test changed.observation == [99, 3]
    end
end

@testset "Execution destructuring follows native defaults, order and entry failures" begin
    for layout in (:mutable, :typed), failure in (:none, :first, :second, :default)
        fixture = (
            init = quote
                events=Any[]
                problem=ErrorException("destructure")
                struct Input
                    label::Symbol
                end
                function Base.iterate(p::Input, state = 1)
                    push!(events, (p.label, state))
                    p.label === $(QuoteNode(failure)) && state == 2 && throw(problem)
                    state > 2 ? nothing : (state, state+1)
                end
                default() = (
                    push!(events, :default);
                    $(failure == :default) && throw(problem);
                    7
                )
            end,
            body = quote
                function work((x, y), (a, b); k = default())
                    push!(events, :body)
                    x+y+a+b+k
                end
                work(Input(:first), Input(:second))
            end,
            observe = :(copy(events))
        )
        plain=run_fixture(fixture)
        for withargs in (false, true)
            make(generator) =
                withargs ? AspectWeaver.Weaving.AdviceWithArgs(generator, layout) :
                AspectWeaver.Weaving.AdviceNoArg(generator)
            advices=AspectWeaver.Advices(
                before = make(jp -> :((args...) -> push!(events, :before))),
                after_throwing = make(jp -> :((args...) -> push!(events, :throwing))),
                after = make(jp -> :((args...) -> push!(events, :after)))
            )
            result=run_fixture(
                fixture;
                transform = ex ->
                    public_weave(ex, [Aspect(@PointcutExecutionFunction(:work), advices)])
            )
            @test result.exception_type === plain.exception_type
            @test result.value === plain.value
            @test result.exception ===
                  (failure == :none ? nothing : Core.eval(result.scope, :problem))
            expected=copy(plain.observation)
            if failure == :none
                insert!(expected, length(expected), :before)
                push!(expected, :after)
            end
            @test result.observation == expected
            @test result.input_unchanged
        end
    end
    # A decomposed name is not available to positional/keyword default wrappers.
    for definition in (:(work((x, y), z = x) = z), :(work((x, y); z = x) = z))
        for global_binding in (false, true)
            fixture=(
                init = global_binding ? :(x=19; events=Any[]) : :(events=Any[]),
                body = Expr(:block, definition, :(work((2, 3)))),
                observe = :(copy(events))
            )
            plain=run_fixture(fixture)
            result=run_fixture(
                fixture;
                transform = ex -> public_weave(
                    ex,
                    [
                        Aspect(
                            @PointcutExecutionFunction(:work),
                            @AdviceBeforeWithArgs(jp -> :(info -> nothing))
                        )
                    ]
                )
            )
            @test result.exception_type === plain.exception_type
            @test result.value === plain.value
            @test plain.exception_type === (global_binding ? nothing : UndefVarError)
            @test result.observation == plain.observation
        end
    end
end

@testset "Execution destructuring defaults, splats, dispatch and local hygiene" begin
    for layout in (:mutable, :typed)
        fixture=(
            init = :(events=Any[]; input=[4, 5]; calls=Ref(0)),
            body = quote
                work((x, y)::Vector{Int} = (calls[]+=1; input), z = 2) =
                    (push!(events, (x, y)); x+y+z)
                work((x, y)::Tuple{Int, Int}, z = 3) = x*y+z
                function outer(x)
                    argument=100
                    function inner((x, y), ::Int, (a, b)...)
                        bump() = (x+=1)
                        bump()
                        (x+y+a+b+argument, () -> (x, y))
                    end
                    answer, captured=inner([2, 3], 9, 4, 5)
                    (x, answer, captured())
                end
                (work(), work((2, 3)), outer(80), calls[])
            end,
            observe = :(copy(events))
        )
        advice=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :(info -> push!(events, info)),
                layout
            )
        )
        result=run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(@PointcutExecutionFunction(:work), advice),
                    Aspect(@PointcutExecutionFunction(:inner), advice)
                ]
            )
        )
        @test result.exception === nothing
        @test result.value == (11, 9, (80, 115, (3, 3)), 1)
        @test result.observation[1].args[1] === Core.eval(result.scope, :input)
        @test result.observation[3].args[1] === (2, 3)
        @test result.observation[4].args[3] === (4, 5)
    end
end

@testset "Mixed execution advice preserves control flow and generator occurrences" begin
    for bad in (false, true)
        counts=Dict{Symbol, Int}()
        generator(kind, code) = jp -> begin
            counts[kind]=get(counts, kind, 0)+1
            code
        end
        before=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                generator(
                    :before,
                    :(info -> push!(events, (:before, info.args[1] === input)))
                )
            )
        )
        running=AspectWeaver.Advices(
            after_returning = AspectWeaver.Weaving.AdviceWithArgs(
                generator(
                    :running,
                    :(
                        (value, info) ->
                            push!(events, (:running, value, info.args[1] === input))
                    )
                ),
                :typed
            )
        )
        throwing=AspectWeaver.Advices(
            after_throwing = AspectWeaver.Weaving.AdviceWithArgs(
                generator(
                    :throwing,
                    :(
                        (err, info) -> push!(
                            events,
                            (:throwing, err === problem, info.args[1] === input)
                        )
                    )
                ),
                :typed
            )
        )
        after=AspectWeaver.Advices(
            after = AspectWeaver.Weaving.AdviceWithArgs(
                generator(
                    :after,
                    :(info -> push!(events, (:after, info.args[1] === input)))
                )
            )
        )
        around=@AdviceRewrite((jp, ex) -> (counts[:around] = get(counts, :around, 0)+1; ex))
        noarg=@AdviceBefore(
            jp -> (
                counts[:noarg] = get(counts, :noarg, 0)+1;
                :(() -> push!(events, (:noarg,)))
            )
        )
        fixture=(
            init = :(events=Any[]; input=[2, 3]; problem=ErrorException("body")),
            body = quote
                function work((x, y))::Float64
                    try
                        $(bad) && throw(problem)
                        for i = 1:3
                            i == 2 && return x+y
                        end
                    finally
                        push!(events, (:finally,))
                    end
                end
                work(input)
            end,
            observe = :(copy(events))
        )
        pc=@PointcutExecutionFunction(:work)
        result=run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(pc, noarg & after),
                    Aspect(pc, before & running & throwing & after & around)
                ]
            )
        )
        @test result.exception === (bad ? Core.eval(result.scope, :problem) : nothing)
        @test result.value === (bad ? nothing : 5.0)
        @test counts ==
              Dict(:before=>1, :running=>1, :throwing=>1, :after=>2, :around=>1, :noarg=>1)
        @test first.(result.observation) ==
              [:noarg, :before, :finally, bad ? :throwing : :running, :after, :after]
        @test result.observation[2] == (:before, true)
        @test result.observation[4] ==
              (bad ? (:throwing, true, true) : (:running, 5.0, true))
        @test result.observation[5:6] == [(:after, true), (:after, true)]
    end
end

@testset "Execution return annotations precede destructuring once" begin
    for layout in (:mutable, :typed), type_failure in (false, true)
        fixture=(
            init = quote
                events=Any[]
                struct Input end
                Base.iterate(::Input, s = 1) = (push!(events, (:iterate, s)); (s, s+1))
                rettype() =
                    (push!(events, :rettype); $(type_failure) && error("type"); Float64)
            end,
            body = quote
                function work((x, y))::rettype()
                    push!(events, :body)
                    x+y
                end
                work(Input())
            end,
            observe = :(copy(events))
        )
        plain=run_fixture(fixture)
        advice=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :(info -> push!(events, :before)),
                layout
            )
        )
        result=run_fixture(
            fixture;
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutExecutionFunction(:work), advice)])
        )
        @test result.exception_type === plain.exception_type
        @test result.value === plain.value
        @test result.observation == (
            type_failure ? [:rettype] :
            [:rettype, (:iterate, 1), (:iterate, 2), :before, :body]
        )
    end
end

const PROPERTY_DESTRUCTURING_EVENTS = Any[]
const PROPERTY_DESTRUCTURING_LOG = GlobalRef(@__MODULE__, :PROPERTY_DESTRUCTURING_EVENTS)

# Counts property reads, so each destructuring of the whole argument is observable.
struct PropertyDestructuringSource
    reads::Vector{Symbol}
end
function Base.getproperty(s::PropertyDestructuringSource, name::Symbol)
    name === :reads && return getfield(s, :reads)
    push!(getfield(s, :reads), name)
    name === :a ? 1 : 2
end

@testset "Property destructuring shares the tuple execution path" begin
    sources = (
        quote
            function work((; a, b), c = 3; k = 4)
                a + b + c + k
            end
        end,
        :(work((; a, b)::NamedTuple, c = 3; k = 4) = a + b + c + k),
        :(work(z, ((; a, b), c) = (z, 3); k = 4) = a + b + c + k)
    )
    # The XML records a destructured argument like a tuple pattern: positional, unnamed.
    index = AspectWeaver.Weaving.structure_index(sources[1])
    @test occursin("arg1_kind=\"normal\" arg1_name=\"\"", string(index.doc))
    for layout in (:typed, :mutable), source in sources[1:2]
        events = empty!(PROPERTY_DESTRUCTURING_EVENTS)
        advice = AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :(info -> push!($PROPERTY_DESTRUCTURING_LOG, info)),
                layout
            )
        )
        scope = Module(gensym(:PropertyDestructuring))
        Core.eval(
            scope,
            public_weave(source, [Aspect(@PointcutExecutionFunction(:work), advice)])
        )
        @test Core.eval(scope, :(work((a = 1, b = 2)))) == 10
        @test Core.eval(scope, :(work((b = 20, a = 10), 5; k = 6))) == 41
        if layout == :typed
            @test events[1] == (args = ((a = 1, b = 2), 3), kargs = (k = 4,))
            @test events[2].args == ((b = 20, a = 10), 5)
        else
            @test events[1].args == Any[(a = 1, b = 2), 3] && events[1].kargs[:k] == 4
            @test events[2].kargs[:k] == 6
        end
    end
    # A nested pattern reads its properties after the enclosing tuple is destructured.
    events = empty!(PROPERTY_DESTRUCTURING_EVENTS)
    advice = @AdviceBeforeWithArgs :typed (
        jp -> :(info -> push!($PROPERTY_DESTRUCTURING_LOG, info.args))
    )
    scope = Module(gensym(:PropertyDestructuring))
    Core.eval(
        scope,
        public_weave(sources[3], [Aspect(@PointcutExecutionFunction(:work), advice)])
    )
    @test Core.eval(scope, :(work((a = 1, b = 2)))) == 10
    @test events == [((a = 1, b = 2), ((a = 1, b = 2), 3))]
    # Around destructures the whole argument again for every proceed.
    for count = 0:2
        around = @AdviceAround(jp -> :(proceed -> begin
            result = nothing
            for _ = 1:($count)
                result = proceed()
            end
            result
        end))
        scope = Module(gensym(:PropertyDestructuringAround))
        Core.eval(
            scope,
            public_weave(sources[1], [Aspect(@PointcutExecutionFunction(:work), around)])
        )
        input = PropertyDestructuringSource(Symbol[])
        @test Core.eval(scope, :(work($input))) == (count == 0 ? nothing : 10)
        @test input.reads == repeat([:a, :b], count)
    end
    replace = @AdviceAroundWithArgs(
        jp -> :((proceed, info) -> proceed(((a = 10, b = 20), 30), (k = 40,)))
    )
    for source in sources[1:2]
        scope = Module(gensym(:PropertyDestructuringReplace))
        Core.eval(
            scope,
            public_weave(source, [Aspect(@PointcutExecutionFunction(:work), replace)])
        )
        @test Core.eval(scope, :(work((a = 1, b = 2)))) == 100
    end
end

@testset "Execution arguments keep promotable objects unconverted" begin
    fixture = (
        init = quote
            events=Any[]
            input=[2, 3]
            other=[4.0, 5.0]
        end,
        body = quote
            pair((x, y), extra) = (x, y, input[1])
            scalars(a, b) = (a, b)
            rest(a, more...) = (a, more)
            named(a; k, j = 2.0) = (a, k, j)
            (
                pair(input, other),
                scalars(1, 2.0),
                rest(input, other, 3),
                named(1; k = input),
                named(input; k = 1, j = other),
                named(1; k = 3),
                named(1; k = input, j = other)
            )
        end,
        observe = :(copy(events))
    )
    record = :(
        info -> begin
            push!(
                events,
                (
                    map(typeof, Tuple(info.args)),
                    info.args[1] === input,
                    map(v -> v === other, Tuple(info.args)),
                    Dict(
                        k => (typeof(v), v === input, v === other) for
                        (k, v) in pairs(info.kargs)
                    )
                )
            )
            info.args[1] isa Vector && (info.args[1][1] = 99)
            nothing
        end
    )
    plain=run_fixture(fixture)
    @test plain.exception === nothing
    observations = Any[]
    for layout in (:mutable, :typed)
        advice = AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(jp -> record, layout)
        )
        result=run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(@PointcutExecutionFunction(:pair), advice),
                    Aspect(@PointcutExecutionFunction(:scalars), advice),
                    Aspect(@PointcutExecutionFunction(:rest), advice),
                    Aspect(@PointcutExecutionFunction(:named), advice)
                ]
            )
        )
        @test result.exception === nothing
        @test result.value == (
            (2, 3, 99),
            (1, 2.0),
            ([99, 3], ([4.0, 5.0], 3)),
            (1, [99, 3], 2.0),
            ([99, 3], 1, [4.0, 5.0]),
            (1, 3, 2.0),
            (1, [99, 3], [4.0, 5.0])
        )
        @test Core.eval(result.scope, :input) == [99, 3]
        @test Core.eval(result.scope, :other) == [4.0, 5.0]
        events = result.observation
        @test events[1][1] == (Vector{Int}, Vector{Float64})
        @test events[1][2] && events[1][3] == (false, true)
        @test events[2][1] == (Int, Float64)
        @test events[3][1] == (Vector{Int}, Tuple{Vector{Float64}, Int})
        @test events[3][2]
        @test events[4][4][:k] == (Vector{Int}, true, false)
        @test events[4][4][:j] == (Float64, false, false)
        @test events[5][4][:k] == (Int, false, false)
        @test events[5][4][:j] == (Vector{Float64}, false, true)
        @test events[6][4] == Dict(:k => (Int, false, false), :j => (Float64, false, false))
        @test events[7][4] ==
              Dict(:k => (Vector{Int}, true, false), :j => (Vector{Float64}, false, true))
        push!(observations, events)
    end
    @test isequal(observations[1], observations[2])
end

@testset "Execution keeps write-only keyword names public" begin
    fixture = (
        init = quote
            calls=Any[]
            events=Any[]
            mark(x) = (push!(calls, x); x)
        end,
        body = quote
            rest(; __...) = 1
            def(a; k = mark(1), _ = mark(2), j = mark(3)) = (a, k, j)
            typed(; __::Int = 2, x = 3) = x
            triple(; ___::Integer = 0, y::Int = 4) = y
            caught(f) =
                try
                    f()
                catch err
                    (
                        typeof(err),
                        occursin(
                            "got unsupported keyword argument",
                            sprint(showerror, err)
                        )
                    )
                end
            (
                rest(; __ = 5),
                def(1),
                def(1; _ = 9, j = 2),
                typed(; __ = 7),
                triple(; ___ = 1, y = 5),
                Base.kwarg_decl(only(methods(def))),
                hasmethod(def, Tuple{Int}, (:_,)),
                hasmethod(def, Tuple{Int}, (:k,)),
                caught(() -> typed(; __ = "s")),
                caught(() -> triple(; ___ = 1.5)),
                caught(() -> typed(; y = 1)),
                caught(() -> def(1; y = 1))
            )
        end,
        observe = :(copy(calls))
    )
    native = run_fixture(fixture)
    @test native.exception === nothing
    @test native.observation == [1, 2, 3, 1, 1, 2, 3]
    targets = [:rest, :def, :typed, :triple]
    for layout in (:mutable, :typed)
        record = AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :(
                    info -> push!(
                        events,
                        (
                            info.args,
                            info.kargs isa NamedTuple ? info.kargs : Dict(info.kargs)
                        )
                    )
                ),
                layout
            )
        )
        result = compare_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutExecutionFunction(t), record) for t in targets]
            )
        ).transformed
        @test result.exception === nothing
        events = Core.eval(result.scope, :events)
        kargs = last.(events)
        if layout == :typed
            @test kargs == [(;), (k = 1, j = 3), (k = 1, j = 2), (x = 3,), (y = 5,)]
        else
            @test kargs == [
                Dict(),
                Dict(:k => 1, :j => 3),
                Dict(:k => 1, :j => 2),
                Dict(:x => 3),
                Dict(:y => 5)
            ]
        end
        @test all(
            e -> collect(e[1]) == (e === events[2] || e === events[3] ? [1] : []),
            events
        )
    end
    for advice in (
        @AdviceAroundWithArgs(jp -> :((proceed, info) -> proceed())),
        @AdviceAroundWithArgs(jp -> :((proceed, info) -> proceed(info.args, info.kargs))),
        @AdviceAround(jp -> :(proceed -> proceed()))
    )
        compare_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutExecutionFunction(t), advice) for t in targets]
            )
        )
    end
    # Julia rejects some write-only keywords when lowering their definition.
    for source in (
        :(required(; _) = 1),
        :(required(; ___::Integer) = 1),
        :(required(; _ = 1, j = identity(:j)) = 1)
    )
        compare_fixture(
            (init = :(), body = source, observe = :(nothing));
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(@PointcutExecutionFunction(:required), advice) for
                    advice in (
                        @AdviceBeforeWithArgs(jp -> :(info -> nothing)),
                        @AdviceAroundWithArgs(jp -> :((proceed, info) -> proceed()))
                    )
                ]
            )
        )
    end
    # The proceed takes the keywords that execution information shows.
    source = quote
        def(a; k = 1, _ = 2, j = 3) = (a, k, j)
        (def(0), def(0; _ = 4))
    end
    replace = @AdviceAroundWithArgs(
        jp -> :((proceed, info) -> proceed(info.args, (k = 10, j = 20)))
    )
    scope = Module(gensym(:WriteOnlyKeywordReplace))
    @test Core.eval(
        scope,
        public_weave(source, [Aspect(@PointcutExecutionFunction(:def), replace)])
    ) == ((0, 10, 20), (0, 10, 20))
    reject = @AdviceAroundWithArgs(
        jp -> :((proceed, info) -> proceed(info.args, (k = 10, _ = 0, j = 20)))
    )
    scope = Module(gensym(:WriteOnlyKeywordReject))
    @test_throws ArgumentError Core.eval(
        scope,
        public_weave(source, [Aspect(@PointcutExecutionFunction(:def), reject)])
    )
end

@testset "Execution keeps native acceptance of write-only positionals with keywords" begin
    syntax_message(err) = first(split(sprint(showerror, err), " around "))
    # Some Julia versions reject these definitions when lowering them.
    for (source, call) in (
        (:(f(_; k) = k), :(f(1; k = 2))),
        (:(f(_; k = 1) = k), :(f(0))),
        (:(f(_; k::Int) = k), :(f(0; k = 3))),
        (:(f(_; kws...) = length(kws)), :(f(0; a = 1))),
        (:(f(_::Int; k = 1) = k), :(f(0))),
        (:(f(__; k = 1) = k), :(f(0))),
        (:(f(_, _; k = 1) = k), :(f(0, 0))),
        (:(f(_ = 1; k = 2) = k), :(f())),
        (:(f(_::Int = 1; k = 2) = k), :(f())),
        (:(f(x, _...; k = 1) = (x, k)), :(f(0, 1, 2))),
        (:(f(_::Int...; k = 1) = k), :(f(1, 2))),
        (:(f((a, b), _; k = 1) = (a, b, k)), :(f((1, 2), 0))),
        (:(f(_::T; k = 1) where {T} = (T, k)), :(f(0))),
        (:(function f(_; k = 1)
            k
        end), :(f(0))),
        (:(f(_; _ = 1) = 1), :(f(0))),
        # Julia accepts these on every supported version.
        (:(f(_;) = 1), :(f(0))),
        (:(f((_, b); k = 1) = (b, k)), :(f((1, 2)))),
        (:(f(x; _ = 1) = x), :(f(0))),
        (:(f(::Int; k = 1) = k), :(f(0)))
    )
        fixture = (
            init = :(calls = Any[]),
            # Woven code runs top-level statements one by one, so nothing precedes the
            # definition that a native lowering failure would skip.
            body = quote
                $source
                (push!(calls, :call); $call)
            end,
            observe = :(copy(calls))
        )
        for advice in (
            @AdviceBeforeWithArgs(jp -> :(info -> (info.args, info.kargs))),
            @AdviceAroundWithArgs(jp -> :((proceed, info) -> proceed())),
            @AdviceAroundWithArgs(
                jp -> :((proceed, info) -> proceed(info.args, info.kargs))
            ),
            @AdviceAround(jp -> :(proceed -> proceed()))
        )
            result = compare_fixture(
                fixture;
                transform = ex ->
                    public_weave(ex, [Aspect(@PointcutExecutionFunction(:f), advice)])
            )
            native = result.original.exception
            woven = result.transformed.exception
            @test isnothing(native) == isnothing(woven)
            isnothing(native) ||
                isnothing(woven) ||
                @test syntax_message(native) == syntax_message(woven)
        end
    end
end
