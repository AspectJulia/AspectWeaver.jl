# Module structure within the package

[日本語](../ja/modules.md)

When using or extending AspectWeaver, you can choose the weaving APIs from `AspectWeaver.Weaving` and the inspection APIs from `AspectWeaver.Tools`. The root `using AspectWeaver` and references such as `AspectWeaver.weave` also remain available.

## Namespaces and roles

| Namespace | Features it defines |
| :--- | :--- |
| `AspectWeaver` | Package loading, loading of child modules, explicit import and export of existing APIs |
| `AspectWeaver.Weaving` | Pointcut, Advice, JoinPoint, Aspect, Introduction, configuration, diagnostics, weaving, registration, source loading, configuration snapshots and AspectBundle |
| `AspectWeaver.Tools` | Selection, partial-support inspection, prepared input, preview, display, diagnostic summaries, Pointcut candidate generation, path display, comparison of original and woven behavior |

`Weaving` and `Tools` are Julia submodules within the same AspectWeaver package. They share the package name, UUID and dependencies, and there is no step to add them as separate packages. `using AspectWeaver.Weaving` also loads the package entry point and loads the whole structure, including `Tools`.

For example, creating, filtering and reordering configuration snapshots, `weave(snapshot)`, and composition and registration with `AspectBundle` are in `Weaving`, while `preview_weave` with that snapshot is in `Tools`.

## Importing only the APIs you need

The following example imports the weaving APIs from `AspectWeaver.Weaving` and the inspection APIs from `AspectWeaver.Tools`.

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore, weave
using AspectWeaver.Tools: select_joinpoints, preview_weave, render_preview

input = quote
    events = Symbol[]
    value = identity(7)
    (value, events)
end
pc = PC(:call_function; pattern=:identity)
aspect = Aspect(pc, @AdviceBefore(_ -> :(() -> push!(events, :before))))
selection = select_joinpoints(input, pc)
preview = preview_weave(input, [aspect])
output = weave(input, [aspect])
@assert length(selection.occurrences) == 1
@assert preview.summary.applied_count == 1
@assert Core.eval(Module(:ModuleGuideWoven), output) == (7, [:before])
@assert Core.eval(Module(:ModuleGuidePreview), preview.after) == (7, [:before])
println(render_preview(preview; view=:generated))
```

```text
Generated (AST display):
$(Expr(:toplevel, :(events = Symbol[]), :(value = begin
          begin
              begin
                  ((()->begin
                          $(Expr(:meta, :inline))
                          push!(events, :before)
                      end))()
                  identity(7)
              end
          end
      end), :((value, events))))
```

This example explicitly evaluates the AST built by `preview_weave` with `Core.eval` to check the value and the effect of the Advice. For what each API runs, see [What the inspection APIs run](debugging.md#What-the-inspection-APIs-run).

## Qualified names and root API compatibility

The root also provides `AspectWeaver.Advices`, `AspectWeaver.PointcutExecutionFunction` and `AspectWeaver.pointcut_source`. Access internals through their defining modules.

The root `AspectWeaver` APIs are the same bindings as the types, functions and macros defined in `AspectWeaver.Weaving` and `AspectWeaver.Tools`. When the package is brought in with `import AspectWeaver`, each API can also be called by its qualified name. Short macro aliases can be referenced from the root in the same way. The following functions are not exported; call them with a qualified name, as in `AspectWeaver.to_xpath`.

| Function | Behavior |
| :--- | :--- |
| `to_xpath(pointcut)` | Turns a Pointcut into an XPath string that selects the same joinpoints ([Converting to an XPath string](pointcuts.md#Converting-to-an-XPath-string)) |
| `extract(expr)` | Classifies an expression as a node that represents a kind of joinpoint |
| `to_xml(node)` | Turns a node returned by `extract` into the XML element of the index. `to_xml(AspectWeaver.extract(:(f(1))))` is `<call name="f" argc="1"/>` |

The defining modules remain the submodules. For example, `parentmodule(AspectWeaver.Aspect)` is `AspectWeaver.Weaving`, and this module name also appears in the display of types and functions, stack traces and the paths of serialized types.

## Where to add and extend functions

When adding a method to an existing function from an external module, explicitly import the target function, as in `import AspectWeaver.Weaving: to_xpath`. Because this extends the same function as the existing `AspectWeaver.to_xpath`, calls through the root also use that method. For where to add features inside the package, see the [development guide](development.md#Adding-to-the-modules-in-the-package).

## User modules that provide Aspects

`module` declarations selected by Pointcuts, and user modules that provide AspectBundles, represent the targets and providers of aspects. Their role differs from that of `Weaving` and `Tools`, which divide the package implementation. For selecting modules, see the [Pointcut guide](pointcuts.md); for sharing named Pointcuts and Aspects, see [Reuse through modules](aspect-bundles.md).
