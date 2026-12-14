# Converting to data for CI and editors

[日本語](../ja/report-data.md)

`report_data(result)` converts inspection and diagnostic results into simple values with a version number. CI and editor extensions use it to store and compare results. The converted value consists only of NamedTuples, `Dict{String, Int}`, Vectors, `String`, `Int`, `Bool` and `nothing`, and contains no Julia types, Symbols, exception objects or ASTs. Symbols and types become strings, and AST positions become `Vector{Int}`.

```julia
using AspectWeaver

input = Meta.parseall("identity(1)"; filename="app.jl")
pc = PC(:call_function; pattern=:identity)
aspect = Aspect(pc & RuntimeIf(:enabled), @AdviceBefore(jp -> :(() -> nothing)); name=:trace)
preview = preview_weave(input, [aspect]; call_scope=:complete)
data = report_data(preview; aspects=[aspect])
@assert data.schema_version == 2
@assert data.runtime_validation == "not_run"
selection = only(data.aspects)
@assert selection.aspect_name == "trace"
occurrence = only(selection.occurrences)
@assert occurrence.runtime_guarded
println((data.summary.selected_count, data.summary.applied_count, data.summary.kinds))
println(occurrence.location)
println(only(data.diagnostics).code)

support = report_data(inspect_support(:(identity(1)), [@PointcutXPath("//*["), pc]))
@assert support.status == "error"
@assert support.selections[1].selected_count === nothing
println([s.status for s in support.selections])
```

```text
(1, 1, Dict("matched" => 1))
(file = "app.jl", line = 1, position = [2], attributes = String[])
matched
["error", "success"]
```

`report_data` only reads the stored result; it does not run preprocessing, generators or the transformed code. To write JSON, use [`report_json`](#Writing-JSON). Because the value uses only simple types, a JSON library such as JSON3.jl or JSON.jl can also write it as is.

## Version and common fields

The `schema_version` for static inspection and diagnostic reports is `2`. Removing, renaming or changing the meaning of a field increments the version number. Version 2 keeps the fields of version 1 and their values, and adds the [fields added in version 2](#Fields-added-in-version-2). Readers tell the versions apart by `schema_version` and ignore unknown fields.

| Field | Content |
| :--- | :--- |
| `schema_version` | The version number. Currently `2` |
| `report` | The kind of the original result: `"selection"`, `"support"`, `"preview"` or `"diagnostics"` |
| `selection_scope` | Always `"static_candidates"`. Selection is a static candidate at transformation time |
| `runtime_validation` | Always `"not_run"`. Runtime conditions such as `RuntimeIf`, `RuntimeArgs`, `RuntimeTarget` and `CFlow` are not evaluated |

## Accepted results and converted fields

| Original result | Fields besides the common ones |
| :--- | :--- |
| `SelectionResult` | `generators_ran` (`false`), `status` (`"success"`), `selected_count`, `occurrences`, `diagnostics`, `included_files`, `outer_constraints` |
| `SupportInspection`, `CompactSupportInspection`, `CountSupportInspection` | `generators_ran` (`false`), `status`, `stages`, `selections`, `diagnostics`, `included_files`, `detail`. A `CompactSupportInspection` gives the same values as the `SupportInspection` for the same arguments |
| `SourceSupportInspection` | The fields of `report_data(report.support)`, and `parsing` and `incomplete` |
| `WeavePreview` | `detail`, `generators_ran` (`true`), `program_evaluated` (`false`), `status` (`"success"`), `changed`, `summary`, `aspects`, `plans`, `cflow_entries`, `diagnostics`, `introduction_constructors` |
| `AbstractVector{WeaveDiagnostic}` | `summary`, `diagnostics` |

The `status` of a `SupportInspection` is `"success"` when preparation, indexing and every selection succeeded, and `"error"` otherwise. `stages` has `preparation` and `indexing`, and each stage has `status` (`"success"`, `"error"` or `"not_run"`) and `failure`. Each element of `selections` has `selector_index`, `status`, `failure`, `selected_count` and `occurrences`. For selections that were not run or that failed, `selected_count` and `occurrences` are `nothing`, distinguishing them from zero matches. The prepared AST is not converted. Per-selection diagnostics are the same as the top-level `diagnostics` and are not repeated.

Each element of `aspects` of a `WeavePreview` has `aspect_index`, `registration_index`, `aspect_name`, `selected_count`, `applied_count` and `occurrences`. `applied_count` is the sum of the applied counts of the same Aspect's `matched` and `no_match` diagnostics. `summary` has the same `selected_count`, `applied_count` and `issue_count` as `summarize_diagnostics`, and `kinds` keyed by the kind name as a string. The AST is not converted, so check the generated code with `render_preview` or `preview.after`.

Each element of `plans` has `aspect_index`, `registration_index`, `aspect_name`, `occurrence_id`, `status` (such as `"planned"`) and `diagnostic`. Each element of `cflow_entries` has `aspect_index`, `registration_index`, `aspect_name`, `condition` (`"CFlow"` or `"CFlowBelow"`), `propagate_tasks`, `entry` (`id`, `path`, `kind`, `expression_type`, `location`), `status` (`"applied"` or `"rejected"`) and `diagnostic`. `diagnostic` is an index, counted from 1, into the same report's `diagnostics`. Both are `nothing` except for `"full"`.

`detail` is the preview's [saved fields](debugging.md#Saving-fewer-fields) mode: `"full"`, `"generated"` or `"summary"`. Items the preview does not store are `nothing`, and the fields themselves remain. `changed` is `nothing` for `"generated"` and `"summary"`. `aspects` is `nothing` for `"generated"`. For `"summary"`, `aspects` is built from `preview.summary.aspects`; each element has `aspect_index`, `registration_index`, `aspect_name`, `selected_count`, `applied_count` and `issue_count`, and `occurrences` is `nothing`. `selected_count` is the sum of the diagnostics' selection counts, not a number of occurrences. `summary` and `diagnostics` have the same values in every mode.

Aspect names are not stored in the results. For a `WeavePreview` and a diagnostics array, passing the Aspect array or configuration snapshot given to the preview or weave as the `aspects` keyword fills `aspect_name` from `aspect_index`. It is `nothing` for unnamed Aspects and when `aspects` is omitted. An `aspect_index` outside the given list raises `ArgumentError`.

## Fields added in version 2

Version 2 adds the following fields after the fields of version 1. The names, order and values of the version 1 fields do not change. Each value is the value the API in the table returns, converted to simple values by the rules above.

| Added to | Field | Content |
| :--- | :--- | :--- |
| The report of a `SelectionResult` | `included_files` | Each file of `included_files(result)` |
| The report of a `SelectionResult` | `outer_constraints` | Each constraint of `outer_constraints(result)` |
| The report of a support inspection | `included_files` | Each file of `included_files(report)` |
| The report of a support inspection | `detail` | `"full"` or `"counts"`. `"full"` for `SupportInspection` and `CompactSupportInspection`, `"counts"` for `CountSupportInspection` |
| Each element of `selections` | `guarded_count` | The number of occurrences that also depend on runtime conditions. Equal to `length(result.guarded)` and to `guarded_count` of a `CountSupportSelection`. `nothing` for a selection whose `selected_count` is `nothing` |
| Each element of `selections` | `outer_constraints` | The `outer_constraints` of the selection. `nothing` for a selection without a result and when `detail` is `"counts"` |
| The report of a `SourceSupportInspection` | `parsing` | The parsing stage. Like the other stages, it has `status` and `failure` |
| The report of a `SourceSupportInspection` | `incomplete` | `report.incomplete`. `true` for an unfinished source |
| The report of a `WeavePreview` | `introduction_constructors` | Each plan of `preview.introduction_constructors`. `nothing` when `detail` is not `"full"` |

| Value | Fields |
| :--- | :--- |
| File read | `path`, `from`, `line`, `mode` (`"static"` or `"runtime"`) |
| Outer constraint | `occurrence_id`, `position` (`Vector{Int}`), `outer` (such as `"@view"`, `"flatten"` or `"broadcast"`), `required` (the head name), `transformation` (`"wrap"`, `"flatten_call"` or `"collect_typed"`), `supported`, `message`, `remedy` (`nothing` at a supported position) |
| Introduction constructor | `registration_index`, `target` (the module path and struct name as an array of strings), `kind` (`"original_arity"` or `"introduced"`), `signature` (the signature syntax as a string), `calls` (the call syntax as a string, or `nothing`), `keys`, `guarded`, `status` (`"planned"`, `"planned_unchecked"` or `"omitted_source"`) |

The report of a `SourceSupportInspection` is the same as `report_data(report.support)` except for `parsing` and `incomplete`, and its `report` is `"support"`. When parsing fails, every later stage is `"not_run"`, so `status` is `"error"`. In the report of a `CountSupportInspection`, `selected_count` has the value of `occurrence_count` and `occurrences` is `nothing`. It differs from the default result for the same arguments only in `detail`, `occurrences` and `outer_constraints`.

The differences from version 1 are as follows.

- `schema_version` is `2`.
- The fields in the tables above are present.
- `CountSupportInspection` and `SourceSupportInspection` are accepted. In version 1 they raised a `MethodError`.

The result of `explain_selection` adds no field, so its `schema_version` stays `1`.

```julia
using AspectWeaver

input = :(y = Base.@view A[1:2])
pc = @PointcutReference(:A)
data = report_data(select_joinpoints(input, pc))
println(only(data.outer_constraints).outer)
support = report_data(inspect_support(input, [pc]; detail=:counts))
println((support.detail, only(support.selections).selected_count, isempty(support.included_files)))
source = report_data(inspect_support_source("f(", [pc]))
println((source.parsing.status, source.incomplete))
```

```text
@view
("counts", 1, true)
("error", true)
```

## Occurrences, locations and diagnostics

| Value | Fields |
| :--- | :--- |
| Occurrence | `id`, `path`, `kind`, `expression_type` (the type name as a string), `location`, `runtime_guarded` |
| Location | `file`, `line` (`nothing` when unknown), `position` (the array of child indices in `selection_input`), `attributes` |
| Diagnostic | `code` (the diagnostic kind), `aspect_index`, `aspect_name`, `selected_count`, `applied_count`, `advices`, `locations`, `message`, `exception_type` (`nothing` without an exception) |
| Failure | `stage`, `selector_index`, `exception_type`, `message`, `location` (`nothing` when unknown) |

For an occurrence whose `runtime_guarded` is `true`, whether the Advice actually runs is decided by runtime conditions. `id` and `position` mean the same as in [Selection and before-and-after comparison](debugging.md#Selection-and-before-and-after-comparison); do not use `id` as a stable ID across calls. `message` is a display string, and its content is not covered by the version number. The `backtrace` and `message_fallback` of a diagnostic are not included in version 2 reports: the frames and paths of a backtrace differ between environments, so reports of the same input could no longer be compared.

## Writing JSON

`report_json(io, result; aspects=nothing)` writes the value of `report_data(result; aspects)` to `io` as RFC 8259 JSON. `report_json(result; aspects=nothing)` returns the same JSON as a string. It uses no new dependency package and writes JSON on one line without whitespace or a trailing newline. When conversion fails, nothing is written to `io`.

```julia
using AspectWeaver

println(report_json(WeaveDiagnostic[]))
```

```text
{"schema_version":2,"report":"diagnostics","selection_scope":"static_candidates","runtime_validation":"not_run","summary":{"selected_count":0,"applied_count":0,"issue_count":0,"kinds":{}},"diagnostics":[]}
```

| Julia value | JSON |
| :--- | :--- |
| `nothing` | `null` |
| `Bool` | `true`, `false` |
| `Integer` | A decimal integer |
| Finite `Float16`, `Float32`, `Float64` | Julia's shortest form that reads back to the same value, with the exponent written as `e` (`1.0e-5`) |
| `NaN`, `Inf`, `-Inf` | `ArgumentError`, because JSON cannot represent them |
| String, Symbol | A string. `"` and `\` become `\"` and `\\`, the control characters U+0000 to U+001F become lowercase `\u00XX`, and all other characters, non-ASCII included, are written as UTF-8. A string that is not valid UTF-8 is an `ArgumentError` |
| NamedTuple | An object, keeping the field order |
| `AbstractDict` | An object. Keys must be strings or Symbols and are written in the order of their strings. Keys that become the same string are an `ArgumentError` |
| Vector, Tuple | An array |
| Any other value | `ArgumentError` |

The value of `report_data` uses only integers, strings and `Dict{String, Int}`, so floating-point numbers and values that raise an error do not occur. The key order is fixed by the NamedTuple order and the sorted `kinds` keys, so the same result gives the same string.
