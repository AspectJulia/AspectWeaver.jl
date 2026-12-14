export report_data, report_json

const REPORT_SCHEMA_VERSION = 2

# `explain_selection` shares the header but keeps its own version: version 2 adds no
# field to it.
const EXPLANATION_SCHEMA_VERSION = 1

report_schema_version(report) =
    report == "behavior_comparison" ? 1 :
    report == "selection_explanation" ? EXPLANATION_SCHEMA_VERSION : REPORT_SCHEMA_VERSION

report_string(::Nothing) = nothing
report_string(value) = string(value)

report_location(location::JoinPointLocation) = (
    file = location.file,
    line = location.line,
    position = Int[location.position...],
    attributes = String[string(a) for a in location.attributes]
)
report_location(::Nothing) = nothing

report_occurrence(occurrence::JoinPointOccurrence, guarded) = (
    id = occurrence.id,
    path = occurrence.path,
    kind = string(occurrence.kind),
    expression_type = string(occurrence.expression_type),
    location = report_location(occurrence.location),
    runtime_guarded = occurrence.id in guarded
)

function report_occurrences(occurrences, guarded)
    guarded_ids = Set(guarded)
    [report_occurrence(occurrence, guarded_ids) for occurrence in occurrences]
end

report_aspect_names(::Nothing) = nothing
report_aspect_names(snapshot::AspectConfiguration) = report_aspect_names(snapshot.aspects)
report_aspect_names(aspects::AbstractVector{Aspect}) =
    Union{Nothing, String}[report_string(aspect.name) for aspect in aspects]

function report_aspect_name(names, index)
    (isnothing(names) || isnothing(index)) && return nothing
    checkbounds(Bool, names, index) || throw(
        ArgumentError("aspects do not contain aspect $index used by the reported result")
    )
    names[index]
end

report_diagnostic(record::WeaveDiagnostic, names) = (
    code = string(record.kind),
    aspect_index = record.aspect_index,
    aspect_name = report_aspect_name(names, record.aspect_index),
    selected_count = record.selected_count,
    applied_count = record.applied_count,
    advices = String[string(a) for a in record.advices],
    locations = [report_location(location) for location in record.locations],
    message = record.message,
    exception_type = isnothing(record.exception) ? nothing :
                     string(typeof(record.exception))
)

report_diagnostics(records, names = nothing) =
    [report_diagnostic(record, names) for record in records]

function report_summary(records)
    summary = summarize_diagnostics(records)
    (
        selected_count = summary.selected_count,
        applied_count = summary.applied_count,
        issue_count = summary.issue_count,
        kinds = Dict{String, Int}(string(k) => v for (k, v) in summary.kinds)
    )
end

report_failure(::Nothing) = nothing
report_failure(failure::InspectionFailure) = (
    stage = string(failure.stage),
    selector_index = failure.selector_index,
    exception_type = string(failure.exception_type),
    message = failure.message,
    location = report_location(failure.location)
)

report_stage(stage::InspectionStage) =
    (status = string(stage.status), failure = report_failure(stage.failure))

report_included_files(files) = [
    (path = file.path, from = file.from, line = file.line, mode = string(file.mode)) for
    file in files
]

report_outer_constraints(constraints) = [
    (
        occurrence_id = constraint.occurrence_id,
        position = Int[constraint.position...],
        outer = string(constraint.outer),
        required = string(constraint.required),
        transformation = string(constraint.transformation),
        supported = constraint.supported,
        message = constraint.message,
        remedy = constraint.remedy
    ) for constraint in constraints
]

report_header(report) = (
    schema_version = report_schema_version(report),
    report = report,
    selection_scope = "static_candidates",
    runtime_validation = "not_run"
)

"""
    report_data(result; aspects = nothing)

Convert an inspection or diagnostic result into plain, versioned data: NamedTuples,
`Dict{String, Int}`, Vectors, `String`, `Int`, `Bool` and `nothing`. No Julia type,
Symbol, exception object or AST is kept; Symbols and types become Strings, positions
become `Vector{Int}`. `schema_version` is 2. Every static report has
`runtime_validation = "not_run"`: RuntimeIf/RuntimeArgs/RuntimeTarget/CFlow guards are not evaluated, and
`runtime_guarded` marks occurrences that depend on them.

A completed `BehaviorComparison` uses its own schema version 1 with
`program_evaluated = true` and `runtime_validation = "observations_compared"`.
It reports only stored match flags, observation names/count and each run's Boolean
`threw`, without inspecting values or evaluating the program again.

Static methods accept a `SelectionResult`, `SupportInspection`, `CompactSupportInspection`
(the same data as the full inspection), `CountSupportInspection`,
`SourceSupportInspection`, `WeavePreview` or `AbstractVector{WeaveDiagnostic}`. For
the last two, `aspects` may be the Aspect vector or snapshot passed to the weave;
aspect names are then filled from `aspect_index`, otherwise they are `nothing`.
A preview report's `detail` is the preview's mode; items that mode does not store,
such as occurrences or `changed`, are `nothing`. Its `plans` and `cflow_entries` give
each occurrence's outcome and each control-flow entry; their `diagnostic` is an index
into `diagnostics`.

Version 2 adds fields after those of version 1, whose values are unchanged:
`included_files` (from `included_files`) to selection and support reports,
`outer_constraints` (from `outer_constraints`) to a selection report and each
support selection, `guarded_count` to each support selection, `detail` (`"full"`,
or `"counts"` for a `CountSupportInspection`) to a support report, `parsing` and
`incomplete` to the report of a `SourceSupportInspection`, which otherwise equals
the report of its `support`, and `introduction_constructors` to a preview report.
"""
function report_data(result::SelectionResult)
    (;
        report_header("selection")...,
        generators_ran = false,
        status = "success",
        selected_count = length(result.occurrences),
        occurrences = report_occurrences(result.occurrences, result.guarded),
        diagnostics = report_diagnostics(result.diagnostics),
        included_files = report_included_files(result.included_files),
        outer_constraints = report_outer_constraints(outer_constraints(result))
    )
end

# The input, occurrences and guarded IDs of one selection, or `nothing` without a result.
support_selected(selection::SupportSelection, report) =
    isnothing(selection.result) ? nothing :
    (
        selection.result.selection_input,
        selection.result.occurrences,
        selection.result.guarded
    )
support_selected(selection::CompactSupportSelection, report) =
    isnothing(selection.occurrences) || isnothing(report.prepared_input) ? nothing :
    (report.prepared_input, selection.occurrences, something(selection.guarded, Int[]))

function report_support_selection(selection, report, facts)
    selected = support_selected(selection, report)
    isnothing(selected) && return (;
        selector_index = selection.selector_index,
        report_stage(selection.stage)...,
        selected_count = nothing,
        occurrences = nothing,
        guarded_count = nothing,
        outer_constraints = nothing
    )
    input, occurrences, guarded = selected
    (;
        selector_index = selection.selector_index,
        report_stage(selection.stage)...,
        selected_count = length(occurrences),
        occurrences = report_occurrences(occurrences, guarded),
        guarded_count = length(guarded),
        outer_constraints = report_outer_constraints(
            outer_constraints(input, occurrences, facts)
        )
    )
end

# A count inspection has the counts only, so occurrences and constraints are `nothing`.
report_support_selection(selection::CountSupportSelection, report, facts) = (;
    selector_index = selection.selector_index,
    report_stage(selection.stage)...,
    selected_count = selection.occurrence_count,
    occurrences = nothing,
    guarded_count = selection.guarded_count,
    outer_constraints = nothing
)

report_support_detail(::Union{SupportInspection, CompactSupportInspection}) = "full"
report_support_detail(::CountSupportInspection) = "counts"

# A compact inspection gives the same data as the full one for the same arguments.
function report_data(
    result::Union{SupportInspection, CompactSupportInspection, CountSupportInspection}
)
    stages = (
        preparation = report_stage(result.preparation),
        indexing = report_stage(result.indexing)
    )
    # A compact inspection's selections share one AST; a full one's have their own.
    facts = Ref{Any}(nothing)
    selections = [
        report_support_selection(selection, result, facts) for
        selection in result.selections
    ]
    stage_ok = (stage.status == :success for stage in (result.preparation, result.indexing))
    selection_ok = (selection.stage.status == :success for selection in result.selections)
    (;
        report_header("support")...,
        generators_ran = false,
        status = all(stage_ok) && all(selection_ok) ? "success" : "error",
        stages,
        selections,
        diagnostics = report_diagnostics(result.diagnostics),
        included_files = report_included_files(result.included_files),
        detail = report_support_detail(result)
    )
end

# A failed parsing leaves every later stage `:not_run`, so `status` is then "error".
report_data(result::SourceSupportInspection) = (;
    report_data(result.support)...,
    parsing = report_stage(result.parsing),
    incomplete = result.incomplete
)

function report_preview_aspects(preview::WeavePreview{Expr}, names)
    counts = diagnostic_aspect_counts(preview.diagnostics)
    [
        (
            aspect_index = selection.aspect_index,
            registration_index = selection.registration_index,
            aspect_name = report_aspect_name(names, selection.aspect_index),
            selected_count = length(selection.occurrences),
            applied_count = get(counts, selection.aspect_index, EMPTY_DIAGNOSTIC_COUNTS).applied_count,
            occurrences = report_occurrences(selection.occurrences, selection.guarded)
        ) for selection in preview.selections
    ]
end
report_preview_aspects(::WeavePreview{Nothing, Expr}, names) = nothing
report_preview_aspects(preview::WeavePreview{Nothing, Nothing}, names) = [
    (
        aspect_index = counts.aspect_index,
        registration_index = counts.registration_index,
        aspect_name = report_aspect_name(names, counts.aspect_index),
        selected_count = counts.selected_count,
        applied_count = counts.applied_count,
        issue_count = counts.issue_count,
        occurrences = nothing
    ) for counts in preview.summary.aspects
]

report_plans(::Nothing, names) = nothing
report_plans(plans::Vector{OccurrencePlan}, names) = [
    (
        aspect_index = plan.aspect_index,
        registration_index = plan.registration_index,
        aspect_name = report_aspect_name(names, plan.aspect_index),
        occurrence_id = plan.occurrence_id,
        status = string(plan.status),
        diagnostic = plan.diagnostic
    ) for plan in plans
]

report_introduction_constructors(::Nothing) = nothing
report_introduction_constructors(plans::Vector{IntroductionConstructorPlan}) = [
    (
        registration_index = plan.registration_index,
        target = String[string(part) for part in plan.target],
        kind = string(plan.kind),
        signature = string(plan.signature),
        calls = report_string(plan.calls),
        keys = copy(plan.keys),
        guarded = plan.guarded,
        status = string(plan.status)
    ) for plan in plans
]

report_cflow_entries(::Nothing, names) = nothing
report_cflow_entries(entries::Vector{CFlowEntryPlan}, names) = [
    (
        aspect_index = entry.aspect_index,
        registration_index = entry.registration_index,
        aspect_name = report_aspect_name(names, entry.aspect_index),
        condition = string(entry.condition),
        propagate_tasks = entry.propagate_tasks,
        entry = (
            id = entry.entry.id,
            path = entry.entry.path,
            kind = string(entry.entry.kind),
            expression_type = string(entry.entry.expression_type),
            location = report_location(entry.entry.location)
        ),
        status = string(entry.status),
        diagnostic = entry.diagnostic
    ) for entry in entries
]

function report_data(preview::WeavePreview; aspects = nothing)
    names = report_aspect_names(aspects)
    (;
        report_header("preview")...,
        detail = string(preview_detail(preview)),
        generators_ran = true,
        program_evaluated = false,
        status = "success",
        changed = preview.changed,
        summary = report_summary(preview.diagnostics),
        aspects = report_preview_aspects(preview, names),
        plans = report_plans(preview.plans, names),
        cflow_entries = report_cflow_entries(preview.cflow_entries, names),
        diagnostics = report_diagnostics(preview.diagnostics, names),
        introduction_constructors = report_introduction_constructors(
            preview.introduction_constructors
        )
    )
end

function report_data(records::AbstractVector{WeaveDiagnostic}; aspects = nothing)
    names = report_aspect_names(aspects)
    (;
        report_header("diagnostics")...,
        summary = report_summary(records),
        diagnostics = report_diagnostics(records, names)
    )
end

json_write(io::IO, ::Nothing) = print(io, "null")
json_write(io::IO, value::Bool) = print(io, value)
json_write(io::IO, value::Integer) = print(io, value)
function json_write(io::IO, value::Union{Float16, Float32, Float64})
    isfinite(value) || throw(ArgumentError("JSON cannot represent the number $value"))
    print(io, replace(string(value), 'f' => 'e'))
end
function json_write(io::IO, value::AbstractString)
    isvalid(value) ||
        throw(ArgumentError("JSON strings must be valid UTF-8: $(repr(value))"))
    print(io, '"')
    for c in value
        if c == '"' || c == '\\'
            print(io, '\\', c)
        elseif c < ' '
            print(io, "\\u", string(UInt32(c); base = 16, pad = 4))
        else
            print(io, c)
        end
    end
    print(io, '"')
end
json_write(io::IO, value::Symbol) = json_write(io, string(value))
json_write(io::IO, value::NamedTuple) = json_object(io, pairs(value))
function json_write(io::IO, value::AbstractDict)
    entries = Pair{String, Any}[json_key(key) => item for (key, item) in value]
    sort!(entries; by = first)
    for i = 2:length(entries)
        first(entries[i-1]) == first(entries[i]) &&
            throw(ArgumentError("JSON object has the key $(repr(first(entries[i]))) twice"))
    end
    json_object(io, entries)
end
function json_write(io::IO, value::Union{AbstractVector, Tuple})
    print(io, '[')
    for (i, item) in enumerate(value)
        i > 1 && print(io, ',')
        json_write(io, item)
    end
    print(io, ']')
end
json_write(::IO, value) =
    throw(ArgumentError("cannot write a value of type $(typeof(value)) as JSON"))

json_key(key::Union{AbstractString, Symbol}) = String(key)
json_key(key) =
    throw(ArgumentError("JSON object keys must be strings or Symbols, not $(typeof(key))"))

function json_object(io::IO, entries)
    print(io, '{')
    for (i, (key, item)) in enumerate(entries)
        i > 1 && print(io, ',')
        json_write(io, json_key(key))
        print(io, ':')
        json_write(io, item)
    end
    print(io, '}')
end

"""
    report_json(io::IO, result; aspects = nothing)
    report_json(result; aspects = nothing) -> String

Write `report_data(result; aspects)` as compact JSON (RFC 8259) to `io`, or return
it as a String. No newline is added, and nothing is written when encoding fails.

Strings keep non-ASCII characters as UTF-8 and escape only `"`, `\\` and the
control characters U+0000 to U+001F, the latter as lowercase `\\u00XX`. `nothing`
becomes `null` and Symbols become strings. NamedTuples become objects in field
order; Dict keys must be strings or Symbols and are written sorted by key.
Vectors and Tuples become arrays. Finite `Float16`, `Float32` and `Float64` values
use Julia's shortest round-trip form, with `e` as the exponent marker. `NaN`,
`Inf` and `-Inf` have no JSON form and throw `ArgumentError`, as do strings that
are not valid UTF-8, other key types and any other value type.
"""
function report_json(io::IO, result; kwargs...)
    buffer = IOBuffer()
    json_write(buffer, report_data(result; kwargs...))
    write(io, take!(buffer))
    nothing
end

report_json(result; kwargs...) = sprint(json_write, report_data(result; kwargs...))
