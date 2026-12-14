module BundleProviderA
using AspectWeaver
const calls = PC(:call_function; pattern = :identity)
record!(sink, value) = (push!(sink, value); nothing)
function make_bundle(sink = Any[]; tag = :a, generated = Ref(0), instance = nothing)
    helper = GlobalRef(@__MODULE__, :record!)
    before = @AdviceBeforeWithArgs(
        :typed,
        jp -> begin
            generated[] += 1
            :((refs, info) -> $helper($sink, ($(QuoteNode(tag)), info.args[1])))
        end
    )
    after = @AdviceAfter(jp -> :(() -> $helper($sink, :after)))
    intro = Introduction(
        PC(:struct; pattern = :Widget),
        target -> :(payload(x::$(target.typeexpr)) = ($helper($sink, :intro); x.value))
    )
    AspectBundle(
        @__MODULE__;
        pointcuts = (calls = calls,),
        aspects = (
            trace = Aspect(calls, before; name = :discarded),
            finished = Aspect(calls, after)
        ),
        introductions = [intro],
        instance
    )
end
end

module BundleProviderB
using AspectWeaver
const calls = PC(:call_function; pattern = :identity)
function make_bundle(sink)
    callback = () -> push!(sink, :b)
    AspectBundle(
        @__MODULE__;
        pointcuts = (calls = calls,),
        aspects = (trace = Aspect(calls, @AdviceBefore(jp -> :(() -> $callback()))),)
    )
end
end

module BundleConsumer
using AspectWeaver
using ..BundleProviderA
const events = Any[]
const generated = Ref(0)
const bundle = BundleProviderA.make_bundle(events; tag = :consumer, generated = generated)
# A consumer binding with the same name must never intercept the provider call.
record!(args...) = error("consumer helper was used")
const snapshot = inspect_aspects([bundle.aspects.trace])
@weave snapshot begin
    result = identity(7)
end
@setupasp bundle
@asp begin
    struct Widget
        value::Int
    end
    second = identity(8)
end
end

@testset "AspectBundle names keep instance and key apart" begin
    noop = Aspect(PC(:call_function; pattern = :identity), @AdviceNothing())
    bundle(instance, key) =
        AspectBundle(Main; instance, aspects = NamedTuple{(key,)}((noop,)))
    name(instance, key) = only(values(bundle(instance, key).aspects)).name

    @test name(:audit, :trace) === Symbol("Main[audit].trace")
    @test name(nothing, :trace) === Symbol("Main.trace")
    @test name(Symbol("a].b"), :c) === Symbol("Main[a\\]\\.b].c")
    @test name(:a, Symbol("b].c")) === Symbol("Main[a].b\\]\\.c")

    collided = bundle(:a, Symbol("b].c")), bundle(Symbol("a].b"), :c)
    @test length(inspect_aspects(collided...).aspects) == 2

    # Each pair joins to the same text as another when delimiters or escapes are unescaped.
    pairs = [
        (:a, Symbol("b].c")),
        (Symbol("a].b"), :c),
        (:a, Symbol("b.c")),
        (Symbol("a.b"), :c),
        (:a, Symbol("b\\.c")),
        (Symbol("a\\"), Symbol("b.c")),
        (Symbol("a\\]"), :c),
        (Symbol("a]"), :c),
        (Symbol("a["), :c),
        (Symbol("["), Symbol("]")),
        (:a, :b),
        (nothing, Symbol("[a].b")),
        (nothing, Symbol("[a\\].b")),
        (nothing, Symbol("a.b"))
    ]
    @test allunique(name(instance, key) for (instance, key) in pairs)

    twice = bundle(Symbol("a].b"), Symbol("c.d")), bundle(Symbol("a].b"), Symbol("c.d"))
    @test_throws "Duplicate aspect name" inspect_aspects(twice...)
    @test_throws "Duplicate aspect name" inspect_aspects(
        bundle(:audit, :trace),
        bundle(:audit, :trace)
    )
end

@testset "AspectBundle definitions, identity and composition" begin
    provider = BundleProviderA
    pc = provider.calls
    original = Aspect(pc, @AdviceNothing(); name = :original)
    inputs = Introduction[Introduction(PC(:struct; pattern = :Unused), _ -> Expr[])]
    bundle = AspectBundle(
        provider;
        pointcuts = (calls = pc,),
        aspects = (trace = original,),
        introductions = inputs
    )
    @test bundle.owner === provider
    @test bundle.pointcuts.calls === pc
    @test bundle.aspects.trace.pointcut === pc
    @test bundle.aspects.trace.advices === original.advices
    @test original.name === :original
    expected = Symbol(join(string.(fullname(provider)), "."), ".trace")
    @test bundle.aspects.trace.name === expected
    @test bundle.introductions isa Tuple
    empty!(inputs)
    @test length(bundle.introductions) == 1
    @test !Base.invokelatest(
        isdefined,
        provider,
        AspectWeaver.Weaving.registered_weaver_slot
    )
    # The same read finds the binding that `@setupasp` made in the consumer.
    @test Base.invokelatest(
        isdefined,
        BundleConsumer,
        AspectWeaver.Weaving.registered_weaver_slot
    )

    for kwargs in (
        (pointcuts = [pc],),
        (pointcuts = (bad = 1,),),
        (aspects = [original],),
        (aspects = (bad = pc,),),
        (introductions = [pc],),
        (introductions = nothing,)
    )
        @test_throws ArgumentError AspectBundle(provider; kwargs...)
    end
    @test isempty(inspect_aspects(AspectBundle(provider)).aspects)
    onlypc = AspectBundle(provider; pointcuts = (calls = pc,))
    @test length(select_joinpoints(:(identity(1)), onlypc.pointcuts.calls).occurrences) == 1
    @test length(select_joinpoints(:(identity(1)), pc | pc).occurrences) == 1
    @test length(select_joinpoints(:(identity(1)), pc & pc).occurrences) == 1

    sink = Any[]
    a = provider.make_bundle(sink)
    b = BundleProviderB.make_bundle(sink)
    combined = inspect_aspects(a, b; sym_prefix = :bundle_test)
    @test combined.aspects == [a.aspects.trace, a.aspects.finished, b.aspects.trace]
    @test combined.order == [1, 2, 3]
    @test combined.registration_indices == [1, 2, 3]
    @test a.aspects.trace.name != b.aspects.trace.name
    @test length(combined.introductions) == 1
    extra = Introduction(PC(:struct; pattern = :Other), _ -> Expr[])
    extra_bundle = AspectBundle(BundleProviderB; introductions = (extra,))
    @test inspect_aspects(a, extra_bundle).introductions == [a.introductions[1], extra]
    @test isempty(inspect_aspects(a, b; introductions = Introduction[]).introductions)
    @test_throws ArgumentError inspect_aspects(a, a)
    @test_throws ArgumentError inspect_aspects(a, provider.make_bundle(Any[]))
    @test_throws ArgumentError inspect_aspects([a.aspects.trace, a.aspects.trace])
    @test_throws ArgumentError inspect_aspects(
        a;
        precedence = [:unknown=>a.aspects.trace.name]
    )
    prioritized =
        inspect_aspects(a, b; precedence = [b.aspects.trace.name=>a.aspects.trace.name])
    @test prioritized.order == [2, 3, 1]
    selected = filter_aspects(x -> x.name == b.aspects.trace.name, combined)
    @test selected.aspects == [b.aspects.trace]
    @test reorder_aspects(combined, [3, 2, 1]).aspects == reverse(combined.aspects)
end

@testset "AspectBundle instance names" begin
    provider = BundleProviderA
    prefix = join(string.(fullname(provider)), ".")
    plain = provider.make_bundle(Any[])
    @test plain.instance === nothing
    @test plain.aspects.trace.name === Symbol(prefix, ".trace")
    @test plain.aspects.finished.name === Symbol(prefix, ".finished")
    @test AspectBundle(provider; aspects = (trace = plain.aspects.trace,)).aspects.trace.name ===
          plain.aspects.trace.name

    audit_events = Any[]
    metrics_events = Any[]
    audit = provider.make_bundle(audit_events; tag = :audit, instance = :audit)
    metrics = provider.make_bundle(metrics_events; tag = :metrics, instance = :metrics)
    @test audit.instance === :audit
    @test audit.aspects.trace.name === Symbol(prefix, "[audit].trace")
    @test metrics.aspects.finished.name === Symbol(prefix, "[metrics].finished")
    @test audit.aspects.trace.name != plain.aspects.trace.name

    combined = inspect_aspects(plain, audit, metrics; introductions = Introduction[])
    @test length(combined.aspects) == 6
    @test length(unique(aspect.name for aspect in combined.aspects)) == 6
    ordered = inspect_aspects(
        audit,
        metrics;
        introductions = Introduction[],
        precedence = [metrics.aspects.trace.name=>audit.aspects.trace.name]
    )
    @test ordered.order == [2, 3, 1, 4]
    scope = Module(gensym(:BundleInstances))
    pair = inspect_aspects(audit, metrics; introductions = Introduction[])
    @test Core.eval(scope, weave(:(identity(5)), pair)) == 5
    @test audit_events == [(:audit, 5), :after]
    @test metrics_events == [(:metrics, 5), :after]

    @test_throws ArgumentError AspectBundle(provider; instance = Symbol(""))
    @test_throws ArgumentError AspectBundle(provider; instance = "audit")
end

@testset "AspectBundle foreign generators, snapshots and explicit application" begin
    @test BundleConsumer.result == 7
    @test BundleConsumer.second == 8
    @test BundleConsumer.events == [(:consumer, 7), (:consumer, 8), :after]
    @test BundleConsumer.payload(BundleConsumer.Widget(9)) == 9
    @test last(BundleConsumer.events) == :intro
    @test BundleConsumer.generated[] == 2

    events = Any[]
    generated = Ref(0)
    bundle = BundleProviderA.make_bundle(events; tag = :fresh, generated = generated)
    snapshot = inspect_aspects(bundle; sym_prefix = :stable)
    fresh = inspect_aspects(bundle; sym_prefix = :stable)
    @test snapshot.aspects !== fresh.aspects
    @test snapshot.introductions !== fresh.introductions
    @test snapshot.aspects[1].advices === bundle.aspects.trace.advices
    empty!(snapshot.aspects)
    empty!(snapshot.introductions)
    @test length(fresh.aspects) == 2 && length(fresh.introductions) == 1
    @test keys(bundle.aspects) == (:trace, :finished)

    preview = preview_weave(:(identity(10)), bundle; sym_prefix = :stable)
    @test generated[] == 1 && isempty(events)
    @test preview.changed && preview.summary.applied_count == 2
    direct = weave(:(identity(10)), bundle; sym_prefix = :stable)
    @test generated[] == 2 && isempty(events)
    consumer = Module(gensym(:BundleForeign))
    Core.eval(consumer, :(record!(args...) = error("shadowed helper")))
    @test Core.eval(consumer, preview.after) == 10
    @test events == [(:fresh, 10), :after]
    preview_events = copy(events)
    empty!(events)
    @test Core.eval(Module(gensym(:BundleDirect)), direct) == 10
    @test events == preview_events

    setupasp(bundle; scope = consumer, sym_prefix = :stable)
    other = Module(gensym(:BundleIndependent))
    setupasp(bundle; scope = other, sym_prefix = :stable)
    active = inspect_aspects(consumer)
    empty!(active.aspects)
    @test length(inspect_aspects(consumer).aspects) == 2
    setupasp(AspectBundle(BundleProviderB); scope = consumer)
    @test isempty(inspect_aspects(consumer).aspects)
    @test length(inspect_aspects(other).aspects) == 2
    @test length(inspect_aspects(bundle).aspects) == 2

    independent = Any[]
    another = BundleProviderA.make_bundle(independent; tag = :another)
    @test another.aspects.trace.advices !== bundle.aspects.trace.advices
    Core.eval(other, weave(:(identity(11)), another))
    @test independent == [(:another, 11), :after]
    @test events == [(:fresh, 10), :after]
    # One shared selector may back several independently named advices.
    @test bundle.aspects.trace.pointcut === bundle.aspects.finished.pointcut

    shared = inspect_aspects(
        bundle,
        BundleProviderB.make_bundle(events);
        introductions = Introduction[]
    )
    Core.eval(other, weave(:(identity(12)), shared))
    @test events == Any[(:fresh, 10), :after, (:fresh, 12), :b, :after]
    @test count(==(:b), events) == 1
    @test generated[] == 3
end

@testset "AspectBundle weaving reuses its own resolved order" begin
    bundle = BundleProviderA.make_bundle(Any[])
    trace, finished = bundle.aspects.trace.name, bundle.aspects.finished.name
    precedence = [finished => trace]
    source = :(identity(1))
    # Each weave draws fresh gensyms; compare the code with their counters removed.
    code(ex) = replace(string(ex), r"#\d+" => "#")
    snapshot = inspect_aspects(bundle; sym_prefix = :order, precedence)
    @test snapshot.order == [2, 1]
    expected = code(weave(source, snapshot))
    @test expected != code(weave(source, bundle; sym_prefix = :order))
    @test code(weave(source, bundle; sym_prefix = :order, precedence)) == expected
    @test code(
        preview_weave(source, bundle; sym_prefix = :order, precedence, detail = :generated).after
    ) == expected
    # A public snapshot's order is resolved again, not trusted after edits.
    snapshot.order .= [1, 2]
    @test code(weave(source, snapshot)) == expected
    push!(snapshot.precedence, trace => finished)
    diagnostics = WeaveDiagnostic[]
    @test_throws ArgumentError weave(source, snapshot; diagnostics)
    @test only(diagnostics).kind === :invalid_input
    # Invalid bundle precedence still fails while building the snapshot.
    empty!(diagnostics)
    cyclic = [finished => trace, trace => finished]
    @test_throws ArgumentError weave(source, bundle; precedence = cyclic, diagnostics)
    @test_throws ArgumentError preview_weave(
        source,
        bundle;
        precedence = cyclic,
        diagnostics
    )
    @test isempty(diagnostics)
    # Keywords that the snapshot method rejects are still rejected by that method.
    for apply in (weave, preview_weave)
        err = try
            apply(source, bundle; unknown = 1)
        catch caught
            caught
        end
        @test err isa MethodError &&
              err.args[2] === apply &&
              err.args[4] isa AspectConfiguration
    end
end

@testset "Introduction syntax copies preserve captured runtime references" begin
    events = Any[]
    helper = GlobalRef(BundleProviderA, :record!)
    captured_ref = Ref(7)
    callback = () -> captured_ref[]
    quoted = QuoteNode(:(quoted_syntax()))
    # The returned AST is reused verbatim by the generator on both transformations.
    body = Expr(:block, quoted, Expr(:call, helper, events, :(x.value)))
    method = Expr(:(=), :(captured(x::Captured)), body)
    generated = Expr(:block, method)
    copied = only(AspectWeaver.Weaving.introduction_outputs(generated).methods)
    @test copied !== method && copied.args[2] !== body
    @test copied.args[2].args[1] !== quoted
    @test copied.args[2].args[1].value !== quoted.value
    @test copied.args[2].args[2].args[2] === events
    @test copied.args[2].args[2].args[1] === helper
    for payload in (events, captured_ref, callback, BundleProviderA, helper)
        @test AspectWeaver.Weaving.copy_introduction_syntax(payload) === payload
    end
    empty!(copied.args[2].args[1].value.args)
    empty!(copied.args[2].args[2].args)
    @test quoted.value == :(quoted_syntax())
    @test length(body.args[2].args) == 3

    # Use an executable body for the real foreign-module checks.
    executable = :(captured(x::Captured) = ($helper($events, x.value); x.value))
    original_body = executable.args[2]
    original_args = copy(original_body.args)
    intro = Introduction(PC(:struct; pattern = :Captured), _ -> executable)
    bundle = AspectBundle(BundleProviderA; introductions = (intro,))
    for value in (21, 22)
        output = weave(:(struct Captured
            ;value::Int;
        end), bundle)
        scope = Module(gensym(:CapturedConsumer))
        Core.eval(scope, output)
        @test Core.eval(scope, :(captured(Captured($value)))) == value
        @test executable.args[2] === original_body
        @test executable.args[2].args == original_args
    end
    @test events == [21, 22]
end

@testset "AspectBundle include_weaved consumer registration" begin
    mktempdir() do dir
        path = joinpath(dir, "consumer.jl")
        write(
            path,
            "using AspectWeaver\nsetupasp(bundle; scope=@__MODULE__)\n@useasp\nresult = identity(13)\n"
        )
        events = Any[]
        bundle = BundleProviderA.make_bundle(events; tag = :included)
        scope = Module(gensym(:BundleInclude))
        Core.eval(scope, :(const bundle = $bundle))
        include_weaved(scope, path)
        @test Base.invokelatest(getfield, scope, :result) == 13
        @test events == [(:included, 13), :after]
    end
end

@testset "Bundle registration transfers private arrays and preserves public independence" begin
    W = AspectWeaver.Weaving
    bundle = BundleProviderA.make_bundle()
    order = [bundle.aspects.trace.name => bundle.aspects.finished.name]
    introductions = collect(Introduction, bundle.introductions)
    scopes = [Module(gensym(:OwnedBundle)) for _ = 1:2]
    for scope in scopes
        setupasp(bundle; scope, precedence = order, introductions, sym_prefix = :bundle)
    end
    owner(scope) = Base.invokelatest(getfield, scope, W.registered_weaver_slot)[]
    first, second = owner.(scopes)
    @test first.aspects !== second.aspects
    @test first.precedence !== second.precedence
    @test first.introductions !== second.introductions
    @test first.precedence !== order
    @test first.introductions !== introductions
    @test first.sym_prefix === second.sym_prefix === :bundle
    empty!(order)
    empty!(introductions)
    @test length(first.aspects) == length(second.aspects) == 2
    @test length(first.precedence) == length(second.precedence) == 1
    @test length(first.introductions) == length(second.introductions) == 1
    inspected = inspect_aspects(scopes[1])
    empty!(inspected.aspects)
    empty!(inspected.precedence)
    empty!(inspected.introductions)
    @test length(first.aspects) == 2
    @test length(first.precedence) == length(first.introductions) == 1
    snapshot = inspect_aspects(
        bundle;
        precedence = [bundle.aspects.trace.name => bundle.aspects.finished.name]
    )
    scope = Module(gensym(:PublicSnapshot))
    setupasp(snapshot; scope)
    registered = owner(scope)
    @test registered.aspects !== snapshot.aspects
    @test registered.precedence !== snapshot.precedence
    @test registered.introductions !== snapshot.introductions
    empty!(snapshot.aspects)
    empty!(snapshot.precedence)
    empty!(snapshot.introductions)
    @test length(registered.aspects) == 2
    @test length(registered.precedence) == length(registered.introductions) == 1
    @test length(bundle.introductions) == 1
    @test_throws ArgumentError setupasp(
        bundle;
        scope = Module(gensym(:InvalidOrder)),
        precedence = [:unknown => :absent]
    )
end
