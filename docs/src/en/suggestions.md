# Getting Pointcut candidates from marked expressions

[日本語](../ja/suggestions.md)

If you have not decided on a Pointcut yet, add `@attr target` to the expressions you want to select and pass them to `suggest_pointcuts`. `suggest_pointcuts` builds Pointcut candidates and returns, for each candidate, how many targets it selected, how many it missed and how many extra positions it selected. For how to write `@attr`, see [Attribute tags](attributes.md); for how to check a selection, see [Inspecting selection and generated code](debugging.md).

This example searches for a condition that selects only `save_order(order)`.

## 1. Mark the expression to select

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    save_order(order, retries)
    load_order(id)
end
suggestions = suggest_pointcuts(marked; tag=:target)
@assert suggestions.status == :ok
@assert length(suggestions.targets) == 1
println(render_suggestions(suggestions))
```

```text
Pointcut suggestions: 1 targets, 8 candidates; status=ok
Search limits: (seeds_per_target = 8, lexical_scopes_per_target = 4, specific_union_branches = 32, negative_scope_candidates = 32); union_truncated=false
rank | hit | missed | extra | requires tag | canonical DSL
1 | 1 | 0 | 0 | false | PC(:call_function; pattern=:save_order, argc=1, file="", line=0)
  Dedicated selector inferred from target syntax.
2 | 1 | 0 | 0 | true | (PC(:call_function; pattern=:save_order, argc=1, file="", line=0) & Tagged(:target))
  Retains the example tag; requires that label on future input.
3 | 1 | 0 | 0 | true | (PC(:call_function; pattern=:save_order, argc=nothing, file="", line=0) & Tagged(:target))
  Retains the example tag; requires that label on future input.
4 | 1 | 0 | 0 | true | (PC(:call_function; pattern=nothing, argc=1, file="", line=0) & Tagged(:target))
  Retains the example tag; requires that label on future input.
5 | 1 | 0 | 0 | true | (PC(:call_function; pattern=nothing, argc=nothing, file="", line=0) & Tagged(:target))
  Retains the example tag; requires that label on future input.
6 | 1 | 0 | 1 | false | PC(:call_function; pattern=:save_order, argc=nothing, file="", line=0)
  Dedicated selector inferred from target syntax.
7 | 1 | 0 | 1 | false | PC(:call_function; pattern=nothing, argc=1, file="", line=0)
  Dedicated selector inferred from target syntax.
8 | 1 | 0 | 2 | false | PC(:call_function; pattern=nothing, argc=nothing, file="", line=0)
  Dedicated selector inferred from target syntax.
DSL display is shortened to 180 characters; candidate.dsl stores the complete canonical DSL.
Evidence for this input only; choose a Pointcut, check Advice compatibility, then preview_weave.
```

`@attr target` serves as an example label on the expression you want to select. Because the call is not evaluated, this example does not need definitions of `save_order`, `order` and so on.

## 2. Compare candidate counts

| Candidate Pointcut (excerpt) | hits (marked, selected) | missed (marked, not selected) | extra (unmarked, selected) | Mark must be kept |
| :--- | :--- | :--- | :--- | :--- |
| `PC(:call_function; pattern=:save_order)` | 1 | 0 | 1 | No |
| `PC(:call_function; pattern=:save_order, argc=1)` | 1 | 0 | 0 | No |
| `PC(:call_function) & Tagged(:target)` | 1 | 0 | 0 | Yes |

Extract the three candidates in the table from the result and check their counts and full DSL.

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    save_order(order, retries)
    load_order(id)
end
suggestions = suggest_pointcuts(marked; tag=:target)

examples = [
    PC(:call_function; pattern=:save_order),
    PC(:call_function; pattern=:save_order, argc=1),
    PC(:call_function) & Tagged(:target),
]
rows = [only(filter(c -> c.dsl == string(pc), suggestions.candidates)) for pc in examples]
@assert [(c.hit_count, c.missed_count, c.extra_count) for c in rows] ==
    [(1, 0, 1), (1, 0, 0), (1, 0, 0)]
@assert [c.requires_tag for c in rows] == [false, false, true]
foreach(c -> println(c.dsl), rows)
```

```text
PC(:call_function; pattern=:save_order, argc=nothing, file="", line=0)
PC(:call_function; pattern=:save_order, argc=1, file="", line=0)
(PC(:call_function; pattern=nothing, argc=nothing, file="", line=0) & Tagged(:target))
```

A candidate containing `Tagged(:target)` requires the attribute to be kept when you actually select with it.

Each candidate contains the actual `Pointcut` and `dsl`, its canonical string form written by `string`. Candidates whose DSL conditions differ are kept even if they select the same locations. A saved DSL can be read back with `parse_pointcut`.

## 3. Choose a Pointcut and check the Advice with preview

Pick the candidate by the DSL of the condition you want, not by its array index. The example above chooses the condition on the name and the number of arguments.

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    save_order(order, retries)
    load_order(id)
end
suggestions = suggest_pointcuts(marked; tag=:target)

wanted = PC(:call_function; pattern=:save_order, argc=1)
chosen = only(filter(c -> c.dsl == string(wanted), suggestions.candidates))
@assert (chosen.hit_count, chosen.missed_count, chosen.extra_count) == (1, 0, 0)
@assert !chosen.requires_tag
@assert chosen.dsl == string(chosen.pointcut)

selection = select_joinpoints(marked, chosen.pointcut)
@assert length(selection.occurrences) == 1

aspect = Aspect(chosen.pointcut, @AdviceBefore(jp -> :(() -> nothing)); name=:save_trace)
trial = preview_weave(marked, [aspect])
@assert trial.summary.selected_count == 1
@assert trial.summary.applied_count == 1
println(render_preview(trial; view=:generated))
```

```text
Generated (AST display):
$(Expr(:toplevel, :(((()->begin
          $(Expr(:meta, :inline))
          nothing
      end))()), :(save_order(order)), :(save_order(order, retries)), :(load_order(id))))
```

Evaluating candidates checks only the Pointcut's selection. A candidate can be passed to `select_joinpoints`, `Aspect` and `preview_weave`, but its compatibility with the Advice must be checked separately. Passing `advices` gives the result of a static check, as described in [Checking compatibility with the Advice](#Checking-compatibility-with-the-Advice).

## Avoiding examples you do not want to select

Mark the expressions you do not want to select with another tag and pass that tag as `negative_tag`. These negative examples are not added to the targets. Each candidate's `forbidden_hits` holds the negative examples that candidate selects, and `forbidden_count` is their number. Every candidate that selects at least one negative example comes after all candidates that select none. Inside each group the order is the same as without `negative_tag`. Candidates are not removed; only their rank is lowered.

`separable` tells whether some candidate that does not keep the tag selects every target and no negative example. When it is `false`, the generated dedicated Pointcuts cannot separate the positive and negative examples. Candidates containing `Tagged` select only marked places, so they are not counted for `separable` even when they select no negative example. When `negative_tag` is omitted, `forbidden_hits` is empty, `separable` and `negative_tag` are `nothing`, and the candidates and their order are unchanged. Passing the same tag as `tag` to `negative_tag` raises `ArgumentError`.

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    @attr avoid save_order(order, retries)
    load_order(id)
end
suggestions = suggest_pointcuts(marked; tag=:target, negative_tag=:avoid)
@assert suggestions.separable
@assert length(suggestions.negatives) == 1

broad = PC(:call_function; pattern=:save_order)
demoted = only(filter(c -> c.dsl == string(broad), suggestions.candidates))
@assert demoted.forbidden_count == 1
best = first(suggestions.candidates)
@assert (best.hit_count, best.missed_count, best.forbidden_count) == (1, 0, 0)
println(render_suggestions(suggestions; limit=1))

unsplit = quote
    @attr target save_order(order)
    @attr avoid save_order(draft)
end
@assert suggest_pointcuts(unsplit; negative_tag=:avoid).separable == false
```

```text
Pointcut suggestions: 1 targets, 8 candidates; status=ok
Search limits: (seeds_per_target = 8, lexical_scopes_per_target = 4, specific_union_branches = 32, negative_scope_candidates = 32); union_truncated=false
Negative examples: 1 with negative_tag=avoid; candidates selecting one rank last.
rank | hit | missed | extra | forbidden | requires tag | canonical DSL
1 | 1 | 0 | 0 | 0 | false | PC(:call_function; pattern=:save_order, argc=1, file="", line=0)
  Dedicated selector inferred from target syntax.
DSL display is shortened to 180 characters; candidate.dsl stores the complete canonical DSL.
Showing 1 of 8; all candidates and occurrence positions are stored in the result.
Evidence for this input only; choose a Pointcut, check Advice compatibility, then preview_weave.
```

## Checking compatibility with the Advice

Passing the Advice you plan to use as `advices` attaches to each candidate the result of a static check of its compatibility with that Advice. The check is the same static check that `weave` runs for each selected place. Besides the Pointcut check when building an `Aspect`, it checks the kind and argument form at each selected occurrence and rejects the following cases. Generators are not called. The candidates and their order are the same as when `advices` is omitted.

- Advice that inserts anything at a position whose shape an outer macro or syntax fixes (such as the argument of `@view` or `@simd`), inside an unexpanded `@.` argument, or on an inner fused broadcast. The `message` is the same as the `ArgumentError` that `weave` throws
- `WithArgs` Advice or `@AdviceAround` on a broadcast operation
- Advice that builds a call frame on a `new` in a struct body
- A `@goto` that jumps into or out of the monitor that `@AdviceAfter` or `@AdviceAfterThrowing` adds

| `advice_status` | Meaning |
| :--- | :--- |
| `:static_check_passed` | The static check passed. This is not a guarantee that the weave accepts the Advice |
| `:check_after_generation` | The static check passed, but some selected places are accepted or rejected by the check of the generated code |
| `:unsupported` | The static check rejects the Advice in the Pointcut check of `Aspect` or at one or more selected occurrences |

The check of the generated code decides the following selected places.

- The execution of a `@generated` function. The Advice code that the generator returns must not capture outer names
- With `@AdviceRewrite`, `@AdviceAppendFront` or `@AdviceAppendBack`. The returned code replaces the code of the selected place, or is added before or after it
- With `WithArgs` Advice or `@AdviceAround` on a function call. The call frame and the generated callbacks are checked when the weave emits code. The result depends on `call_scope`

`advice_issues` holds one `(; occurrence, status, message)` for each selected place whose status is `:unsupported` or `:check_after_generation`, in selection order. When the Pointcut check rejects the Advice, it holds only one entry, whose `occurrence` is `nothing`. The result's `advices` is the `Advices` used for the check. When `advices` is omitted, the result's `advices` and each candidate's `advice_status` are `nothing` and `advice_issues` is empty.

Passing the static check does not yet cover the checks made during the weave, such as whether the generator accepts its arguments and whether it returns an `Expr`. To check the Advice in practice, call `preview_weave` with the chosen candidate.

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    save_order(order, retries)
end
trace = @AdviceBefore(jp -> :(() -> nothing))
suggestions = suggest_pointcuts(marked; tag=:target, advices=trace)
@assert suggestions.advices === trace
@assert all(c -> c.advice_status == :static_check_passed, suggestions.candidates)
println(render_suggestions(suggestions; limit=1))

withargs = suggest_pointcuts(marked; advices=@AdviceBeforeWithArgs(jp -> :(() -> nothing)))
best = first(withargs.candidates)
@assert best.advice_status == :check_after_generation
issue = only(best.advice_issues)
@assert issue.occurrence.id == only(best.hits).id
println(issue.message)

modules = quote
    @attr target module Orders
    end
end
after = suggest_pointcuts(modules; advices=@AdviceAfter(jp -> :(() -> nothing)))
rejected = first(after.candidates)
@assert rejected.advice_status == :unsupported
@assert only(rejected.advice_issues).occurrence === nothing
println(only(rejected.advice_issues).message)
```

```text
Pointcut suggestions: 1 targets, 8 candidates; status=ok
Search limits: (seeds_per_target = 8, lexical_scopes_per_target = 4, specific_union_branches = 32, negative_scope_candidates = 32); union_truncated=false
Advice check: static only, generators not called; static_check_passed is not a guarantee, check_after_generation and unsupported list advice_issues.
rank | hit | missed | extra | advice | requires tag | canonical DSL
1 | 1 | 0 | 0 | static_check_passed | false | PC(:call_function; pattern=:save_order, argc=1, file="", line=0)
  Dedicated selector inferred from target syntax.
DSL display is shortened to 180 characters; candidate.dsl stores the complete canonical DSL.
Showing 1 of 8; all candidates and occurrence positions are stored in the result.
Evidence for this input only; choose a Pointcut, check Advice compatibility, then preview_weave.

The call frame and generated callbacks are checked when the weave emits code; the result depends on call_scope
ArgumentError: Module definitions support only Before among insertion advice; After would place the module outside top level
```

## Multiple targets, locations and generation limits

When several expressions are marked, `hits`, `missed` and `extra` are returned for each candidate over all targets. Candidates are ordered by most targets selected, then fewest extra selections. To filter and reorder them by the misses and extras you allow, use [`rank_suggestions`](#Narrowing-candidates-by-allowed-misses-and-extras). Matching the current example does not guarantee that the same intent will be selected in future code.

`targets` and each candidate's `hits` and `extra` are `Vector`s of occurrences, and `missed` is a read-only `AbstractVector` of the `targets` without the hits, in target order; `collect` it when a `Vector` is needed. Their locations refer to `suggestions.selection_input`. For the fields of a location, see [Selection and before-and-after comparison](debugging.md#Selection-and-before-and-after-comparison).

A finite set of candidates is built from the corresponding dedicated Pointcuts, names, static argument counts, `Within` conditions on lexical functions and modules, and similar sources. The runtime count of a splat and runtime values and types are not inferred. Candidate generation has limits; you can check the limits and truncation with `generation_limits` and `union_truncated`.

For a function definition, candidates also take the declared argument list as an `args` condition when it can round-trip through the DSL. A named function gets two more candidates, with and without the name condition, and an anonymous function, arrow or do callback gets one. The condition keeps the number and position of the declarations, the positional and keyword split, the type annotations as written, and the variadic and default flags. Positional argument names are left open, keyword names are kept, and default value expressions are not part of the condition. Keywords are ordered by name, so their written order does not affect the candidate. Type aliases are not resolved, and runtime subtyping and dispatch are not inferred. Definitions of the same name that differ only in an annotation can thus be told apart without keeping the tag.

If an annotation contains a macro such as `@NamedTuple` and `parse_pointcut` cannot read it back, candidates with `args` are omitted. Candidates based on the function name, kind, tag and `Within` are generated as usual; type macros are not expanded.

```julia
using AspectWeaver

marked = quote
    @attr target load_record(x::Int) = x
    load_record(x::AbstractString) = x
end
suggestions = suggest_pointcuts(marked)
signature = PC(:execution_function; pattern=:load_record, args=[AType(:Int)])
candidate = only(filter(c -> c.dsl == string(signature), suggestions.candidates))
@assert (candidate.hit_count, candidate.missed_count, candidate.extra_count) == (1, 0, 0)
@assert !candidate.requires_tag
```

| Result | What to check next |
| :--- | :--- |
| `status == :missing_tag` | There is no valid mark on the structural index. Add `@attr` directly to each target expression. A mark on an ordinary block does not propagate to its descendants, and marks inside quote/inert are invalid |
| `unsupported_targets` is not empty | Some marked targets belong to families that candidate generation does not support. This does not mean other selection APIs cannot select them |
| `union_truncated == true` | The generation limit for tag-free union candidates was reached. Check `missed` for all targets |

`render_suggestions(suggestions; limit=10)` limits the number of candidates displayed and shows the total number of candidates and what was omitted. All candidates and locations are available from the result's fields.

`suggest_pointcuts(expr; tag=:target, negative_tag=nothing, advices=nothing, dir=pwd(), strict=true, expand_dot_macro=false)` runs only [preprocessing](debugging.md#What-the-inspection-APIs-run). With `expand_dot_macro=true` it expands `@.` before building candidates, as `select_joinpoints` does. Diagnostics kept with `strict=false` are in `diagnostics`.

## Narrowing candidates by allowed misses and extras

The order of `suggest_pointcuts` is fixed, and candidates that select more targets come first. So a candidate that selects every target with 100 extra selections ranks before one that misses one target with no extra selection. To express the judgment "one miss is acceptable, but Advice must not reach extra places", filter and reorder the saved candidates with `rank_suggestions`.

`rank_suggestions(suggestions; allow_tags=true, max_missed=nothing, max_extra=nothing, max_forbidden=nothing, allow_unsupported_advice=true, objective=:default)` first removes candidates by the constraints, then orders only the remaining candidates by `objective`. The constraints are as follows; `nothing` means no limit.

| Argument | Candidates removed |
| :--- | :--- |
| `allow_tags=false` | Candidates whose `requires_tag` is `true` |
| `max_missed` | Candidates whose `missed_count` exceeds the limit |
| `max_extra` | Candidates whose `extra_count` exceeds the limit |
| `max_forbidden` | Candidates whose `forbidden_count` exceeds the limit |
| `allow_unsupported_advice=false` | Candidates whose `advice_status` is `:unsupported` |

| `objective` | Order |
| :--- | :--- |
| `:default` | The order of `suggest_pointcuts`: candidates selecting more targets first, then those with fewer extra selections |
| `:fewest_extra` | Candidates with fewer extra selections first; on a tie, those selecting more targets first |
| `:fewest_errors` | Candidates with fewer misses plus extra selections first; on a tie, those selecting more targets first |

Every `objective` puts candidates that select no negative example first, and breaks the remaining ties by tag-free selectors, structural simplicity and canonical DSL. So the same input and arguments always give the same order. Counts are XML occurrences, not necessarily distinct AST positions.

The result is a `RankedSuggestions` holding the original result `suggestions`, the remaining candidates `candidates`, `objective`, the given constraints `constraints`, the number of candidates each constraint removed `rejected`, and `status`. A candidate that violates several constraints is counted under each. `status` is `:ok` when a candidate remains, `:no_matching_candidate` when the constraints removed every candidate, and `:no_generated_candidates` when the original result has no candidate. Candidate generation has limits (`generation_limits`), so an empty result means "none of the candidates generated this time matches", not that no Pointcut satisfies the conditions.

Reordering reads only the stored counts such as `hits`, `missed` and `extra`, and runs no preprocessing, selection or Advice generator. The original result is not changed, so the same analysis result can be compared under different conditions as often as needed. With no constraint and `objective=:default`, it returns the same candidates as the original result in the same order. `render_suggestions(ranked; limit=10)` shows the order, the constraints, the number of remaining candidates and, when empty, the constraints that removed candidates.

```julia
using AspectWeaver

marked = quote
    @attr target save_order(1)
    @attr target save_order(2)
    @attr target save_draft(0)
    save_draft(1)
    save_draft(2)
end
suggestions = suggest_pointcuts(marked)
broad = first(c for c in suggestions.candidates if !c.requires_tag)
@assert (broad.hit_count, broad.missed_count, broad.extra_count) == (3, 0, 2)

ranked = rank_suggestions(suggestions; allow_tags=false, max_missed=1, max_extra=0)
best = first(ranked.candidates)
@assert (best.hit_count, best.missed_count, best.extra_count) == (2, 1, 0)
@assert rank_suggestions(suggestions).candidates == suggestions.candidates
println(render_suggestions(ranked; limit=1))

none = rank_suggestions(suggestions; allow_tags=false, max_missed=0, max_extra=0)
@assert isempty(none.candidates) && none.status == :no_matching_candidate
println(none.rejected)
```

```text
Ranked Pointcut suggestions: 3 targets, 13 candidates; status=ok
Search limits: (seeds_per_target = 8, lexical_scopes_per_target = 4, specific_union_branches = 32, negative_scope_candidates = 32); union_truncated=false
Ranking: objective=default; allow_tags=false, max_missed=1, max_extra=0, max_forbidden=nothing, allow_unsupported_advice=true; kept 2 of 13 candidates; status=ok; counts are XML occurrences, not distinct AST positions.
rank | hit | missed | extra | requires tag | canonical DSL
1 | 2 | 1 | 0 | false | PC(:call_function; pattern=:save_order, argc=1, file="", line=0)
  Dedicated selector inferred from target syntax.
DSL display is shortened to 180 characters; candidate.dsl stores the complete canonical DSL.
Showing 1 of 2; all candidates and occurrence positions are stored in the result.
Evidence for this input only; choose a Pointcut, check Advice compatibility, then preview_weave.

(allow_tags = 6, max_missed = 8, max_extra = 5, max_forbidden = 0, allow_unsupported_advice = 0)
```

## Using the same prepared input for candidates, selection and preview

`suggest_pointcuts(context; tag=:target, negative_tag=nothing, advices=nothing)` uses the prepared AST, index and selection-result cache of an [`InspectionContext`](inspection.md#Reusing-prepared-input). It does not preprocess again, and `dir`, `strict` and `expand_dot_macro` follow the settings given when the context was created. The result is the same as that of `suggest_pointcuts` given the Expr with the same input and settings. Passing the same context to `select_joinpoints` and `preview_weave` lets you check candidate generation, selection and preview on one snapshot.

```julia
using AspectWeaver

marked = quote
    @attr target save_order(order)
    save_order(order, retries)
    load_order(id)
end
context = prepare_inspection_context(marked)
suggestions = suggest_pointcuts(context; tag=:target)
wanted = PC(:call_function; pattern=:save_order, argc=1)
chosen = only(filter(c -> c.dsl == string(wanted), suggestions.candidates))
@assert (chosen.hit_count, chosen.missed_count, chosen.extra_count) == (1, 0, 0)

selection = select_joinpoints(context, chosen.pointcut)
@assert length(selection.occurrences) == 1

aspect = Aspect(chosen.pointcut, @AdviceBefore(jp -> :(() -> nothing)))
trial = preview_weave(context, [aspect])
@assert trial.summary.applied_count == 1
println(trial.summary)
```

```text
(selected_count = 1, applied_count = 1, issue_count = 0, kinds = Dict(:matched => 1))
```

## Getting candidates from selected occurrences

For unannotated code, pass an occurrence vector selected on the same `InspectionContext` to `suggest_pointcuts(context, targets; negatives=JoinPointOccurrence[], advices=nothing, negative_scope_exclusions=false)`. Extract `.occurrences` from a `SelectionResult` explicitly.

```julia
using AspectWeaver

context = prepare_inspection_context(quote
    save_order(order)
    save_order(order, retries)
    load_order(id)
end)
targets = select_joinpoints(context, PC(:call_function; pattern=:save_order, argc=1)).occurrences
negatives = select_joinpoints(context, PC(:call_function; pattern=:load_order)).occurrences
suggestions = suggest_pointcuts(context, targets; negatives)
@assert suggestions.tag === suggestions.negative_tag === nothing
@assert all(c -> !c.requires_tag, suggestions.candidates)
@assert any(c -> c.hit_count == 1 && c.missed_count == 0 &&
                 c.extra_count == 0 && c.forbidden_count == 0, suggestions.candidates)
```

Targets and negatives resolve on the full index, including zero-index reads, operations and default arguments. Occurrences from all eight combinations of these three index options are accepted. Resolution requires a unique match by kind, expression type, AST position, file and line. Incoming IDs and display paths are not identity evidence; returned IDs are comparable only within the result. Negative scoring, ranking and `separable` have the same meaning as in tag mode; `separable` is `nothing` when negatives are empty.

The caller must supply values from the same context. Occurrences carry no proof of their originating context: a foreign value with equal public fields can resolve, so this API cannot verify provenance. Duplicates within each set are removed in full-index order. Unknown or ambiguous matches and overlap between resolved target and negative sets throw `ArgumentError`. Empty targets still validate negatives, then return `status == :missing_targets` and no candidates. Unsupported families remain in `unsupported_targets`. Numeric IDs, Bool values, scalar occurrences, `SelectionResult` and arbitrary iterators are not accepted; `tag` and `negative_tag` cannot be combined with occurrence arguments.

Generation limits, DSL, ranking and static Advice checks follow the existing rules. Membership in the full index does not promise new dedicated seeds for operations, default arguments or zero-index reads, or a candidate that covers every target exactly. No tag is added, and source, prepared AST and supplied occurrence attributes are unchanged. Preparation is reused; neither program bodies nor Advice or Introduction generators run. Existing tagged Expr/context calls remain available.

## Adding candidates that exclude the functions of negative examples

Pass `negative_scope_exclusions=true` to `suggest_pointcuts(context, targets; negatives, advices=nothing, negative_scope_exclusions=false)` to add candidates that exclude the functions containing negative examples. With the default `false`, the candidates, their order and the result are unchanged. Tag-based calls and `rank_suggestions` are not affected.

Candidates are added only for negative examples that are calls with a name and an argument count, when the targets also produce the same `PC(:call_function; pattern, argc)`. The innermost named function that encloses the negative example is `scope`, and the candidate is `Except(base, base & Within(PC(:execution_function; pattern=scope)))`, where `base` is that `PC(:call_function; pattern, argc)`. A negative example that has only a module around it, one outside any named function, or one that is not a call adds nothing.

```julia
using AspectWeaver

context = prepare_inspection_context(quote
    save_order(order)
    suppressed() = save_order(order)
end)
calls = select_joinpoints(context, PC(:call_function; pattern=:save_order, argc=1)).occurrences
targets = filter(o -> !occursin("function", o.path), calls)
negatives = filter(o -> occursin("function", o.path), calls)
@assert suggest_pointcuts(context, targets; negatives).separable == false

suggestions = suggest_pointcuts(context, targets; negatives, negative_scope_exclusions=true)
best = first(suggestions.candidates)
@assert best.pointcut isa ExceptPointcut && suggestions.separable == true
@assert (best.hit_count, best.missed_count, best.extra_count, best.forbidden_count) == (1, 0, 0, 0)
@assert !suggestions.negative_scope_truncated
```

When one `base` has several functions with negative examples, one candidate excludes all of them and one candidate is added per function; subsets of functions are not enumerated. At most `generation_limits.negative_scope_candidates` (32) candidates are added. Beyond that the rest are not generated, `negative_scope_truncated` is `true`, and `render_suggestions` shows it. The candidate that excludes all functions is generated first, so it survives the limit.

The added candidates go through the same selection, DSL deduplication, scoring on every target and negative example, static Advice check and ranking as the others. `separable` is decided from the generated candidates only, including the added ones. When a target and a negative example are in the same function, excluding that function also drops the target, so the candidate is not a complete separator and the dropped target counts in `missed`. These candidates fit the negative examples of the current input; there is no guarantee that they select the same intent in future code.
