export diff_previews

function diff_registrations(preview::WeavePreview, side)
    detail = preview_detail(preview)
    detail === :generated && throw(
        ArgumentError(
            "diff_previews needs detail=:full or detail=:summary previews; the $side preview has detail=:generated and stores no registration indices"
        )
    )
    registrations = Dict{Int, Int}()
    if detail === :full
        for selection in preview.selections
            registrations[selection.aspect_index] = selection.registration_index
        end
    else
        for counts in preview.summary.aspects
            registrations[counts.aspect_index] = counts.registration_index
        end
    end
    registrations
end

function diff_aspect_counts(preview, registrations)
    by_aspect = diagnostic_aspect_counts(preview.diagnostics)
    counts = Dict{Int, NamedTuple}()
    for (aspect_index, registration_index) in registrations
        counts[registration_index] =
            (; aspect_index, get(by_aspect, aspect_index, EMPTY_DIAGNOSTIC_COUNTS)...)
    end
    counts
end

count_change(old, new, field) = (
    old = getfield(old, field),
    new = getfield(new, field),
    delta = getfield(new, field) - getfield(old, field)
)

function diff_aspects(old_counts, new_counts)
    empty =
        (; aspect_index = nothing, selected_count = 0, applied_count = 0, issue_count = 0)
    rows = NamedTuple[]
    for registration_index in sort!(collect(union(keys(old_counts), keys(new_counts))))
        old = get(old_counts, registration_index, empty)
        new = get(new_counts, registration_index, empty)
        selected = count_change(old, new, :selected_count)
        applied = count_change(old, new, :applied_count)
        issues = count_change(old, new, :issue_count)
        !isnothing(old.aspect_index) &&
            !isnothing(new.aspect_index) &&
            all(iszero, (selected.delta, applied.delta, issues.delta)) &&
            continue
        push!(
            rows,
            (;
                registration_index,
                old_aspect_index = old.aspect_index,
                new_aspect_index = new.aspect_index,
                selected,
                applied,
                issues
            )
        )
    end
    rows
end

diff_location_key(registration_index, occurrence::JoinPointOccurrence) = (;
    registration_index,
    kind = string(occurrence.kind),
    file = occurrence.location.file,
    line = occurrence.location.line,
    position = Int[occurrence.location.position...]
)

# Keys keep first-appearance order so results follow the stored selections.
function diff_location_counts(preview)
    counts = Dict{NamedTuple, Int}()
    order = NamedTuple[]
    for selection in preview.selections, occurrence in selection.occurrences
        key = diff_location_key(selection.registration_index, occurrence)
        haskey(counts, key) || push!(order, key)
        counts[key] = get(counts, key, 0) + 1
    end
    counts, order
end

function diff_locations(old, new)
    old_counts, old_order = diff_location_counts(old)
    new_counts, new_order = diff_location_counts(new)
    added, removed, unmatched = NamedTuple[], NamedTuple[], NamedTuple[]
    for key in unique!([old_order; new_order])
        old_count = get(old_counts, key, 0)
        new_count = get(new_counts, key, 0)
        old_count == new_count && continue
        if max(old_count, new_count) > 1
            push!(unmatched, (; key..., old_count, new_count))
        else
            push!(iszero(old_count) ? added : removed, key)
        end
    end
    by = key -> key.registration_index
    sort!(added; by), sort!(removed; by), sort!(unmatched; by)
end

diff_diagnostic_key(record::WeaveDiagnostic, registrations) = (;
    code = string(record.kind),
    registration_index = get(registrations, record.aspect_index, nothing),
    advices = String[string(a) for a in record.advices],
    locations = [
        (file = l.file, line = l.line, position = Int[l.position...]) for
        l in record.locations
    ],
    message = record.message,
    exception_type = isnothing(record.exception) ? nothing :
                     string(typeof(record.exception))
)

# Identical issue records cannot be told apart, so copies are compared by count.
function diff_diagnostics(old, old_registrations, new, new_registrations)
    keys_of(preview, registrations) = [
        diff_diagnostic_key(record, registrations) for
        record in preview.diagnostics if !(record.kind in (:matched, :no_match))
    ]
    old_keys = keys_of(old, old_registrations)
    new_keys = keys_of(new, new_registrations)
    function extra(keys, others)
        remaining = Dict{NamedTuple, Int}()
        for key in others
            remaining[key] = get(remaining, key, 0) + 1
        end
        result = NamedTuple[]
        for key in keys
            if get(remaining, key, 0) > 0
                remaining[key] -= 1
            else
                push!(result, key)
            end
        end
        result
    end
    extra(new_keys, old_keys), extra(old_keys, new_keys)
end

"""
    diff_previews(old::WeavePreview, new::WeavePreview)

Compare two stored previews without rerunning anything. Both must have `detail=:full`
or `detail=:summary`; a `detail=:generated` preview stores no registration indices and
throws `ArgumentError`. The result is plain data in the `report_data` value types:

- `summary`: changes of the overall `selected_count`, `applied_count`, `issue_count`.
- `aspects`: per-aspect `selected`, `applied` and `issues` as `(old, new, delta)`, only
  for aspects whose counts changed or that exist on one side only. Aspects are matched by
  `registration_index`; absent aspects have `aspect_index = nothing` and zero counts.
- `newly_selected`, `no_longer_selected`, `unmatched`: occurrence locations, compared
  only when both previews have `detail=:full` (`locations_compared`), else `nothing`.
  Occurrence IDs are never compared; a location is matched by registration index,
  `kind`, `file`, `line` and AST `position`. A location stored more than once on
  either side with different counts is listed in `unmatched` with both counts.
- `new_diagnostics`, `resolved_diagnostics`: issue records (not `:matched` or
  `:no_match`) present on only one side, compared by code, registration index,
  advices, locations, message and exception type.

`changed` is `false` exactly when every count change is zero and every list is empty.
Generated ASTs are not compared.
"""
function diff_previews(old::WeavePreview, new::WeavePreview)
    old_registrations = diff_registrations(old, "old")
    new_registrations = diff_registrations(new, "new")
    summary = (
        selected_count = new.summary.selected_count - old.summary.selected_count,
        applied_count = new.summary.applied_count - old.summary.applied_count,
        issue_count = new.summary.issue_count - old.summary.issue_count
    )
    aspects = diff_aspects(
        diff_aspect_counts(old, old_registrations),
        diff_aspect_counts(new, new_registrations)
    )
    locations_compared = preview_detail(old) === preview_detail(new) === :full
    newly_selected, no_longer_selected, unmatched =
        locations_compared ? diff_locations(old, new) : (nothing, nothing, nothing)
    new_diagnostics, resolved_diagnostics =
        diff_diagnostics(old, old_registrations, new, new_registrations)
    changed =
        any(!iszero, summary) ||
        !isempty(aspects) ||
        any(
            list -> !isnothing(list) && !isempty(list),
            (newly_selected, no_longer_selected, unmatched)
        ) ||
        !isempty(new_diagnostics) ||
        !isempty(resolved_diagnostics)
    (;
        old_detail = string(preview_detail(old)),
        new_detail = string(preview_detail(new)),
        locations_compared,
        changed,
        summary,
        aspects,
        newly_selected,
        no_longer_selected,
        unmatched,
        new_diagnostics,
        resolved_diagnostics
    )
end
