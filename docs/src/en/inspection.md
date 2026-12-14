# Inspecting partial support and reusing prepared input

[日本語](../ja/inspection.md)

Use `inspect_support` to investigate unsupported syntax and errors during selection. When you select and preview the same input repeatedly, you can reuse an `InspectionContext` prepared with `prepare_inspection_context`. For how to read ordinary selection results, preview ASTs and diagnostics, see [Inspecting selection and generated code](debugging.md). To turn the result of `inspect_support` into values for CI and editors, see [Converting to data for CI and editors](report-data.md#Converting-to-data-for-CI-and-editors).

## Finding the failed stage and the results obtained

`inspect_support(input::Expr, selectors::AbstractVector; dir=pwd(), strict=false, expand_dot_macro=false, detail=:full)` reports the preparation of the input AST, the creation of the structural index, and the selection by each Pointcut separately. `selectors` is an array of Pointcuts, and an empty array is also accepted. An array that contains anything other than Pointcuts results in an `ArgumentError`. Unlike the `true` of `weave` and `select_joinpoints`, the default of `strict` is `false`, so that unsupported syntax is reported as a diagnostic instead of stopping the inspection. To inspect with the same judgment as `weave`, pass `strict=true`. Parsing of input strings is not included. Inspect source strings with `inspect_support_source` in [Inspecting source strings with a parsing stage](#Inspecting-source-strings-with-a-parsing-stage). For the shape of the result, see [Keeping the results of many Pointcuts together](#Keeping-the-results-of-many-Pointcuts-together).

```julia
using AspectWeaver

input = :(identity(1))
pc = PC(:call_function; pattern=:identity)
report = inspect_support(input, [pc])
@assert report.preparation.status == :success
@assert report.indexing.status == :success
@assert report.selections[1].stage.status == :success
@assert length(report.selections[1].result.occurrences) == 1
@assert input == :(identity(1))
println((report.preparation.status, report.indexing.status,
    report.selections[1].stage.status))
display(report.selections[1].result.occurrences)
```

```text
(:success, :success, :success)
1-element Vector{JoinPointOccurrence}:
 JoinPointOccurrence(1, "/call[@name='identity'][@argc='1']", :call, AspectWeaver.Weaving.FunctionCallNode, JoinPointLocation((1,), nothing, nothing, Symbol[]))
```

`SupportInspection` has the following fields.

| Field | Contents |
| :--- | :--- |
| `preparation` | Stage result of copying, include loading and attribute processing |
| `indexing` | Result of the stage that builds the structural index |
| `prepared_input` | The prepared AST; `nothing` if it could not be obtained |
| `diagnostics` | Diagnostics obtained this time |
| `selections` | Sequence of `SupportSelection` corresponding to each Pointcut passed |
| `included_files` | Sequence of `IncludedFile` for the files preprocessing read. When preparation fails, the files read before the failure. See [Listing the files preprocessing read](#Listing-the-files-preprocessing-read) |

`InspectionStage.status` of each stage is one of `:success`, `:error` or `:not_run`. The `failure` of a failed stage is an `InspectionFailure` with the following fields; for successful and not-run stages it is `nothing`.

| Field | Contents |
| :--- | :--- |
| `stage` | One of `:preparation`, `:indexing` or `:selection`, or `:parsing` for a parsing failure of `inspect_support_source` |
| `selector_index` | Number of the Pointcut whose selection failed; `nothing` for failures in preparation or index creation |
| `exception_type` | Type of the exception |
| `message` | Message of the exception |
| `location` | `JoinPointLocation` if the position could be obtained; `nothing` otherwise |

If preparation succeeds and index creation fails, the prepared AST remains in `prepared_input`.

`SupportSelection` has `selector_index`, `stage` and `result`. Even if preparation or index creation fails, the element corresponding to each Pointcut remains. The `result` of a selection that was not run or that failed is `nothing`, so do not treat it as a selection count of 0; check `stage.status` first. Even if selection by one Pointcut fails, the results of the other Pointcuts are kept.

As in the following example, even if a selection with an invalid XPath fails, you can check the results of subsequent Pointcuts.

```julia
using AspectWeaver

bad = @PointcutXPath("//*[")
good = PC(:call_function; pattern=:identity)
report = inspect_support(:(identity(1)), [bad, good])
@assert report.selections[1].stage.status == :error
@assert report.selections[1].stage.failure.stage == :selection
@assert report.selections[1].result === nothing
@assert report.selections[2].stage.status == :success
@assert length(report.selections[2].result.occurrences) == 1
display(report.selections[1].stage)

mktempdir() do dir
    failed = inspect_support(:(include("missing.jl")), [good]; dir=dir)
    @assert failed.preparation.status == :error
    @assert failed.indexing.status == :not_run
    @assert failed.prepared_input === nothing
    @assert failed.selections[1].stage.status == :not_run
    @assert failed.selections[1].result === nothing
    println((failed.preparation.failure.stage, failed.preparation.failure.exception_type))
end
```

```text
InspectionStage(:error, InspectionFailure(:selection, 1, EzXML.XMLError, "XMLError: Invalid expression from XPath module (code: 1207, line: 0)", nothing))
(:preparation, SystemError)
```

Unexpected exceptions caught during inspection also become `:error`. Interrupts, out-of-memory and stack overflow are rethrown. The ordinary `select_joinpoints`, `weave` and `preview_weave` throw exceptions.

Even when a stage is `:success`, check `diagnostics` for unsupported syntax kept with `strict=false`.

## Inspecting source strings with a parsing stage

When the input is a source string, such as an editor buffer being edited or a file read in CI, use `inspect_support_source(source::AbstractString, selectors::AbstractVector; filename="none", dir=pwd(), strict=false, expand_dot_macro=false, detail=:full)`. It parses the source with `Meta.parseall(source; filename)` and returns a `SourceSupportInspection` that combines the result of the parsing stage with the result of `inspect_support`. `filename` is the file name recorded in line positions; no file is read. The other keywords are the same as for `inspect_support`.

| Field | Contents |
| :--- | :--- |
| `parsing` | The `InspectionStage` of parsing |
| `incomplete` | `true` when parsing failed because the source is unfinished (an unclosed `function`, parenthesis, string and so on). `false` on success and on failure from a syntax error |
| `support` | A `SupportInspection` with `detail=:full`, a `CompactSupportInspection` with `detail=:compact`, or a `CountSupportInspection` with `detail=:counts` |

When the parsed tree contains an `Expr(:error, ...)` or `Expr(:incomplete, ...)`, parsing of the whole source fails, even when the leading expressions are valid. `parsing` is then `:error`; the `stage` of its `failure` is `:parsing`, `exception_type` is usually `Base.Meta.ParseError`, `location` has the file name and line of the statement that contains the error, and its `position` is an empty tuple. The preparation and indexing of `support` are `:not_run`, `prepared_input` is `nothing`, the diagnostics and files read are empty, and the selection of each Pointcut is `:not_run` without a result (`result`, `occurrences` and `guarded` are `nothing`). When parsing succeeds, `support` is the same as the result of passing the parsed AST to `inspect_support`; check failures of later stages and diagnostics of unsupported syntax there. An empty string, or a source with nothing to select, parses successfully and gives selections with zero occurrences, so it is distinguished from a parsing failure. `included_files(report)` returns the files `support` read. `report_data(report)` and `report_json(report)` give the report of `report.support` with the parsing stage `parsing` and `incomplete` added ([Fields added in version 2](report-data.md#Fields-added-in-version-2)). Errors in `selectors` and `detail` throw `ArgumentError` before parsing.

```julia
using AspectWeaver

pc = PC(:call_function; pattern=:identity)
ok = inspect_support_source("a = identity(1)\nidentity(a)\n", [pc]; filename="buffer.jl")
@assert ok isa SourceSupportInspection{SupportInspection}
@assert ok.parsing.status == :success
@assert length(ok.support.selections[1].result.occurrences) == 2

unfinished = inspect_support_source("identity(1)\nfunction f(", [pc]; filename="buffer.jl")
@assert unfinished.parsing.status == :error
@assert unfinished.incomplete
@assert unfinished.support.preparation.status == :not_run
@assert unfinished.support.selections[1].result === nothing
location = unfinished.parsing.failure.location
println((unfinished.parsing.failure.stage, unfinished.parsing.failure.exception_type,
    location.file, location.line))

broken = inspect_support_source("identity(1)\ny = )\n", [pc])
@assert broken.parsing.status == :error && !broken.incomplete

empty = inspect_support_source("", [pc])
@assert empty.parsing.status == :success
println(length(empty.support.selections[1].result.occurrences))
```

```text
(:parsing, Base.Meta.ParseError, "buffer.jl", 2)
0
```

## Keeping the results of many Pointcuts together

By default (`detail=:full`), `inspect_support` builds, for every successful selection, a `SelectionResult` with its own copy of the prepared AST and the diagnostics. With many Pointcuts or a large input, pass `detail=:compact` to get a `CompactSupportInspection`, which holds the prepared AST and the diagnostics only once. The stage results, diagnostics, files read, and each Pointcut's occurrences and their positions are the same as in the default result.

`CompactSupportInspection` has the fields `preparation`, `indexing`, `prepared_input`, `diagnostics`, `selections` and `included_files`, named as in `SupportInspection`. `prepared_input` is the single prepared AST, and `selections` is a vector of `CompactSupportSelection`. `CompactSupportSelection` has the following fields and holds no AST or diagnostics.

| Field | Contents |
| :--- | :--- |
| `selector_index` | Number of the Pointcut passed |
| `stage` | `InspectionStage` of the selection |
| `occurrences` | Vector of the selected `JoinPointOccurrence`s. Positions address `prepared_input`. `nothing` for selections that were not run or that failed |
| `guarded` | IDs of the occurrences that also depend on run-time conditions. `nothing` when `occurrences` is `nothing` |

Build results with their own AST only when you need them, with the following functions. The built result copies `prepared_input`, the occurrences, the diagnostics, and the ID and file lists, so changing it does not affect the original report or other built results.

| Function | Result |
| :--- | :--- |
| `SelectionResult(report, i)` | `SelectionResult` of the `i`th selection, with the same contents as the result the default `inspect_support` returns. A selection that did not succeed gives an `ArgumentError`, and an index out of range a `BoundsError` |
| `SupportInspection(report)` | `SupportInspection` with the same contents as the default `inspect_support` |

`report_data` and `report_json` convert a `CompactSupportInspection` to the same values as the default result. `included_files(report)` also works. `prepared_input` is returned without copying, so changing it also changes results built afterwards. `copy` it first if you change it. Passing anything other than `:full`, `:compact` or `:counts` as `detail` gives an `ArgumentError`.

```julia
using AspectWeaver
input = quote
    identity(1)
    g(x) = identity(x)
end
selectors = [
    PC(:call_function; pattern=:identity),
    @PointcutXPath("//*["),
    PC(:execution_function),
]
report = inspect_support(input, selectors; detail=:compact)
@assert report isa CompactSupportInspection
@assert [s.stage.status for s in report.selections] == [:success, :error, :success]
@assert report.selections[2].occurrences === nothing
println([o.location.position for o in report.selections[1].occurrences])

result = SelectionResult(report, 1)
@assert result.selection_input == report.prepared_input
@assert result.selection_input !== report.prepared_input
@assert try
    SelectionResult(report, 2)
    false
catch err
    err isa ArgumentError
end
full = SupportInspection(report)
@assert full.selections[3].result.selection_input !== result.selection_input
@assert report_data(report) == report_data(inspect_support(input, selectors))
```

```text
Tuple{Int64, Vararg{Int64}}[(2,), (4, 2, 2)]
```

## Reporting only counts

When only counts are needed, as in CI, summaries or dashboards, pass `detail=:counts`. `inspect_support` then returns a `CountSupportInspection`, which holds, for each Pointcut, only the number of occurrences and the number of occurrences that also depend on run-time conditions. It builds no occurrences, so it builds no display paths or location strings. It does not hold the prepared AST either. The stage results, diagnostics, files read and each count are the same as in the default result. The selections use the same index and cache of query results as the default result.

`CountSupportInspection` has the fields `preparation`, `indexing`, `diagnostics`, `selections` and `included_files`. Diagnostics and failures have the same location information as in a `SupportInspection`. `selections` is a vector of `CountSupportSelection`, which has the following fields.

| Field | Contents |
| :--- | :--- |
| `selector_index` | The number of the given Pointcut |
| `stage` | The `InspectionStage` of the selection |
| `occurrence_count` | The number of selected occurrences, equal to `length(result.occurrences)` of the default result. `nothing` for a selection that did not run or failed |
| `guarded_count` | The number of occurrences that also depend on run-time conditions, equal to `length(result.guarded)` of the default result. `nothing` for a selection whose `occurrence_count` is `nothing` |

`included_files(report)` also works. `report_data` and `report_json` return a report whose `detail` is `"counts"`. Each selection has the counts `selected_count` and `guarded_count`, and its `occurrences` and `outer_constraints` are `nothing`. When you need the occurrences and positions, inspect again with `detail=:compact` or `detail=:full`. `inspect_support_source` accepts the same `detail`.

```julia
using AspectWeaver
input = quote
    identity(1)
    g(x) = identity(x)
end
selectors = [
    PC(:call_function; pattern=:identity),
    @PointcutXPath("//*["),
    PC(:call_function; pattern=:identity) & RuntimeIf(:enabled),
]
counts = inspect_support(input, selectors; detail=:counts)
@assert counts isa CountSupportInspection
full = inspect_support(input, selectors)
@assert [s.occurrence_count for s in counts.selections] ==
    [isnothing(s.result) ? nothing : length(s.result.occurrences) for s in full.selections]
println([(s.stage.status, s.occurrence_count, s.guarded_count) for s in counts.selections])
```

```text
Tuple{Symbol, Any, Any}[(:success, 2, 0), (:error, nothing, nothing), (:success, 2, 2)]
```

## Checking the constraints of outer macros

The direct argument of `@view`, `@simd`, `Threads.@threads` and `@kwdef` (on Julia versions whose `Threads.@threads` accepts a comprehension, that comprehension and its generator too), the outer generator of a multi-`for` generator, and the generator of a typed comprehension must keep a given form, which the outer macro or syntax requires. So must an expression inside an unexpanded `@.` argument and an inner broadcast of a fused broadcast, which the outer expression requires to keep as it is. `outer_constraints` returns the constraints on the selected occurrences at such positions, decided as `weave` decides them. Occurrences without a constraint are left out. It changes neither the result nor the input.

| Call | Target |
| :--- | :--- |
| `outer_constraints(result::SelectionResult)` | A `select_joinpoints` result, each `result` of a `SupportInspection`, or `SelectionResult(report, i)` |
| `outer_constraints(report::CompactSupportInspection, i)` | The `i`th selection of a `detail=:compact` report. A selection that did not succeed throws `ArgumentError`, and an index out of range throws `BoundsError` |
| `outer_constraints(input::Expr, occurrences)` | Occurrences whose positions address `input`. For a preview, pass `preview.selection_input` and `preview.selections[i].occurrences` |

The result is a list of `OuterConstraint` in occurrence order. Each element has these fields.

| Field | Contents |
| :--- | :--- |
| `occurrence_id` / `position` | The occurrence's `id` and `location.position` |
| `outer` | The name of the outer macro (`Symbol("@view")`, `Symbol("@simd")`, `Symbol("@threads")` or `Symbol("@kwdef")`), `:flatten` for a multi-`for` generator, `:typed_comprehension` for a typed comprehension, `Symbol("@.")` for an unexpanded `@.` argument, or `:broadcast` for an inner fused broadcast |
| `required` | The head the position requires (`:ref`, `:for`, `:struct` or `:generator`). For `Symbol("@.")` and `:broadcast`, the head of the expression at the position (such as `:call` or `:.`), which must stay as it is |
| `transformation` | What the weave does to place Advice there. `:wrap` wraps the expression in a block. `:flatten_call` rewrites the multi-`for` generator to the `Base.Flatten` and `collect` calls Julia lowers it to. `:collect_typed` rewrites the typed comprehension to a call that evaluates the iterator before the type |
| `supported` | Whether the position accepts Advice and control-flow entries |
| `message` | The `ArgumentError` message `weave` gives when the position does not accept them; `nothing` when it does |
| `remedy` | An expression to select instead when the position does not accept them; `nothing` when it does |

A position with `Symbol("@.")` or `:broadcast` always has `supported=false`. The `@.` constraint goes away when the argument is expanded with `expand_dot_macro=true`, and the fused broadcast constraint when the outermost broadcast is selected. Where a macro argument is also inside an `@.` argument, the `Symbol("@.")` constraint is returned, as `weave` decides. `weave` throws `ArgumentError` at a position with `supported=false`, even with `strict=false`, so no preview can be made either. An aspect without Advice leaves the position unchanged, and its entry in a preview's `plans` is `:skipped_inactive`. For multi-`for` generators and typed comprehensions, the decision depends on the lowering of the running Julia. Except for `@.`, expressions inside a macro argument have no constraint.

```julia
using AspectWeaver

input = quote
    A = zeros(3)
    Base.@view A[1:2]
    A[1]
end
pc = @PointcutReference(:A)
result = select_joinpoints(input, pc)
@assert length(result.occurrences) == 2
constraint = only(outer_constraints(result))
@assert constraint.occurrence_id == result.occurrences[1].id
@assert constraint.outer === Symbol("@view") && constraint.required === :ref
@assert !constraint.supported
err = try
    weave(input, [Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))])
    nothing
catch e
    e
end
@assert err isa ArgumentError && err.msg == constraint.message
println((constraint.position, constraint.transformation, constraint.remedy))

preview = preview_weave(input, [Aspect(pc, AspectWeaver.Advices())])
selection = only(preview.selections)
@assert outer_constraints(preview.selection_input, selection.occurrences) ==
    [constraint]
```

```text
((4, 3), :wrap, "select an expression inside the `ref` argument of @view")
```

## Reusing prepared input

`prepare_inspection_context(input; dir=pwd(), strict=true, expand_dot_macro=false, query_cache_capacity=nothing)` creates an `InspectionContext` that holds the input and the preparation settings. Pass the created context as the first argument of `select_joinpoints`, `preview_weave` and `suggest_pointcuts`. For `query_cache_capacity`, see [Inspecting and clearing the selection cache](#Inspecting-and-clearing-the-selection-cache).

The second argument of `preview_weave(context, ...)` can be a vector of `Aspect`, a configuration snapshot or an `AspectBundle`. `preview_weave(context, bundle; config, sym_prefix, precedence, introductions, kwargs...)` returns the same result as passing the snapshot made by `inspect_aspects(bundle; config, sym_prefix, precedence, introductions)` to `preview_weave(context, snapshot; kwargs...)`. `config` defaults to the `strict` and `expand_dot_macro` of the context. A value that differs from the context raises `ArgumentError`. Without `introductions` the bundle's Introductions are used; given, it replaces them. The other keywords are `diagnostics`, `preserve_source`, `call_scope` and `detail`.

Creating a context follows the same strict exceptions as ordinary selection, and failures in preparation or index creation are thrown. If you need the failed stage and partial results, use `inspect_support`.

```julia
using AspectWeaver

input = :(identity(1))
pc = PC(:call_function; pattern=:identity)
context = prepare_inspection_context(input)
first = select_joinpoints(context, pc)
second = select_joinpoints(context, pc)
@assert length(first.occurrences) == 1
@assert length(second.occurrences) == 1
display(first.occurrences)

aspect = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))
preview = preview_weave(context, [aspect])
@assert preview.summary.selected_count == 1
@assert preview.summary.applied_count == 1
@assert input == :(identity(1))
println(preview.summary)
```

```text
1-element Vector{JoinPointOccurrence}:
 JoinPointOccurrence(1, "/call[@name='identity'][@argc='1']", :call, AspectWeaver.Weaving.FunctionCallNode, JoinPointLocation((1,), nothing, nothing, Symbol[]))
(selected_count = 1, applied_count = 1, issue_count = 0, kinds = Dict(:matched => 1))
```

A context is a snapshot of the original AST at creation time, the loaded includes, and the preparation settings. It is not updated automatically when the original AST or included files change. To reflect changes, create a new context.

`context.rawinput`, `context.selection_input` and `context.diagnostics` return copies of the original AST, the prepared AST and the diagnostics from preparation, respectively. `context.dir` is an absolute path, and `context.strict` and `context.expand_dot_macro` are the settings at creation time.

You can use `preview_weave(context, aspects; config, sym_prefix, diagnostics, precedence, introductions, preserve_source, detail)` and `preview_weave(context, snapshot; diagnostics, preserve_source, detail)`, which takes a configuration snapshot. For `detail`, see [Saving fewer fields](debugging.md#Saving-fewer-fields). If `config.strict` or `snapshot.config.strict` differs from `context.strict`, or `expand_dot_macro` differs from the context's setting, an `ArgumentError` is raised. Passing keywords that context calls do not accept, such as `dir` or `strict`, also results in an error.

ASTs and results returned from selection and preview are copies, so changes by the caller do not affect the context. Directly rewriting internal fields of a context is not supported.

Payloads of the input AST go through the same copy processing as ordinary selection and weave. The identity of Modules referenced by `GlobalRef` is preserved, and a Module object embedded as a literal in the AST, as well as a value that Base refuses to `deepcopy` because it holds a Module inside (such as the `:module => M` of an expanded docstring), is shared as it is instead of copied. Any other value that cannot be `deepcopy`ed raises the same exception as the ordinary API.

Use the same context sequentially. Concurrent calls and re-entering the same context from a generator are not supported. To investigate in parallel, create a separate context for each task.

## Inspecting and clearing the selection cache

A context keeps the results of the XPaths and combinations it evaluated in a cache, and reuses them in calls to `select_joinpoints`, `explain_selection`, `suggest_pointcuts`, and `preview_weave` without Introductions. `selection_cache_stats(context)` returns the state of the cache as a `NamedTuple` with the following fields.

| Field | Content |
| :--- | :--- |
| `entries` | The number of stored results |
| `result_slots` | The total number of occurrences in the stored results. A result stored under several keys is counted for each key |
| `hits` | The number of lookups answered from the cache |
| `misses` | The number of lookups that evaluated a query |

The counts are taken since the context was created or since the last `clear_selection_cache!`. Lookups are also counted for each side of a combination and each `Within` scope, so one selection can increase them more than once. Pointcuts that select zero-index reads, short-circuit or chained comparison expressions, or default arguments use a separate cache for each call and are not counted.

`clear_selection_cache!(context)` discards the stored results, resets the counts to 0, and returns `context`. The prepared AST, the XML index, the diagnostics and the included files are kept, so includes are not reread and the `@attr` preprocessing is not redone. Selections after the clear evaluate their queries again and return the same occurrence IDs, order and positions. Results returned before the clear do not change.

`prepare_inspection_context(input; query_cache_capacity=n)` keeps at most `n` results. A result evaluated after the limit is reached is returned without being stored, and the stored results remain. The default `nothing` sets no limit. 0 disables the cache. A negative value is an `ArgumentError`. The limit does not change results.

Zero-index reads, short-circuit and chained comparison expressions, and default arguments are not included as occurrences in the prepared XML index. Pointcuts that select them use a dedicated XML index for each combination of these kinds. `select_joinpoints` and `explain_selection` build the index inside the context when that combination is first selected and reuse it until the context is discarded. Combinations that are never selected get no index. These indexes are not query results, so `selection_cache_stats` does not count them and neither `clear_selection_cache!` nor `query_cache_capacity` applies to them. The memory of each combination's index is held until the context is discarded. Query results over a dedicated index refer to XML nodes of that index, so the context does not keep them; they go into a separate cache for each call. A `preview_weave` call given an Aspect that selects these rebuilds the input index on every call and does not keep a dedicated index in the context.

```julia
using AspectWeaver

input = :(identity(1) + identity(2))
pc = PC(:call_function; pattern=:identity)
context = prepare_inspection_context(input)
first = select_joinpoints(context, pc)
again = select_joinpoints(context, pc)
stats = selection_cache_stats(context)
@assert stats == (entries=1, result_slots=2, hits=1, misses=1)
println(stats)

clear_selection_cache!(context)
@assert selection_cache_stats(context) == (entries=0, result_slots=0, hits=0, misses=0)
after = select_joinpoints(context, pc)
@assert [o.id for o in after.occurrences] == [o.id for o in first.occurrences]
@assert length(first.occurrences) == 2

bounded = prepare_inspection_context(input; query_cache_capacity=0)
@assert length(select_joinpoints(bounded, pc).occurrences) == 2
@assert selection_cache_stats(bounded).entries == 0
```

```text
(entries = 1, result_slots = 2, hits = 1, misses = 1)
```

## Listing the files preprocessing read

`included_files(x)` returns the files that preprocessing read for literal `include`s, as a `Vector{IncludedFile}` in reading order. `x` can be an `InspectionContext`, a `SelectionResult`, a `SupportInspection`, a `CompactSupportInspection` or a `CountSupportInspection`. `SelectionResult`, `SupportInspection`, `CompactSupportInspection` and `CountSupportInspection` also hold the same list in their `included_files` field. The returned array is a copy, so changing it does not affect the result or the context. For a context, it returns the files read once at creation, and the selections and `preview_weave(context, ...)` of that context use the same list.

`IncludedFile` has the following fields.

| Field | Contents |
| :--- | :--- |
| `path` | Normalized absolute path of the file read |
| `from` | File the `include` was written in. For a file preprocessing read, its `path`; for an `include` written directly in the input AST, the file name of the preceding line information as it is. `nothing` without line information |
| `line` | Line the `include` was written on: the line number of the preceding line information, or `nothing` without it |
| `mode` | `:static` means the file's statements were expanded in place, at a statement position such as the top level of a file. `:runtime` means a non-statement position such as a function body, where the woven statements are evaluated at the module's global scope at run time. Both are woven |

Each file comes before the files it includes. Including the same file twice gives two entries. An `include` inside a quote is not read and is not listed. When the preparation of `inspect_support` fails, the files read before the failure are returned.

```julia
using AspectWeaver

mktempdir() do dir
    write(joinpath(dir, "child.jl"), "identity(2)
")
    main = joinpath(dir, "main.jl")
    source = "include(\"child.jl\")
load() = include(\"child.jl\")
"
    input = Meta.parseall(source; filename=main)
    context = prepare_inspection_context(input; dir=dir)
    files = included_files(context)
    @assert [file.mode for file in files] == [:static, :runtime]
    @assert all(file -> file.path == joinpath(dir, "child.jl"), files)
    @assert [(file.from, file.line) for file in files] == [(main, 1), (main, 2)]
    result = select_joinpoints(context, PC(:call_function; pattern=:identity))
    @assert result.included_files == files
    println([(basename(file.path), file.line, file.mode) for file in files])
end
```

```text
[("child.jl", 1, :static), ("child.jl", 2, :runtime)]
```

## Side effects that occur even during inspection

`inspect_support` and context creation run preprocessing, which reads the files of literal `include`s. Macros inside `@attr` are not expanded. They therefore cannot be used to avoid the side effects of file loading. `preview_weave(context, ...)` also runs generators. For the differences between APIs, see [What the inspection APIs run](debugging.md#What-the-inspection-APIs-run).

## Checking Pointcut DSL against cases

`check_pointcut_cases(dsl, cases; dir=pwd(), strict=true, expand_dot_macro=false, limits=PointcutDSLLimits())` reads the DSL once with `parse_pointcut(dsl; limits)` and compares each source's static selection count with its expected count. Each case is a NamedTuple requiring `name`, `source` and `expected_count`, with an optional `filename`.

```julia
using AspectWeaver
result = check_pointcut_cases("PC(:call_function; pattern=:identity)", [
    (name="positive", source="identity(1)", expected_count=1),
    (name="negative", source="other(1)", expected_count=0),
])
@assert result.passed && result.completed
@assert [row.actual_count for row in result.cases] == [1, 0]
```

`name` must be a nonempty string. `source` and `filename` must also be strings; `AbstractString` values are converted to `String`. The default filename is `"none"`. `expected_count` must be a nonnegative integer within the range of `Int`; `Bool` is rejected. Unknown fields, missing required fields and invalid types raise `ArgumentError` with fixed text before any source preprocessing. `dir` must be a string, `strict` and `expand_dot_macro` must be `Bool`, and `limits` must be a `PointcutDSLLimits`. All case values are copied before inspection, and caller inputs remain unchanged. Duplicate names are allowed; `case_index` is the one-based input position.

The result is a plain NamedTuple with these fields.

| Field | Contents |
| :--- | :--- |
| `passed` | Whether every case succeeded at every stage and matched its expected count |
| `completed` | Whether every validated case reached a result row, including failed cases |
| `pointcut_status` | `"success"` when the DSL was read, otherwise `"error"` |
| `status` | `"success"`, `"case_failure"` or `"pointcut_parse_error"` |
| `static_only` | Always `true` |
| `cases` | A vector of case results in input order |

Each row has `case_index`, `name`, `filename`, `expected_count`, `actual_count`, `guarded_count`, `passed`, `static_only=true`, `status`, `stages` and `diagnostics_count`. Its `status` is `"success"`, `"count_mismatch"` or `"stage_error"`. `stages` is a NamedTuple of `parsing`, `preparation`, `indexing` and `selection`, each holding `"success"`, `"error"` or `"not_run"`. A failed stage leaves `actual_count` and `guarded_count` as `nothing`, distinct from a successful zero count. `diagnostics_count` is the diagnostic count after source parsing succeeds, or `nothing` when parsing fails.

Invalid DSL yields `completed=false`, `status="pointcut_parse_error"` and empty `cases`. An empty suite still parses the DSL and, on success, yields `passed=true` and `completed=true`. Ordinary stage failures allow later cases to continue. Exceptions treated as fatal by the existing inspector, including process-control and resource exceptions, propagate. The result contains no DSL, source, AST, exception, message or diagnostic payload. Existing `report_data` and `report_json` schemas remain unchanged.

### Limiting the DSL read

Passing a `PointcutDSLLimits` as `limits` applies those limits only to reading the DSL. The default is `PointcutDSLLimits()`, and a call that omits it returns the same result as before. As with `parse_pointcut(dsl; limits)`, the limits decide whether the DSL can be read. `max_bytes` counts UTF-8 bytes, not characters. A DSL rejected by a limit gives the same `pointcut_parse_error` result as an invalid DSL (`completed=false` and empty `cases`), and no case source is preprocessed. The limits do not apply to case sources, counts or expected positions. A `limits` value that is not a `PointcutDSLLimits` raises `ArgumentError` with fixed text. The limits last for one call only and are not kept for later calls.

### Checking expected positions

To tell apart a case that selects the right number of places from one that selects the wrong places, add an optional `expected_positions` to the case. It is a vector of integer tuples with as many elements as `expected_count`.

```julia
using AspectWeaver
dsl = "PC(:call_function; pattern=:save)"
report = inspect_support_source("save(1); unsafe(2)", [parse_pointcut(dsl)]; detail=:compact)
positions = [o.location.position for o in only(report.support.selections).occurrences]
result = check_pointcut_cases(dsl, [
    (name="save", source="save(1); unsafe(2)", expected_count=1, expected_positions=positions),
])
@assert result.passed
```

A case with `expected_positions` is inspected with `detail=:compact`. The `location.position` of each selected occurrence is collected, and the case passes only when the count matches and the two sets of positions are equal, regardless of order. A case without it keeps the `detail=:counts` path and its row fields.

A position is a path in the AST of that case's source after preprocessing. It is not a source line, a mapping between revisions, or the result of a runtime condition. Take expected values from `inspect_support_source(...; detail=:compact)` with the same preprocessing; counting by hand drifts when `include`, `@attr` or `@.` expansion changes the tree.

A malformed value (not a vector, a non-tuple element, a non-integer element, `Bool`, or out of `Int` range), duplicates, and a length different from `expected_count` raise a fixed-message `ArgumentError` before preprocessing. Caller values are never passed to `show`.

A row with positions has, besides the usual fields, `expected_positions`, `actual_positions`, `missing_positions` and `unexpected_positions`, each a sorted vector of integer tuples. When the selection fails, `actual_positions`, `missing_positions` and `unexpected_positions` are `nothing`, distinct from a successful zero count. When the count matches but the positions differ, `status` is `"position_mismatch"`. Distinct occurrences can share one AST position; the actual positions are then repeated and do not equal the expectation. A row holds only tuples and counts, never source or AST. `guarded_count` remains the number of static candidates with runtime conditions, separate from the position check.

Each case uses the preprocessing and selection of `inspect_support_source(...; detail=:counts)`. Literal bare `include` reads files recursively relative to `dir`, including includes inside functions. `dir` is not a containment boundary; provide trusted source. Preprocessing handles `@attr` and explicitly enabled `@.`. It does not expand arbitrary macros, execute source bodies or call Advice or Introduction generators. `guarded_count` counts static candidates with runtime conditions, rather than the results of executing those conditions.

The default `strict=true` treats unsupported syntax as failure. Explicit `strict=false` preserves the existing inspector's partial selection and diagnostics. In that mode, `passed=true` does not certify complete language support; check `diagnostics_count` too.
