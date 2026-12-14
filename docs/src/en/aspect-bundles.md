# Reusing Pointcuts and Aspects across modules

[日本語](../ja/aspect-bundles.md)

`AspectBundle` is a value for providing named Pointcuts and Aspects, plus ordered Introductions, from an ordinary Julia module. The consumer selects the definitions it needs and either weaves them without registering, or registers them explicitly in the consumer module. The provider does not need to call `setupasp`.

Each code block runs on its own in a fresh Julia session.

## Provider module and factory

Receive configurable settings through an ordinary Julia function, like `make_bundle` below. If you only provide fixed selection conditions, a constant such as `selectors` also works.

```julia
module TraceTools
using AspectWeaver

const calls = PC(:call_function; pattern=:identity)
const selectors = AspectBundle(@__MODULE__; pointcuts=(calls=calls,))
record!(sink, value) = push!(sink, value)

function make_bundle(sink; tag=:trace)
    helper = GlobalRef(@__MODULE__, :record!)
    before = @AdviceBeforeWithArgs(:typed, jp ->
        :((refs, info) -> $helper($sink, ($(QuoteNode(tag)), info.args[1]))))
    AspectBundle(@__MODULE__; pointcuts=(calls=calls,),
        aspects=(trace=Aspect(calls, before),))
end
end
```

Specify `pointcuts` and `aspects` as NamedTuples. Each value can be retrieved with `bundle.pointcuts.calls` or `bundle.aspects.trace`. A Pointcut can also be shared by multiple Aspects. The constructor does not run generators and does not register anything in a module.

If the provider lives in a separate file, `include("TraceTools.jl")` it before loading the consumer. To distribute it as a package, set up the dependency as an ordinary Julia package and load it with `using TraceTools` or similar. `AspectBundle` itself has no facility for loading files or packages.

## Selecting and running in another module

In the consumer, you can select named Aspects and turn them into a configuration snapshot. `preview_weave` runs the generators and inspects the generated code, but does not run the generated callbacks. In the following example, the subsequent `@weave` runs the code at the consumer's top level.

```julia
module TraceTools
using AspectWeaver

const calls = PC(:call_function; pattern=:identity)
const selectors = AspectBundle(@__MODULE__; pointcuts=(calls=calls,))
record!(sink, value) = push!(sink, value)

function make_bundle(sink; tag=:trace)
    helper = GlobalRef(@__MODULE__, :record!)
    before = @AdviceBeforeWithArgs(:typed, jp ->
        :((refs, info) -> $helper($sink, ($(QuoteNode(tag)), info.args[1]))))
    AspectBundle(@__MODULE__; pointcuts=(calls=calls,),
        aspects=(trace=Aspect(calls, before),))
end
end

module Client
using AspectWeaver
using ..TraceTools

const events = Any[]
const bundle = TraceTools.make_bundle(events; tag=:client)
const selected = inspect_aspects([bundle.aspects.trace])
const preview = preview_weave(:(identity(7)), selected)
@assert isempty(events)
println(preview.summary)

@weave selected begin
    result = identity(7)
end
@assert result == 7
@assert events == Any[(:client, 7)]
end
```

```text
(selected_count = 1, applied_count = 1, issue_count = 0, kinds = Dict(:matched => 1))
```

To use all Aspects, you can pass the bundle directly to `weave(expr, bundle)`, `preview_weave(expr, bundle)` and `@weave bundle begin ... end`. A prepared [`InspectionContext`](inspection.md#Reusing-prepared-input) takes it as `preview_weave(context, bundle)`. The value that `inspect_aspects` returns in the example above is called a snapshot. A snapshot is a value (`AspectConfiguration`) that holds a list of Aspects together with the configuration, precedence and Introductions, and it can be passed to `weave`, `preview_weave`, `@weave` and `setupasp` in place of a list of Aspects. For filtering and reordering snapshots, see [Inspecting and changing the configuration](aspect-configuration.md#Inspecting-and-changing-the-configuration).

## Reusing only Pointcuts

You can combine a shared Pointcut with the consumer's own Advice instead of the provider's Advice. The following example takes the condition from `selectors`, a bundle that contains only Pointcuts.

```julia
module TraceTools
using AspectWeaver

const calls = PC(:call_function; pattern=:identity)
const selectors = AspectBundle(@__MODULE__; pointcuts=(calls=calls,))
record!(sink, value) = push!(sink, value)

function make_bundle(sink; tag=:trace)
    helper = GlobalRef(@__MODULE__, :record!)
    before = @AdviceBeforeWithArgs(:typed, jp ->
        :((refs, info) -> $helper($sink, ($(QuoteNode(tag)), info.args[1]))))
    AspectBundle(@__MODULE__; pointcuts=(calls=calls,),
        aspects=(trace=Aspect(calls, before),))
end
end

module SelectiveClient
using AspectWeaver
using ..TraceTools

const events = Symbol[]
const calls = TraceTools.selectors.pointcuts.calls
const local_aspects = [Aspect(calls,
    @AdviceBefore(jp -> :(() -> push!($events, :local))))]
@weave local_aspects begin
    result = identity(8)
end
@assert result == 8
@assert events == [:local]
end
```

A retrieved Pointcut can also be used for inspection with `select_joinpoints(expr, calls)` and for [combining Pointcuts](pointcuts.md#Combining-Pointcuts) with `|` and `&`.

## Composing multiple bundles and names

When you use multiple providers, build one snapshot with `inspect_aspects(first, rest...)` and pass that snapshot to the transformation APIs. In the following example, a different provider also uses the same entry name `trace`.

```julia
module TraceTools
using AspectWeaver

const calls = PC(:call_function; pattern=:identity)
const selectors = AspectBundle(@__MODULE__; pointcuts=(calls=calls,))
record!(sink, value) = push!(sink, value)

function make_bundle(sink; tag=:trace)
    helper = GlobalRef(@__MODULE__, :record!)
    before = @AdviceBeforeWithArgs(:typed, jp ->
        :((refs, info) -> $helper($sink, ($(QuoteNode(tag)), info.args[1]))))
    AspectBundle(@__MODULE__; pointcuts=(calls=calls,),
        aspects=(trace=Aspect(calls, before),))
end
end

module AuditTools
using AspectWeaver
using ..TraceTools

function make_bundle(sink)
    helper = GlobalRef(Base, :push!)
    after = @AdviceAfter(jp -> :(() -> $helper($sink, :audit)))
    AspectBundle(@__MODULE__;
        aspects=(trace=Aspect(TraceTools.calls, after),))
end
end

module CombinedClient
using AspectWeaver
using ..TraceTools
using ..AuditTools

const events = Any[]
const trace = TraceTools.make_bundle(events; tag=:combined)
const audit = AuditTools.make_bundle(events)
const selected = inspect_aspects(trace, audit)
const preview = preview_weave(:(identity(9)), selected)
@assert isempty(events)
println(preview.summary)
const output = weave(:(identity(9)), selected)
@assert Core.eval(@__MODULE__, output) == 9
@assert events == Any[(:combined, 9), :audit]
@assert trace.aspects.trace.name != audit.aspects.trace.name
end
```

```text
(selected_count = 2, applied_count = 2, issue_count = 0, kinds = Dict(:matched => 2))
```

The `Aspect.name` inside a bundle replaces the existing name of the Aspect you passed, and becomes a Symbol that joins the owner's `fullname` and the NamedTuple key with `.`. In the example above, these are normally `Symbol("Main.TraceTools.trace")` and `Symbol("Main.AuditTools.trace")`. To specify precedence, you can use the actual names, as in `trace.aspects.trace.name => audit.aspects.trace.name`. If you specify an instance name Symbol, as in `AspectBundle(owner; instance=:audit, ...)`, `[instance]` is inserted after the owner, giving names such as `Symbol("Main.TraceTools[audit].trace")`. A `\`, `[`, `]` or `.` in the instance name or a key is written with a preceding `\`, so different instance and key pairs always give different names. With the default `instance=nothing`, the names do not change. The given value is available as `bundle.instance`.

Aspects are registered in the order the bundles are passed, and within a bundle in the declaration order of the NamedTuple. An Aspect registered earlier forms an outer layer. For the order with `precedence` and the execution order of Advice, see [Aspect precedence](advices.md#Aspect-precedence).

Composing entries with the same fully qualified name is an error. This also applies when you call the same owner's factory twice and compose results that have the same key. Use conflicting bundles in separate consumers. To apply the same factory at the same time with different settings, for example for auditing and for metrics, have the factory pass an `instance` keyword through to `AspectBundle`, and create the bundles with different instance names, as in `make_bundle(audit_sink; instance=:audit)` and `make_bundle(metrics_sink; instance=:metrics)`. A result without an instance name and one with an instance name have different names and can be composed, but results with the same instance name collide. If you cannot change the factory, create Aspects with different names using the existing `Aspect(pc, advices; name=...)` and collect them into an array. Dynamic Modules with the same owner `fullname` can also collide.

## Introductions and registering in the consumer

Introductions are kept as ordered processing separate from Aspects. You can pass them to a bundle with `introductions=[intro]`. In a snapshot of multiple bundles, the Introductions of each bundle are concatenated in order. Specifying the `introductions` keyword explicitly replaces the entire default set of Introductions. Specifying an empty `Introduction[]` excludes them.

In the following example, a method that calls the provider's helper is added to the consumer's `Widget`. Because `@asp` is used repeatedly, the consumer calls `setupasp`.

```julia
module WidgetTools
using AspectWeaver

record!(sink, value) = push!(sink, value)
function make_bundle(sink)
    helper = GlobalRef(@__MODULE__, :record!)
    intro = Introduction(PC(:struct; pattern=:Widget), target ->
        :(payload(x::$(target.typeexpr)) = $helper($sink, x.value)))
    AspectBundle(@__MODULE__; introductions=[intro])
end
end

module RegisteredClient
using AspectWeaver
using ..WidgetTools

const events = Int[]
const bundle = WidgetTools.make_bundle(events)
setupasp(bundle; scope=@__MODULE__)
@asp begin
    struct Widget
        value::Int
    end
end
payload(Widget(5))
@assert events == [5]
end
```

The registration target of `setupasp(bundle; scope=@__MODULE__)` is the calling consumer module. For multiple bundles, pass a snapshot composed beforehand to `setupasp(selected; scope=@__MODULE__)`. `@setupasp bundle` can also be used. For the evaluation order of registration and subsequent macros, follow [Top-level weaving](weave.md). To add a method to an existing function of an external module, write the name in qualified syntax such as `Provider.method(...)`. For the constraints on type annotations and conflict detection, see [Introduction](introductions.md).

## Helper binding, state and portability

Bare names in the AST returned by a generator are resolved in the consumer ([Where the counter lives](usage-patterns.md#Where-the-counter-lives)). To call a provider function, embed `GlobalRef(provider, :helper)` in the AST as in the example, or interpolate a callable, as in `:(() -> $callback())`. A bundle does not rewrite names in arbitrary ASTs, and the same rules apply to Introduction method bodies. `RuntimeIf(:pred)` and `RuntimeIf(:(Provider.pred))` in a Pointcut also resolve in the consumer, so a consumer that imports only the bundle, as in `using Provider: bundle`, does not find the name. Write a provider predicate as `RuntimeIf(GlobalRef(@__MODULE__, :pred))` to decide by the provider's binding whatever names the consumer has ([Runtime conditions](pointcuts.md#Runtime-conditions)). Such a condition cannot be written to a DSL string.

A bundle keeps references to Pointcuts, Advice, generator closures, sinks, IO and other captured values, and makes no deep copy, so if you pass the same sink, consumers share it. To keep records separate, pass a different sink to each factory call.

Bundles do not provide a serialization format or transfer of closures to other processes. What `string(pc)` turns into a string is a Pointcut, not an Aspect or an entire bundle.
