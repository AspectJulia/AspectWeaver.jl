# Inspecting selection and generated code

[日本語](../ja/debugging.md)

This page collects the APIs to use when the result of weaving differs from what you expected, or when you want to check the targets before attaching Advice. Choose the API by what you want to know. Each code block runs on its own.

| What you want to know | API | See |
| :--- | :--- | :--- |
| Which positions a Pointcut selects | `select_joinpoints` | [Selection and before-and-after comparison](#Selection-and-before-and-after-comparison) |
| How the AST changes by weaving | `preview_weave`, `render_preview` | [Selection and before-and-after comparison](#Selection-and-before-and-after-comparison), [Displaying the generated AST](#Displaying-the-generated-AST) |
| Why a position is or is not selected | `explain_selection` | [Finding why an occurrence is or is not selected](#Finding-why-an-occurrence-is-or-is-not-selected) |
| Whether weaving changed the behavior | `compare_woven`, `assert_woven_matches` | [Comparing the behavior of the original and woven code](#Comparing-the-behavior-of-the-original-and-woven-code) |
| Pointcut candidates that fit the expressions you want to select | `suggest_pointcuts` | [Getting Pointcut candidates from marked expressions](suggestions.md) |
| Turning results into values for CI and editors | `report_data`, `report_json` | [Converting to data for CI and editors](report-data.md) |
| The registered Aspect list and configuration | `inspect_aspects` | [Inspecting and changing the configuration](aspect-configuration.md) |
| Which stage fails on unsupported syntax | `inspect_support` | [Inspecting partial support and reusing prepared input](inspection.md) |

These APIs are available through `using AspectWeaver`. For the namespaces where they are defined, see [Module structure](modules.md). The inspection APIs may also run input preprocessing and generators. The differences between the APIs are in [What the inspection APIs run](#What-the-inspection-APIs-run).

## Selection and before-and-after comparison

This example selects one call to `identity` and weaves Before Advice into it.

```julia
using AspectWeaver

input = :(identity(1))
pc = PC(:call_function; pattern=:identity)
selection = select_joinpoints(input, pc)
@assert length(selection.occurrences) == 1

aspect = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)); name=:trace)
records = WeaveDiagnostic[]
preview = preview_weave(input, [aspect]; sym_prefix=:example, diagnostics=records)
@assert preview.summary.selected_count == 1
@assert preview.summary.applied_count == 1
@assert preview.summary.issue_count == 0
@assert summarize_diagnostics(records) == preview.summary
println(render_preview(preview))
```

```text
Changed; generators ran during preview; program bodies were not evaluated.
selection_scope=static_candidates; runtime_validation=not_run
Per-aspect occurrences: selected=1, applied=1, issues=0
aspect 1 (registration 1), occurrence 1 call /call[@name='identity'][@argc='1'] at unknown source:? position (1,); runtime_guarded=false; plan=planned
Before introductions (AST display):
$(Expr(:toplevel, :(identity(1))))
Generated (AST display):
$(Expr(:toplevel, :(((()->begin
          $(Expr(:meta, :inline))
          nothing
      end))()), :(identity(1))))
```

`select_joinpoints` takes a `Pointcut`. To use a saved string, read it back first with `parse_pointcut(text)`. The base directory for includes is specified with `dir` (default `pwd()`).

Each element of `selection.occurrences` has the following information.

| Field | How to read it |
| :--- | :--- |
| `id` | Number identifying the occurrence within one structural index. Do not use it as a stable ID across separate calls |
| `path` | Display path for reading the XML structure. Not a unique XPath |
| `kind` / `expression_type` | Kind of XML element / classification type of the corresponding syntax |
| `location.position` | Tuple of child indices within `selection.selection_input`. Traverse it skipping internal metadata |
| `location.file` / `location.line` | Original file and line. `nothing` when the information is unavailable |

Separate occurrences in the XML that correspond to the same AST location each remain in the result. Removing duplicates by `path` or `position` loses selection counts.

`preview_weave` performs one actual weave and saves the following stages.

| Field | Saved AST or result |
| :--- | :--- |
| `rawinput` | Copy of the original AST passed to the call |
| `before` | Normalized AST before Introductions are applied |
| `selection_input` | AST after Introductions and before Advice. The reference for selection locations within the preview |
| `after` | Actual weaving result |
| `selections` | Selection results per Aspect. Has `aspect_index`, `registration_index` in the original list, and `occurrences` |
| `plans` | The application plan (`OccurrencePlan`) of each occurrence an Aspect selected, in weave order |
| `cflow_entries` | The instrumentation added at `CFlow` and `CFlowBelow` entries (`CFlowEntryPlan`) |
| `introduction_constructors` | The constructors that introductions will place after the structs they selected (`IntroductionConstructorPlan`), in placement order |

`preview.changed` is the result of comparing the whole `before` and `after` ASTs once. It does not compare per Aspect or per selection, and because `before` precedes Introductions, changes made by Introductions are included. It is not a value representing a textual diff of the original code.

The comparison is structural equality, not identity: it compares each Expr's `head` and its arguments in order. Line-number metadata (`LineNumberNode` and `:line` expressions) among the arguments of `:block` and `:quote` and among the top-level arguments is ignored; a `LineNumberNode` in other positions, such as a `macrocall` argument, is compared. Symbols are compared by name, and gensyms or renamed variables are not treated as equal, so Advice that inserts a gensym makes the value `true`. A `QuoteNode` is compared by content, and a quoted expression is compared including its line-number metadata. On every Julia version, values other than Expr and `QuoteNode` are equal when they have the same type and `isequal` is true. Therefore replacing the literal `1` with `1.0` gives `true`. A mutable value embedded in the AST, such as an array, is equal to its copy in `before` when the contents are the same, so without Aspects the value is `false`.

`changed` is separate from the applied count. Without matching Advice it is `false`. A Before Advice whose body is only `nothing` still weaves a call, so it gives `true`. A Rewrite that returns the original expression or a copy of it gives `false` at a statement position. At positions such as a call argument, weave wraps the replacement in `begin` blocks, so returning the same expression still gives `true`.

Because methods generated by Introductions can also be selected by Advice, use `selection_input`, not `before`, to investigate locations.

Preview locations are followed within `preview.selection_input`. With Introductions, they can differ from the locations obtained by passing `preview.selection_input` to `select_joinpoints` again. Weave keeps the number of top-level statements equal to that of the original AST after applying Introductions. A statement that received introduced methods therefore becomes one `begin` block holding the original statement and the introduced definitions, and stays a single top-level element of `selection_input`. The value of that block is the value of the last introduced definition (the function for a method, the type for a constructor), not the `nothing` of a plain struct statement; when that statement is the last expression of `include_weaved` or `@weave`, that value is returned. `select_joinpoints`, on the other hand, expands top-level `begin` blocks during preparation, so the indices inside that block and of the statements after it shift. Each location is correct within the `selection_input` of its own result. Follow reselected locations in the `selection_input` of the reselected result.

```julia
using AspectWeaver

intro = Introduction(PC(:struct; pattern=:Widget),
    _ -> :(payload(x::Widget) = identity(x.value)))
pc = PC(:call_function; pattern=:identity)
aspect = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))
preview = preview_weave(:(struct Widget; value::Int; end), [aspect];
    introductions=[intro])
reselected = select_joinpoints(preview.selection_input, pc)
shown = only(only(preview.selections).occurrences).location.position
again = only(reselected.occurrences).location.position
@assert Meta.isexpr(only(preview.selection_input.args), :block)
@assert length(reselected.selection_input.args) == 2
println((shown, again))
```

```text
((1, 2, 2, 2), (2, 2, 2))
```

`preview.summary` is a summary of this call's `diagnostics` and has `selected_count`, `applied_count`, `issue_count` and `kinds`, the counts per kind. If several Aspects select the same location, each selection is counted. `issue_count` is the number of other diagnostic records, not the number of deduplicated locations.

Each element of `plans` has `aspect_index`, `registration_index`, `occurrence_id`, `status` and `diagnostic`. `occurrence_id` is the `id` of the occurrence in `selections`. `status` is one of the following, and `diagnostic` is the index in `preview.diagnostics` of the record explaining a skip (`nothing` when no record explains it).

| `status` | Meaning |
| :--- | :--- |
| `:planned` | The Aspect's Advice is placed there |
| `:skipped_unsupported` | The occurrence does not accept the Advice and is skipped. `diagnostic` points to the `unsupported` record |
| `:skipped_inactive` | An Aspect without Advice leaves unchanged a position whose syntax shape a macro or generator requires. There is no record |
| `:skipped_generated` | Advice on that `@generated` function was rejected, so the function takes no Advice at all. `diagnostic` points to the rejection record |

Per Aspect, the number of `:planned` entries equals the `applied_count` of its `matched`/`no_match` record, and the number of entries equals its `selected_count`. The meanings of `selected_count` and `applied_count` do not change.

Each element of `cflow_entries` is one entry of a `CFlow` or `CFlowBelow` condition of an Aspect and has `aspect_index`, `registration_index`, `condition` (`:CFlow` or `:CFlowBelow`), `propagate_tasks` (the condition's Task propagation setting), `entry` (the entry occurrence, whose `location` has the file, line and AST position), `status` (`:applied` or `:rejected`) and `diagnostic` (the index of the record giving the rejection reason, or `nothing`). Entries are listed apart from Advice selection and are not counted in `selected_count` or `applied_count`.

```julia
using AspectWeaver

input = Meta.parseall("entry() = target(1)\nidentity.([1])\ntarget(2)"; filename="app.jl")
target = PC(:call_function; pattern=:target)
before = @AdviceBefore(jp -> :(() -> nothing))
propagate = isdefined(Base, :ScopedValues)
aspects = [
    Aspect(target & CFlow(PC(:execution_function; pattern=:entry)), before),
    Aspect(target & CFlowBelow(PC(:call_function; pattern=:identity); propagate_tasks=propagate), before),
]
preview = preview_weave(input, aspects; strict=false, call_scope=:complete)
@assert all(plan -> plan.status === :planned, preview.plans)
applied, rejected = preview.cflow_entries
@assert applied.condition === :CFlow && applied.status === :applied
@assert applied.entry.location.line == 1
@assert rejected.condition === :CFlowBelow && rejected.propagate_tasks == propagate
@assert rejected.status === :rejected
println(preview.diagnostics[rejected.diagnostic].message)
```

```text
ArgumentError: Unsupported syntax at app.jl:2, AST position (4,): ArgumentError: Control-flow entries and dynamic guards do not support broadcast calls
```

Each element of `introduction_constructors` is one constructor that passed the checks of the introductions. The preview does not change how introductions are computed; it records what the weave decided. When a collision is found, the preview throws the same `ArgumentError` as the weave and returns no list. Methods other than constructors that a generator returned are not listed. Original-arity constructors are created when fields are introduced into a struct without inner constructors (see [Introducing supertypes and fields](introductions.md#Introducing-supertypes-and-fields)). Each element has the following fields.

| Field | Content |
| :--- | :--- |
| `registration_index` | The position of the Introduction in `introductions`. For an original-arity constructor, the position of the first Introduction that introduced a field |
| `target` | A tuple of the path of the modules containing the struct and the struct name (for example `(:M, :S)`) |
| `kind` | `:original_arity` (a constructor that takes the original number of fields and fills the defaults of the introduced fields) or `:introduced` (a constructor a generator returned) |
| `signature` | The syntax of the signature to be generated, with `where` and the return type annotation. An original-arity constructor uses the field types written in the source |
| `calls` | The call of the constructor taking every field that an original-arity constructor makes (for example `:(S(x, y))`); `nothing` for `:introduced` |
| `keys` | The strings of the keys compared to detect collisions, one per created method |
| `guarded` | When `true`, the emitted definition is evaluated after the struct definition and reads the field types and type parameter bounds from the defined struct, so the emitted AST is not `signature` itself |
| `status` | One of the values in the next table |

| `status` | Meaning |
| :--- | :--- |
| `:planned` | Emitted, after checking for collisions with source methods and with the methods of earlier introductions |
| `:planned_unchecked` | Emitted without the check, because no collision key can be made from the syntax of a field type. `keys` is empty |
| `:omitted_source` | Not emitted, because a source method with the same key replaces the automatic constructor |

```julia
using AspectWeaver

source = quote
    struct Point
        x::Int
    end
    struct Label
        text
    end
    Label(text) = Label(text, :none)
end
fields = Introduction(PC(:struct), _ -> IntroducedField(:(tag::Symbol = :none)))
parse_point = Introduction(PC(:struct; pattern=:Point),
    _ -> :(Point(s::String) = Point(parse(Int, s))))
preview = preview_weave(source; introductions=[fields, parse_point])
untyped, typed, parsed, omitted = preview.introduction_constructors
@assert untyped.kind === :original_arity && untyped.calls == :(Point(x, tag))
@assert typed.signature == :(Point(x::Int)) && typed.guarded
@assert parsed.kind === :introduced && parsed.registration_index == 2
@assert omitted.target == (:Label,) && omitted.status === :omitted_source
text = render_preview(preview)
println(join(filter(startswith("introduction constructor"), split(text, '\n')), '\n'))
```

```text
introduction constructor (registration 1) for Point: original_arity Point(x); calls Point(x, tag); planned; guarded=false
introduction constructor (registration 1) for Point: original_arity Point(x::Int); calls Point(x, tag); planned; guarded=true
introduction constructor (registration 2) for Point: introduced Point(s::String); planned; guarded=false
introduction constructor (registration 1) for Label: original_arity Label(text); calls Label(text, tag); omitted_source; guarded=false
```

This call's records are appended exactly once to an external `diagnostics` array, on success and on failure alike. Existing records are kept and are not included in the preview summary. To re-summarize a saved array, use `summarize_diagnostics(records)`.

### Saving fewer fields

The `detail` keyword selects which fields the preview builds and saves. The default is `:full`, which saves every field above. Every mode weaves exactly once. The number and order of generator calls, the records appended to an external `diagnostics` array, and the separation of an `InspectionContext` cache from the results do not depend on the mode.

| `detail` | Saved fields | Fields that are `nothing` |
| :--- | :--- | :--- |
| `:full` | All | None |
| `:generated` | `after`, `diagnostics`, `summary` | `rawinput`, `before`, `selection_input`, `selections`, `changed`, `plans`, `cflow_entries`, `introduction_constructors` |
| `:summary` | `diagnostics`, and a `summary` with per-Aspect counts added | The fields of `:generated` and `after` |

Fields that are `nothing` are never built. Skipping the copies of the original AST and of the ASTs before and after Introductions, the occurrence lists and the `changed` comparison reduces time and allocation. `diagnostics` is built by the weave itself, so every mode saves it.

In `:summary`, `summary` has the same `selected_count`, `applied_count`, `issue_count` and `kinds` as in `:full`, plus `aspects`. `aspects` is a vector of NamedTuples in Aspect order, each with `aspect_index`, `registration_index`, `selected_count`, `applied_count` and `issue_count`. Diagnostics not tied to an Aspect are counted only in the overall counts.

A `:generated` preview can be displayed by `render_preview` only with `view=:generated`, which becomes its default. Passing `view=:comparison` raises an `ArgumentError`. A `:summary` preview has no AST, so `render_preview` raises an `ArgumentError`. The `text/plain` display, as in the REPL, shows the generated AST for `:generated` and the overall and per-Aspect counts for `:summary`.

The type parameters of `WeavePreview` record the types of the saved fields. With a constant `detail`, the default `:full` included, the return type is inferred as one concrete type. In `:full`, the field types are `Expr`, `Vector{AspectSelection}` and `Bool` as before. `plans`, `cflow_entries` and `introduction_constructors` are not type parameters; they are Vectors in `:full` and `nothing` otherwise. Any value other than `:full`, `:generated` or `:summary` raises an `ArgumentError` before preprocessing or any generator runs.

```julia
using AspectWeaver

calls = Ref(0)
pc = PC(:call_function; pattern=:identity)
aspect = Aspect(pc, @AdviceBefore(jp -> (calls[] += 1; :(() -> nothing))))
input = :(identity(identity(1)))

full = preview_weave(input, [aspect])
generated = preview_weave(input, [aspect]; detail=:generated)
counts = preview_weave(input, [aspect]; detail=:summary)
@assert calls[] == 3 * 2
@assert generated.before === nothing && generated.selections === nothing
@assert occursin("Generated", render_preview(generated))
@assert counts.after === nothing
@assert counts.summary.selected_count == full.summary.selected_count == 2
@assert only(counts.summary.aspects).applied_count == 2
show(stdout, MIME"text/plain"(), counts)
```

```text
Per-aspect occurrences: selected=2, applied=2, issues=0
aspect 1 (registration 1): selected=2, applied=2, issues=0
```

### Comparing two previews

`diff_previews(old, new)` compares two saved previews and returns how the selections and diagnostics changed between them. It does not rerun the weave or generators and does not evaluate any AST. It does not diff the structure of the generated AST; to compare generated ASTs, use the output of `render_preview` or `preview.after`.

```julia
using AspectWeaver

trace = Aspect(PC(:call_function; pattern=:identity), @AdviceBefore(jp -> :(() -> nothing)); name=:trace)
old = preview_weave(Meta.parseall("identity(1)\nsave(2)"; filename="app.jl"), [trace])
new = preview_weave(Meta.parseall("identity(1)\nidentity(2)"; filename="app.jl"), [trace])
@assert !diff_previews(old, old).changed

changes = diff_previews(old, new)
@assert changes.changed
row = only(changes.aspects)
@assert row.registration_index == 1
println(row.selected)
println(only(changes.newly_selected))
@assert isempty(changes.no_longer_selected) && isempty(changes.unmatched)
@assert isempty(changes.new_diagnostics)

counts = preview_weave(Meta.parseall("identity(1)\nidentity(2)"; filename="app.jl"), [trace]; detail=:summary)
reduced = diff_previews(old, counts)
@assert !reduced.locations_compared && reduced.newly_selected === nothing
@assert only(reduced.aspects).selected.delta == 1
```

```text
(old = 1, new = 2, delta = 1)
(registration_index = 1, kind = "call", file = "app.jl", line = 2, position = [4])
```

The result consists of the same simple values as `report_data` (NamedTuples, Vectors, `String`, `Int`, `Bool` and `nothing`).

| Field | Contents |
| :--- | :--- |
| `old_detail` / `new_detail` | The `detail` of each preview (`"full"` or `"summary"`) |
| `locations_compared` | `true` when both are `detail=:full` and selected locations were compared |
| `changed` | `false` only when every count change is 0 and every list is empty |
| `summary` | Changes (new − old) of the overall `selected_count`, `applied_count` and `issue_count` |
| `aspects` | Aspects whose counts changed or that exist on only one side. Each element has `registration_index`, `old_aspect_index`, `new_aspect_index` and `(old, new, delta)` for `selected`, `applied` and `issues` |
| `newly_selected` / `no_longer_selected` | Locations newly selected / no longer selected. Each element has `registration_index`, `kind`, `file`, `line` and `position` |
| `unmatched` | Locations that cannot be matched one-to-one. The fields above plus `old_count` and `new_count` |
| `new_diagnostics` / `resolved_diagnostics` | Diagnostics that newly appear / no longer appear. Only diagnostics other than `matched` and `no_match` are compared; each element has `code`, `registration_index`, `advices`, `locations`, `message` and `exception_type` |

Aspects are matched by `registration_index`. This is the index in the original Aspect list or configuration snapshot and is kept when `filter_aspects` or `reorder_aspects` changes the list. For an Aspect present on only one side, the missing side has `aspect_index` `nothing` and counts of 0. Previews do not store Aspect names, so names are not used for matching. Two previews that register different Aspects at the same index are compared as the same Aspect.

Occurrence `id`s are valid only within one inspection, so they are not used for comparison. Two selected locations are the same when `registration_index`, `kind`, `file`, `line` and the AST `position` are all equal. Inserting a line before an expression changes its line and AST position, so the same expression appears as a pair of a location no longer selected and a newly selected location. When distinct XML occurrences correspond to the same AST position, the same location appears more than once. If a location appears two or more times on one side and its count differs between the two previews, which occurrences correspond cannot be decided, so `unmatched` lists it with both counts. Equal counts count as no change.

Two diagnostics are the same when all of the fields above are equal. Identical diagnostics are compared by count: the extra copies go to `new_diagnostics` and the missing copies to `resolved_diagnostics`. Gensym names and the like in `message` are not normalized.

Per-Aspect counts are taken from the diagnostics, so `detail=:summary` previews can also be compared. If either side is `:summary`, there are no occurrences and locations are not compared; `newly_selected`, `no_longer_selected` and `unmatched` are `nothing`. A `detail=:generated` preview does not store the Aspects' `registration_index`, so passing one on either side throws `ArgumentError`.

### Listing locations where several Aspects overlap

`selection_overlap_report(preview)` reads a `detail=:full` preview and lists the occurrences at which two or more different Aspects that have Advice are planned. It is meant for checking, before review, whether Advice from several Aspects lands on the same expression.

The work is split in two. `preview_weave`, which creates the preview, runs the Advice and Introduction generators as before. `selection_overlap_report` only reads the stored `selections`, `plans` and `diagnostics`: it does not weave, select, run a generator or evaluate an AST. It does not change the preview either, so calling it any number of times does not increase the generator run count.

```julia
using AspectWeaver

calls = Ref(0)
advice = @AdviceBefore(jp -> (calls[] += 1; :(() -> nothing)))
pc = PC(:call_function; pattern=:identity)
audit = Aspect(pc, advice; name=:audit)
trace = Aspect(pc, advice; name=:trace)
note = Aspect(pc, @AdviceNothing(); name=:note)
input = Meta.parseall("identity(1)"; filename="app.jl")

preview = preview_weave(input, [audit, trace, note])
generated = calls[]
row = only(selection_overlap_report(preview))
@assert calls[] == generated
println((row.kind, row.file, row.line))
for member in row.members
    println((member.aspect_index, member.registration_index, member.runtime_guarded))
end

reversed = preview_weave(input, [audit, trace, note]; precedence=[:trace => :audit])
println([m.registration_index for m in only(selection_overlap_report(reversed)).members])
```

```text
(:call, "app.jl", 1)
(1, 1, false)
(2, 2, false)
[2, 1]
```

The result is a `Vector` of `SelectionOverlapRow`, empty when nothing overlaps. Each row has these fields.

| Field | Content |
| :--- | :--- |
| `occurrence_id` | The occurrence `id`, valid only within the preview |
| `kind` / `expression_type` | The occurrence kind and the expression type |
| `file` / `line` / `position` | The location. `file` and `line` are `nothing` when unknown; `position` is the AST position tuple |
| `members` | A `Vector` of `SelectionOverlapMember`, one per Aspect that places Advice there; always two or more |

A `SelectionOverlapMember` has `aspect_index`, `registration_index`, `plan_index` and `runtime_guarded`. `plan_index` is the index in `preview.plans` of that Aspect's first plan at the occurrence. `runtime_guarded` is `true` when that Aspect's own selection lists the occurrence as depending on runtime conditions. It is decided per Aspect, so members of one row can differ.

What is counted:

- Only plans whose final status is `:planned` count. Plans with `:skipped_unsupported`, `:skipped_inactive` or `:skipped_generated` do not. A plan withdrawn by the rejection of a `@generated` function carries `:skipped_generated` or `:skipped_unsupported`, so it is not counted either.
- Only an Aspect whose saved `:matched` diagnostic lists Advice counts. An `@AdviceNothing()` Aspect does not count even though its plan is `:planned`; `note` in the example is not a member.
- Several plans of one Aspect at one occurrence make one member.
- Distinct XML occurrences that correspond to the same AST position give separate rows with different `occurrence_id` values.
- Rows follow the first `:planned` plan, in `preview.plans`, of an Aspect that has Advice at the occurrence, not the first appearance of the occurrence there, and not `occurrence_id`. Members follow each Aspect's first plan, which is the resolved precedence order, highest first; they are never sorted by `registration_index`. With `precedence`, the `registration_index` values come out as `[2, 1]`, as in the example. `registration_index` keeps the original registration number, gaps included.

The list is a static selection result and says nothing about overlap at run time. A `runtime_guarded` member may not apply when its runtime condition is not met. The result does not show that the Advice runs together, the order of the Advice phases, interference between Advice, vulnerabilities or sandboxing. Use it as a hint for which locations to check in review. A preview does not store Aspect names, so none are included.

A `detail=:generated` or `detail=:summary` preview does not store `selections` and `plans`, so it throws `ArgumentError`. So does a preview that was built or edited by hand so that `selections`, `plans` and `diagnostics` contradict each other, for example when a planned Aspect has no selection or `:matched` diagnostic, when a planned occurrence is not in that Aspect's selection, or when `registration_index` differs between the selection and the plan.

### Generator execution and exceptions

Preview runs the Advice and Introduction generators ([What the inspection APIs run](#What-the-inspection-APIs-run)). Even with `strict=false`, the following and similar are thrown:

- a call whose callee evaluation order cannot be preserved
- Pointcut parse errors
- failures in preprocessing or file reading
- exceptions from custom generators

A failed `preview_weave` call returns no `WeavePreview`. To examine the results up to the failure, call `try_preview_weave` with the same arguments. On success it returns the same `WeavePreview` as `preview_weave`; on failure it returns a `PreviewFailure` instead of throwing. `preview_weave` itself is unchanged and throws the same exception. `try_preview_weave` still throws an `InterruptException`.

| Field | Content |
| :--- | :--- |
| `stage` | The step that failed: `:input` (argument checks), `:preprocess` (normalization and reading includes), `:introduction` (applying Introductions), `:selection` (selecting an Aspect's Pointcut and checking the expected match counts) or `:weave` (after the selection input was made: placing and generating Advice and emitting code) |
| `exception` / `backtrace` | The exception `preview_weave` throws, and its `catch_backtrace()` |
| `rawinput` | A copy of the original AST passed to the call |
| `before` | The normalized AST, or `nothing` if preprocessing did not finish |
| `selection_input` | The AST after Introductions, or `nothing` if applying Introductions did not finish |
| `selections` / `plans` / `cflow_entries` / `introduction_constructors` | The selection results, application plans, CFlow entries and constructors recorded up to the failure, with the same types as in `WeavePreview`. Withdrawals of plans that are made only when the weave runs to the end are not applied |
| `diagnostics` | The diagnostics up to the failure, including the record of the failure. As with `WeavePreview.diagnostics`, records already in the `diagnostics` keyword array are not included |

With `detail=:generated` and `detail=:summary`, only `stage`, `exception`, `backtrace` and `diagnostics` are saved, and the other fields are `nothing`. When the call fails before the weave starts, as with an invalid `detail` value or keyword, `stage` is `:input`, the ASTs and lists are `nothing`, and `diagnostics` is empty.

```julia
using AspectWeaver

input = Meta.parseall("identity(1)
identity(2)"; filename="failing.jl")
pc = PC(:call_function; pattern=:identity)
traced = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))
broken = Aspect(pc, @AdviceBefore(jp -> error("generator failed")))

failure = try_preview_weave(input, [traced, broken]; strict=false)
@assert failure isa PreviewFailure
@assert failure.stage === :weave
@assert failure.exception isa ErrorException
@assert length(failure.selections) == 2
@assert last(failure.diagnostics).exception === failure.exception
@assert try_preview_weave(input, [traced]) isa WeavePreview
```

The diagnostics up to the failure are still added to the external `diagnostics` array as before. For the kinds of diagnostics and how they differ from exceptions, see [Diagnosing weave results](diagnostics.md).

`preview_weave` also defaults to `call_scope=:fragment`, and accepts `call_scope=:complete` whether it is given an AST, a configuration snapshot, a bundle or an `InspectionContext`. The selection APIs return candidates without checking the surrounding bindings, but a preview needs the conditions of [Call Advice input scope](weave.md#Call-Advice-input-scope). Do not specify `:complete` merely because selection succeeded.

## Finding why an occurrence is or is not selected

`explain_selection(context, pointcut; occurrence=nothing)` returns why each occurrence of an [`InspectionContext`](inspection.md#Reusing-prepared-input) is or is not selected by a Pointcut. Pass as `occurrence` an occurrence, or its `id`, from a `select_joinpoints` or `suggest_pointcuts` result on the same context. Without it, every occurrence is explained in id order. An occurrence from another context is explained as the occurrence of this context with the same `id`, position and kind when there is one, and raises `ArgumentError` otherwise. Reads without an index, short-circuit and chained comparison expressions and argument default values are occurrences only of an index built for a Pointcut that selects them, and their ids depend on that index. Such an occurrence is found by its position and kind; when the index of the given Pointcut does not hold it, its row has `selected` and `explained` set to `false`. When the input holds more than one of these three sorts, a numeric `id` cannot tell them apart and raises `ArgumentError`; pass the occurrence itself. It uses the context's preprocessing result, runs no generator and evaluates no program body.

The following example uses a Pointcut that selects only the one-argument `save_order` call inside module `Shop`, and checks why the other calls are not selected.

```julia
using AspectWeaver

input = quote
    module Shop
    save_order(order)
    save_order(order, retries)
    end
    save_order(draft)
end
context = prepare_inspection_context(input)
pc = PC(:call_function; pattern=:save_order, argc=1) & WithinModule((:Shop,))
selection = select_joinpoints(context, pc)
@assert length(selection.occurrences) == 1

result = explain_selection(context, pc)
calls = filter(row -> row.kind == "call", result.occurrences)
@assert [row.selected for row in calls] == [true, false, false]
for row in calls
    println(row.id, " ", row.path, ": ", row.reason)
end

row = only(explain_selection(context, pc; occurrence=calls[2].id).occurrences)
for check in only(row.explanation.parts).checks
    println(check)
end
```

```text
2 /module[@name='Shop']/call[@name='save_order'][@argc='1']: selected
3 /module[@name='Shop']/call[@name='save_order'][@argc='2']: not selected: argc expected 1, found 2
4 /call[@name='save_order'][@argc='1']: not selected: no enclosing occurrence is selected by the Within scope (PC(:module; pattern=nothing, notbare=true, file="", line=0) & ModulePath((:Shop,)))
(check = "kind", status = "passed", expected = "FunctionCallNode", actual = "FunctionCallNode")
(check = "name", status = "passed", expected = "== save_order", actual = "save_order")
(check = "argc", status = "failed", expected = 1, actual = 2)
```

Each occurrence's `selected` always agrees with whether `select_joinpoints(context, pointcut)` on the same context selects it. The `matched` of each part of `|`, `&` and conditioned Pointcuts is also the selector's result for that part's Pointcut. The explanation checks names, argument counts, argument conditions, tags and so on with the same predicates as the selector, and gives no reason where those checks do not reproduce the selector's result.

Like `report_data`, the result consists only of NamedTuples, Vectors, Strings, numbers, Bools and `nothing`. It has `schema_version`, `report="selection_explanation"`, `pointcut`, `selected_count`, `occurrence_count` and `occurrences`. Each element of `occurrences` has the items of a `report_data` occurrence and the following items.

| Item | How to read it |
| :--- | :--- |
| `selected` | Whether the selector selects this occurrence |
| `explained` | Whether the reasons of all parts could be given |
| `reason` | One sentence on why it is not selected; `"selected"` when it is |
| `explanation` | The explanation, following the structure of the Pointcut |

`explanation` and each element of its `parts` have `pointcut` (the display form), `form`, `matched`, `explained`, `branch`, `checks`, `parts` and `note`. `form` is `"leaf"` for a single Pointcut, `"union"` for `|`, `"intersection"` for `&` between Pointcuts, `"except"` for `Except`, `"filtered"` for a conditioned Pointcut and `"custom"` for a Pointcut without an explanation. For `union`, `intersection` and `except`, `branch` gives the side that matched: `"left"`, `"right"`, `"both"` or `"none"`. For `except` the left side is `base` and the right side is `exclude`; an occurrence that `base` selects and `exclude` removes is `"both"`, and its reason is `not selected: excluded by` followed by the display form of `exclude`. The `parts` of `filtered` holds the one Pointcut without the conditions.

Each element of `checks` has `check`, `status`, `expected` and `actual`. A leaf checks `kind` (the syntax classification type of the occurrence), `name`, `argc`, `argument_count`, `arguments`, the first failing argument condition such as `argument 2 type`, `type`, `ref`, `op`, `iterc`, `syntax`, `notbare` and `mutable`. A `filtered` part lists one per condition. The `actual` of `Within` is the `id` of the nearest enclosing occurrence that satisfies it. The `expected` of `InSourceFile` is the condition's path and its `actual` the occurrence's recorded file after `normpath`, or `nothing` when the file is unknown or relative (such as `"none"`). The `expected` of `AtSource` is `path:3-5` (`path:3` for one line), and its `actual` shows the recorded file and representative line as `file:4`, writing an unknown part as `nothing`. These two values tell whether the file differs, the file is unknown or relative (`nothing:4`), the line is outside the range, or the line is unknown (`file:nothing`). The `expected` of `HasKeyword` shows the keyword's name and the given fields as `timeout; type = Real, hasdefault = true`. Its `actual` shows every field of the declaration that the selector compares as `timeout; type = nothing, hasdefault = false, variadic = false` (an unannotated type is `nothing`), choosing a declaration that satisfies the condition when there is one and otherwise the declaration of that name. It is `nothing` when no keyword of that name is declared (a positional parameter, a prefix of the name, or an occurrence that is not a function definition). These two values tell whether the type, the default or the vararg mark differs. The `expected` of `HasWhereUpperBound` shows the required bound as `<: Real` (`T <: Real` with a `parameter`). Its `actual` lists the upper bounds written on the method's own `where` in source order as `S <: Vector{T}, T <: Real`, and is `nothing` when none is written (`where T`, a lower bound only, a `where` inside an argument type, or an occurrence that is not a function definition). The `expected` of `ReferenceKind` is the required kind (`index` or `field`), and its `actual` is the kind of the last operation of the reference read (the outermost step of the chain): `field` for `a[1].g`, and `index` for `a.f[1]` and `r[]`. It is `nothing` for an occurrence that is not a reference read (such as an assignment). A leaf of `PC(:default_argument)` checks `kind` (`DefaultArgumentNode`) and, for each given field, `owner`, `parameter`, `keyword` and `position`. The `expected` of `owner` and `parameter` is written as for `name`, `== build` or `contains "b"`. Their `actual` is the function name as the definition writes it (including a qualified name such as `Base.show`) and the parameter name. For a parameter without a name (`f(::Int = 1)`), the `actual` of `parameter` is `nothing`, which only the empty String `""` matches. The `expected` of `keyword` and `position` is the given value, and their `actual` is the declaration's value. `keyword` is `true` for a keyword argument, and `position` is the 1-based number among the positional, or among the keyword, declarations. Besides `"passed"` and `"failed"`, `status` is `"runtime"` for `RuntimeIf`, `RuntimeArgs`, `RuntimeTarget`, `CFlow` and `CFlowBelow`, which are decided at run time. Static selection treats these conditions as satisfied. `PointcutXPath`, custom Pointcuts and custom conditions cannot be explained, so they give `explained=false` and a `note`. Even then, `matched` is the selector's result.

When argument conditions that include an unnamed keyword condition (such as `KAAny(nothing)`) do not match, `checks` lists one check for each keyword condition that could not be placed on a declaration, not only the first failing condition. When exactly one declaration is compared, the check names the failing field, such as `argument 2 type`; a named condition with no declaration of its name gives `argument 2 name` with `actual` `nothing`. When the compared declaration is not unique, the check is `argument 1 keyword`, with the condition as `expected` and the compared declarations as `actual` (`nothing` when there are none). When a declaration that accepts the condition was taken by another condition, `actual` is that declaration followed by `taken by argument 1`, the number of the condition that took it. For a declaration without a name (such as `f(::Int)`), the `actual` of `name` is `nothing`, not the empty name.

## Displaying the generated AST

From the `preview` of the previous section, output only the generated result to a string or an IO.

```julia
using AspectWeaver

input = :(identity(1))
pc = PC(:call_function; pattern=:identity)
selection = select_joinpoints(input, pc)
@assert length(selection.occurrences) == 1

aspect = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)); name=:trace)
records = WeaveDiagnostic[]
preview = preview_weave(input, [aspect]; sym_prefix=:example, diagnostics=records)
@assert preview.summary.selected_count == 1
@assert preview.summary.applied_count == 1
@assert preview.summary.issue_count == 0
@assert summarize_diagnostics(records) == preview.summary

generated = render_preview(preview; view=:generated)
@assert occursin("Generated", generated)
println(generated)

buffer = IOBuffer()
render_preview(buffer, preview; view=:comparison, linenumbers=true)
@assert !isempty(String(take!(buffer)))
```

```text
Generated (AST display):
$(Expr(:toplevel, :(((()->begin
          $(Expr(:meta, :inline))
          nothing
      end))()), :(identity(1))))
```

`view=:comparison` shows, with labels, the AST before Introductions and after generation, the positions of the selected locations with their application plan (`plan=`), the CFlow entries (lines starting with `cflow entry`), the constructors introductions will place (lines starting with `introduction constructor`), and diagnostic issues. `view=:generated` shows only the generated AST. Line numbers are hidden by default and shown with `linenumbers=true`. `text/plain` display, such as in the REPL, also uses the comparison format.

With many occurrences, the `limit` keyword bounds the rows shown. The occurrence, CFlow entry, introduction constructor and diagnostic issue lists each show at most `limit` rows, and the rest only as a count, such as `... 3 more occurrence rows (limit=1)`. ASTs are always shown in full. The default is no limit; a negative value raises an `ArgumentError`.

Display reads the saved ASTs and does not re-weave, rerun generators or evaluate code. What is displayed is Julia's AST display; it is not guaranteed to be source that can be rerun or rebuilt as is, nor a textual diff. To examine the AST itself, use `preview.after`.

## Comparing the behavior of the original and woven code

`compare_woven(code, aspects; ...)` evaluates `code` and the result of `weave(code, aspects)` once each, each in a new Module (the original first), and compares the chosen observations. The original code is also evaluated as top-level statements, as the output of `weave` is, so a `module` or a macro defined and used inside a `quote` works. The evaluating Module defines the same `include` as a `module` block does. When the original code uses a macro of this package such as `@attr`, pass `setup=:(using AspectWeaver)`. Use it in tests to check that Advice does not change the original behavior. It compares only the chosen observations of these runs and does not show equivalence in general. A failing weave is thrown instead of compared.

```julia
using AspectWeaver

code = quote
    save(x) = (push!(log, (:save, x)); x)
    save(order)
end
trace = Aspect(PC(:call_function; pattern=:save), @AdviceBefore(jp -> :(() -> push!(log, :trace))); name=:trace)
setup = quote
    log = Any[]
    order = [1, 2]
    (; order)
end

result = compare_woven(code, [trace]; setup, events=:log, identity=(_, state) -> (state.order,))
@assert !result.matched
@assert result[:value].matched && result[:identity].matched
@assert result[:events].woven == [:trace, (:save, [1, 2])]
show(stdout, MIME"text/plain"(), result)
println()

checked = assert_woven_matches(code, [trace]; setup, events=:log, intentional_events=(:trace,))
@assert checked.woven.events == [:trace, (:save, [1, 2])]

failing = Aspect(PC(:call_function; pattern=:save), @AdviceBefore(jp -> :(() -> error("rejected"))))
mismatch = compare_woven(code, [failing]; setup, compare=(:value, :exception))
@assert mismatch[:exception].woven === ErrorException
@assert mismatch[:value].woven === nothing
```

```text
Behavior comparison: 1 of 5 observations differ
  match    value
  match    value_type
  match    exception
  MISMATCH events
    native: Any[(:save, [1, 2])]
    woven:  Any[:trace, (:save, [1, 2])]
  match    identity
```

Each run proceeds in this order.

1. `setup` initializes the new Module and returns `state`. An expression is evaluated in that Module; a function is called as `scope -> state`. A failure is thrown.
2. `code` (original or woven) is evaluated, then `run` if given. `run` is an expression or a function `(scope, state) -> value`, and the last result is the return value. An exception from either is recorded instead of thrown.
3. `observe`, `events` and `counts` are evaluated, even if step 2 ended with an exception. `identity` is evaluated only after normal completion. Each is an expression (evaluated in the Module) or a function `(scope, state)`.

List the observation names in `compare`. By default `:value`, `:value_type`, `:exception` and each observation whose keyword is given are compared.

| Observation | Compared value |
| :--- | :--- |
| `:value` | The return value, compared with `isequal`. `nothing` when the run ended with an exception |
| `:value_type` | The `typeof` of the return value. `nothing` when the run ended with an exception. Types are compared by the name shown from each run's Module, so a type that `code` defines matches the same type of the other run. Because the closures Advice inserts shift the numbering, the numbers after `#` in the names of closure and anonymous function types are ignored |
| `:exception` | `nothing` without an exception, otherwise the exception type, compared like `:value_type`. With `exception_message=true`, the pair of the type and the `showerror` text |
| `:observation` | The result of `observe`, compared with `isequal` |
| `:events` | The elements of the collection that `events` returns, compared in order with `isequal`. Woven events matched by `intentional_events` (a predicate, or a collection tested with `in`) are removed first |
| `:identity` | The indices of the objects returned by `identity` (typically taken from `state`) that are `===` to the return value. `nothing` when the run ended with an exception |
| `:counts` | The result of `counts`, compared with `isequal`. Use it with evaluation counters prepared by `setup` |

A Symbol or expression such as `events=:log` reads a variable of that Module. Requesting an observation in `compare` without its keyword throws `ArgumentError`.

The result is a `BehaviorComparison` with `matched`, the list `observations` of per-observation `ObservationComparison`s (`name`, `matched`, `native`, `woven`), the run records `native` and `woven` (`scope`, `state`, `value`, `threw`, `exception`, and the observations such as the unfiltered `events`), and `woven_code`, the AST evaluated by the woven run. `result[:events]` retrieves an observation by name. `threw` is `true` when the run ended by throwing. It distinguishes `throw(nothing)` from successfully returning `nothing`, even though both run records have `exception === nothing`.

Save a completed comparison with `report_data(result)` or `report_json(result)`. Its independent report uses `schema_version=1`, `report="behavior_comparison"`, `program_evaluated=true`, and `runtime_validation="observations_compared"`. `matched` preserves the stored aggregate flag; `mismatch_count` counts observations whose `matched` is false. `observations` contains only string `name` and `matched` fields in stored order. `native` and `woven` each contain only a Boolean `threw`. A manually constructed result keeps its aggregate flag even when it disagrees with the observations.

Return values, observation values, exception contents, run state, and ASTs are omitted. Reporting does not display or traverse these values or evaluate the code again. A run record without a Boolean `threw` causes a conversion error. `report_json(io, result)` writes nothing to `io` when projection or JSON encoding fails.

`assert_woven_matches` compares with the same arguments, returns the result when everything matches, and otherwise throws a `BehaviorMismatchError` that shows both values of each differing observation. AspectWeaver does not depend on Test; to record a failure inside a testset, write `@test compare_woven(code, aspects; ...).matched`. Pass weave settings as `weave_options=(; config, call_scope)`.

### Checking prerequisite order in saved events

`check_event_order(result, rules; side=:woven)` checks the saved raw event vector. Each rule is a two-element Tuple such as `(:audit, :finish)`: every occurrence of the second name requires a strictly earlier occurrence of the first. Prerequisites are not consumed. With equal names, the first occurrence violates the rule. An absent guarded event and a recorded empty vector pass, so callers check event existence separately.

`side` accepts exactly the Symbols `:native` and `:woven`. Rule and event names must be Symbols or concrete Strings; `:audit` and `"audit"` remain distinct. Invalid sides, rules, record shapes and event elements raise `ArgumentError` without displaying their values. Event elements are validated even with empty rules.

```julia
using AspectWeaver

result = compare_woven(:(begin push!(log, :finish); push!(log, :audit); 1 end), Aspect[];
    setup=:(log = Symbol[]), events=:log, compare=(:value,))
order = check_event_order(result, [(:audit, :finish)])
@assert result.matched
@assert !order.passed && order.status == "order_violation"
@assert order.violations == [(rule_index=1, event_index=1)]
```

The returned NamedTuple contains `passed::Bool`, `status::String`, `side::String`, `event_count`, `rule_count::Int` and `violations`. The status is `"success"`, `"order_violation"` or `"events_unavailable"`. Unavailable events (`nothing`) give `passed=false`, `event_count=nothing` and an empty violations vector, even with empty rules. Available events give an Int count. Violations contain only one-based `rule_index` and `event_index` values, in rule order and then event order. Duplicate rules retain their results.

This check never reruns executions or hooks and leaves the original `matched` flag, observations, records, `report_data` and `report_json` output unchanged. Captured events remain checkable with `compare=(:value,)` and after an execution throws. Raw recorded events ignored by `intentional_events` during comparison still participate. Order results are not automatically added to existing reports.

## What the inspection APIs run

The inspection APIs may also run input preprocessing and generators. None of them modifies the input AST.

| API | Preprocessing | Advice and Introduction generators | Transformed program body and generated callbacks |
| :--- | :--- | :--- | :--- |
| `weave` | Runs | Runs | Not evaluated. The caller evaluates the returned AST |
| `preview_weave` | Runs | Runs | Not evaluated |
| `try_preview_weave` | Runs | Runs | Not evaluated |
| `select_joinpoints` | Runs | Not run | Not evaluated |
| `suggest_pointcuts` | Runs | Not run | Not evaluated |
| `inspect_support` | Runs | Not run | Not evaluated |
| `prepare_inspection_context` | Runs | Not run | Not evaluated |
| `explain_selection` | Not run; uses the context's preprocessing result | Not run | Not evaluated |
| `report_data` | Not run | Not run | Not evaluated |
| `diff_previews` | Not run | Not run | Not evaluated |
| `selection_overlap_report` | Not run | Not run | Not evaluated |
| `compare_woven` / `assert_woven_matches` | Runs | Runs | Evaluated in a new Module, together with the original code |

Preprocessing reads unquoted literal `include`s relative to `dir` and converts `@attr` into internal metadata. Macros inside `@attr` are not expanded; they are expanded in the evaluating Module when the output is evaluated. These APIs therefore cannot be used to avoid the side effects of file loading. `suggest_pointcuts`, `select_joinpoints` and `preview_weave` given an `InspectionContext` use the preprocessing result from its creation. When checking generator behavior, count preview calls as executions too.
