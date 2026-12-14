# Configuration and errors

[日本語](../ja/configuration.md)

`AspConfig` is a value that holds the weaving settings. Create it by specifying fields as keywords, and pass it as the `config` of `weave`, `@weave` or `setupasp`.

```julia
using AspectWeaver

code = quote
    work(x) = x + 1
    work(1)
end
aspects = [Aspect(@PointcutExecutionFunction(:work), @AdviceBefore(jp -> :(() -> nothing)))]
config = AspConfig(strict = false, preserve_linenumbernodes = true)
output = weave(code, aspects; config)
@assert Core.eval(Module(gensym(:Configured)), output) == 2
```

| Field | Default | Contents |
| :--- | :--- | :--- |
| `strict` | `true` | Makes Advice on unsupported syntax an `ArgumentError`. With `false`, the Advice at that location is omitted and a diagnostic is recorded ([Diagnosing weave results](diagnostics.md)). It can also be given as the `strict` keyword of `weave` |
| `preserve_linenumbernodes` | `false` | With `true`, the line numbers of the input (`LineNumberNode`) are kept in the output AST. With `false`, they are removed |
| `expand_dot_macro` | `false` | With `true`, Base's `@.` is expanded before selection, so its inside can be selected |
| `debug_print_generated_syntax_tree` | `false` | With `true`, the full generated code is written to the log |
| `toolsetname_header` | `:asp` | The prefix of the names of the functions and macros that `setupasp` registers. With `:asp`, it registers `asp_code`, `asp_src`, `asp_code_nr`, `asp_src_nr`, `@asp` and `@asp_nr` |
| `preserve_module` | `false` | With `true`, each module of the input is kept as it is, and the woven module is renamed and emitted beside it |
| `newname_prefix`, `newname_suffix` | `nothing` | The Symbols placed before and after the name of the woven module when `preserve_module=true` |

`call_scope`, `precedence` and `introductions` are not fields of `AspConfig`; they are given as keywords of `weave` and the other entry points ([Getting only the AST with `weave`](weave.md#Getting-only-the-AST-with-weave)).

## Notes on each field

`AspConfig()` does not print the full generated code. When investigating, specify `debug_print_generated_syntax_tree=true`. Loading AspectWeaver does not change the user's global logger. Where logs are stored and which levels are shown follow the caller's Logging configuration.

`expand_dot_macro=true` expands Base's `@.` before the index is created, so its inside can be selected. The default is `false`. For details, see [Broadcast selection and Advice](pointcuts.md#Broadcast-selection-and-Advice).

To display a saved weaving result, see [Displaying the generated AST](debugging.md#Displaying-the-generated-AST); to inspect, filter and reorder registered configuration, see [Inspecting and changing configuration](aspect-configuration.md#Inspecting-and-changing-the-configuration).

`preserve_module=true` requires a non-empty `newname_prefix` or `newname_suffix`. If both are `nothing` or an empty Symbol, `setupasp` returns an `ArgumentError` before registering the tool functions.

Renaming changes only the name each module declares. An expression inside the module that refers to it by its original name (the `A.x` in `module A ... A.x ... end`) is not renamed, so `A` is undefined in the renamed module. When a renamed name coincides with the name of another top-level module of the same input, `weave` raises an `ArgumentError`.
