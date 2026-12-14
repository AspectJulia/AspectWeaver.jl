# Diagnosing weave results

[日本語](../ja/diagnostics.md)

Diagnostics record the number of positions each Aspect selected, the number of positions where Advice was applied, and the reasons Advice could not be applied. Use them to check that a Pointcut selected the intended positions, and to find why weaving stopped on unsupported syntax.

Create `diagnostics = WeaveDiagnostic[]` and pass it to `weave(expr, aspects; diagnostics)`; structured results are appended to that array. You do not need a log of the full generated code. In the following example, the first Aspect selects two places and the second selects none.

```julia
using AspectWeaver

code = quote
    load(x) = x
    load(1)
    load(2)
end
before = @AdviceBefore(jp -> :(() -> nothing))
aspects = [
    Aspect(@PointcutCallFunction(:load), before),
    Aspect(@PointcutCallFunction(:save), before)
]
diagnostics = WeaveDiagnostic[]
weave(code, aspects; diagnostics)
@assert [(d.aspect_index, d.kind, d.selected_count, d.applied_count) for d in diagnostics] ==
        [(1, :matched, 2, 2), (2, :no_match, 0, 0)]
```

Use `preview_weave` to check the selected locations and the code before and after weaving together, and `summarize_diagnostics` to summarize the counts of saved diagnostics. [Selection and before/after comparison](debugging.md#Selection-and-before-and-after-comparison) has examples and the scope of the summary.

Each `WeaveDiagnostic` record has the following fields.

| Field | Content |
| :--- | :--- |
| `kind` | One of `:matched`, `:no_match`, `:unsupported`, `:invalid_input`, `:internal_error` and `:output_limit` ([Output size limit](#Output-size-limit)) |
| `aspect_index` | 1-based index in the sequence that was passed; `nothing` for errors that concern the whole run |
| `selected_count` | Number of nodes selected by XPath |
| `applied_count` | Number of planned applications excluding unsupported locations. Runtime suppression by [dynamic conditions](pointcuts.md#Runtime-conditions) and woven cflow entries are not counted |
| `advices` | Kinds of Advice |
| `locations` | Sequence of `JoinPointLocation`, each with `position` (a tuple of child indices in the preprocessed AST), `file`, `line` and `attributes` |
| `message` | Description |
| `exception` | The original exception; for an unsupported-construct exception with location attached, that exception |
| `backtrace` | For an exception inside a generator, the `catch_backtrace()` taken where the generator call is caught; `nothing` for other records |
| `message_fallback` | `true` when `showerror` of the exception failed and `message` (for an unsupported-construct exception, its part for the original exception) is the fallback text naming the exception type |

If a later generator or similar step fails, an earlier `:matched` does not guarantee that the transformation succeeded. For a hand-built AST without line numbers, `file` and `line` are `nothing`. Even when the output is configured to strip line numbers, diagnostics use the line numbers of the input.

The default is `AspConfig(strict=true)`; switch to lenient mode with `weave(...; strict=false)` or `AspConfig(strict=false)`. In strict mode, detected unsupported syntax (broadcast calls with WithArgs, Around on `@generated` functions and so on) becomes an `ArgumentError`, and the extent of the location information depends on the kind of error. In lenient mode, the Advice at that location is omitted, the original code is kept and a diagnostic is recorded. If no array is passed, a warning is logged. Advice for supported children and other locations is still applied. Weaving stops even in lenient mode in the following cases.

- Invalid input, such as invalid XPath, invalid input types or Before on an object. A violation of a generator's argument count or return type is also invalid input
- An exception inside a generator. It is recorded as `:internal_error` and the same exception is rethrown. The exception type is not changed. Violations of an Introduction generator's arguments or return type, and collision and invalid-field errors, are also recorded as `:internal_error`, without a location.

When a generator fails in `weave` (a violation of the arguments or the return type, or an exception inside it), the diagnostic has the number of that Aspect in `aspect_index`, the kind of the failed Advice (such as `:before`) as the one element of `advices`, and the target location as the one element of `locations`. The message and the log show the same Aspect and location ([Adding expressions and composing Advice](advices.md#Adding-expressions-and-composing-Advice)).

The diagnostic of an exception inside a generator holds the backtrace of that exception in `backtrace`. `stacktrace(d.backtrace)` turns it into a list of frames, and `Base.show_backtrace(stdout, d.backtrace)` displays it. The backtrace is taken only on failure, without running the generator again or copying the exception. It is not included in the diagnostics of `report_data` and `report_json`.

## When the call evaluation order cannot be determined

When the order in which the callee and arguments are determined, as required by Advice with WithArgs, Around, dynamic conditions or control-flow entries, cannot be preserved, `:unsupported` is recorded. In strict mode, weaving throws an `ArgumentError` that shows the target call, the reason and a workaround. In lenient mode, that Advice and those control-flow entries at the call are omitted, the call is kept as it is, and a diagnostic with its location is recorded. Advice such as Before without arguments at the same call and Advice at other locations is still applied.

A rejection of the code a generator returned by the capture audit of generated Advice also records `:unsupported`. In strict mode, it throws an `ArgumentError` without a structured `JoinPointLocation`. Investigate it from the target expression, the reason and the workaround in the message. In lenient mode, all Advice that the Aspect weaves into that call is left out, and a diagnostic with the `aspect_index` and one location remains. The generator of the rejected Advice is still called only once. Advice of other Aspects at the same call and Advice at other places are applied.

In the following fragment, the bindings outside `identity(x)` cannot be checked. Selection itself is possible, but Advice that determines the arguments cannot be woven. Strict mode stops, and lenient mode keeps the call as it is.

```julia
using AspectWeaver

input = :(identity(x))
pc = @PointcutCallFunction(:identity)
aspect = Aspect(pc, @AdviceBeforeWithArgs(jp -> :((args, info) -> 0)))
@assert length(select_joinpoints(input, pc).occurrences) == 1
failure = try
    weave(input, [aspect])
    nothing
catch err
    err
end
@assert failure isa ArgumentError
records = WeaveDiagnostic[]
kept = weave(input, [aspect]; strict=false, diagnostics=records)
owner = Module(gensym(:KeptCall))
Core.eval(owner, :(x = 3))
@assert Core.eval(owner, kept) == 3
@assert any(d -> d.kind == :unsupported &&
    occursin("call_scope=:complete", d.message) && length(d.locations) == 1, records)
println([d.kind for d in records])

complete = quote
    function work(x)
        identity(x)
    end
    work(3)
end
output = weave(complete, [aspect]; call_scope=:complete)
@assert Core.eval(Module(gensym(:RecoveredCall)), output) == 3
```

```text
[:unsupported, :matched]
```

To work around this, pass a program that meets the [conditions for complete input](weave.md#Call-Advice-input-scope) and specify `call_scope=:complete`, or rewrite the code into a form allowed for fragments, such as literal arguments or a callee expression that is determined as a value before the arguments. Merely adding the option to the same fragment cannot guarantee the omitted outer bindings or later captures.

## Expected selection counts

`weave` records `:no_match` and continues when an Aspect selects nothing, so the transformation succeeds when a rename leaves an Aspect without a selection or a broad Pointcut selects too much. For named Aspects (`Aspect(...; name)`), `expect_matches` declares how many occurrences each statically selects; outside that count, no result is returned. For example, specify `expect_matches=Dict(:audit_save => 1, :trace => 1:10)`.

- The value is a `Dict`, vector or tuple of `name => count` pairs. A count is a nonnegative integer (exactly that count) or a nonempty range of nonnegative integers (such as `1:10`).
- The count is the diagnostics' `selected_count`: the occurrences the Pointcut statically selects. It does not count how often a [dynamic condition](pointcuts.md#Runtime-conditions) passes at run time, the woven CFlow entries, or `applied_count`. Locations left out without strict still count as selected.
- The check runs after the selections of every Aspect and the CFlow entries are decided and before any ordinary Advice generator runs. It throws an `ArgumentError` naming the Aspect, the expectation and the actual count, and records one `:invalid_input` in `diagnostics`. With one Aspect outside its count the record has that `aspect_index`; with several it has `nothing` and the message lists them all. It also throws with `strict=false`.
- Introductions are applied before this check and their generators run first. Undoing an Introduction generator's run on a violation is not guaranteed.
- Unknown names, a repeated name and other values throw an `ArgumentError` before preprocessing and record `:invalid_input`. Unnamed Aspects cannot be named in it.
- Without it (the default `nothing`), the behavior and the generated code are as before.
- `weave` and `preview_weave` (including `try_preview_weave`) take it with a list of Aspects, a configuration snapshot (`AspectConfiguration`) or a bundle (`AspectBundle`). With a snapshot, the names are those of the Aspects in its `aspects`. With a bundle, they are the qualified names in the snapshot built from the bundle (`Symbol("Provider.audit_save")` for the key `audit_save` of the owner `Provider`). The key alone, `:audit_save`, is an unknown name, and the error message shows the matching qualified name. `preview_weave` with an `InspectionContext`, `include_weaved`, `setupasp` and the registered transformation functions do not take it.

```julia
using AspectWeaver

input = quote
    save(x) = x
    save(1)
end
audit = Aspect(@PointcutCallFunction(:save), @AdviceBefore(jp -> :(() -> nothing));
    name=:audit_save)
output = weave(input, [audit]; expect_matches=Dict(:audit_save => 1))
@assert Core.eval(Module(gensym(:ExpectedSave)), output) == 1

renamed = :(store(1))
failure = try
    weave(renamed, [audit]; strict=false, expect_matches=Dict(:audit_save => 1))
    nothing
catch err
    err
end
@assert failure isa ArgumentError
println(failure.msg)
```

```text
expect_matches not met: Aspect :audit_save selected 0 occurrences, expected 1
```

## Output size limit

Stacking conditional `@AdviceRewrite` at one position roughly doubles the generated code per layer ([Runtime conditions](pointcuts.md#Runtime-conditions)). In a large function, generation, display and compilation become heavy. A positive integer for `max_output_nodes` declares an upper limit on the size of the generated code; over it, no result is returned. For example, specify `weave(expr, aspects; max_output_nodes=200_000)`.

- What is counted is the number of `Expr` occurrences in the syntax tree. A single `Expr` object placed at several positions counts once per position. Counting enters `Expr` arguments and `QuoteNode` values; `:line` line metadata does not count.
- At each position, every time an Advice layer is built, from the inside out, the code up to that layer is counted. For a conditional `@AdviceRewrite` layer, this is the sum of both branches, the replacement and the original expression, and the code the layer adds. The weave stops at the layer over the limit, so the `@AdviceRewrite` generators of the outer layers do not run. At the end, the whole returned output is also counted. Both counts stop once they pass the limit.
- When the code of a layer is counted, the `:block` and `:toplevel` nodes at its root are not counted, because a top-level statement is returned with them flattened. When the whole output is within the limit, the layer checks also stay within it, except when an outer layer or an `@AdviceRewrite` at an enclosing position makes the code smaller. Even then, an inner layer over the limit is rejected.
- The size is not estimated before generators run in order to reject early, since a generator may also make the code smaller. As without a limit, each generator runs once, and the size after the rewrite is counted. When the weave stops over the limit, the allocations and side effects of the generators that already ran are not undone.
- Over the limit, the weave throws an `ArgumentError` without leaving out any Advice, also with `strict=false`, and records one `:output_limit` in `diagnostics`. When a layer is over the limit, the message shows the limit, the layer number (the outermost layer is 1) and the number of layers, the index and name of the Aspect, the AST position, the source location and the count. The record has the `aspect_index` of that Aspect, the kinds of the Advice of that layer in `advices`, and one location in `locations`. When the whole output is over the limit, `aspect_index` is `nothing` and `locations` is empty. The count is the value where counting stopped, one more than the limit.
- Generated Advice on an `@generated` function is not counted per layer; it is counted in the whole output.
- One check walks at most one more `Expr` than the limit. Within the limit, the check of each layer walks the code up to that layer, and the last check walks the whole output.
- Integers below 1, `Bool` and non-integer values throw an `ArgumentError` before preprocessing and record `:invalid_input`.
- Without it (the default `nothing`), the behavior and the generated code are as before.
- `weave` and `preview_weave` (including `try_preview_weave`) take it with a list of Aspects, a configuration snapshot (`AspectConfiguration`) or a bundle (`AspectBundle`). Over the limit, `try_preview_weave` returns a `PreviewFailure` at stage `:weave`. `preview_weave` with an `InspectionContext`, `include_weaved`, `setupasp` and the registered transformation functions do not take it.

In the following example, the output of two layers stays within the limit. With four layers, the second layer from the outside goes over the limit, and the generator of the layer outside it does not run.

```julia
using AspectWeaver

input = quote
    enabled(_) = true
    work(x) = x
    work(1)
end
calls = @PointcutCallFunction(:work) & RuntimeIf(:enabled)
steps = [Aspect(calls, @AdviceRewrite((jp, ex) -> :($ex + $i)); name=Symbol(:step, i))
    for i in 1:4]
output = weave(input, steps[3:4]; max_output_nodes=1_000)
@assert Core.eval(Module(gensym(:Bounded)), output) == 8

records = WeaveDiagnostic[]
failure = try
    weave(input, steps; strict=false, diagnostics=records, max_output_nodes=60)
    nothing
catch err
    err
end
@assert failure isa ArgumentError
limit = last(records)
@assert limit.kind == :output_limit && limit.exception === failure
@assert startswith(failure.msg, "max_output_nodes = 60 exceeded: the code of layer 2 of 4")
println((limit.aspect_index, limit.advices, length(limit.locations)))
```

```text
(2, [:around], 1)
```
