module DynamicDepthProbe
using AspectWeaver
const visits = Int[]
struct Marker <: Pointcut
    id::Int
    dynamic::Bool
end
AspectWeaver.Weaving.contains_dynamic(pc::Marker) = (push!(visits, pc.id); pc.dynamic)
end

@testset "Dynamic detection handles deep composite trees in operand order" begin
    contains = AspectWeaver.Weaving.contains_dynamic
    leaf = PC(:call_function)
    for combine in (|, &), left_nested in (true, false)
        deep = leaf
        for _ = 1:100_000
            deep = left_nested ? combine(deep, leaf) : combine(leaf, deep)
        end
        @test !contains(deep)
        @test CFlow(deep) isa CFlow
        @test contains(combine(deep, leaf & RuntimeIf(:allowed)))
    end
    marker = DynamicDepthProbe.Marker
    empty!(DynamicDepthProbe.visits)
    @test contains((marker(1, false) | marker(2, true)) & marker(3, false))
    @test DynamicDepthProbe.visits == [1, 2]
end

@testset "Dynamic conditions construct, compose and round-trip" begin
    entry = @PointcutExecutionFunction(:entry)
    calls = @PointcutCallFunction(:target)
    flow = CFlow(entry)
    # Each value owns its runtime state; equality and DSL ignore that identity.
    @test flow == CFlow(entry) && flow.id != CFlow(entry).id
    @test CFlowBelow(entry) != flow
    condition = RuntimeArgs(:Int, :(Vector{Int}), :_, :...; k = :(Base.Missing), a = :_)
    @test condition.positional == Any[:Int, :(Vector{Int}), :_]
    @test condition.rest
    @test first.(condition.keywords) == [:a, :k]
    @test RuntimeArgs(String).positional == Any[:String]
    @test RuntimeIf(:(Main.ready)).name == :(Main.ready)
    pc = calls & flow & CFlowBelow(entry) & condition & RuntimeIf(:ready)
    @test pc isa FilteredPointcut && length(pc.conditions) == 4
    text = repr(pc)
    restored = parse_pointcut(text)
    @test repr(restored) == text
    @test restored.conditions[1] == flow && restored.conditions[1].id != flow.id
    @test restored.conditions[3] == condition
    union = repr(pc | (calls & RuntimeArgs(:String)))
    @test repr(parse_pointcut(union)) == union
end

@testset "Control-flow entries with argument conditions compare structurally" begin
    entries = (
        () -> PC(:execution_function; pattern = :entry, args = ArgumentSpec[]),
        () -> PC(
            :execution_function;
            pattern = :entry,
            args = [AType(:(Vector{Int}), :x), KAType(:Int, :k; hasdefault = true)]
        ),
        () -> PC(:execution_do_block; args = [VAAny(:rest)]),
        () ->
            PC(:execution_function; pattern = :entry, args = [AAny()]) |
            PC(:call_function; pattern = :g),
        () ->
            Except(
                PC(:execution_function; pattern = :entry, args = [AAny(:x)]),
                PC(:execution_function; pattern = :entry, args = ArgumentSpec[])
            ) & Within(PC(:execution_function; pattern = :outer, args = [AAny()])),
        () ->
            PC(:execution_function; pattern = :entry, args = [AAny()]) &
            PC(:call_function; pattern = :g, argc = 1)
    )
    for make in entries
        @test make() == make() && hash(make()) == hash(make())
        for C in (CFlow, CFlowBelow), propagate_tasks in (false, true)
            propagate_tasks && !isdefined(Base, :ScopedValues) && continue
            flow = C(make(); propagate_tasks)
            # Rebuilt values own new runtime state but compare equal.
            again = C(make(); propagate_tasks)
            @test again == flow && hash(again) == hash(flow) && again.id != flow.id
            pc = PC(:call_function; pattern = :target) & flow
            restored = parse_pointcut(repr(pc))
            @test repr(restored) == repr(pc)
            condition = restored.conditions[1]
            @test condition == flow && hash(condition) == hash(flow)
            @test condition.id != flow.id
            @test restored == pc && hash(restored) == hash(pc)
            @test length(Set([flow, again, condition])) == 1
            if isdefined(Base, :ScopedValues) || propagate_tasks
                @test C(make(); propagate_tasks = !propagate_tasks) != flow
            end
        end
    end
    with_args = PC(:execution_function; pattern = :entry, args = [AAny(:x)])
    for other in (
        PC(:execution_function; pattern = :entry, args = [AAny(:y)]),
        PC(:execution_function; pattern = :entry, args = ArgumentSpec[]),
        PC(:execution_function; pattern = :entry),
        PC(:execution_function; pattern = :other, args = [AAny(:x)]),
        PC(:execution_function; pattern = :entry, args = [AAny(:x)], line = 3)
    )
        @test other != with_args
        @test CFlow(other) != CFlow(with_args)
    end
    @test CFlow(with_args) != CFlowBelow(with_args)
    @test AType(:(Vector{Int}), :x) == AType(:(Vector{Int}), :x)
    @test hash(AType(:(Vector{Int}), :x)) == hash(AType(:(Vector{Int}), :x))
    @test AType(:(Vector{Int}), :x) != AType(:(Vector{Int}), :x; hasdefault = true)
end

@testset "Dynamic conditions reject evaluable syntax and lexical misuse" begin
    entry = @PointcutExecutionFunction(:entry)
    for bad in (:(f(x)), :(x -> x), :(Vector{f()}), :($(Expr(:$, :x))), 1.5, "Int")
        @test_throws ArgumentError RuntimeArgs(bad)
        @test_throws ArgumentError RuntimeIf(bad)
    end
    @test_throws ArgumentError RuntimeArgs(Vector{Int})
    # `Tuple{}` is named `Tuple`, which would also accept every non-empty tuple.
    @test_throws ArgumentError RuntimeArgs(Tuple{})
    @test_throws ArgumentError RuntimeArgs(:_; k = Tuple{})
    # A function type's name `#sin` is no binding in the woven module.
    for type in (typeof(sin), typeof(+), typeof(x -> x))
        @test_throws ArgumentError RuntimeArgs(type)
        @test_throws ArgumentError RuntimeArgs(:_; k = type)
    end
    @test RuntimeArgs(Int; k = Int) == RuntimeArgs(:Int64; k = :Int64)
    # Literals are type parameters only; a top-level literal is no type for `isa`.
    for bad in (1, true, QuoteNode(:a), :(Val{1}.x))
        @test_throws ArgumentError RuntimeArgs(bad)
        @test_throws ArgumentError RuntimeArgs(:_; k = bad)
    end
    @test RuntimeArgs(:(Val{1}), :(Val{:a}), :(Base.Val{true})).positional ==
          Any[:(Val{1}), :(Val{:a}), :(Base.Val{true})]
    @test RuntimeArgs(:(Dict{Symbol, Vector{Val{2}}})).positional ==
          Any[:(Dict{Symbol, Vector{Val{2}}})]
    @test_throws ArgumentError RuntimeIf(identity)
    @test_throws ArgumentError RuntimeIf(:(A{Int}))
    @test_throws ArgumentError CFlow(entry & CFlow(entry))
    @test_throws ArgumentError Within(entry & RuntimeIf(:ready))
    # The reader validates through the same constructors and never evaluates.
    for text in (
        "PC(:call_function; pattern=:target) & RuntimeIf(:(rm()))",
        "PC(:call_function; pattern=:target) & RuntimeArgs(:(f()))",
        "PC(:call_function; pattern=:target) & RuntimeArgs(Int)",
        "PC(:call_function; pattern=:target) & RuntimeArgs(1)",
        "PC(:call_function; pattern=:target) & RuntimeArgs(true)",
        "PC(:call_function; pattern=:target) & RuntimeArgs(:(:a))",
        "PC(:call_function; pattern=:target) & RuntimeArgs(:_; k = 1)",
        "PC(:call_function; pattern=:target) & CFlow(1)",
        "PC(:call_function; pattern=:target) & RuntimeIf(:a, :b)"
    )
        @test_throws ArgumentError parse_pointcut(text)
    end
    pc = @PointcutCallFunction(:target) & RuntimeIf(:ready)
    err = try
        AspectWeaver.Weaving.to_xpath(pc)
        nothing
    catch caught
        caught
    end
    @test err isa ArgumentError && occursin("dynamic", sprint(showerror, err))
end

@testset "Static selection treats dynamic conditions as candidates" begin
    entry = @PointcutExecutionFunction(:entry)
    calls = @PointcutCallFunction(:target)
    source = quote
        entry() = target(1)
        target(2)
        other(3)
    end
    plain = select_joinpoints(source, calls)
    dynamic = select_joinpoints(source, calls & CFlow(entry) & RuntimeArgs(:Int))
    @test getproperty.(dynamic.occurrences, :id) == getproperty.(plain.occurrences, :id)
    @test dynamic.guarded == getproperty.(dynamic.occurrences, :id)
    @test isempty(plain.guarded)
    # A statically unconditional branch removes the guard at that occurrence.
    mixed = select_joinpoints(
        source,
        (calls & RuntimeIf(:ready)) | @PointcutCallFunction(:other)
    )
    other = only(
        o.id for o in mixed.occurrences if o.location.position == only(
            o.location.position for
            o in select_joinpoints(source, @PointcutCallFunction(:other)).occurrences
        )
    )
    @test !(other in mixed.guarded)
    @test length(mixed.guarded) == 2
    # applied_count counts static application; entries are not advice applications.
    advice = @AdviceBefore(jp -> :(() -> nothing))
    diagnostics = WeaveDiagnostic[]
    weave(
        source,
        [Aspect(calls & CFlow(entry), advice)];
        diagnostics,
        call_scope = :complete
    )
    matched = only(d for d in diagnostics if d.kind == :matched)
    @test matched.selected_count == 2 && matched.applied_count == 2
end

@testset "Empty tuple and literal type parameters select woven values" begin
    mark =
        @AdviceBeforeWithArgs(jp -> :((context...) -> push!(events, last(context).args[1])))
    run(condition, body; woven = true) = run_fixture(
        (init = :(events = Any[]), body, observe = :(copy(events)));
        transform = ex ->
            woven ?
            public_weave(
                ex,
                [Aspect(@PointcutCallFunction(:f) & condition, mark)];
                call_scope = :complete
            ) : ex
    )
    # Empty tuple type conditions fire only on empty tuples.
    empty_tuples = quote
        f(x; k = ()) = x
        (f(()), f((1,)), f((1, 2)), f(1; k = ()), f(1; k = (1,)))
    end
    literals = quote
        f(x; k = nothing) = x
        (f(Val(1)), f(Val(2)), f(Val(:a)), f(Val(true)), f(1; k = Val(1)))
    end
    for (body, cases) in (
        (
            empty_tuples,
            (
                (RuntimeArgs(:(Tuple{})), [()]),
                (RuntimeArgs(:_; k = :(Tuple{})), [1]),
                (RuntimeArgs(Int), [1, 1])
            )
        ),
        (
            literals,
            (
                (RuntimeArgs(:(Val{1})), Any[Val(1)]),
                (RuntimeArgs(:(Val{true})), Any[Val(true)]),
                (RuntimeArgs(:(Val{:a})), Any[Val(:a)]),
                (RuntimeArgs(:(Base.Val{true})), Any[Val(true)]),
                (RuntimeArgs(:_; k = :(Val{1})), Any[1])
            )
        )
    )
        native = run(RuntimeArgs(:_), body; woven = false)
        for (condition, fired) in cases
            woven = run(condition, body)
            @test isnothing(woven.exception)
            @test woven.value == native.value
            @test woven.observation == fired
        end
        @test isempty(native.observation)
    end
end

@testset "RuntimeArgs equality preserves literal types" begin
    calls = PC(:call_function; pattern = :target)
    for (a, b) in (
        (RuntimeArgs(:(Val{1})), RuntimeArgs(:(Val{true}))),
        (RuntimeArgs(:(Val{1})), RuntimeArgs(:(Val{1.0}))),
        (RuntimeArgs(:(Val{((1, :x),)})), RuntimeArgs(:(Val{((true, :x),)}))),
        (RuntimeArgs(:_; k = :(Val{1})), RuntimeArgs(:_; k = :(Val{true}))),
        (RuntimeArgs(:Int), RuntimeArgs(:Int, :...))
    )
        restored = only(parse_pointcut(repr(calls & a)).conditions)
        @test a == restored
        @test isequal(a, restored)
        @test hash(a) == hash(restored)
        @test a != b
        @test !isequal(a, b)
        @test length(Set((a, b, restored))) == 2
    end
    ordered = RuntimeArgs(:_; x = :(Val{1}), y = :(Val{true}))
    reversed = RuntimeArgs(:_; y = :(Val{true}), x = :(Val{1}))
    @test isequal(ordered, reversed)
    @test hash(ordered) == hash(reversed)
end

@testset "Bounded type parameters construct, validate and round-trip" begin
    calls = @PointcutCallFunction(:target)
    condition = RuntimeArgs(
        :(AbstractVector{<:Real}),
        :(Ref{>:Int}),
        :(Dict{Symbol, <:Base.Real});
        k = :(AbstractVector{<:Val{1}})
    )
    @test condition.positional ==
          Any[:(AbstractVector{<:Real}), :(Ref{>:Int}), :(Dict{Symbol, <:Base.Real})]
    @test only(condition.keywords) == (:k => :(AbstractVector{<:Val{1}}))
    pc = calls & condition
    text = repr(pc)
    restored = parse_pointcut(text)
    @test repr(restored) == text
    @test only(restored.conditions) == condition
    # A bound is a type: literals, calls, binary `<:` and a top-level bound are rejected.
    for bad in (
        :(Vector{<:1}),
        :(Vector{>:true}),
        :(Vector{<:(:a)}),
        :(Vector{<:f()}),
        :(Vector{<:Val{f()}}),
        :(Vector{T <: Real}),
        Expr(:curly, :Vector, Expr(:<:)),
        Expr(:curly, :Vector, Expr(:<:, :Real, :Int)),
        :(<:Real),
        :(>:Int)
    )
        @test_throws ArgumentError RuntimeArgs(bad)
        @test_throws ArgumentError RuntimeArgs(:_; k = bad)
    end
    @test_throws ArgumentError RuntimeIf(:(Vector{<:Real}))
    for text in (
        "PC(:call_function; pattern=:target) & RuntimeArgs(:(Vector{<:f()}))",
        "PC(:call_function; pattern=:target) & RuntimeArgs(:(<:Real))",
        "PC(:call_function; pattern=:target) & RuntimeArgs(:_; k = :(Vector{<:1}))"
    )
        @test_throws ArgumentError parse_pointcut(text)
    end
end

@testset "Bounded type parameters select values in the woven module" begin
    mark =
        @AdviceBeforeWithArgs(jp -> :((context...) -> push!(events, last(context).args[1])))
    values = :((Int[1, 2], Float64[0.5], Real[1, 2.5], String["a"], Any[1, 2]))
    run(condition, body; woven = true) = run_fixture(
        (init = :(events = Any[]), body, observe = :(copy(events)));
        transform = ex ->
            woven ?
            public_weave(
                ex,
                [Aspect(@PointcutCallFunction(:f) & condition, mark)];
                call_scope = :complete
            ) : ex
    )
    # A local `Real` at the joinpoint does not shadow the woven module's global.
    body = quote
        f(x; k = nothing) = x
        function caller((a, b, c, d, e))
            Real = String
            Int = String
            (f(a), f(b), f(c), f(d), f(e)),
            (f(0; k = a), f(0; k = b), f(0; k = c), f(0; k = d), f(0; k = e))
        end
        caller($values)
    end
    native = run(RuntimeArgs(:_), body; woven = false)
    expected = [v for v in eval(values) if v isa AbstractVector{<:Real}]
    @test expected == Any[Int[1, 2], Float64[0.5], Real[1, 2.5]]
    for (condition, fired) in (
        (RuntimeArgs(:(AbstractVector{<:Real})), expected),
        (RuntimeArgs(:(AbstractVector{<:Base.Real})), expected),
        (RuntimeArgs(:_; k = :(AbstractVector{<:Real})), fill(0, length(expected))),
        (RuntimeArgs(:(Vector{<:AbstractString})), Any[String["a"]]),
        (RuntimeArgs(:(Vector{>:Int})), Any[Int[1, 2], Real[1, 2.5], Any[1, 2]])
    )
        woven = run(condition, body)
        @test isnothing(woven.exception)
        @test woven.value == native.value
        @test woven.observation == fired
    end
    @test isempty(native.observation)
end

@testset "Tuple type parameters construct, validate and round-trip" begin
    calls = @PointcutCallFunction(:target)
    condition = RuntimeArgs(
        :(NamedTuple{(:x, :y)}),
        :(NamedTuple{(:x, :y), Tuple{Int, Int}}),
        :(Val{(1, 2)}),
        :(Val{()}),
        :(Val{((1, true), (:a,), (Int, Base.Missing))}),
        :(Val{('a', 1.5, 1.0f0, -1)});
        k = :(Val{(N,)})
    )
    @test condition.positional == Any[
        :(NamedTuple{(:x, :y)}),
        :(NamedTuple{(:x, :y), Tuple{Int, Int}}),
        :(Val{(1, 2)}),
        :(Val{()}),
        :(Val{((1, true), (:a,), (Int, Base.Missing))}),
        :(Val{('a', 1.5, 1.0f0, -1)})
    ]
    @test only(condition.keywords) == (:k => :(Val{(N,)}))
    pc = calls & condition
    text = repr(pc)
    restored = parse_pointcut(text)
    @test repr(restored) == text
    @test only(restored.conditions) == condition
    # Char and float literals are type parameters too, but still not top-level types.
    @test RuntimeArgs(:(Val{'a'}), :(Val{1.5})).positional == Any[:(Val{'a'}), :(Val{1.5})]
    # A tuple is a type parameter value: it is no top-level type, holds no bounds,
    # splats, keywords or calls, and is no predicate name.
    for bad in (
        :((:x, :y)),
        :((Int, Int)),
        'a',
        1.0f0,
        :(Val{(<:Real,)}),
        :(Val{(>:Int, 1)}),
        :(Val{(a...,)}),
        :(Val{(x = 1,)}),
        :(Val{(; x = 1)}),
        :(Val{(f(),)}),
        :(Val{("a",)}),
        :(Val{((1, f()),)}),
        :(Vector{<:(1, 2)})
    )
        @test_throws ArgumentError RuntimeArgs(bad)
        @test_throws ArgumentError RuntimeArgs(:_; k = bad)
    end
    @test_throws ArgumentError RuntimeIf(:((:x, :y)))
    @test_throws ArgumentError RuntimeIf(:(Val{(1, 2)}))
    for text in (
        "PC(:call_function; pattern=:target) & RuntimeArgs(:((:x, :y)))",
        "PC(:call_function; pattern=:target) & RuntimeArgs(:(Val{(f(),)}))",
        "PC(:call_function; pattern=:target) & RuntimeArgs(:_; k = :(Val{(<:Real,)}))"
    )
        @test_throws ArgumentError parse_pointcut(text)
    end
end

@testset "Tuple type parameters select values in the woven module" begin
    mark =
        @AdviceBeforeWithArgs(jp -> :((context...) -> push!(events, last(context).args[1])))
    values = :((
        (x = 1, y = "a"),
        (x = 1, y = 2),
        (x = 1, z = 2),
        (y = 2, x = 1),
        (x = 1,),
        Val((1, 2)),
        Val((2, 1)),
        Val((1,)),
        Val((2,)),
        Val(('a', 1.5)),
        Val(()),
        1
    ))
    run(condition, body; woven = true) = run_fixture(
        (init = quote
            events = Any[]
            const N = 1
        end, body, observe = :(copy(events)));
        transform = ex ->
            woven ?
            public_weave(
                ex,
                [Aspect(@PointcutCallFunction(:f) & condition, mark)];
                call_scope = :complete
            ) : ex
    )
    # Locals `N`, `Int` and `x` at the joinpoint do not shadow the woven module's
    # globals, and the quoted `:x` stays the name value.
    body = quote
        f(x; k = nothing) = x
        function caller(vs)
            N = 2
            Int = String
            x = :z
            positional, keyword = Any[], Any[]
            for v in vs
                push!(positional, f(v))
                push!(keyword, f(0; k = v))
            end
            positional, keyword
        end
        caller($values)
    end
    native = run(RuntimeArgs(:_), body; woven = false)
    @test isnothing(native.exception)
    @test isempty(native.observation)
    xy = Any[(x = 1, y = "a"), (x = 1, y = 2)]
    for (condition, fired) in (
        (RuntimeArgs(:(NamedTuple{(:x, :y)})), xy),
        (RuntimeArgs(:(NamedTuple{(:x, :y), Tuple{Int, Int}})), Any[(x = 1, y = 2)]),
        (RuntimeArgs(:(NamedTuple{(:x, :y), <:Tuple{Int, Any}})), xy),
        (RuntimeArgs(:(Val{(1, 2)})), Any[Val((1, 2))]),
        (RuntimeArgs(:(Base.Val{(N,)})), Any[Val((1,))]),
        (RuntimeArgs(:(Val{('a', 1.5)})), Any[Val(('a', 1.5))]),
        (RuntimeArgs(:(Val{()})), Any[Val(())]),
        (RuntimeArgs(:_; k = :(Val{(N,)})), Any[0])
    )
        woven = run(condition, body)
        @test isnothing(woven.exception)
        @test woven.value == native.value
        @test woven.observation == fired
    end
end

@testset "RuntimeTarget constructs, round-trips and selects candidates" begin
    @test RuntimeTarget(:sin).name === :sin
    @test RuntimeTarget(:(Base.sin)).name == :(Base.sin)
    @test RuntimeTarget(:(Base.sin)) == RuntimeTarget(:(Base.sin))
    @test hash(RuntimeTarget(:(Base.sin))) == hash(RuntimeTarget(:(Base.sin)))
    @test RuntimeTarget(:sin) != RuntimeTarget(:cos)
    @test RuntimeTarget(:sin) != RuntimeIf(:sin)
    @test RuntimeTarget(:sin) isa DynamicCondition
    # Function values and closures are never embedded; only name syntax is accepted.
    for bad in (sin, x -> x, :(A{Int}), :(f()), 1, QuoteNode(:sin), :((:x, :y)))
        @test_throws ArgumentError RuntimeTarget(bad)
    end
    calls = PC(:call_function; pattern = :f)
    pc = calls & RuntimeTarget(:(Base.sin))
    @test AspectWeaver.Weaving.contains_dynamic(pc)
    text = repr(pc)
    @test occursin("RuntimeTarget(:(Base.sin))", text)
    @test parse_pointcut(text) == pc
    @test repr(parse_pointcut(text)) == text
    for text in (
        "PC(:call_function; pattern=:f) & RuntimeTarget(:(rm()))",
        "PC(:call_function; pattern=:f) & RuntimeTarget(:a, :b)",
        "PC(:call_function; pattern=:f) & RuntimeTarget(1)"
    )
        @test_throws ArgumentError parse_pointcut(text)
    end
    @test_throws ArgumentError Within(calls & RuntimeTarget(:sin))
    @test_throws ArgumentError CFlow(calls & RuntimeTarget(:sin))
    source = quote
        apply29(f, x) = f(x)
        apply29(sin, 0.5)
        apply29(cos, 0.5)
    end
    plain = select_joinpoints(source, calls)
    dynamic = select_joinpoints(source, pc)
    @test !isempty(plain.occurrences)
    @test getproperty.(dynamic.occurrences, :id) == getproperty.(plain.occurrences, :id)
    @test dynamic.guarded == getproperty.(dynamic.occurrences, :id)
end

@testset "RuntimeIf accepts a predicate bound to a provider module" begin
    provider = Module(:RuntimeIfProvider53)
    twin = Module(:RuntimeIfProvider53)
    ref = GlobalRef(provider, :accept)
    c = RuntimeIf(ref)
    @test c.name === ref
    @test c == RuntimeIf(GlobalRef(provider, :accept))
    @test hash(c) == hash(RuntimeIf(GlobalRef(provider, :accept)))
    # Same-named modules and names in the woven module are different predicates.
    @test c != RuntimeIf(GlobalRef(twin, :accept))
    @test c != RuntimeIf(GlobalRef(provider, :other))
    @test c != RuntimeIf(:accept)
    @test c != RuntimeIf(:(RuntimeIfProvider53.accept))
    @test isequal(RuntimeIf(:(A.b)), RuntimeIf(:(A.b)))
    @test length(
        Set([
            c,
            RuntimeIf(GlobalRef(provider, :accept)),
            RuntimeIf(GlobalRef(twin, :accept))
        ])
    ) == 2
    # Only RuntimeIf takes a GlobalRef; the shared name syntax is unchanged.
    @test_throws ArgumentError RuntimeTarget(ref)
    @test_throws ArgumentError RuntimeArgs(ref)
    @test_throws ArgumentError RuntimeArgs(:Int; k = ref)
    @test_throws ArgumentError RuntimeIf(:(Vector{$ref}))
    @test AspectWeaver.Weaving.condition_selection_key(c) == (:dynamic,)
    calls = PC(:call_function; pattern = :target)
    source = quote
        target(1)
        other(2)
    end
    plain = select_joinpoints(source, calls)
    dynamic = select_joinpoints(source, calls & c)
    @test getproperty.(dynamic.occurrences, :id) == getproperty.(plain.occurrences, :id)
    @test dynamic.guarded == getproperty.(dynamic.occurrences, :id)
end
