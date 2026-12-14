export PointcutSuggestion,
    PointcutSuggestions,
    RankedSuggestions,
    suggest_pointcuts,
    rank_suggestions,
    render_suggestions

using ..Weaving:
    to_xpath,
    ExceptPointcut,
    PointcutCallFunction,
    PointcutExecutionFunction,
    PointcutObject,
    PointcutAssignment,
    PointcutAssignmentMutable,
    PointcutSelector,
    ArgumentSpec,
    parse_arguments,
    parse_pointcut,
    canonical_arguments,
    Advices,
    AdviceWithArgs,
    AdviceAround,
    AdviceRewrite,
    AdviceAppendFront,
    AdviceAppendBack,
    validate,
    validate_selected,
    selection_rejection,
    outer_placement,
    shaped_macro_arguments,
    broadcast_selection_guards,
    syntax_rejections,
    goto_label_pairs,
    contains_dynamic,
    GuardPlan,
    PositionKey,
    occurrence_id,
    to_joinpoint_param,
    generated_boundary,
    selected_occurrence_value,
    JoinPointParamCallFunction,
    DocumentRanks,
    selection_key

# Targets a candidate did not select, in target order, as a read-only difference over
# the result's shared `targets`. `positions` are sorted target positions: the hits
# when `excluded` (missed is their complement), otherwise the missed ones. The
# shorter side is stored, so a candidate keeps O(min(hit, missed)) positions instead
# of a copy of every missed occurrence. Display matches the materialized Vector.
struct MissedOccurrences <: AbstractVector{JoinPointOccurrence}
    targets::Vector{JoinPointOccurrence}
    positions::Vector{Int}
    excluded::Bool
end

# Positions are never mutated after construction, so empty ones share one vector.
const NO_POSITIONS = Int[]

function MissedOccurrences(targets, hitpositions::Vector{Int})
    count = length(targets)
    length(hitpositions) == count && return MissedOccurrences(targets, NO_POSITIONS, false)
    isempty(hitpositions) && return MissedOccurrences(targets, NO_POSITIONS, true)
    2 * length(hitpositions) <= count &&
        return MissedOccurrences(targets, hitpositions, true)
    missed = Vector{Int}(undef, count - length(hitpositions))
    next, h = 1, 1
    for j = 1:count
        if h <= length(hitpositions) && hitpositions[h] == j
            h += 1
        else
            missed[next] = j
            next += 1
        end
    end
    MissedOccurrences(targets, missed, false)
end

Base.size(m::MissedOccurrences) =
    (m.excluded ? length(m.targets) - length(m.positions) : length(m.positions),)
Base.IndexStyle(::Type{MissedOccurrences}) = IndexLinear()

function Base.getindex(m::MissedOccurrences, i::Int)
    @boundscheck checkbounds(m, i)
    positions = m.positions
    m.excluded || return m.targets[positions[i]]
    # The largest hit index k whose position has fewer than i missed targets before
    # it; the i-th missed target follows exactly k hits.
    low, high = 0, length(positions)
    while low < high
        middle = (low + high + 1) >> 1
        if positions[middle] - middle < i
            low = middle
        else
            high = middle - 1
        end
    end
    m.targets[i+low]
end

function Base.iterate(m::MissedOccurrences, state = (1, 1))
    j, h = state
    positions = m.positions
    if m.excluded
        while h <= length(positions) && positions[h] == j
            j += 1
            h += 1
        end
        j > length(m.targets) && return nothing
        m.targets[j], (j + 1, h)
    else
        h > length(positions) && return nothing
        m.targets[positions[h]], (j, h + 1)
    end
end

# The view advertises Vector display: translate a context that knows that Vector's
# element type before using Base's bounded AbstractArray printer.
function missed_display_context(io)
    typeinfo = get(io, :typeinfo, Any)
    compatible =
        Vector{JoinPointOccurrence} <: typeinfo &&
        Base.typeinfo_eltype(typeinfo) === JoinPointOccurrence
    IOContext(io, :typeinfo => (compatible ? MissedOccurrences : Any))
end
Base.show(io::IO, m::MissedOccurrences) =
    invoke(show, Tuple{IO, AbstractArray}, missed_display_context(io), m)
Base.show(io::IO, mime::MIME"text/plain", m::MissedOccurrences) =
    isempty(m) ? show(io, m) :
    invoke(
        show,
        Tuple{IO, MIME"text/plain", AbstractArray},
        missed_display_context(io),
        mime,
        m
    )
Base.summary(io::IO, m::MissedOccurrences) =
    print(io, length(m), "-element ", Vector{eltype(m)})

# One occurrence or Pointcut whose Advice check is not a plain static pass.
const AdviceCheckIssue = NamedTuple{
    (:occurrence, :status, :message),
    Tuple{Union{Nothing, JoinPointOccurrence}, Symbol, String}
}

"""One reusable selector scored on the result's single prepared input.
`hits`, `missed`, and `extra` contain XML occurrences, not distinct AST positions.
`missed` is a read-only `AbstractVector{JoinPointOccurrence}` view of the result's
`targets` without the hits, in target order; `collect` it for a `Vector`.
`forbidden_hits` are the selected negative examples, in selection order, whether
labelled with `negative_tag` or supplied explicitly.
`advice_status` is `nothing` when no `advices` is given. Otherwise it is
`:unsupported` when the static check rejects the result's `advices` for this
Pointcut or for one of its selected occurrences, `:check_after_generation` when it
passes but some occurrence is accepted only by checks on the generated code, and
`:static_check_passed` otherwise. `advice_issues` holds one
`(; occurrence, status, message)` per rejected or generation-checked occurrence in
selection order; `occurrence` is `nothing` for a Pointcut-level rejection.
Selection evidence does not guarantee future matches, and a passed static check does
not guarantee that the weave accepts the Advice.
"""
struct PointcutSuggestion
    pointcut::Pointcut
    dsl::String
    hits::Vector{JoinPointOccurrence}
    missed::MissedOccurrences
    extra::Vector{JoinPointOccurrence}
    requires_tag::Bool
    explanation::String
    forbidden_hits::Vector{JoinPointOccurrence}
    advice_status::Union{Nothing, Symbol}
    advice_issues::Vector{AdviceCheckIssue}
end

function Base.getproperty(candidate::PointcutSuggestion, name::Symbol)
    name == :hit_count && return length(getfield(candidate, :hits))
    name == :missed_count && return length(getfield(candidate, :missed))
    name == :extra_count && return length(getfield(candidate, :extra))
    name == :forbidden_count && return length(getfield(candidate, :forbidden_hits))
    getfield(candidate, name)
end
Base.propertynames(::PointcutSuggestion, private::Bool = false) = (
    fieldnames(PointcutSuggestion)...,
    :hit_count,
    :missed_count,
    :extra_count,
    :forbidden_count
)

"""Candidate search and all targets on one `selection_input`.
Occurrence IDs are comparable only inside this result. `unsupported_targets` means
no dedicated generation family, not that no possible selector can match them.
`tag` is `nothing` for occurrence examples. `status` is :missing_tag for no active
selectable tagged occurrence, :missing_targets for empty occurrence examples,
:ok otherwise, or :unsupported_targets when some targets have no generation family.
`negatives` are the explicitly supplied examples or active occurrences labelled
with `negative_tag`. In occurrence mode `negative_tag` is `nothing` and `separable`
is `nothing` when negatives are empty. Tag mode keeps `separable=nothing` when no
`negative_tag` is given. Otherwise it tells whether a tag-free candidate selects
every target and no negative example. `advices` is the `Advices` that every
candidate's `advice_status` was checked against, or `nothing`.
`negative_scope_truncated` is true when `negative_scope_exclusions` could not add every
candidate because `generation_limits.negative_scope_candidates` was reached; it is
false otherwise, including when the option is off.
"""
struct PointcutSuggestions
    selection_input::Expr
    tag::Union{Nothing, Symbol}
    targets::Vector{JoinPointOccurrence}
    unsupported_targets::Vector{JoinPointOccurrence}
    candidates::Vector{PointcutSuggestion}
    diagnostics::Vector{WeaveDiagnostic}
    status::Symbol
    generation_limits::NamedTuple
    union_truncated::Bool
    negative_tag::Union{Nothing, Symbol}
    negatives::Vector{JoinPointOccurrence}
    separable::Union{Nothing, Bool}
    advices::Union{Nothing, Advices}
    negative_scope_truncated::Bool
end

const SUGGESTION_LIMITS = (
    seeds_per_target = 8,
    lexical_scopes_per_target = 4,
    specific_union_branches = 32,
    negative_scope_candidates = 32
)

# The `Except(base, base & Within(scope))` Pointcuts of `negative_scope_exclusions`.
# A negative contributes only when it is a call with a name and an argument count whose
# `PC(:call_function; pattern, argc)` seed is already proposed from a target (`dsls`
# holds the keys of those seeds), and only through its nearest named function; module
# scopes and negatives without a named function add nothing. A base with several such
# scopes gets one candidate excluding all of them (listed first, so the limit keeps
# it) and one per scope; scope subsets are not enumerated. Returns the Pointcuts, at
# most `limit`, and whether any was left out.
function negative_scope_pointcuts(
    negativenodes,
    index,
    dsls,
    modulepaths,
    scope_links,
    limit
)
    bases = Dict{Any, Int}()
    entries = Tuple{Pointcut, Vector{Symbol}}[]
    for node in negativenodes
        _, type = index.occurrences[node["_ajid"]]
        type isa FunctionCallNode || continue
        haskey(node, "name") && !isempty(node["name"]) && haskey(node, "argc") || continue
        parameters = (pattern = Symbol(node["name"]), argc = parse(Int, node["argc"]))
        haskey(dsls, (:call_function, parameters, typeof(parameters))) || continue
        scopekey = nothing
        for (key, _) in suggestion_scopes(node, modulepaths, scope_links)
            if key[1] === :function
                scopekey = key[2]
                break
            end
        end
        isnothing(scopekey) && continue
        slot = get!(bases, parameters) do
            push!(entries, (PC(:call_function; parameters...), Symbol[]))
            length(entries)
        end
        names = last(entries[slot])
        scopekey in names || push!(names, scopekey)
    end
    pointcuts = Pointcut[]
    truncated = false
    for (base, names) in entries
        scopes = Pointcut[PC(:execution_function; pattern = name) for name in names]
        length(scopes) > 1 && pushfirst!(scopes, suggestion_union(scopes))
        for scope in scopes
            if length(pointcuts) >= limit
                truncated = true
                break
            end
            push!(pointcuts, ExceptPointcut(base, base & Within(scope)))
        end
        truncated && break
    end
    pointcuts, truncated
end

# Only existing dedicated selectors are generated. XML attributes are the same
# syntax facts consumed by those selectors; names are literal exact matchers.
# Each Pointcut is paired with a key holding every construction argument and its
# type, so equal keys always write the same DSL and the DSL is written once per key.
function suggestion_seeds(node, type, signatures = Dict{Any, Bool}())
    name = haskey(node, "name") && !isempty(node["name"]) ? Symbol(node["name"]) : nothing
    seeds = Tuple{Any, Pointcut}[]
    function seed(kind; parameters...)
        arguments = values(parameters)
        push!(seeds, ((kind, arguments, typeof(arguments)), PC(kind; parameters...)))
    end
    function named(kind; parameters...)
        seed(kind; parameters...)
        isnothing(name) || seed(kind; pattern = name, parameters...)
    end
    if type isa FunctionCallNode
        named(:call_function)
        haskey(node, "argc") && named(:call_function; argc = parse(Int, node["argc"]))
    elseif type isa FunctionDefinitionNode
        args = suggestion_signature(type)
        serializable = get!(signatures, args) do
            dsl = repr(PC(:execution_function; args))
            try
                repr(parse_pointcut(dsl)) == dsl
            catch err
                err isa ArgumentError || rethrow()
                false
            end
        end
        if isnothing(type.syntax)
            named(:execution_function)
            serializable && named(:execution_function; args)
        else
            kind =
                type.syntax == "do" ? :execution_do_block :
                type.syntax == "arrow" ? :execution_arrow : :execution_anonymous_function
            seed(kind)
            serializable && seed(kind; args)
        end
    elseif type isa ModuleNode
        named(:module; notbare = type.isnotbare)
    elseif type isa StructNode
        named(:struct; mutable = type.ismutable)
    elseif type isa Union{AssignmentNode, ReferenceAssignmentNode}
        named(:assignment)
        if type isa ReferenceAssignmentNode
            named(:update_assignment; op = type.op)
        elseif haskey(node, "ref")
            node["ref"] == "%[]" && named(:assignment_array)
            occursin("%.", node["ref"]) && named(:assignment_struct)
        end
    elseif type isa ReferenceNode
        named(:reference)
        if haskey(node, "ref")
            node["ref"] == "%[]" && named(:reference_array)
            occursin("%.", node["ref"]) && named(:reference_struct)
        end
    elseif type isa Union{StdForNode, GeneratorNode}
        kind = type isa GeneratorNode ? :generator : :for
        seed(kind)
        seed(kind; iterc = length(type.ranges))
    end
    seeds
end

# The declared signature as argument conditions: the count, the position and keyword
# split, the annotation as written, and the variadic and default flags. Positional
# names are open and keyword names kept; a default's value is not a condition.
# Keywords are in the canonical name order that the selector also normalizes to.
suggestion_signature(type::FunctionDefinitionNode) = ArgumentSpec[
    ArgumentSpec(
        spec.kind,
        spec.kind === :kw ? spec.symbol : nothing,
        copy_for_result(spec.type),
        spec.isvariadic,
        spec.hasdefault,
        nothing
    ) for spec in canonical_arguments(parse_arguments(type.arg_exprs))
]

suggestion_parent(node) =
    EzXML.hasparentnode(node) && EzXML.iselement(EzXML.parentnode(node)) ?
    EzXML.parentnode(node) : nothing

# The complete path of a module element. Only requested modules are cached: a target
# asks for at most a few of its enclosing modules, and caching every prefix on the way
# would hold a path per level of the chain. A known enclosing path ends the walk.
function suggestion_module_path!(paths, module_node)
    get!(paths, module_node.ptr) do
        names = Symbol[Symbol(module_node["name"])]
        outer = ()
        parent = suggestion_parent(module_node)
        while !isnothing(parent)
            if parent.name == "module"
                known = get(paths, parent.ptr, nothing)
                if !isnothing(known)
                    outer = known
                    break
                end
                push!(names, Symbol(parent["name"]))
            end
            parent = suggestion_parent(parent)
        end
        (outer..., reverse!(names)...)
    end
end

function nearest_suggestion_scope!(links, node)
    isnothing(node) && return nothing
    haskey(links, node.ptr) && return links[node.ptr]
    visited = Ptr{EzXML._Node}[]
    while !isnothing(node)
        if haskey(links, node.ptr)
            node = links[node.ptr]
            break
        end
        push!(visited, node.ptr)
        if haskey(node, "_ajid") &&
           (node.name == "module" || node.name == "function" && haskey(node, "name"))
            break
        end
        node = suggestion_parent(node)
    end
    for ptr in visited
        links[ptr] = node
    end
    node
end

function suggestion_scopes(
    node,
    paths = Dict{Ptr{EzXML._Node}, Tuple}(),
    links = Dict{Ptr{EzXML._Node}, Union{Nothing, EzXML.Node}}()
)
    scopes = Tuple{Any, Pointcut}[]
    # Strict XML ancestry is the selector's lexical boundary, including transparent
    # AST containers but excluding the selected container itself and sibling aliases.
    # Links skip shared non-scope ancestors without walking beyond the scope limit.
    ancestor = suggestion_parent(node)
    while !isnothing(ancestor) &&
          length(scopes) < SUGGESTION_LIMITS.lexical_scopes_per_target
        ancestor = nearest_suggestion_scope!(links, ancestor)
        isnothing(ancestor) && break
        if ancestor.name == "function"
            name = Symbol(ancestor["name"])
            push!(scopes, ((:function, name), PC(:execution_function; pattern = name)))
        else
            path = suggestion_module_path!(paths, ancestor)
            notbare = !haskey(ancestor, "bare")
            push!(
                scopes,
                ((:module, notbare, path), PC(:module; notbare) & ModulePath(path))
            )
        end
        ancestor = suggestion_parent(ancestor)
    end
    scopes
end

# Balanced composition bounds depth logarithmically; the specific union also has
# an explicit branch budget. Generic-family unions have a fixed finite vocabulary.
function suggestion_union(pointcuts, first = 1, last = length(pointcuts))
    first == last && return pointcuts[first]
    middle = (first + last) ÷ 2
    suggestion_union(pointcuts, first, middle) | suggestion_union(pointcuts, middle+1, last)
end

suggestion_complexity(::Pointcut) = 1
suggestion_complexity(pc::CompositePointcut) =
    1 + suggestion_complexity(pc.left) + suggestion_complexity(pc.right)
suggestion_complexity(pc::ExceptPointcut) =
    1 + suggestion_complexity(pc.base) + suggestion_complexity(pc.exclude)
suggestion_complexity(pc::FilteredPointcut) =
    suggestion_complexity(pc.base) +
    sum(c isa Within ? 1 + suggestion_complexity(c.scope) : 1 for c in pc.conditions)

# A filtered candidate is selected under its key as `selected_nodes!` would, given the
# document places of the index.
suggestion_nodes!(index, @nospecialize(pc::Pointcut), queries, ranks) =
    selected_nodes!(index, pc, queries)
suggestion_nodes!(index, @nospecialize(pc::FilteredPointcut), queries, ranks) =
    selected_nodes!(index, pc, queries, selection_key(pc), ranks)

"""Infer finite reusable Pointcuts from existing `@attr target` example labels.
The input is copied and prepared once, just like `select_joinpoints`: literal
includes are read and @attr expanded (and `@.` with `expand_dot_macro=true`), but
program bodies and Advice/Introduction generators are never evaluated. An
`InspectionContext` reuses its prepared input, index, settings and query cache, so
the result equals the `Expr` method with the context's settings. `tag` uses
`Tagged` validation. Labels in quoted
code are inactive; labels on transparent blocks do not propagate to descendants.

Every candidate is scored by the existing selector on the same index as targets.
The candidate count is linear in target count: at most 8 seeds, 4 nearest named
lexical scopes and tagged unscoped seeds per target, plus two balanced unions. A
definition's seeds include its declared signature as `args`: positional names are
open, keyword names, annotations as written and the variadic and default flags are
kept, and default values, aliases and runtime dispatch are not considered.
Signatures that cannot round-trip through the restricted DSL are omitted; name,
kind, tag and scope candidates remain available without expanding type macros. A
name-specific selector takes its occurrences from one evaluation of the same selector
without the name, grouped by name; tag and scope filters then examine those
occurrences, and the result keeps each candidate's hits and extras. Misses share `targets` and keep only the shorter of
the hit or missed target positions per candidate. The tag-free union uses at most 32
distinct specific seeds (`union_truncated` reports omission); the tag-retaining union includes all dedicated families/actual object flags. Targets,
individual candidates and evaluations are never truncated. Only canonical DSL
duplicates are removed. Rank prefers coverage, fewer extras, tag-free selectors,
then lower structural complexity and canonical DSL. With `negative_tag`, the
occurrences labelled with it are negative examples: each candidate records the
ones it selects in `forbidden_hits`, and every candidate that selects one ranks
after all candidates that select none, keeping the order above inside each group.
`separable` reports whether a tag-free candidate selects every target and no
negative example. With `advices`, each candidate's `advice_status` and
`advice_issues` report the static check that `weave` runs for that Advice at every
occurrence it selects (the outer macro or syntax placement, `selection_rejection`,
`validate_selected`, and the Pointcut check of `Aspect`); no generator is called and
the rank is unchanged. This is example evidence,
not a guarantee for unseen code, and a passed static check is not a guarantee that
the weave accepts the Advice; confirm it with `preview_weave`.
"""
function suggest_pointcuts(
    ex::Expr;
    tag::Symbol = :target,
    negative_tag::Union{Nothing, Symbol} = nothing,
    advices::Union{Nothing, Advices} = nothing,
    dir::AbstractString = pwd(),
    strict::Bool = true,
    expand_dot_macro::Bool = false
)
    condition = Tagged(tag)
    negative = negative_condition(tag, negative_tag)
    prepared = prepare_inspection(ex, dir, strict, expand_dot_macro)
    pointcut_suggestions(
        prepared.input,
        prepared.index,
        prepared.records,
        Dict{Any, Vector{EzXML.Node}}(),
        condition,
        negative,
        advices
    )
end

"""Suggest Pointcuts on the context's prepared snapshot without preparing again;
`dir`, `strict` and `expand_dot_macro` are the context's settings."""
function suggest_pointcuts(
    context::InspectionContext;
    tag::Symbol = :target,
    negative_tag::Union{Nothing, Symbol} = nothing,
    advices::Union{Nothing, Advices} = nothing
)
    condition = Tagged(tag)
    negative = negative_condition(tag, negative_tag)
    pointcut_suggestions(
        getfield(context, :_input),
        getfield(context, :_index),
        deepcopy(getfield(context, :_records)),
        getfield(context, :_queries),
        condition,
        negative,
        advices
    )
end

negative_condition(_, ::Nothing) = nothing
function negative_condition(tag, negative_tag::Symbol)
    negative_tag == tag && throw(ArgumentError("negative_tag must differ from tag :$tag"))
    Tagged(negative_tag)
end

# Membership is structural: these public values carry no context provenance.
suggestion_place(o::JoinPointOccurrence) =
    (o.kind, o.expression_type, o.location.position, o.location.file, o.location.line)

function resolve_suggestion_nodes(supplied, occurrences, nodes)
    places = Dict{Any, Vector{Int}}()
    for (i, occurrence) in enumerate(occurrences)
        push!(get!(places, suggestion_place(occurrence), Int[]), i)
    end
    chosen = Set{Int}()
    for occurrence in supplied
        matches = get(places, suggestion_place(occurrence), Int[])
        length(matches) == 1 || throw(
            ArgumentError(
                isempty(matches) ? "Unknown or incompatible occurrence" :
                "Ambiguous occurrence"
            )
        )
        push!(chosen, only(matches))
    end
    [nodes[i] for i in eachindex(nodes) if i in chosen]
end

"""Suggest tag-free Pointcuts from occurrences selected on this same context.
All eight combinations of the zero-index-read, operation and default-argument
indexes are supported. Values resolve uniquely by kind, type, AST position, file
and line on the full index; IDs and display paths are local to their index.
Public occurrence fields cannot authenticate provenance: equal-field values from
another context can resolve too, so using the same context is the caller's duty.
Duplicates within each set are removed in full-index order; unknown, ambiguous or
overlapping positive/negative sets throw `ArgumentError`. Empty targets yield
`:missing_targets` after validating negatives. No body or generator runs.

With `negative_scope_exclusions=true` (default `false`, which changes nothing), more
candidates `Except(base, base & Within(PC(:execution_function; pattern = scope)))` are
added for negative examples that are calls with a name and argument count, when a
target gives the same `PC(:call_function; pattern, argc)` seed (`base`). `scope` is the
nearest named function that encloses the negative; module scopes and negatives without
a named function add nothing. Several scopes of one `base` give one candidate that
excludes all of them and one per scope, never their subsets. At most
`generation_limits.negative_scope_candidates` candidates are added, and
`negative_scope_truncated` reports omission. They are selected, deduplicated, scored on
every target and negative, Advice-checked and ranked like the others; `separable`
reflects only the generated candidates. A candidate excluding a scope that also holds a
target misses that target. The candidates fit this input's negatives and need not
generalize to other code.
"""
function suggest_pointcuts(
    context::InspectionContext,
    targets::AbstractVector{JoinPointOccurrence};
    negatives::AbstractVector{JoinPointOccurrence} = JoinPointOccurrence[],
    advices::Union{Nothing, Advices} = nothing,
    negative_scope_exclusions::Bool = false
)
    index = context_full_index(context)
    queries = Dict{Any, Vector{EzXML.Node}}()
    allnodes = selected_nodes!(index, "//*[@_ajid]", queries)
    occurrences = inspection_occurrences(index, allnodes)
    nodes = resolve_suggestion_nodes(targets, occurrences, allnodes)
    negativenodes = resolve_suggestion_nodes(negatives, occurrences, allnodes)
    isempty(intersect(Set(n.ptr for n in nodes), Set(n.ptr for n in negativenodes))) ||
        throw(ArgumentError("Target and negative occurrences overlap"))
    pointcut_suggestions(
        getfield(context, :_input),
        index,
        deepcopy(getfield(context, :_records)),
        queries,
        nothing,
        nothing,
        advices;
        nodes,
        negativenodes,
        negative_scope_exclusions
    )
end

# The result takes `records` as given, so the caller decides whether it needs a copy.
function pointcut_suggestions(
    input,
    index,
    records,
    queries,
    condition::Union{Nothing, Tagged},
    negative::Union{Nothing, Tagged} = nothing,
    advices::Union{Nothing, Advices} = nothing;
    nodes = nothing,
    negativenodes = nothing,
    negative_scope_exclusions::Bool = false
)
    tag = isnothing(condition) ? nothing : condition.tag
    # Internal all-family target query deliberately includes macro XML occurrences
    # for which no dedicated PC exists. It is never returned as a candidate.
    nodes =
        isnothing(nodes) ?
        selected_nodes!(
            index,
            "//*[@_ajid][" * condition_predicate(condition) * "]",
            queries
        ) : nodes
    # Candidates overlap in occurrences; each is built once for this call.
    shared = SharedOccurrences(length(nodes))
    targets = inspection_occurrences(index, nodes, shared)
    targetpositions = Dict(o.id => j for (j, o) in enumerate(targets))
    unsupported = EzXML.Node[]
    proposals = Tuple{Pointcut, String, Bool, String}[]
    seen = Set{String}()
    function propose(pc, tagged, explanation)
        dsl = repr(pc)
        if !(dsl in seen)
            push!(seen, dsl)
            push!(proposals, (pc, dsl, tagged, explanation))
        end
        dsl
    end
    # A key already present was proposed with the DSL it maps to.
    dsls = Dict{Any, String}()
    propose_keyed(build, key, tagged, explanation) =
        haskey(dsls, key) || (dsls[key] = propose(build(), tagged, explanation))
    specific = Pointcut[]
    specific_seen = Set{String}()
    generic = Pointcut[]
    generic_seen = Set{String}()
    union_truncated = false
    modulepaths = Dict{Ptr{EzXML._Node}, Tuple}()
    scope_links = Dict{Ptr{EzXML._Node}, Union{Nothing, EzXML.Node}}()
    # Whether a `Within` candidate is proposed.
    scoped = false
    signatures = Dict{Any, Bool}()
    for node in nodes
        _, type = index.occurrences[node["_ajid"]]
        seeds = suggestion_seeds(node, type, signatures)
        if isempty(seeds)
            push!(unsupported, node)
            continue
        end
        scopes = suggestion_scopes(node, modulepaths, scope_links)
        scoped |= !isempty(scopes)
        for (key, seed) in seeds
            propose_keyed(
                () -> seed,
                key,
                false,
                "Dedicated selector inferred from target syntax."
            )
            isnothing(condition) || propose_keyed(
                () -> seed & condition,
                (:tagged, key),
                true,
                "Retains the example tag; requires that label on future input."
            )
            for (scopekey, scope) in scopes
                propose_keyed(
                    () -> seed & Within(scope),
                    (:within, key, scopekey),
                    false,
                    "Requires a strict lexical named function or complete module-path ancestor."
                )
            end
        end
        key, seed = last(seeds)
        dsl = isempty(scopes) ? dsls[key] : dsls[(:within, key, first(first(scopes)))]
        if !(dsl in specific_seen)
            push!(specific_seen, dsl)
            if length(specific) < SUGGESTION_LIMITS.specific_union_branches
                push!(specific, isempty(scopes) ? seed : seed & Within(last(first(scopes))))
            else
                union_truncated = true
            end
        end
        # First seed is the generic dedicated family with actual object flags.
        key, family = first(seeds)
        dsl = dsls[key]
        if !(dsl in generic_seen)
            push!(generic_seen, dsl)
            push!(generic, family)
        end
    end
    isempty(specific) || propose(
        suggestion_union(specific),
        false,
        "Union of specific target syntax (at most 32 distinct branches); inspect misses and extras."
    )
    isnothing(condition) ||
        isempty(generic) ||
        propose(
            suggestion_union(generic) & condition,
            true,
            "Tag-retaining union of all supported target families; requires the example labels."
        )
    # Negative examples are matched by XML node and never change the targets.
    negativenodes =
        isnothing(negativenodes) ?
        (
            isnothing(negative) ? EzXML.Node[] :
            selected_nodes!(
                index,
                "//*[@_ajid][" * condition_predicate(negative) * "]",
                queries
            )
        ) : negativenodes
    negative_scope_truncated = false
    if negative_scope_exclusions
        added, negative_scope_truncated = negative_scope_pointcuts(
            negativenodes,
            index,
            dsls,
            modulepaths,
            scope_links,
            SUGGESTION_LIMITS.negative_scope_candidates
        )
        for pc in added
            propose(
                pc,
                false,
                "Excludes the lexical scopes of negative examples from a call selector; fits this input's negatives only."
            )
        end
    end
    share_named_selections!(index, queries, (first(p) for p in proposals))
    negativeptrs = Set(node.ptr for node in negativenodes)
    candidates = PointcutSuggestion[]
    # Candidates overlap in occurrences; each occurrence is checked once.
    advicechecks = Dict{Int, Union{Nothing, Tuple{Symbol, String}}}()
    # The input facts that the weaver's selection checks read, walked on first use.
    newscache = Ref{Any}(nothing)
    news() = isnothing(newscache[]) ? (newscache[] = syntax_rejections(input)) : newscache[]
    jumpscache = Ref{Any}(nothing)
    jumps() =
        isnothing(jumpscache[]) ? (jumpscache[] = goto_label_pairs(input)) : jumpscache[]
    shapedcache = Ref{Any}(nothing)
    shaped() =
        isnothing(shapedcache[]) ? (shapedcache[] = shaped_macro_arguments(input)) :
        shapedcache[]
    guardscache = Ref{Any}(nothing)
    guards() =
        isnothing(guardscache[]) ? (guardscache[] = broadcast_selection_guards(input)) :
        guardscache[]
    facts = (; input, queries, news, jumps, shaped, guards)
    # A scoped candidate takes the candidates inside its scope by document place.
    ranks = scoped ? DocumentRanks(index) : nothing
    for (pc, dsl, tagged, explanation) in proposals
        selected = suggestion_nodes!(index, pc, queries, ranks)
        occurrences = inspection_occurrences(index, selected, shared)
        hits = filter(o -> haskey(targetpositions, o.id), occurrences)
        hitpositions =
            isempty(hits) ? NO_POSITIONS :
            unique!(sort!([targetpositions[o.id] for o in hits]))
        missed = MissedOccurrences(targets, hitpositions)
        extra = filter(o -> !haskey(targetpositions, o.id), occurrences)
        forbidden = JoinPointOccurrence[
            occurrences[i] for i in eachindex(selected) if selected[i].ptr in negativeptrs
        ]
        advice_status, advice_issues =
            isnothing(advices) ? (nothing, AdviceCheckIssue[]) :
            suggestion_advice_check(
                index,
                pc,
                advices,
                selected,
                occurrences,
                advicechecks,
                facts
            )
        push!(
            candidates,
            PointcutSuggestion(
                pc,
                dsl,
                hits,
                missed,
                extra,
                tagged,
                explanation,
                forbidden,
                advice_status,
                advice_issues
            )
        )
    end
    sort_suggestions!(candidates)
    status =
        isempty(targets) ? (isnothing(condition) ? :missing_targets : :missing_tag) :
        isempty(unsupported) ? :ok : :unsupported_targets
    PointcutSuggestions(
        copy_for_result(input),
        tag,
        targets,
        inspection_occurrences(index, unsupported, shared),
        candidates,
        records,
        status,
        SUGGESTION_LIMITS,
        union_truncated,
        isnothing(negative) ? nothing : negative.tag,
        inspection_occurrences(index, negativenodes, shared),
        (isnothing(condition) ? isempty(negativenodes) : isnothing(negative)) ? nothing :
        any(
            c -> !c.requires_tag && c.missed_count == 0 && c.forbidden_count == 0,
            candidates
        ),
        advices,
        negative_scope_truncated
    )
end

# The check of one selected occurrence: `nothing` for a plain static pass, or the
# status and message. The outer placement, `selection_rejection` and then
# `validate_selected` are the checks the weaver runs per hit; `guard_plan` is the
# candidate's dynamic guard plan.
function suggestion_occurrence_check(index, node, advices, guard_plan, facts)
    position, type = selected_occurrence_value(index, node)
    active = any(name -> !isnothing(getfield(advices, name)), fieldnames(Advices))
    # The weaver refuses an outer placement before the other checks, and Advice that
    # inserts nothing leaves the position in place.
    if active
        key = PositionKey(position)
        placement =
            outer_placement(facts.input, facts.shaped(), facts.guards(), key, position)
        if !isnothing(placement) && !isnothing(placement.message)
            err = ArgumentError(placement.message * " at AST position $position")
            return (:unsupported, diagnostic_message(err))
        end
    end
    param = try
        to_joinpoint_param(type)
    catch err
        err isa ArgumentError || rethrow()
        return (:unsupported, diagnostic_message(err))
    end
    issue = try
        rejection, _ = selection_rejection(
            type,
            param,
            PositionKey(position),
            position,
            advices,
            guard_plan,
            occurrence_id(node),
            facts.news,
            facts.jumps
        )
        isnothing(rejection) ? validate_selected(type, param, advices) : rejection
    catch err
        err isa ArgumentError || rethrow()
        err
    end
    isnothing(issue) || return (:unsupported, diagnostic_message(issue))
    active || return nothing
    generated_boundary(type) && return (
        :check_after_generation,
        "Generated execution accepts the Advice only if the code its generator returns is capture-free"
    )
    advices.around isa Union{AdviceRewrite, AdviceAppendFront, AdviceAppendBack} && return (
        :check_after_generation,
        "The code the Around generator returns replaces or joins the joinpoint code"
    )
    inserts =
        (advices.before, advices.after_returning, advices.after_throwing, advices.after)
    if param isa JoinPointParamCallFunction &&
       (advices.around isa AdviceAround || any(a -> a isa AdviceWithArgs, inserts))
        return (
            :check_after_generation,
            "The call frame and generated callbacks are checked when the weave emits code; the result depends on call_scope"
        )
    end
    nothing
end

# The Pointcut-level check is the one `Aspect` runs; then every selected occurrence.
function suggestion_advice_check(index, pc, advices, selected, occurrences, checks, facts)
    try
        validate(pc, advices)
    catch err
        err isa ArgumentError || rethrow()
        issue = (;
            occurrence = nothing,
            status = :unsupported,
            message = diagnostic_message(err)
        )
        return (:unsupported, AdviceCheckIssue[issue])
    end
    # A dynamic guard depends on the Pointcut, so its checks are not shared.
    guard_plan = contains_dynamic(pc) ? GuardPlan(index, pc, facts.queries) : nothing
    issues = AdviceCheckIssue[]
    for i in eachindex(selected)
        occurrence = occurrences[i]
        check =
            isnothing(guard_plan) ?
            get!(checks, occurrence.id) do
                suggestion_occurrence_check(index, selected[i], advices, nothing, facts)
            end :
            suggestion_occurrence_check(index, selected[i], advices, guard_plan, facts)
        isnothing(check) && continue
        status, message = check
        push!(issues, (; occurrence, status, message))
    end
    status =
        any(i -> i.status == :unsupported, issues) ? :unsupported :
        isempty(issues) ? :static_check_passed : :check_after_generation
    (status, issues)
end

# The order of `suggest_pointcuts` and of `rank_suggestions` with `objective=:default`.
suggestion_rank_key(c::PointcutSuggestion) = (
    c.forbidden_count > 0,
    -c.hit_count,
    c.extra_count,
    c.requires_tag,
    suggestion_complexity(c.pointcut),
    c.dsl
)
suggestion_rank_key(c::PointcutSuggestion, ::Val{:default}) = suggestion_rank_key(c)
suggestion_rank_key(c::PointcutSuggestion, ::Val{:fewest_extra}) = (
    c.forbidden_count > 0,
    c.extra_count,
    -c.hit_count,
    c.requires_tag,
    suggestion_complexity(c.pointcut),
    c.dsl
)
suggestion_rank_key(c::PointcutSuggestion, ::Val{:fewest_errors}) = (
    c.forbidden_count > 0,
    c.missed_count + c.extra_count,
    -c.hit_count,
    c.requires_tag,
    suggestion_complexity(c.pointcut),
    c.dsl
)

function sort_suggestions!(
    candidates::Vector{PointcutSuggestion},
    objective = Val(:default)
)
    length(candidates) < 2 && return candidates
    # Complexity walks the pointcut tree. Sort cached keys so each tree is walked
    # once per ranking; sortperm preserves input order for equal keys.
    keys = map(c -> suggestion_rank_key(c, objective), candidates)
    permute!(candidates, sortperm(keys))
end

const RANKING_OBJECTIVES = (:default, :fewest_extra, :fewest_errors)

"""Saved suggestions filtered and reordered by `rank_suggestions`.
`suggestions` is the unchanged `PointcutSuggestions` the candidates come from, and
`candidates` are the ones that satisfy every constraint, in `objective` order.
`constraints` holds `allow_tags`, `max_missed`, `max_extra`, `max_forbidden` and
`allow_unsupported_advice` after normalization; integer count limits larger than
`typemax(Int)` are stored as `typemax(Int)`. `rejected` has the same keys and counts, for
each constraint, the saved candidates that fail it; a candidate failing several
constraints is counted under each. Counts are XML occurrences, as in
`PointcutSuggestion`. `status` is `:ok` when a candidate remains,
`:no_generated_candidates` when the saved result has no candidate, and
`:no_matching_candidate` when the constraints reject every saved candidate. An empty
result covers only the candidates generated within `generation_limits`.
"""
struct RankedSuggestions
    suggestions::PointcutSuggestions
    candidates::Vector{PointcutSuggestion}
    objective::Symbol
    constraints::NamedTuple{
        (:allow_tags, :max_missed, :max_extra, :max_forbidden, :allow_unsupported_advice),
        Tuple{Bool, Union{Nothing, Int}, Union{Nothing, Int}, Union{Nothing, Int}, Bool}
    }
    rejected::NamedTuple{
        (:allow_tags, :max_missed, :max_extra, :max_forbidden, :allow_unsupported_advice),
        NTuple{5, Int}
    }
    status::Symbol
end

ranking_limit(name, ::Nothing) = nothing
function ranking_limit(name, value::Integer)
    value >= 0 || throw(ArgumentError("$name must be nonnegative or nothing"))
    # Counts are vector lengths, so a larger limit is equivalent to typemax(Int).
    Int(min(value, typemax(Int)))
end

"""Filter and reorder the saved candidates of `suggest_pointcuts` without selecting
again. Constraints apply first: `allow_tags=false` drops candidates with
`requires_tag`, `max_missed`, `max_extra` and `max_forbidden` bound `missed_count`,
`extra_count` and `forbidden_count` (`nothing` is no bound), and
`allow_unsupported_advice=false` drops candidates whose `advice_status` is
`:unsupported`. The counts are XML occurrences, not distinct AST positions. The
remaining candidates are ordered by `objective`:

- `:default`: the order of `suggest_pointcuts`; without constraints the candidates
  are the saved ones in the saved order.
- `:fewest_extra`: fewer extras first, then more hits.
- `:fewest_errors`: fewer misses plus extras first, then more hits.

Every objective keeps candidates without forbidden hits first and breaks ties by
tag-free selectors, lower structural complexity and canonical DSL, so equal input
and options give the same order. The saved result is not changed, and no selection,
index or Advice generator runs. Returns a `RankedSuggestions`.
"""
function rank_suggestions(
    result::PointcutSuggestions;
    allow_tags::Bool = true,
    max_missed::Union{Nothing, Integer} = nothing,
    max_extra::Union{Nothing, Integer} = nothing,
    max_forbidden::Union{Nothing, Integer} = nothing,
    allow_unsupported_advice::Bool = true,
    objective::Symbol = :default
)
    objective in RANKING_OBJECTIVES || throw(
        ArgumentError(
            "objective must be one of $(join(repr.(RANKING_OBJECTIVES), ", ")), got $(repr(objective))"
        )
    )
    constraints = (;
        allow_tags,
        max_missed = ranking_limit("max_missed", max_missed),
        max_extra = ranking_limit("max_extra", max_extra),
        max_forbidden = ranking_limit("max_forbidden", max_forbidden),
        allow_unsupported_advice
    )
    within(count, limit) = isnothing(limit) || count <= limit
    tags = missed = extra = forbidden = advice = 0
    kept = PointcutSuggestion[]
    for c in result.candidates
        tagok = allow_tags || !c.requires_tag
        missedok = within(c.missed_count, constraints.max_missed)
        extraok = within(c.extra_count, constraints.max_extra)
        forbiddenok = within(c.forbidden_count, constraints.max_forbidden)
        adviceok = allow_unsupported_advice || c.advice_status !== :unsupported
        tags += !tagok
        missed += !missedok
        extra += !extraok
        forbidden += !forbiddenok
        advice += !adviceok
        tagok && missedok && extraok && forbiddenok && adviceok && push!(kept, c)
    end
    sort_suggestions!(kept, Val(objective))
    rejected = (;
        allow_tags = tags,
        max_missed = missed,
        max_extra = extra,
        max_forbidden = forbidden,
        allow_unsupported_advice = advice
    )
    status =
        !isempty(kept) ? :ok :
        isempty(result.candidates) ? :no_generated_candidates : :no_matching_candidate
    RankedSuggestions(result, kept, objective, constraints, rejected, status)
end

"""Render a bounded candidate table without recomputing selection. Full candidates
and target/source positions remain available through the stored result fields."""
render_suggestions(io::IO, result::PointcutSuggestions; limit::Int = 10) =
    render_suggestion_table(io, result, result.candidates, nothing, limit)

"""Render the candidates kept by `rank_suggestions` in their ranked order, with the
objective, the constraints and, per constraint, the saved candidates it rejected."""
render_suggestions(io::IO, ranked::RankedSuggestions; limit::Int = 10) =
    render_suggestion_table(io, ranked.suggestions, ranked.candidates, ranked, limit)

function render_suggestion_table(io, result, candidates, ranked, limit)
    limit >= 0 || throw(ArgumentError("limit must be nonnegative"))
    println(
        io,
        isnothing(ranked) ? "" : "Ranked ",
        "Pointcut suggestions: ",
        length(result.targets),
        " targets, ",
        length(result.candidates),
        " candidates; status=",
        result.status
    )
    println(
        io,
        "Search limits: ",
        result.generation_limits,
        "; union_truncated=",
        result.union_truncated
    )
    result.negative_scope_truncated && println(
        io,
        "negative_scope_truncated=true: negative-scope candidates stopped at the limit of ",
        result.generation_limits.negative_scope_candidates,
        "."
    )
    isnothing(ranked) || render_ranking(io, ranked)
    if result.status == :missing_tag
        println(
            io,
            "No active selectable @attr ",
            result.tag,
            " target. Quoted labels are inactive; transparent block labels do not propagate."
        )
    end
    isempty(result.unsupported_targets) || println(
        io,
        length(result.unsupported_targets),
        " targets have no dedicated generation family; inspect unsupported_targets and candidate misses."
    )
    result.status == :missing_targets && println(io, "No target occurrences supplied.")
    negatives = !isnothing(result.negative_tag) || !isempty(result.negatives)
    if negatives
        println(
            io,
            "Negative examples: ",
            length(result.negatives),
            isnothing(result.negative_tag) ? " explicitly supplied" :
            " with negative_tag=$(result.negative_tag)",
            "; candidates selecting one rank last."
        )
        result.separable === false && println(
            io,
            "No tag-free candidate selects every target and no negative example."
        )
    end
    checked = !isnothing(result.advices)
    checked && println(
        io,
        "Advice check: static only, generators not called; static_check_passed is not a guarantee, check_after_generation and unsupported list advice_issues."
    )
    println(
        io,
        "rank | hit | missed | extra | ",
        negatives ? "forbidden | " : "",
        checked ? "advice | " : "",
        "requires tag | canonical DSL"
    )
    for (rank, candidate) in enumerate(Iterators.take(candidates, limit))
        display_dsl =
            length(candidate.dsl) > 180 ? first(candidate.dsl, 177) * "..." : candidate.dsl
        println(
            io,
            rank,
            " | ",
            candidate.hit_count,
            " | ",
            candidate.missed_count,
            " | ",
            candidate.extra_count,
            " | ",
            negatives ? string(candidate.forbidden_count, " | ") : "",
            checked ? string(candidate.advice_status, " | ") : "",
            candidate.requires_tag,
            " | ",
            display_dsl
        )
        println(io, "  ", candidate.explanation)
    end
    println(
        io,
        "DSL display is shortened to 180 characters; candidate.dsl stores the complete canonical DSL."
    )
    length(candidates) > limit && println(
        io,
        "Showing ",
        limit,
        " of ",
        length(candidates),
        "; all candidates and occurrence positions are stored in the result."
    )
    println(
        io,
        "Evidence for this input only; choose a Pointcut, check Advice compatibility, then preview_weave."
    )
    nothing
end
function render_ranking(io, ranked)
    listed(values) = join((string(k, "=", repr(v)) for (k, v) in pairs(values)), ", ")
    println(
        io,
        "Ranking: objective=",
        ranked.objective,
        "; ",
        listed(ranked.constraints),
        "; kept ",
        length(ranked.candidates),
        " of ",
        length(ranked.suggestions.candidates),
        " candidates; status=",
        ranked.status,
        "; counts are XML occurrences, not distinct AST positions."
    )
    if ranked.status == :no_matching_candidate
        rejected = filter(p -> p.second > 0, collect(pairs(ranked.rejected)))
        println(
            io,
            "No generated candidate satisfies the constraints; rejected by ",
            join((string(k, "=", v) for (k, v) in rejected), ", "),
            " (a candidate failing several constraints counts under each). Only candidates generated within the search limits were compared."
        )
    elseif ranked.status == :no_generated_candidates
        println(io, "No candidate was generated, so no constraint was applied.")
    end
end

function render_suggestions(
    result::Union{PointcutSuggestions, RankedSuggestions};
    kwargs...
)
    io = IOBuffer()
    render_suggestions(io, result; kwargs...)
    String(take!(io))
end
Base.show(io::IO, ::MIME"text/plain", result::PointcutSuggestions) =
    render_suggestions(io, result)
Base.show(io::IO, ::MIME"text/plain", ranked::RankedSuggestions) =
    render_suggestions(io, ranked)
