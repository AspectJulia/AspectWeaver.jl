export JoinPointOccurrence,
    SelectionResult,
    select_joinpoints,
    InspectionContext,
    prepare_inspection_context,
    selection_cache_stats,
    clear_selection_cache!,
    InspectionFailure,
    InspectionStage,
    SupportSelection,
    SupportInspection,
    CompactSupportSelection,
    CompactSupportInspection,
    CountSupportSelection,
    CountSupportInspection,
    SourceSupportInspection,
    inspect_support,
    inspect_support_source,
    check_pointcut_cases,
    IncludedFile,
    included_files,
    OuterConstraint,
    outer_constraints

using ..Weaving:
    DisplayPaths,
    share_named_selections!,
    IncludeRecord,
    broadcast_selection_guards,
    diagnostic_message,
    is_fatal_exception,
    PointcutDSLLimits,
    parse_pointcut,
    is_parser_error,
    occurrence_location,
    outer_placement,
    reads_zero_index,
    selects_operations,
    selects_default_arguments,
    shaped_macro_arguments

"""One file that preprocessing read for a literal `include`, in reading order.

`path` is the absolute, normalized path of the file. `from` is the file the `include`
was written in: the absolute, normalized path when preprocessing read that file too,
otherwise the file named by the nearest preceding line node of the input, as written;
`line` is that line node's line. Both are `nothing` when the input has no line
metadata. `mode` is `:static` when the file's statements were expanded in place of a
file-level `include`, or `:runtime` when the `include` is inside other syntax, such as
a function body, and the woven statements are evaluated at the module's global scope
when that code runs. Both are woven. Each `include` read gives one entry, so a file
included twice is listed twice.
"""
struct IncludedFile
    path::String
    from::Union{Nothing, String}
    line::Union{Nothing, Int}
    mode::Symbol
end

IncludedFile(record::IncludeRecord) =
    IncludedFile(record.path, record.from, record.line, record.mode)

included_list(records::Vector{IncludeRecord}) =
    IncludedFile[IncludedFile(record) for record in records]


"""One XML occurrence. `id` is local to one inspection; `path` is a display selector,
not a unique XPath. `location.position` addresses `selection_input`, skipping AJ metadata.
Source file/line can be unknown. Distinct XML occurrences can share an AST position.
"""
struct JoinPointOccurrence
    id::Int
    path::String
    kind::Symbol
    expression_type::DataType
    location::JoinPointLocation
end

"""Static selection. `guarded` lists occurrence IDs whose advice also depends on
dynamic conditions decided at run time. `included_files` lists the files that
preprocessing read (`IncludedFile`); it is empty when constructed without it."""
struct SelectionResult
    selection_input::Expr
    occurrences::Vector{JoinPointOccurrence}
    diagnostics::Vector{WeaveDiagnostic}
    guarded::Vector{Int}
    included_files::Vector{IncludedFile}
end

SelectionResult(selection_input, occurrences, diagnostics, guarded) =
    SelectionResult(selection_input, occurrences, diagnostics, guarded, IncludedFile[])

function inspection_occurrence(index, node, paths::DisplayPaths)
    ajid = node["_ajid"]
    position, type = index.occurrences[ajid]
    id = parse(Int, ajid)
    JoinPointOccurrence(
        id,
        xml_display_path(node, paths),
        Symbol(node.name),
        typeof(type),
        occurrence_location(index, id, position, type)
    )
end

function inspection_occurrences(index, nodes)
    # Selected nodes share most ancestors; each element's segment is built once.
    paths = DisplayPaths(length(nodes))
    [inspection_occurrence(index, node, paths) for node in nodes]
end

"""Occurrences of several selections on one index within one call: display paths and
each node's occurrence are built once. Discard it with the call; it is not a cache
across inputs."""
struct SharedOccurrences
    paths::DisplayPaths
    built::Dict{Ptr{EzXML._Node}, JoinPointOccurrence}
end

SharedOccurrences(n::Integer = 0) = SharedOccurrences(
    DisplayPaths(n),
    sizehint!(Dict{Ptr{EzXML._Node}, JoinPointOccurrence}(), n)
)

# A node's first occurrence is returned as built; later ones get their own mutable
# `attributes`, so no two returned occurrences share it. The cache is internal and
# never read after the call, so the first one is not changed while it is copied.
function inspection_occurrences(index, nodes, shared::SharedOccurrences)
    result = Vector{JoinPointOccurrence}(undef, length(nodes))
    for (i, node) in enumerate(nodes)
        built = get(shared.built, node.ptr, nothing)
        result[i] = if isnothing(built)
            shared.built[node.ptr] = inspection_occurrence(index, node, shared.paths)
        else
            copy_occurrence(built)
        end
    end
    result
end

"""An occurrence with its own mutable `attributes`; the other fields are immutable."""
function copy_occurrence(occurrence::JoinPointOccurrence)
    location = occurrence.location
    JoinPointOccurrence(
        occurrence.id,
        occurrence.path,
        occurrence.kind,
        occurrence.expression_type,
        JoinPointLocation(
            location.position,
            location.file,
            location.line,
            copy(location.attributes)
        )
    )
end

# The result takes `records` as given, so the caller decides whether it needs a copy.
# A filtered selector's type names its base's type, so the functions that take a
# selector are not specialized on it; see `selection_key`.
Base.@nospecializeinfer function build_selection_result(
    input,
    index,
    records,
    @nospecialize(selector),
    queries,
    included
)
    nodes = selected_nodes!(index, selector, queries)
    SelectionResult(
        copy_for_result(input),
        inspection_occurrences(index, nodes),
        records,
        guarded_occurrences(index, selector, nodes, queries),
        copy(included)
    )
end

"""`pre_weave` for inspection, recording the files read in `read`."""
prepare_input(ex, dir, expand_dot_macro, read) =
    pre_weave(dir, true; copy = true, expand_dot = expand_dot_macro, included = read)(ex)

function prepare_inspection(
    ex::Expr,
    dir,
    strict,
    expand_dot_macro = false;
    zero_index_reads::Bool = false,
    operations::Bool = false,
    default_arguments::Bool = false
)
    records = WeaveDiagnostic[]
    context = DiagnosticContext(records, strict, false, nothing)
    read = IncludeRecord[]
    prepared = prepare_input(ex, dir, expand_dot_macro, read)
    input = Expr(:toplevel, top_statements(prepared; value = true, root = true)...)
    index = structure_index(
        input;
        on_unsupported = (err, location) -> unsupported!(context, err, location),
        zero_index_reads,
        operations,
        default_arguments
    )
    (; input, index, records, included = included_list(read))
end

"""The XML selection results of one `InspectionContext`, keyed as the plain dictionaries
of a weave are. Lookups through `get!` count as hits or misses. With a `capacity`, a
result computed when `capacity` entries are stored is returned without being stored, so
entries already stored stay. Clearing does not change results returned before it."""
mutable struct SelectionCache <: AbstractDict{Any, Vector{EzXML.Node}}
    const results::Dict{Any, Vector{EzXML.Node}}
    const capacity::Union{Nothing, Int}
    const memberships::Dict{Any, Set{Int}}
    nodes_by_id::Union{Nothing, Dict{Int, EzXML.Node}}
    hits::Int
    misses::Int
end

function SelectionCache(capacity::Union{Nothing, Integer})
    isnothing(capacity) ||
        capacity >= 0 ||
        throw(
            ArgumentError("query_cache_capacity must be nothing or nonnegative: $capacity")
        )
    SelectionCache(
        Dict{Any, Vector{EzXML.Node}}(),
        isnothing(capacity) ? nothing : Int(capacity),
        Dict{Any, Set{Int}}(),
        nothing,
        0,
        0
    )
end

Base.length(cache::SelectionCache) = length(cache.results)
Base.iterate(cache::SelectionCache, state...) = iterate(cache.results, state...)
Base.haskey(cache::SelectionCache, key) = haskey(cache.results, key)
Base.get(cache::SelectionCache, key, default) = get(cache.results, key, default)
Base.getindex(cache::SelectionCache, key) = cache.results[key]

function Base.setindex!(cache::SelectionCache, value, key)
    results = cache.results
    capacity = cache.capacity
    if isnothing(capacity) || haskey(results, key) || length(results) < capacity
        results[key] = value
        delete!(cache.memberships, key)
    end
    cache
end

function Base.get!(f::Base.Callable, cache::SelectionCache, key)
    found = get(cache.results, key, nothing)
    if !isnothing(found)
        cache.hits += 1
        return found
    end
    cache.misses += 1
    # `f` can store other entries, so the capacity is checked when it returns.
    value = convert(Vector{EzXML.Node}, f())
    cache[key] = value
    value
end

function Base.empty!(cache::SelectionCache)
    empty!(cache.results)
    empty!(cache.memberships)
    cache.nodes_by_id = nothing
    cache.hits = 0
    cache.misses = 0
    cache
end

"""An input-local, sequential-use inspection snapshot. Construct with
`prepare_inspection_context`; source, resolved includes and preparation settings
are fixed until the context is discarded. `rawinput`, `selection_input` and
`diagnostics` return defensive copies. Internal fields are not a mutation API.
Do not use one context concurrently or reentrantly. No global cache is used.
"""
struct InspectionContext
    _rawinput::Expr
    _input::Expr
    _index::NamedTuple
    _records::Vector{WeaveDiagnostic}
    _queries::SelectionCache
    _opt_in_indexes::Dict{NTuple{3, Bool}, NamedTuple}
    _included::Vector{IncludedFile}
    dir::String
    strict::Bool
    expand_dot_macro::Bool
end

function Base.getproperty(context::InspectionContext, name::Symbol)
    name == :rawinput && return copy_for_result(getfield(context, :_rawinput))
    name == :selection_input && return copy_for_result(getfield(context, :_input))
    name == :diagnostics && return deepcopy(getfield(context, :_records))
    name in (:dir, :strict, :expand_dot_macro) && return getfield(context, name)
    throw(ArgumentError("InspectionContext internal fields are not a public API"))
end

Base.propertynames(::InspectionContext, private::Bool = false) =
    (:rawinput, :selection_input, :diagnostics, :dir, :strict, :expand_dot_macro)

"""Prepare and index one private snapshot, including literal includes and @attr
expansion, and `@.` expansion with `expand_dot_macro=true` as `AspConfig` enables it.
Preparation has the same effects and strict errors as selection.
Later selection/preview calls reuse normalization, XML and query results; they
never reread includes. Advice/introduction generators run only during preview.
`query_cache_capacity` bounds the number of cached query results (`nothing` for no
bound; a negative value is an `ArgumentError`). It never changes a result. See
`selection_cache_stats` and `clear_selection_cache!`.
"""
function prepare_inspection_context(
    ex::Expr;
    dir::AbstractString = pwd(),
    strict::Bool = true,
    expand_dot_macro::Bool = false,
    query_cache_capacity::Union{Nothing, Integer} = nothing
)
    queries = SelectionCache(query_cache_capacity)
    directory = abspath(dir)
    raw = copy_input(ex)
    prepared = prepare_inspection(raw, directory, strict, expand_dot_macro)
    InspectionContext(
        raw,
        prepared.input,
        prepared.index,
        prepared.records,
        queries,
        Dict{NTuple{3, Bool}, NamedTuple}(),
        prepared.included,
        directory,
        strict,
        expand_dot_macro
    )
end

"""The index and query cache of `context` for `selector`. Reads without an index
(`index_count = 0`) are occurrences only of an index built for a selector that selects
them; that index gives the other occurrences the context's ids. Short-circuit and
chained comparison expressions (`selects_operations`) and default values
(`selects_default_arguments`) are occurrences the same way. Its unsupported syntax was
already reported when the context was prepared.

That index is built once for each combination of those three and kept with the context,
because selection only reads it. Its query results stay with one call: they hold XML
nodes of that index, and `clear_selection_cache!` and `query_cache_capacity` govern only
the context's own cache."""
Base.@nospecializeinfer function context_index(
    context::InspectionContext,
    @nospecialize(selector::Pointcut)
)
    zero_index_reads = reads_zero_index(selector)
    operations = selects_operations(selector)
    default_arguments = selects_default_arguments(selector)
    zero_index_reads ||
        operations ||
        default_arguments ||
        return getfield(context, :_index), getfield(context, :_queries)
    key = (zero_index_reads, operations, default_arguments)
    index = context_opt_in_index(context, key) do
        structure_index(
            getfield(context, :_input);
            on_unsupported = ignore_inspection_unsupported,
            zero_index_reads,
            operations,
            default_arguments
        )
    end
    index, Dict{Any, Vector{EzXML.Node}}()
end

ignore_inspection_unsupported(_, _) = nothing

context_opt_in_index(build, context::InspectionContext, key::NTuple{3, Bool}) =
    get!(build, getfield(context, :_opt_in_indexes), key)

"""The context's cached index with all optional occurrences enabled."""
function context_full_index(context::InspectionContext)
    context_opt_in_index(context, (true, true, true)) do
        structure_index(
            getfield(context, :_input);
            on_unsupported = ignore_inspection_unsupported,
            zero_index_reads = true,
            operations = true,
            default_arguments = true
        )
    end
end

"""    selection_cache_stats(context::InspectionContext)

The query cache of `context` as a `NamedTuple`: `entries` is the number of stored
results, `result_slots` the number of occurrences they hold in total (a result stored
under several keys is counted for each), `hits` the lookups answered from the cache and
`misses` the lookups that evaluated a query, since preparation or the last
`clear_selection_cache!`. Selectors that read zero-index references use a separate
cache for one call and are not counted. The XML indexes those selectors reuse are not
query results and are not counted either.
"""
function selection_cache_stats(context::InspectionContext)
    cache = getfield(context, :_queries)
    (
        entries = length(cache.results),
        result_slots = sum(length, values(cache.results); init = 0),
        hits = cache.hits,
        misses = cache.misses
    )
end

"""    clear_selection_cache!(context::InspectionContext)

Discard the cached query results of `context` and reset its hits and misses; return
`context`. The prepared input, the XML indexes, the diagnostics and the included files
are kept, so includes are not reread and `@attr` is not prepared again. Later
selections evaluate their queries again and return the same occurrence IDs, order and
positions. Results returned before the call are not changed.
"""
function clear_selection_cache!(context::InspectionContext)
    empty!(getfield(context, :_queries))
    context
end

Base.@nospecializeinfer function select_joinpoints(
    context::InspectionContext,
    @nospecialize(selector::Pointcut)
)
    index, queries = context_index(context, selector)
    build_selection_result(
        getfield(context, :_input),
        index,
        deepcopy(getfield(context, :_records)),
        selector,
        queries,
        getfield(context, :_included)
    )
end

"""    included_files(context::InspectionContext)
    included_files(result::SelectionResult)
    included_files(report::SupportInspection)

The files preprocessing read for literal `include`s, as a new `Vector{IncludedFile}`
in reading order: each file is listed before the files it includes. For a context,
these are the files read once when it was prepared, which its selections and
`preview_weave(context, ...)` reuse. A failed `inspect_support` preparation lists the
files read before the failure.
"""
included_files(context::InspectionContext) = copy(getfield(context, :_included))
included_files(result::SelectionResult) = copy(result.included_files)

"""One failed inspection stage. A location is supplied only when known. This
does not classify unexpected exceptions as unsupported syntax.
"""
struct InspectionFailure
    stage::Symbol
    selector_index::Union{Nothing, Int}
    exception_type::DataType
    message::String
    location::Union{Nothing, JoinPointLocation}
end

"""Stage status is :success, :error or :not_run; failure exists only for :error."""
struct InspectionStage
    status::Symbol
    failure::Union{Nothing, InspectionFailure}
end

struct SupportSelection
    selector_index::Int
    stage::InspectionStage
    result::Union{Nothing, SelectionResult}
end

"""Partial results for an Expr input (there is no parsing stage). An unavailable
selection is `nothing`, never a zero count. Preparation/index diagnostics remain
available after failure, and independent selectors continue after query errors.
`included_files` lists the files preprocessing read, up to a preparation failure;
it is empty when constructed without it.
"""
struct SupportInspection
    preparation::InspectionStage
    indexing::InspectionStage
    prepared_input::Union{Nothing, Expr}
    diagnostics::Vector{WeaveDiagnostic}
    selections::Vector{SupportSelection}
    included_files::Vector{IncludedFile}
end

SupportInspection(preparation, indexing, prepared_input, diagnostics, selections) =
    SupportInspection(
        preparation,
        indexing,
        prepared_input,
        diagnostics,
        selections,
        IncludedFile[]
    )

included_files(report::SupportInspection) = copy(report.included_files)

"""One selector of a `CompactSupportInspection`. `stage` is the selection's
`InspectionStage`. For a successful selection, `occurrences` are its XML occurrences,
whose positions address the report's `prepared_input`, and `guarded` lists the IDs of
those whose advice also depends on run-time conditions. Both are `nothing` when the
selection did not run or failed. It holds no AST and no diagnostics; build a
`SelectionResult` with `SelectionResult(report, selector_index)`.
"""
struct CompactSupportSelection
    selector_index::Int
    stage::InspectionStage
    occurrences::Union{Nothing, Vector{JoinPointOccurrence}}
    guarded::Union{Nothing, Vector{Int}}
end

"""The result of `inspect_support(...; detail = :compact)`. It has the stages,
diagnostics and files of a `SupportInspection`, but holds the prepared input once, in
`prepared_input`, and each selector's result as a `CompactSupportSelection` without a
copy of the AST or the diagnostics. `SelectionResult(report, i)` and
`SupportInspection(report)` build independent results equal to those of
`inspect_support(...; detail = :full)`. `included_files` is empty when constructed
without it.
"""
struct CompactSupportInspection
    preparation::InspectionStage
    indexing::InspectionStage
    prepared_input::Union{Nothing, Expr}
    diagnostics::Vector{WeaveDiagnostic}
    selections::Vector{CompactSupportSelection}
    included_files::Vector{IncludedFile}
end

CompactSupportInspection(preparation, indexing, prepared_input, diagnostics, selections) =
    CompactSupportInspection(
        preparation,
        indexing,
        prepared_input,
        diagnostics,
        selections,
        IncludedFile[]
    )

included_files(report::CompactSupportInspection) = copy(report.included_files)

"""One selector of a `CountSupportInspection`. `stage` is the selection's
`InspectionStage`. For a successful selection, `occurrence_count` is the number of its
XML occurrences and `guarded_count` the number of those whose advice also depends on
run-time conditions, as `length` of `occurrences` and `guarded` of the full result.
Both are `nothing` when the selection did not run or failed.
"""
struct CountSupportSelection
    selector_index::Int
    stage::InspectionStage
    occurrence_count::Union{Nothing, Int}
    guarded_count::Union{Nothing, Int}
end

"""The result of `inspect_support(...; detail = :counts)`. It has the stages,
diagnostics and files of a `SupportInspection`, and each selector's result as a
`CountSupportSelection` with only its counts. It holds no prepared input and no
occurrences, so occurrence display paths and locations are not built; the locations of
diagnostics and failures are kept. `included_files` is empty when constructed
without it.
"""
struct CountSupportInspection
    preparation::InspectionStage
    indexing::InspectionStage
    diagnostics::Vector{WeaveDiagnostic}
    selections::Vector{CountSupportSelection}
    included_files::Vector{IncludedFile}
end

CountSupportInspection(preparation, indexing, diagnostics, selections) =
    CountSupportInspection(preparation, indexing, diagnostics, selections, IncludedFile[])

included_files(report::CountSupportInspection) = copy(report.included_files)

"""    SelectionResult(report::CompactSupportInspection, selector_index::Integer)

The `SelectionResult` of one successful selection of a compact inspection, equal to
the one `inspect_support(...; detail = :full)` returns for that selector. Its AST,
occurrences, diagnostics, guarded IDs and files are new copies, so changing it does
not change `report` or other extracted results. Throws `ArgumentError` when that
selection did not succeed, and `BoundsError` for an index outside `report.selections`.
"""
function SelectionResult(report::CompactSupportInspection, selector_index::Integer)
    selection = report.selections[selector_index]
    (
        selection.stage.status == :success &&
        !isnothing(selection.occurrences) &&
        !isnothing(selection.guarded) &&
        !isnothing(report.prepared_input)
    ) || throw(
        ArgumentError(
            "selection $selector_index has status :$(selection.stage.status) and no result"
        )
    )
    SelectionResult(
        copy_for_result(report.prepared_input),
        JoinPointOccurrence[copy_occurrence(o) for o in selection.occurrences],
        deepcopy(report.diagnostics),
        copy(selection.guarded),
        copy(report.included_files)
    )
end

"""    SupportInspection(report::CompactSupportInspection)

The full `SupportInspection` of a compact inspection, equal to the result of
`inspect_support(...; detail = :full)` for the same arguments: each successful
selection gets its own `SelectionResult`. Nothing is shared with `report`.
"""
function SupportInspection(report::CompactSupportInspection)
    selections = [
        SupportSelection(
            selection.selector_index,
            deepcopy(selection.stage),
            selection.stage.status == :success && !isnothing(selection.occurrences) ?
            SelectionResult(report, i) : nothing
        ) for (i, selection) in enumerate(report.selections)
    ]
    SupportInspection(
        deepcopy(report.preparation),
        deepcopy(report.indexing),
        isnothing(report.prepared_input) ? nothing : copy_for_result(report.prepared_input),
        deepcopy(report.diagnostics),
        selections,
        copy(report.included_files)
    )
end

function inspection_failure(stage, err, records; selector_index = nothing)
    is_fatal_exception(err) && rethrow()
    location =
        isempty(records) ||
        last(records).exception !== err ||
        isempty(last(records).locations) ? nothing :
        deepcopy(first(last(records).locations))
    InspectionStage(
        :error,
        InspectionFailure(
            stage,
            selector_index,
            typeof(err),
            diagnostic_message(err),
            location
        )
    )
end

"""Prepare and index the input of `inspect_support`. `failed` is `nothing`,
`:preparation` or `:indexing`; `stage` is then the failed stage."""
function support_index(ex, selectors, dir, strict, expand_dot_macro)
    records = WeaveDiagnostic[]
    read = IncludeRecord[]
    input = try
        prepared = prepare_input(ex, dir, expand_dot_macro, read)
        Expr(:toplevel, top_statements(prepared; value = true, root = true)...)
    catch err
        stage = inspection_failure(:preparation, err, records)
        return (;
            failed = :preparation,
            stage,
            input = nothing,
            index = nothing,
            records,
            included = included_list(read)
        )
    end
    included = included_list(read)
    context = DiagnosticContext(records, strict, false, nothing)
    index = try
        structure_index(
            input;
            on_unsupported = (err, location) -> unsupported!(context, err, location),
            zero_index_reads = any(reads_zero_index, selectors),
            operations = any(selects_operations, selectors),
            default_arguments = any(selects_default_arguments, selectors)
        )
    catch err
        stage = inspection_failure(:indexing, err, records)
        return (; failed = :indexing, stage, input, index = nothing, records, included)
    end
    (; failed = nothing, stage = nothing, input, index, records, included)
end

"""Inspect preparation, indexing and independent selectors without invoking any
advice/introduction generator or evaluating program bodies. Literal includes are
read and @attr is expanded. Operational errors are returned by stage; malformed
API arguments and process-control/resource exceptions propagate. `strict=false`
retains existing unsupported-syntax diagnostics while continuing indexing.
`detail = :full` (the default) returns a `SupportInspection`, whose every successful
selection has its own `SelectionResult`; `detail = :compact` returns a
`CompactSupportInspection`, which holds the prepared input and diagnostics once;
`detail = :counts` returns a `CountSupportInspection`, which holds each selection's
occurrence and guarded counts instead of its occurrences.
"""
function inspect_support(
    ex::Expr,
    selectors::AbstractVector;
    dir::AbstractString = pwd(),
    strict::Bool = false,
    expand_dot_macro::Bool = false,
    detail::Symbol = :full
)
    check_support_arguments(selectors, detail)
    prepared = support_index(ex, selectors, dir, strict, expand_dot_macro)
    detail === :compact ? compact_support(prepared, selectors) :
    detail === :counts ? count_support(prepared, selectors) :
    full_support(prepared, selectors)
end

# Compact reports keep the prepared input, diagnostics and files without copies;
# nothing else keeps them after the call returns. Counts use the same index and
# query cache but build no occurrences and retain only diagnostics and files.
# Generate separate methods so result storage and copying stay specialized by format.
for (name, selection, inspection) in (
    (:full_support, :SupportSelection, :SupportInspection),
    (:compact_support, :CompactSupportSelection, :CompactSupportInspection),
    (:count_support, :CountSupportSelection, :CountSupportInspection)
)
    full = name === :full_support
    compact = name === :compact_support
    empty_result = full ? [:nothing] : [:nothing, :nothing]
    selected = if full
        :(build_selection_result(input, index, deepcopy(records), selector, queries, included))
    elseif compact
        quote
            nodes = selected_nodes!(index, selector, queries)
            occurrences = inspection_occurrences(index, nodes, shared)
            guarded = guarded_occurrences(index, selector, nodes, queries)
            (occurrences, guarded)
        end
    else
        quote
            nodes = selected_nodes!(index, selector, queries)
            guarded = guarded_occurrences(index, selector, nodes, queries)
            (length(nodes), length(guarded))
        end
    end
    payload = name === :count_support ? [] : [full ? :(copy_for_result(input)) : :input]
    empty_input = name === :count_support ? [] : [:nothing]
    result_records = full ? :(deepcopy(records)) : :records
    @eval function $name(prepared, selectors)
        (; input, index, records, included) = prepared
        success = InspectionStage(:success, nothing)
        not_run = InspectionStage(:not_run, nothing)
        selections =
            [$selection(i, not_run, $(empty_result...)) for (i, _) in enumerate(selectors)]
        prepared.failed === :preparation && return $inspection(
            prepared.stage,
            not_run,
            $(empty_input...),
            records,
            selections,
            included
        )
        prepared.failed === :indexing && return $inspection(
            success,
            prepared.stage,
            $(payload...),
            $result_records,
            selections,
            included
        )
        queries = Dict{Any, Vector{EzXML.Node}}()
        share_named_selections!(index, queries, selectors)
        $(compact ? :(shared = SharedOccurrences()) : nothing)
        for (i, selector) in enumerate(selectors)
            selections[i] = try
                result = $selected
                $selection(i, success, $(full ? :result : :(result...)))
            catch err
                $selection(
                    i,
                    inspection_failure(
                        :selection,
                        err,
                        WeaveDiagnostic[];
                        selector_index = i
                    ),
                    $(empty_result...)
                )
            end
        end
        $inspection(success, success, $(payload...), $result_records, selections, included)
    end
end

"""The result of `inspect_support_source`: the parsing stage of a source string and the
`inspect_support` result for the parsed input.

`parsing` is the parsing stage. On success, `support` is what
`inspect_support(Meta.parseall(source; filename), selectors; ...)` returns. When the
source has a syntax error or is unfinished, `parsing` is `:error` with an
`InspectionFailure` of stage `:parsing`, `incomplete` is `true` only for an unfinished
source, and `support` has `:not_run` preparation and indexing, no prepared input, no
diagnostics and files, and a `:not_run` selection without result for each selector.
`R` is `SupportInspection` for `detail = :full`, `CompactSupportInspection` for
`detail = :compact` and `CountSupportInspection` for `detail = :counts`.
"""
struct SourceSupportInspection{
    R <: Union{SupportInspection, CompactSupportInspection, CountSupportInspection}
}
    parsing::InspectionStage
    incomplete::Bool
    support::R
end

included_files(report::SourceSupportInspection) = included_files(report.support)

function check_support_arguments(selectors, detail)
    all(selector -> selector isa Pointcut, selectors) ||
        throw(ArgumentError("selectors must contain only Pointcuts"))
    detail in (:full, :compact, :counts) ||
        throw(ArgumentError("detail must be :full, :compact or :counts, got :$detail"))
    nothing
end

"""The first parser error node of `ast` in source order, with the line node before it."""
function first_parser_error(ast, location::LineNumberNode)
    ast isa Expr || return nothing
    is_parser_error(ast) && return (ast, location)
    for arg in ast.args
        if arg isa LineNumberNode
            location = arg
            continue
        end
        found = first_parser_error(arg, location)
        isnothing(found) || return found
    end
    nothing
end

function parsing_failure(err, location::LineNumberNode, filename)
    file = isnothing(location.file) ? filename : String(location.file)
    InspectionStage(
        :error,
        InspectionFailure(
            :parsing,
            nothing,
            typeof(err),
            diagnostic_message(err),
            JoinPointLocation((), file, location.line, Symbol[])
        )
    )
end

function parse_failed_support(selectors, detail, stage, incomplete)
    not_run = InspectionStage(:not_run, nothing)
    support = if detail === :counts
        CountSupportInspection(
            not_run,
            not_run,
            WeaveDiagnostic[],
            [
                CountSupportSelection(i, not_run, nothing, nothing) for
                (i, _) in enumerate(selectors)
            ],
            IncludedFile[]
        )
    elseif detail === :compact
        CompactSupportInspection(
            not_run,
            not_run,
            nothing,
            WeaveDiagnostic[],
            [
                CompactSupportSelection(i, not_run, nothing, nothing) for
                (i, _) in enumerate(selectors)
            ],
            IncludedFile[]
        )
    else
        SupportInspection(
            not_run,
            not_run,
            nothing,
            WeaveDiagnostic[],
            [SupportSelection(i, not_run, nothing) for (i, _) in enumerate(selectors)],
            IncludedFile[]
        )
    end
    SourceSupportInspection(stage, incomplete, support)
end

"""    inspect_support_source(source::AbstractString, selectors::AbstractVector; filename="none", dir=pwd(), strict=false, expand_dot_macro=false, detail=:full)

Parse `source` with `Meta.parseall(source; filename)` and inspect it as
`inspect_support` does, returning a `SourceSupportInspection`. A source whose parsed
tree has an `Expr(:error, ...)` or `Expr(:incomplete, ...)` node, or whose parsing
throws, fails the parsing stage, and nothing is prepared, indexed or selected; this
is not a zero-occurrence result. A valid source without targets, including an empty
one, succeeds with zero occurrences. `filename` names the file of line positions.
Malformed `selectors` and `detail` throw `ArgumentError` before parsing.
"""
function inspect_support_source(
    source::AbstractString,
    selectors::AbstractVector;
    filename::AbstractString = "none",
    dir::AbstractString = pwd(),
    strict::Bool = false,
    expand_dot_macro::Bool = false,
    detail::Symbol = :full
)
    check_support_arguments(selectors, detail)
    start = LineNumberNode(1, Symbol(filename))
    ast = try
        Meta.parseall(source; filename)
    catch err
        is_fatal_exception(err) && rethrow()
        stage = parsing_failure(err, start, filename)
        return parse_failed_support(selectors, detail, stage, false)
    end
    found = first_parser_error(ast, start)
    if !isnothing(found)
        node, location = found
        err = isempty(node.args) ? nothing : first(node.args)
        err isa Exception || (err = Meta.ParseError(isnothing(err) ? "" : string(err)))
        stage = parsing_failure(err, location, filename)
        return parse_failed_support(selectors, detail, stage, node.head === :incomplete)
    end
    support = inspect_support(ast, selectors; dir, strict, expand_dot_macro, detail)
    SourceSupportInspection(InspectionStage(:success, nothing), false, support)
end

# Validates `expected_positions` before any preprocessing; the messages are fixed and
# caller values are never formatted.
function case_expected_positions(value, count::Int)
    value isa AbstractVector ||
        throw(ArgumentError("case expected_positions must be a vector of integer tuples"))
    positions = Tuple{Vararg{Int}}[]
    for element in value
        element isa Tuple && all(
            x -> x isa Integer && !(x isa Bool) && typemin(Int) <= x <= typemax(Int),
            element
        ) || throw(
            ArgumentError("case expected_positions must be a vector of integer tuples")
        )
        push!(positions, Tuple{Vararg{Int}}(Int.(element)))
    end
    length(unique(positions)) == length(positions) ||
        throw(ArgumentError("case expected_positions must not contain duplicates"))
    length(positions) == count ||
        throw(ArgumentError("case expected_positions length must equal expected_count"))
    sort!(positions)
end

"""    check_pointcut_cases(dsl::AbstractString, cases::AbstractVector; dir=pwd(), strict=true, expand_dot_macro=false, limits=PointcutDSLLimits())

Parse one Pointcut DSL and compare its static counts with ordered named source cases.
Each case has `name`, `source`, `expected_count` and optional `filename`. A case may
also have `expected_positions`, a vector of integer tuples with `expected_count`
distinct elements; it then passes only if the selected occurrences' `location.position`
values, in any order, equal them. A position is a path in the preprocessed AST of that
fixture, not a source line. Such a row adds `expected_positions`, `actual_positions`,
`missing_positions` and `unexpected_positions` (sorted tuples, `nothing` when the
selection failed) and may have status `"position_mismatch"`; count-only rows are unchanged.
Arguments are validated and copied before preprocessing. The plain NamedTuple result
contains only statuses, counts and case metadata; failed stages have unavailable
counts. Ordinary case failures continue, while fatal exceptions propagate.
`limits` (default `PointcutDSLLimits()`) bounds only the read of `dsl`, as in
`parse_pointcut(dsl; limits)`. A `dsl` over a limit gives the `pointcut_parse_error`
result with no cases, and the case sources are not preprocessed.

Preprocessing reads literal includes relative to `dir` (not a containment boundary),
expands `@attr` and optionally `@.`. It does not evaluate source bodies or run
advice/introduction generators. Runtime guards count only static candidates.
With `strict=false`, a pass may include unsupported-syntax diagnostics and does
not certify complete language support. Existing report schemas are unchanged.
"""
function check_pointcut_cases(
    dsl::AbstractString,
    cases::AbstractVector;
    dir = pwd(),
    strict = true,
    expand_dot_macro = false,
    limits = PointcutDSLLimits()
)
    dir isa AbstractString || throw(ArgumentError("dir must be an AbstractString"))
    strict isa Bool || throw(ArgumentError("strict must be a Bool"))
    expand_dot_macro isa Bool || throw(ArgumentError("expand_dot_macro must be a Bool"))
    limits isa PointcutDSLLimits ||
        throw(ArgumentError("limits must be a PointcutDSLLimits"))
    directory = String(dir)
    frozen = map(cases) do entry
        entry isa NamedTuple || throw(ArgumentError("cases must contain NamedTuples"))
        fields = keys(entry)
        all(
            key -> key in (:name, :source, :expected_count, :filename, :expected_positions),
            fields
        ) && all(key -> key in fields, (:name, :source, :expected_count)) || throw(
            ArgumentError(
                "case fields must be name, source, expected_count and optional filename and expected_positions"
            )
        )
        entry.name isa AbstractString ||
            throw(ArgumentError("case name must be a nonempty AbstractString"))
        name = String(entry.name)
        isempty(name) &&
            throw(ArgumentError("case name must be a nonempty AbstractString"))
        entry.source isa AbstractString ||
            throw(ArgumentError("case source must be an AbstractString"))
        source = String(entry.source)
        filename = haskey(entry, :filename) ? entry.filename : "none"
        filename isa AbstractString ||
            throw(ArgumentError("case filename must be an AbstractString"))
        count = entry.expected_count
        count isa Integer && !(count isa Bool) && 0 <= count <= typemax(Int) || throw(
            ArgumentError(
                "case expected_count must be a nonnegative Int-range integer other than Bool"
            )
        )
        positions = nothing
        if haskey(entry, :expected_positions)
            positions = case_expected_positions(entry.expected_positions, Int(count))
        end
        (;
            name,
            source,
            filename = String(filename),
            expected_count = Int(count),
            positions
        )
    end
    pc = try
        parse_pointcut(dsl; limits)
    catch err
        is_fatal_exception(err) && rethrow()
        return (;
            passed = false,
            completed = false,
            pointcut_status = "error",
            status = "pointcut_parse_error",
            static_only = true,
            cases = NamedTuple[]
        )
    end
    rows = NamedTuple[]
    for (case_index, entry) in enumerate(frozen)
        with_positions = !isnothing(entry.positions)
        report = inspect_support_source(
            entry.source,
            [pc];
            filename = entry.filename,
            dir = directory,
            strict,
            expand_dot_macro,
            detail = with_positions ? :compact : :counts
        )
        support = report.support
        selection = only(support.selections)
        stages = (;
            parsing = String(report.parsing.status),
            preparation = String(support.preparation.status),
            indexing = String(support.indexing.status),
            selection = String(selection.stage.status)
        )
        succeeded = all(==("success"), stages)
        actual = with_positions ? selection.occurrences : nothing
        actual_count =
            with_positions ? (isnothing(actual) ? nothing : length(actual)) :
            selection.occurrence_count
        guarded_count =
            with_positions ?
            (isnothing(selection.guarded) ? nothing : length(selection.guarded)) :
            selection.guarded_count
        found = nothing
        if with_positions && succeeded && !isnothing(actual)
            found = sort!(
                Tuple{Vararg{Int}}[
                    Tuple{Vararg{Int}}(Int.(occurrence.location.position)) for
                    occurrence in actual
                ]
            )
        end
        passed =
            succeeded &&
            actual_count == entry.expected_count &&
            (!with_positions || found == entry.positions)
        status =
            !succeeded ? "stage_error" :
            passed ? "success" :
            actual_count == entry.expected_count ? "position_mismatch" : "count_mismatch"
        row = (;
            case_index,
            name = entry.name,
            filename = entry.filename,
            expected_count = entry.expected_count,
            actual_count,
            guarded_count,
            passed,
            static_only = true,
            status,
            stages,
            diagnostics_count = report.parsing.status === :success ?
                                length(support.diagnostics) : nothing
        )
        if with_positions
            row = merge(
                row,
                (;
                    expected_positions = copy(entry.positions),
                    actual_positions = found,
                    missing_positions = isnothing(found) ? nothing :
                                        setdiff(entry.positions, found),
                    unexpected_positions = isnothing(found) ? nothing :
                                           sort!(unique(setdiff(found, entry.positions)))
                )
            )
        end
        push!(rows, row)
    end
    passed = all(row -> row.passed, rows)
    (;
        passed,
        completed = true,
        pointcut_status = "success",
        status = passed ? "success" : "case_failure",
        static_only = true,
        cases = rows
    )
end

"""Inspect a Pointcut without running advice/introduction generators. Preprocessing
reads literal includes and expands @attr, and `@.` with `expand_dot_macro=true`, as
weave does. Unsupported syntax obeys
`strict`; malformed selectors and other errors propagate. Input syntax is copied.
"""
Base.@nospecializeinfer function select_joinpoints(
    ex::Expr,
    @nospecialize(selector::Pointcut);
    dir::AbstractString = pwd(),
    strict::Bool = true,
    expand_dot_macro::Bool = false
)
    prepared = prepare_inspection(
        ex,
        dir,
        strict,
        expand_dot_macro;
        zero_index_reads = reads_zero_index(selector),
        operations = selects_operations(selector),
        default_arguments = selects_default_arguments(selector)
    )
    build_selection_result(
        prepared.input,
        prepared.index,
        prepared.records,
        selector,
        Dict{Any, Vector{EzXML.Node}}(),
        prepared.included
    )
end


"""The constraint that an outer macro or syntax puts on one selected occurrence: its
direct argument must keep a head, and Advice there is woven as `weave` decides.

`occurrence_id` and `position` identify the occurrence. `outer` is the macro name
(`Symbol("@view")`, `Symbol("@simd")`, `Symbol("@threads")` or `Symbol("@kwdef")`),
`:flatten` for the outer generator of a multi-`for` generator, `:typed_comprehension`
for the generator of a typed comprehension, `Symbol("@.")` for a position inside an
unexpanded `@.` argument, or `:broadcast` for an inner fused broadcast. `required` is the
head the position must keep; for `Symbol("@.")` and `:broadcast` it is the head of the
expression there, which must stay as it is, and the position is never supported. `transformation` is what the weave does with Advice there: `:wrap` (wrap the
expression in a block), `:flatten_call` (rewrite the multi-`for` generator to the Base
calls Julia lowers it to) or `:collect_typed` (evaluate the iterator before the type).
`supported` is whether Advice and control-flow entries are accepted there. For an
unsupported position, `message` is the `ArgumentError` message `weave` gives, and
`remedy` suggests another selection; both are `nothing` for a supported one.
"""
struct OuterConstraint
    occurrence_id::Int
    position::Tuple
    outer::Symbol
    required::Symbol
    transformation::Symbol
    supported::Bool
    message::Union{Nothing, String}
    remedy::Union{Nothing, String}
end

"""    outer_constraints(result::SelectionResult)
    outer_constraints(report::CompactSupportInspection, selector_index::Integer)
    outer_constraints(input::Expr, occurrences::AbstractVector{JoinPointOccurrence})

The `OuterConstraint` of each occurrence whose position is the direct argument of an
outer macro or syntax that requires its head, inside an unexpanded `@.` argument, or an
inner fused broadcast, in occurrence order; occurrences without
one are left out. The decision is the one `weave` makes at that position. Positions
address `input`: `result.selection_input`, `report.prepared_input`, or a preview's
`selection_input` with the occurrences of one of its `selections`. Nothing is changed.
For a compact report, a selection that did not succeed throws `ArgumentError`.
"""
function outer_constraints(
    input::Expr,
    occurrences::AbstractVector{JoinPointOccurrence},
    facts::Ref{Any} = Ref{Any}(nothing)
)
    constraints = OuterConstraint[]
    isempty(occurrences) && return constraints
    shaped, guards = outer_facts!(facts, input)
    for occurrence in occurrences
        position = occurrence.location.position
        placement = outer_placement(input, shaped, guards, position, position)
        isnothing(placement) && continue
        supported = isnothing(placement.message)
        push!(
            constraints,
            OuterConstraint(
                occurrence.id,
                position,
                placement.outer,
                placement.required,
                placement.transformation,
                supported,
                supported ? nothing : placement.message * " at AST position $position",
                placement.remedy
            )
        )
    end
    constraints
end

# `facts` holds the two whole-AST walks of the last input, so that selections of one
# prepared AST walk it once. It lives only as long as one report, because the AST is
# public and mutable.
function outer_facts!(facts::Ref{Any}, input::Expr)
    held = facts[]
    !isnothing(held) && held[1] === input && return held[2], held[3]
    shaped = shaped_macro_arguments(input)
    guards = broadcast_selection_guards(input)
    facts[] = (input, shaped, guards)
    shaped, guards
end

outer_constraints(result::SelectionResult) =
    outer_constraints(result.selection_input, result.occurrences)

function outer_constraints(report::CompactSupportInspection, selector_index::Integer)
    selection = report.selections[selector_index]
    (
        selection.stage.status == :success &&
        !isnothing(selection.occurrences) &&
        !isnothing(report.prepared_input)
    ) || throw(
        ArgumentError(
            "selection $selector_index has status :$(selection.stage.status) and no result"
        )
    )
    outer_constraints(report.prepared_input, selection.occurrences)
end
