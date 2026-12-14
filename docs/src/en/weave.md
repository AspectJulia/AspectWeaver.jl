# Top-level weaving and AST transformation

[日本語](../ja/weave.md)

Choose the weaving entry point by how the target code is given and what is done with the result.

| Entry point | Target | Result |
| :--- | :--- | :--- |
| `@weave aspects begin ... end` | The wrapped code | Executed in place; returns the value of the last expression |
| `@asp begin ... end` after `@setupasp aspects` | The wrapped code | Executed in place, using the registered Aspect list and settings |
| `weave(expr, aspects)` | An `Expr` | Returns the transformed AST without executing it |
| `include_weaved(scope, path)` | The part of a file after `@useasp` | Evaluated in `scope` ([Source input API](source-api.md)) |
| `asp_code(expr)`, `asp_src(path)` | An `Expr`, a whole file | Transformed with the registered settings and evaluated. `asp_code_nr` and `asp_src_nr` return the AST ([Transforming whole files and ASTs](source-api.md#Transforming-whole-files-and-ASTs)) |

Use `@weave` to weave in a single place, `@setupasp` and `@asp` to use the same Aspect list in several places, and `weave` to inspect the result of the transformation or to evaluate it yourself.

## Running code wrapped in `@weave`

To place function definitions and assignments at the caller's top level, wrap the target in `@weave aspects begin ... end`. In the following example, Advice is called before `work` runs, and the result is stored in `result`.

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]

@weave aspects begin
    function work(x)
        return x + 1
    end
    result = work(2)
    result
end

@assert result == 3
@assert events == [:enter]
@assert work(4) == 5
```

`work` and `result` are defined in the caller's Module. No separate Module or local scope is created for the wrapped code, and the value of the last expression is returned. Because the macro's result is evaluated as one block, a `local` declaration directly in the body spans the whole body. A literal `include` inside the body is never expanded in place, because the macro cannot tell a top-level position from a function body; it runs at run time in the module's global scope, as `include` does, with the child woven at expansion. Declarations that are legal at top level, such as `using`, `import`, `export`, `const`, `struct` and `macro`, can also be placed there. `return` follows Julia's own behavior at that location; the macro does not create a new function to return from. Weaving targets only the explicitly wrapped code.

### Preparing Aspects and options in advance

`@weave` reads the Aspect list and the options at macro expansion time. These expressions are evaluated once each, in the order written, in the global environment of the caller's Module. Values available at that point are used; local variables of a function, or variables first created by running the wrapped code, cannot be passed. The program body runs as the transformed code. Because Advice generators are called during transformation, also take care with their side effects.

Options are specified as `name=value` between the Aspect list and the body.

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]

work(x) = x + 1

@weave aspects config=AspConfig(preserve_linenumbernodes=true) begin
    work(2)
end
```

The names that can be specified are the eight names `config`, `dir`, `sym_prefix`, `strict`, `diagnostics`, `precedence`, `introductions` and `call_scope`, with the same meaning as the [keywords of `weave`](#Getting-only-the-AST-with-weave). Any other name results in an `ArgumentError`. `expect_matches` and `max_output_nodes` cannot be specified for `@weave`; use them with `weave` and `preview_weave`. The configuration defaults are the same as for `weave`, with `preserve_linenumbernodes=false`. `dir` is the parent directory of the calling file, or the working directory in a REPL without a file. An unquoted literal `include("path.jl")` is loaded during transformation relative to this base. Do not pass `call_scope=:complete`, which assumes that the body is a complete program, somewhere other than top level, such as a function body.

## Registering the same settings with `@setupasp`

To use the same settings in several regions, register the tools in the caller's Module. Each of the following examples runs on its own, and the latter runs the registration and `@asp` as separate top-level evaluations.

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]

@setupasp aspects config=AspConfig()
```

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]

@setupasp aspects config=AspConfig()

@asp begin
    function work(x)
        return x + 1
    end
end
@assert work(2) == 3
```

The function form is `setupasp(aspects; config=AspConfig(), scope=Main, sym_prefix=gensym(), precedence=[], introductions=[])`. It registers the transformation functions (`asp_code`, `asp_src`, `asp_code_nr`, `asp_src_nr`) and macros (`@asp`, `@asp_nr`) in `scope`. The name prefix `asp` can be changed with `toolsetname_header` of `AspConfig`. To check in advance whether the registration is possible, use `check_registration` ([Public API and reference tables](api.md#Transformation-entry-points)).

`@setupasp` is a helper macro that calls `setupasp(...; scope=caller)` (where `caller` is the calling Module) at run time, and accepts `config`, `sym_prefix`, `precedence` and `introductions`. It does not accept an explicit `scope`. If the registration and `@asp` are combined in the same outer `begin ... end`, `@asp` is expanded before the registration runs, so this cannot be used for the first registration. In a REPL as well, run the registration and then use `@asp` in the next input.

The existing `setupasp(aspects; scope=@__MODULE__)` followed by `@asp begin ... end` can also handle top-level code. `@asp` and `@asp_nr` transform their body by the same rules as `@weave` (the span of a `local` directly in the body, and the run-time evaluation of a literal `include`). The default `scope` of `setupasp` is `Main`, so specify the registration target when using it in another Module. `@setupasp` fills in this specification, and `@weave` skips registering the tools in advance.

To weave the rest of a file after its settings, place `@useasp` and load the file with `include_weaved`. See [File execution examples and scope conditions](source-api.md).

## Getting only the AST with `weave`

To inspect the code before and after transformation together with the selected locations, use `preview_weave` from [Inspecting selection and generated code](debugging.md). A saved generated AST can be displayed with `render_preview`.

`weave(expr, aspects=Aspect[]; ...)` returns a new AST. The keywords are as follows.

| Keyword | Default | Contents |
| :--- | :--- | :--- |
| `config` | `AspConfig()` | The weaving settings ([Configuration and errors](configuration.md)) |
| `dir` | `pwd()` | The base directory for loading a literal `include("path.jl")` |
| `strict` | `config.strict` (`true`) | Whether Advice on unsupported syntax is an `ArgumentError` ([Diagnosing weave results](diagnostics.md)) |
| `diagnostics` | `nothing` | When a `WeaveDiagnostic[]` is passed, the results of selection and application are appended to it |
| `precedence` | No constraints | Constraints on Aspect precedence ([Aspect precedence](advices.md#Aspect-precedence)) |
| `introductions` | None | A list of `Introduction`s that add declarations to structs ([Introduction](introductions.md)) |
| `call_scope` | `:fragment` | The scope of the input passed to WithArgs and Around on calls ([Call Advice input scope](#Call-Advice-input-scope)) |
| `expect_matches` | `nothing` | Declares the number of selections for each named Aspect ([Expected selection counts](diagnostics.md#Expected-selection-counts)) |
| `max_output_nodes` | `nothing` | The limit on the size of the generated code ([Output size limit](diagnostics.md#Output-size-limit)) |
| `sym_prefix` | A `gensym` for each call | The prefix for the names of temporary variables in the generated code. Normally not specified |
| `preserve_source` | `false` | With `true`, the line numbers of the input are kept in the output regardless of the configuration |

It does not modify the input, and does not execute or register the target program, generated Advice callbacks, function definitions or module definitions. The caller can evaluate the returned AST with `Core.eval(scope, ast)`. [Precedence constraints](advices.md#Aspect-precedence) are validated before generators are called.

Advice generators are called during transformation. Users are responsible for the side effects of the generators themselves. As preprocessing, an unquoted `include("literal/path.jl")` loads the file relative to `dir`, and `@attr` is converted into internal metadata. A literal `include` outside a top-level statement position (a function body, `let`, `try`, `if`, a closure, the right side of `=`) has its child file woven, and is evaluated at run time in the global scope of the Module with the child file's `SOURCE_PATH` set, as Julia's include does. Unlike Julia's include, its relative path is resolved at transformation time against the same base, not at run time. When a child file expanded in place is empty, a `nothing` statement, the value of its `include`, is left. Preprocessing runs even for an empty Aspect list. includes and macros inside quoted code are not expanded. For how this compares with the inspection APIs, see [What the inspection APIs run](debugging.md#What-the-inspection-APIs-run). Tools registered by `setupasp` use the same transformation, and `*_nr` returns the AST.

```julia
using AspectWeaver
input = :(identity(3))
output = weave(input)
@assert Core.eval(Module(:Preview), output) == 3
```

## Call Advice input scope

Advice that determines the call target and arguments in advance, such as Advice with WithArgs or Around, must preserve the evaluation order of the original callee. `call_scope` specifies the range of input that can be used for that judgment. The default is `:fragment`. APIs that only perform selection, and Advice that does not use this determination step, do not need a complete-input declaration.

| Input | Handling |
| :--- | :--- |
| `:fragment` with literal arguments that involve no evaluation | Allowed. This covers numbers, strings, quoted values, tuples consisting only of these, and similar values |
| `:fragment` with a callee that is itself a call, index or property expression, a type application `T{...}` or a type assertion `x::T` | Allowed on supported runtimes, because the target can be determined as a value before the arguments |
| `:fragment` passing arguments that may involve evaluation to a symbol or `GlobalRef` callee | Because the surrounding bindings and captures are unknown, the target call Advice is rejected with a diagnostic |
| `:complete` | Analyzes the bindings, assignments and captures within the required input, and preserves the evaluation order of supported syntax. At global scope, including a top-level statement that declares a `local`, calls inside `try`, generators and comprehensions are rejected |

Even when the permission conditions in the table are met, captures by generated Advice are audited. For fragments, the generated callback must also not depend on unknown outer local bindings. Use regular argument declarations, literals, expressions that use the arguments, explicit local temporary variables and the like, and identify the binding of external helpers with `GlobalRef`. For example, even for a fragment with literal arguments, if the generated Advice refers to `push!(events, ...)` by a bare name, it is rejected because that name may capture an outer local variable that was not provided. Pass complete input, or make the bindings of the helper and the storage target explicit.

In this check, a bare `nothing` is also treated as an unbound name. For a Before callback that does nothing, an expression that returns `0`, as in the following example, can be used. For Around, `p -> p()`, which refers only to its own argument, satisfies this condition. Syntax that cannot be checked, such as generated callbacks with typed arguments or default arguments, is rejected for fragments.

When an unbound name is rejected, the error message names the first such name and how to avoid it. Interpolating the value in the generator, as in `:((args, info) -> $nothing)`, puts the value rather than a name into the generated code, so it passes this check. When complete input including the surrounding bindings can be passed, `call_scope=:complete` can also be used.

In the following example, the argument `3` involves no evaluation, so the fragment can be woven as is.

```julia
using AspectWeaver

aspect = Aspect(@PointcutCallFunction(:identity),
    @AdviceBeforeWithArgs(jp -> :((args, info) -> 0)))
output = weave(:(identity(3)), [aspect])
@assert Core.eval(Module(gensym(:LiteralCall)), output) == 3
```

On the other hand, when an argument reads a local variable, pass the complete lexical program that contains the call. The following example is rooted at the top level and includes the function's arguments and body in the same input.

```julia
using AspectWeaver

aspect = Aspect(@PointcutCallFunction(:identity),
    @AdviceBeforeWithArgs(jp -> :((args, info) -> 0)))
input = quote
    function work(x)
        identity(x)
    end
    work(3)
end
output = weave(input, [aspect]; call_scope=:complete)
@assert Core.eval(Module(gensym(:CompleteCall)), output) == 3
```

`call_scope=:complete` is a declaration by the caller that it "passed a fully expanded, complete outer lexical program rooted at the top level". It includes outer local bindings, assignments and captures by the original closures. The mere appearance of having passed a whole function is not sufficient. Even with `:complete`, the target call is rejected, or the result is not guaranteed, in the following cases.

- If the scope information needed to preserve the evaluation order cannot be confirmed, because of unexpanded macros, `eval` that changes bindings, or the like, the target call is rejected.
- If captures of outer local variables cannot be determined, because of child scopes that cannot be analyzed or references hidden inside typed signatures, the affected outer calls are also rejected. Default argument expressions are analyzed ([rules for defaults](calls.md)).
- Calls inside the body of a `struct` definition, inner constructors included, are rejected because the body's scope is not analyzed. A `struct` definition at the top level or directly in a module only creates the global binding of the type name, so it does not prevent the analysis of calls outside the definition. A `struct` definition inside a local scope such as `let` also rejects the calls in that scope and in the enclosing local scopes.
- Inserting the returned AST into a new outer function or closure, or adding outer captures afterwards, is not guaranteed.

When a call is rejected because a construct such as an unexpanded macro stops the scope analysis, the error message (with `strict=false`, the diagnostic message) names the kind and name of the first construct that stopped the analysis, and adds its file:line when the location is known; for example `(first: macro call Threads.@spawn at script.jl:3)`. One construct in an enclosing scope stops the analysis of that whole scope, so calls that read names unrelated to the construct are also rejected. To avoid this, pass the expression expanded with `macroexpand(Main, input)` or the like, or remove the construct. For constructs other than macros, remove the construct or move the call out of its scope. For calls inside the body of a `struct` definition, the message gives the reason in the `struct` item above.

The runtimes that support the evaluation order of arguments that involve evaluation are Julia 1.10 and 1.11–1.14. When the callee is read depends on the bindings and the call syntax, and keywords and splats also follow the original Julia syntax. Do not apply it by guesswork to unconfirmed runtimes or unsupported syntax. For the `:fragment` limitation on when an update assignment reads its operator in Julia 1.10, see [References and assignment](references.md). For how to check rejections and workarounds, see [Diagnostics](diagnostics.md#When-the-call-evaluation-order-cannot-be-determined).
