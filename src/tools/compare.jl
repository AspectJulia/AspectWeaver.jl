export compare_woven,
    check_event_order,
    assert_woven_matches,
    BehaviorComparison,
    ObservationComparison,
    BehaviorMismatchError

const COMPARE_OBSERVATIONS =
    (:value, :value_type, :exception, :observation, :events, :identity, :counts)

"""
    ObservationComparison

One compared observation of [`compare_woven`](@ref): its `name`, whether it `matched`,
and the `native` and `woven` values that were compared.
"""
struct ObservationComparison
    name::Symbol
    matched::Bool
    native::Any
    woven::Any
end

"""
    BehaviorComparison

Result of [`compare_woven`](@ref). `matched` is `true` exactly when every compared
observation matched. `observations` holds one [`ObservationComparison`](@ref) per
requested observation, in the requested order; `result[name]` returns the one named
`name`. `native` and `woven` keep each run's record (`scope`, `state`, `value`,
`threw`, `exception`, `observation`, unfiltered `events`, `identity`, `counts`), and
`woven_code` the AST that the woven run evaluated.
"""
struct BehaviorComparison
    matched::Bool
    observations::Vector{ObservationComparison}
    native::NamedTuple
    woven::NamedTuple
    woven_code::Any
end

"""
    check_event_order(result::BehaviorComparison, rules::AbstractVector; side=:woven)

Check captured raw events without rerunning either execution. Each two-element
Tuple in `rules` names a prerequisite and a guarded event, both Symbols or concrete
Strings. Every guarded occurrence requires a strictly earlier prerequisite;
prerequisites are not consumed. Symbol and String names remain distinct.

Return a plain NamedTuple with `passed`, `status`, `side`, `event_count`,
`rule_count` and index-only `violations`, ordered by rule then event index.
Missing events return `events_unavailable`, including with empty rules; an empty
recorded vector passes. Invalid sides, rules, records or event elements raise
ArgumentError without displaying payloads. This postcheck leaves comparisons and
reports unchanged and does not require that guarded events exist.
"""
function check_event_order(result::BehaviorComparison, rules::AbstractVector; side = :woven)
    side isa Symbol && (side === :native || side === :woven) ||
        throw(ArgumentError("side must be :native or :woven"))
    for rule in rules
        rule isa Tuple &&
        length(rule) == 2 &&
        all(name -> name isa Symbol || name isa String, rule) ||
            throw(ArgumentError("rules must be pairs of Symbol or String event names"))
    end
    record = side === :native ? result.native : result.woven
    haskey(record, :events) || throw(ArgumentError("record must contain events"))
    events = record.events
    violations = NamedTuple{(:rule_index, :event_index), Tuple{Int, Int}}[]
    side_name = side === :native ? "native" : "woven"
    if events === nothing
        return (
            passed = false,
            status = "events_unavailable",
            side = side_name,
            event_count = nothing,
            rule_count = length(rules),
            violations = violations
        )
    end
    events isa AbstractVector ||
        throw(ArgumentError("record events must be a vector or nothing"))
    for event in events
        event isa Symbol ||
            event isa String ||
            throw(ArgumentError("events must contain only Symbol or String names"))
    end
    for (rule_index, (prerequisite, guarded)) in enumerate(rules)
        seen = false
        for (event_index, event) in enumerate(events)
            # Check before marking: equal names still require an earlier occurrence.
            if isequal(event, guarded) && !seen
                push!(violations, (; rule_index, event_index))
            end
            seen |= isequal(event, prerequisite)
        end
    end
    (
        passed = isempty(violations),
        status = isempty(violations) ? "success" : "order_violation",
        side = side_name,
        event_count = length(events),
        rule_count = length(rules),
        violations = violations
    )
end

"""
    report_data(result::BehaviorComparison)

Summarize completed observations without evaluating code or inspecting their values.
This independent schema preserves the stored aggregate `matched` flag, even for a
manually constructed result whose observations disagree with it. Run records must
contain a Boolean `threw`; all other run fields and `woven_code` are ignored.
"""
function report_data(result::BehaviorComparison)
    native_threw = result.native.threw::Bool
    woven_threw = result.woven.threw::Bool
    (
        schema_version = report_schema_version("behavior_comparison"),
        report = "behavior_comparison",
        program_evaluated = true,
        runtime_validation = "observations_compared",
        matched = result.matched,
        mismatch_count = count(o -> !o.matched, result.observations),
        observations = [
            (name = String(o.name), matched = o.matched) for o in result.observations
        ],
        native = (threw = native_threw,),
        woven = (threw = woven_threw,)
    )
end

function Base.getindex(result::BehaviorComparison, name::Symbol)
    for observation in result.observations
        observation.name === name && return observation
    end
    throw(KeyError(name))
end

mismatches(result::BehaviorComparison) = filter(o -> !o.matched, result.observations)

function show_observation(io::IO, observation::ObservationComparison)
    print(io, observation.matched ? "  match    " : "  MISMATCH ", observation.name)
    observation.matched && return
    print(io, "\n    native: ")
    show(io, observation.native)
    print(io, "\n    woven:  ")
    show(io, observation.woven)
end

function Base.show(io::IO, ::MIME"text/plain", result::BehaviorComparison)
    count = length(mismatches(result))
    print(
        io,
        "Behavior comparison: ",
        result.matched ? "all $(length(result.observations)) observations match" :
        "$count of $(length(result.observations)) observations differ"
    )
    for observation in result.observations
        println(io)
        show_observation(io, observation)
    end
end

"""
    BehaviorMismatchError(comparison::BehaviorComparison)

Thrown by [`assert_woven_matches`](@ref) when an observation differs; `comparison`
holds the full result.
"""
struct BehaviorMismatchError <: Exception
    comparison::BehaviorComparison
end

function Base.showerror(io::IO, err::BehaviorMismatchError)
    print(io, "BehaviorMismatchError: woven code behaves differently\n")
    show(io, MIME"text/plain"(), err.comparison)
end

# A hook is either code evaluated in the run's module or a function called with it.
compare_hook(hook::Function, scope, state) = Base.invokelatest(hook, scope, state)
compare_hook(hook, scope, _) = Core.eval(scope, hook)

compare_setup(::Nothing, _) = nothing
compare_setup(setup::Function, scope) = Base.invokelatest(setup, scope)
compare_setup(setup, scope) = Core.eval(scope, setup)

compare_events(::Nothing, _, _) = nothing
compare_events(events, scope, state) =
    vec(Base.invokelatest(collect, compare_hook(events, scope, state)))

compare_optional(::Nothing, _, _) = nothing
compare_optional(hook, scope, state) = compare_hook(hook, scope, state)

function compare_identity(::Nothing, _, _, _, _)
    nothing
end
function compare_identity(identity, scope, state, value, threw)
    threw && return nothing
    objects = Base.invokelatest(collect, compare_hook(identity, scope, state))
    findall(object -> object === value, objects)
end

"""The original code as the native run evaluates it: a block runs as top-level
statements, as `weave` emits its output, so a `module` or a macro definition inside
a `quote` behaves as in a file."""
native_code(code) =
    code isa Expr && code.head in (:block, :toplevel) ? Expr(:toplevel, code.args...) : code

function compare_run(code, side; setup, run, observe, events, identity, counts)
    scope = Module(gensym(side))
    # A fresh module has no `include`; a `module` block defines one like this.
    Core.eval(scope, :(include(path) = $(Base.include)($scope, path)))
    state = compare_setup(setup, scope)
    value = nothing
    exception = nothing
    threw = false
    try
        value = Core.eval(scope, code)
        isnothing(run) || (value = compare_hook(run, scope, state))
    catch err
        threw = true
        exception = err
    end
    (;
        scope,
        state,
        value,
        threw,
        exception,
        observation = compare_optional(observe, scope, state),
        events = compare_events(events, scope, state),
        identity = compare_identity(identity, scope, state, value, threw),
        counts = compare_optional(counts, scope, state)
    )
end

intentional_event(predicate::Function, event) = Base.invokelatest(predicate, event)::Bool
intentional_event(collection, event) = Base.invokelatest(in, event, collection)

function compare_exception(record, exception_message)
    err = record.exception
    record.threw || return nothing
    exception_message ? (typeof(err), Base.invokelatest(diagnostic_message, err)) :
    typeof(err)
end

# A type that `code` defines is a new type in each run's module. Types and messages
# are compared as the text shown from that module, with the module's own name
# removed where it still appears, as in the types of nested modules. The closures
# that Advice inserts shift Julia's numbering of closure types (`var"#2#3"`), so the
# counter segments after `#` are removed too, except for names written in the input.
function comparison_source_names!(names::Set{String}, x, seen_types = Base.IdSet{Any}())
    if x isa Symbol
        push!(names, string(x))
        if startswith(string(x), "#")
            push!(names, sprint(Base.show_unquoted, x))
            push!(names, "`" * string(x) * "`")
        end
    elseif x isa Expr
        foreach(a -> comparison_source_names!(names, a, seen_types), x.args)
    elseif x isa QuoteNode
        comparison_source_names!(names, x.value, seen_types)
    elseif x isa GlobalRef
        comparison_source_names!(names, x.name, seen_types)
    elseif x isa Type
        type = Base.unwrap_unionall(x)
        type in seen_types && return names
        push!(seen_types, type)
        if type isa DataType
            comparison_source_names!(names, nameof(type), seen_types)
            foreach(p -> comparison_source_names!(names, p, seen_types), type.parameters)
        elseif type isa Union
            foreach(
                t -> comparison_source_names!(names, t, seen_types),
                Base.uniontypes(type)
            )
        end
    elseif x isa Function
        comparison_source_names!(names, typeof(x), seen_types)
    end
    names
end

function scoped_text(x, scope, source_names; closure_numbers = true)
    text = x isa AbstractString ? x : sprint(show, x; context = :module => scope)
    own = sprint(show, scope)
    scoped = replace(text, own * "." => "", own => "")
    closure_numbers || return scoped
    replace(
        scoped,
        r"var\"#(?:[^\"\\]|\\.)*\"|`#[^`]*`" =>
            name ->
                name in source_names ? name : replace(name, r"(?<=#)\d+(?=#|[\"`])" => "")
    )
end

function module_within(mod::Module, scope::Module)
    while mod !== scope
        parent = parentmodule(mod)
        parent === mod && return false
        mod = parent
    end
    true
end

# Only types owned by a run's module can be renumbered by weaving. The `#` names of any
# other type are its identity, whichever way the value reached the run, so they stay in
# the key, once per occurrence in type-tree order so that swapped parameters differ.
function external_hashed_types!(found::Vector{String}, x, scope)
    if x isa UnionAll
        external_hashed_types!(found, x.var.lb, scope)
        external_hashed_types!(found, x.var.ub, scope)
        external_hashed_types!(found, x.body, scope)
    elseif x isa Union
        foreach(t -> external_hashed_types!(found, t, scope), Base.uniontypes(x))
    elseif x isa Core.TypeofVararg
        isdefined(x, :T) && external_hashed_types!(found, x.T, scope)
    elseif x isa DataType
        owner = parentmodule(x)
        name = string(nameof(x))
        '#' in name &&
            !module_within(owner, scope) &&
            push!(found, string(owner, '.', name))
        foreach(p -> external_hashed_types!(found, p, scope), x.parameters)
    end
    found
end

function comparison_closure_owners(T, scope, source_names)
    type = Base.unwrap_unionall(T)
    type isa DataType &&
    type <: Function &&
    occursin(r"^#\d+#\d+$", string(nameof(type))) || return nothing
    owner = parentmodule(type)
    module_within(owner, scope) || return nothing
    function mentions(x)
        if x isa GlobalRef
            Base.invokelatest(isdefined, x.mod, x.name) || return false
            x = Base.invokelatest(getfield, x.mod, x.name)
        end
        if x isa Type
            value = Base.unwrap_unionall(x)
            return value isa DataType && value.name === type.name
        end
        x isa Expr && return any(mentions, x.args)
        x isa QuoteNode && return mentions(x.value)
        false
    end
    # Julia 1.10 names these closures only by counters. Their enclosing source
    # methods still name the allocated type in lowered code; inspect, never call them.
    owners = String[]
    for name in source_names
        symbol = Symbol(name)
        Base.invokelatest(isdefined, owner, symbol) || continue
        f = Base.invokelatest(getfield, owner, symbol)
        f isa Function && parentmodule(f) === owner || continue
        for method in methods(f)
            method.module === owner || continue
            code = Base.uncompressed_ast(method)
            code isa Core.CodeInfo &&
                any(mentions, code.code) &&
                push!(owners, string(method.name))
        end
    end
    isempty(owners) ? nothing : sort!(unique!(owners))
end

scoped_observation(::Nothing, _, _) = nothing
scoped_observation(T::Type, scope, source_names) = (
    scoped_text(T, scope, source_names),
    comparison_closure_owners(T, scope, source_names),
    external_hashed_types!(String[], T, scope)
)
scoped_observation((T, message)::Tuple{Type, AbstractString}, scope, source_names) = (
    scoped_observation(T, scope, source_names),
    scoped_text(message, scope, source_names; closure_numbers = T === MethodError)
)

"""Whether the observation `name` matches: types by their module-relative text."""
function compare_match(name, a, b, native_scope, woven_scope, source_names)
    name in (:value_type, :exception) || return Base.invokelatest(isequal, a, b)
    a === b && return true
    isequal(
        scoped_observation(a, native_scope, source_names),
        scoped_observation(b, woven_scope, source_names)
    )
end

function compare_observed(name, record, intentional_events, exception_message, woven)
    name === :value && return record.threw ? nothing : record.value
    name === :value_type && return record.threw ? nothing : typeof(record.value)
    name === :exception && return compare_exception(record, exception_message)
    name === :events &&
        woven &&
        return filter(event -> !intentional_event(intentional_events, event), record.events)
    getfield(record, name)
end

function compare_names(compare, hooks)
    names = if isnothing(compare)
        (
            :value,
            :value_type,
            :exception,
            (
                name for name in (:observation, :events, :identity, :counts) if
                !isnothing(hooks[name])
            )...
        )
    else
        Tuple(compare)
    end
    for name in names
        name in COMPARE_OBSERVATIONS || throw(
            ArgumentError(
                "unknown observation $(repr(name)); expected one of $(join(map(repr, COMPARE_OBSERVATIONS), ", "))"
            )
        )
        haskey(hooks, name) &&
            isnothing(hooks[name]) &&
            throw(
                ArgumentError(
                    "observation $(repr(name)) needs the $(name === :observation ? :observe : name) keyword"
                )
            )
    end
    allunique(names) || throw(ArgumentError("observations must not repeat"))
    names
end

"""
    compare_woven(code, aspects; setup=nothing, run=nothing, observe=nothing,
                  events=nothing, intentional_events=(), identity=nothing,
                  counts=nothing, compare=nothing, exception_message=false,
                  weave_options=(;))

Evaluate `code` and `weave(code, aspects; weave_options...)` once each, in a new
module per run (native first), and compare the chosen observations. This checks only
the listed observations of these runs; it is not a proof of equivalence. A failing
weave throws instead of being compared. `aspects` is anything `weave` accepts.

Each run:

1. `setup` initializes the run's new module and returns its `state`: an expression
   evaluated there, or a function `scope -> state`. Its failure is thrown.
2. `code` (native or woven) is evaluated in the module, then `run`, if given, an
   expression or a function `(scope, state) -> value`. The last result is the value;
   an exception from either is recorded instead.
3. `observe`, `events` and `counts` run after step 2, even if it threw. `identity`
   runs only after normal completion.
   Each is an expression evaluated in the module or a function `(scope, state)`.

Observations, named in `compare` (by default `:value`, `:value_type`, `:exception`
and each one whose keyword is given):

- `:value`: compared with `isequal`; `nothing` when the run threw.
- `:value_type`: `typeof(value)`; `nothing` when the run threw. Types are compared
  by the name shown from the run's module, so a type that `code` defines matches
  its counterpart of the other run.
- `:exception`: `nothing` or the exception type, compared like `:value_type`; with
  `exception_message=true`, the type and the `showerror` text.
- `:observation`: the result of `observe`, compared with `isequal`.
- `:events`: the elements of the collection `events` returns, compared in order with
  `isequal`. Woven events for which `intentional_events` holds (a predicate, or a
  collection tested with `in`) are removed first.
- `:identity`: the indices of the objects returned by `identity` (typically taken
  from `state`) that are `===` to the value; `nothing` when the run threw.
- `:counts`: the result of `counts`, typically evaluation counters kept by `setup`,
  compared with `isequal`.

Return a [`BehaviorComparison`](@ref). See also [`assert_woven_matches`](@ref).
"""
function compare_woven(
    code,
    aspects;
    setup = nothing,
    run = nothing,
    observe = nothing,
    events = nothing,
    intentional_events = (),
    identity = nothing,
    counts = nothing,
    compare = nothing,
    exception_message::Bool = false,
    weave_options::NamedTuple = (;)
)
    hooks = (; observation = observe, events, identity, counts)
    names = compare_names(compare, hooks)
    woven_code = weave(code, aspects; weave_options...)
    options = (; setup, run, observe, events, identity, counts)
    native = compare_run(native_code(code), :Native; options...)
    woven = compare_run(woven_code, :Woven; options...)
    source_names = Set{String}()
    if :value_type in names || :exception in names
        seen_types = Base.IdSet{Any}()
        comparison_source_names!(source_names, code, seen_types)
        comparison_source_names!(source_names, setup, seen_types)
    end
    observations = ObservationComparison[
        let
            a = compare_observed(name, native, intentional_events, exception_message, false)
            b = compare_observed(name, woven, intentional_events, exception_message, true)
            ObservationComparison(
                name,
                compare_match(name, a, b, native.scope, woven.scope, source_names),
                a,
                b
            )
        end for name in names
    ]
    BehaviorComparison(
        all(o -> o.matched, observations),
        observations,
        native,
        woven,
        woven_code
    )
end

"""
    assert_woven_matches(code, aspects; kwargs...)

Run [`compare_woven`](@ref) with the same arguments and return its result when every
observation matches; otherwise throw [`BehaviorMismatchError`](@ref), whose message
lists both values of each differing observation. Inside a `Test` testset, write
`@test compare_woven(code, aspects; kwargs...).matched` to record a failure instead.
"""
function assert_woven_matches(code, aspects; kwargs...)
    result = compare_woven(code, aspects; kwargs...)
    result.matched || throw(BehaviorMismatchError(result))
    result
end
