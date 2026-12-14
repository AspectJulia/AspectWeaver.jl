export AspectConfiguration, inspect_aspects, filter_aspects, reorder_aspects, reconfigure

"""Shallow metadata snapshot. Arrays are copied; immutable entries and opaque
pointcut/generator payloads, closures, modules, IO and locks remain shared references.
Inspect/filter/reorder never change active registration. Use setupasp explicitly.
`registration_indices` tracks the original supplied-array positions through edits.
"""
struct AspectConfiguration
    aspects::Vector{Aspect}
    config::AspConfig
    sym_prefix::Symbol
    precedence::Vector{Pair{Symbol, Symbol}}
    introductions::Vector{Introduction}
    order::Vector{Int}
    registration_indices::Vector{Int}
end

function aspect_configuration(
    aspects,
    config,
    sym_prefix,
    precedence,
    introductions,
    registrations
)
    isvalid(config) || throw(
        ArgumentError(
            "preserve_module requires a nonempty newname_prefix or newname_suffix"
        )
    )
    validate_introductions(introductions)
    aspects = aspect_vector(aspects)
    order = aspect_order(aspects, precedence)
    AspectConfiguration(
        aspects,
        config,
        sym_prefix,
        collect(Pair{Symbol, Symbol}, precedence),
        introduction_vector(introductions),
        order,
        collect(Int, registrations)
    )
end

function inspect_aspects(
    aspects::AbstractVector{Aspect};
    config::AspConfig = AspConfig(),
    sym_prefix::Symbol = gensym(:aspect),
    precedence = Pair{Symbol, Symbol}[],
    introductions = Introduction[]
)
    aspect_configuration(
        aspects,
        config,
        sym_prefix,
        precedence,
        introductions,
        1:length(aspects)
    )
end

"""Read the latest live registration in a module, independent of its custom tool header.
No arbitrary expression evaluation or module-name resolution is performed.
"""
function inspect_aspects(scope::Module)
    owner = registered_owner(
        scope,
        "module has no AspectWeaver registration",
        "invalid AspectWeaver registration binding"
    )
    inspect_aspects(
        owner.aspects;
        config = owner.config,
        sym_prefix = owner.sym_prefix,
        precedence = owner.precedence,
        introductions = owner.introductions
    )
end

# Index aspects and registration positions together so edits keep provenance.
function select_aspects(snapshot::AspectConfiguration, indices, precedence)
    aspect_configuration(
        snapshot.aspects[indices],
        snapshot.config,
        snapshot.sym_prefix,
        precedence,
        snapshot.introductions,
        snapshot.registration_indices[indices]
    )
end

# Join kept Aspects that the original precedence graph links through removed ones.
function project_precedence(snapshot::AspectConfiguration, indices)
    kept = Set{Symbol}(
        snapshot.aspects[i].name for i in indices if !isnothing(snapshot.aspects[i].name)
    )
    successors = Dict{Symbol, Vector{Symbol}}()
    for (high, low) in snapshot.precedence
        push!(get!(Vector{Symbol}, successors, high), low)
    end
    projected = Pair{Symbol, Symbol}[]
    visited = Dict{Symbol, Set{Symbol}}()
    frontiers = Dict{Symbol, Vector{Symbol}}()
    active = Set{Symbol}()
    stack = Tuple{Symbol, Bool}[]
    function frontier(start)
        push!(stack, (start, false))
        while !isempty(stack)
            name, expanded = pop!(stack)
            haskey(frontiers, name) && continue
            if name in kept
                frontiers[name] = [name]
                continue
            end
            children = get(successors, name, nothing)
            if expanded
                frontiers[name] = if !isnothing(children) && length(children) == 1
                    # Frontiers are never changed once built, so a removed chain
                    # shares one instead of copying it at every node.
                    frontiers[only(children)]
                else
                    reachable = Symbol[]
                    seen = Set{Symbol}()
                    for child in something(children, ())
                        for target in frontiers[child]
                            target in seen && continue
                            push!(seen, target)
                            push!(reachable, target)
                        end
                    end
                    reachable
                end
                delete!(active, name)
            else
                name in active &&
                    throw(ArgumentError("cyclic precedence through removed aspects"))
                push!(active, name)
                push!(stack, (name, true))
                isnothing(children) || append!(
                    stack,
                    ((child, false) for child in Iterators.reverse(children))
                )
            end
        end
        frontiers[start]
    end
    for (high, low) in snapshot.precedence
        high in kept || continue
        seen = get!(Set{Symbol}, visited, high)
        for name in frontier(low)
            name in seen && continue
            push!(seen, name)
            push!(projected, high => name)
        end
    end
    projected
end

"""Return a new snapshot keeping the Aspects for which `predicate` is true.
By default the original `precedence` is revalidated, so a constraint naming a
removed Aspect raises `ArgumentError`; pass an explicit vector to replace it.
`precedence = :project` keeps the precedence between kept Aspects instead: a path
in the original graph from a kept Aspect through removed Aspects to the next kept
Aspect becomes one constraint, and duplicates are dropped.
"""
function filter_aspects(
    predicate,
    snapshot::AspectConfiguration;
    precedence = snapshot.precedence
)
    indices = findall(predicate, snapshot.aspects)
    precedence === :project && (precedence = project_precedence(snapshot, indices))
    select_aspects(snapshot, indices, precedence)
end

# Positions refer to `snapshot.aspects`, the same positions as `snapshot.order`.
explain_precedence(snapshot::AspectConfiguration; pair = nothing) =
    explain_precedence(snapshot.aspects, snapshot.precedence; pair)

function reorder_aspects(
    snapshot::AspectConfiguration,
    permutation;
    precedence = snapshot.precedence
)
    permutation isa AbstractVector{<:Integer} && !(eltype(permutation) <: Bool) ||
        throw(ArgumentError("order must be an integer permutation"))
    indices = collect(permutation)
    is_permutation(indices, length(snapshot.aspects)) ||
        throw(ArgumentError("order must contain each aspect index exactly once"))
    select_aspects(snapshot, indices, precedence)
end

# One pass: right length, each value in 1:n (checked before `Int`), none repeated.
function is_permutation(indices::AbstractVector{<:Integer}, n::Int)
    length(indices) == n || return false
    seen = falses(n)
    for value in indices
        1 <= value <= n || return false
        position = Int(value)
        seen[position] && return false
        seen[position] = true
    end
    true
end

"""Return a new snapshot with replaced settings and the same Aspect list.
`config`, `sym_prefix`, `precedence` and `introductions` are revalidated as in
`inspect_aspects`; `registration_indices` is kept. Change the Aspect list itself with
`filter_aspects` or `reorder_aspects`. The given snapshot is not changed.
"""
function reconfigure(
    snapshot::AspectConfiguration;
    config::AspConfig = snapshot.config,
    sym_prefix::Symbol = snapshot.sym_prefix,
    precedence = snapshot.precedence,
    introductions = snapshot.introductions,
    options...
)
    isempty(options) || throw(
        ArgumentError(
            "reconfigure accepts config, sym_prefix, precedence and introductions; use filter_aspects or reorder_aspects to change $(join(keys(options), ", "))"
        )
    )
    aspect_configuration(
        snapshot.aspects,
        config,
        sym_prefix,
        precedence,
        introductions,
        snapshot.registration_indices
    )
end

# Public snapshots may have mutated vectors; only private snapshots reuse their order.
for (name, order) in ((:weave, :nothing), (:weave_owned, :(snapshot.order)))
    @eval begin
        function $name(
            ex,
            snapshot::AspectConfiguration;
            dir::AbstractString = pwd(),
            strict::Bool = snapshot.config.strict,
            diagnostics = nothing,
            preserve_source::Bool = false,
            call_scope::Symbol = :fragment,
            expect_matches = nothing,
            max_output_nodes = nothing,
            _toplevel::Bool = true
        )
            weave_snapshot(
                ex,
                snapshot,
                $order,
                dir,
                strict,
                diagnostics,
                preserve_source,
                call_scope,
                expect_matches,
                max_output_nodes,
                _toplevel
            )
        end
    end
end

@doc """
    weave(ex, snapshot::AspectConfiguration; dir, strict, diagnostics, preserve_source,
          call_scope, expect_matches, max_output_nodes)

Weave `ex` as `weave(ex, snapshot.aspects; ...)` with the snapshot's `config`,
`sym_prefix`, `precedence` and `introductions`, without registering anything. The
snapshot is validated again, since its vectors may have changed after it was built.
`strict` defaults to `snapshot.config.strict`; the other keywords have the defaults of
`weave(ex, aspects)`.

`expect_matches`, a `Dict`, vector or tuple of `name => count` pairs, declares how many
occurrences each named Aspect of the snapshot (`aspect.name`) statically selects, as a
nonnegative integer or a nonempty range. Outside it, the weave throws an
`ArgumentError` before any Advice generator runs, also with `strict=false`; unknown or
repeated names are errors. `max_output_nodes`, a positive integer, limits the `Expr`
occurrences of the woven code as for `weave(ex, aspects)`. Without them, the weave is
unchanged.
""" weave(::Any, ::AspectConfiguration)

# The keywords of `weave(ex, ::AspectConfiguration)`; other keywords take that method.
const SNAPSHOT_WEAVE_KEYWORDS = (
    :dir,
    :strict,
    :diagnostics,
    :preserve_source,
    :call_scope,
    :expect_matches,
    :max_output_nodes,
    :_toplevel
)

@doc """Weave with a snapshot the caller built in this call and never exposed, so its
validated `order` is reused instead of resolved again. Keywords match
`weave(ex, ::AspectConfiguration)`.""" weave_owned(::Any, ::AspectConfiguration)

function weave_snapshot(
    ex,
    snapshot::AspectConfiguration,
    order,
    dir,
    strict,
    diagnostics,
    preserve_source,
    call_scope,
    expect_matches,
    max_output_nodes = nothing,
    _toplevel = true
)
    weave(
        ex,
        snapshot.aspects;
        config = snapshot.config,
        sym_prefix = snapshot.sym_prefix,
        precedence = snapshot.precedence,
        introductions = snapshot.introductions,
        dir,
        strict,
        diagnostics,
        preserve_source,
        call_scope,
        expect_matches,
        max_output_nodes,
        _order = order,
        _toplevel
    )
end

function setupasp(snapshot::AspectConfiguration; scope::Module = Main, options...)
    isempty(options) || throw(
        ArgumentError(
            "setupasp with an AspectConfiguration accepts only scope; the snapshot already fixes $(join(keys(options), ", "))"
        )
    )
    setupasp_snapshot(snapshot, copy; scope)
end

function setupasp_snapshot(snapshot::AspectConfiguration, transfer; scope::Module)
    setupasp(
        transfer(snapshot.aspects);
        scope,
        config = snapshot.config,
        sym_prefix = snapshot.sym_prefix,
        precedence = transfer(snapshot.precedence),
        introductions = transfer(snapshot.introductions)
    )
end
