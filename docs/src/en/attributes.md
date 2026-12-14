# Attribute tags

[日本語](../ja/attributes.md)

`@attr tracked f(1)` attaches the `tracked` tag to the call. A tag is metadata used for matching and is not included in the actual arguments or in the result. The call can still be selected by an ordinary call Pointcut, and in this example it has one positional argument.

To stack tags, write `@attr tracked @attr second f(1)`. Attaching the same tag more than once counts as a single tag. Specify a tag as a Symbol that contains no whitespace. The tagged target must be an expression. A bare variable name or literal as the target (`@attr tracked x`), a form without a target (`@attr tracked`) and a form with too many arguments raise an `ArgumentError`.

To narrow calls by tag, add a `Tagged` condition.

```julia
using AspectWeaver
pc = PC(:call_function) & Tagged(:tracked)
```

`Tagged(:tracked)` matches a single tag exactly. It does not match `tracked_extra`, but it does match `tracked` among multiple tags. For an example that also adds name and scope conditions, see [combining Pointcut conditions](pointcuts.md#Combining-conditions).

The XML `attr` attribute is a string of the tags in order of first appearance, separated by spaces. A single tag can be matched with `//call[@attr='tracked']`. To check for `tracked` including the case of multiple tags, the following XPath can also be used.

```julia
using AspectWeaver
@PointcutXPath("//call[contains(concat(' ', @attr, ' '), ' tracked ')]")
```

## Reserved qualifiers

Weaving reads `@attr` on the AST, before expansion. The qualifiers `AspectWeaver`, `AspectJulia` and their `Weaving` submodules (`AspectWeaver.Weaving`, `AspectJulia.Weaving`) are reserved names there: what they actually refer to in the evaluating module is not resolved. This holds for both `weave` and `@weave`. Therefore, even if a user module of one of those names defines its own `@attr`, `AspectJulia.@attr tracked f(1)` is read as AspectWeaver's attribute tag and the user's macro does not run.

To run your own macro, call it without going through a reserved name. In the following forms the call stays user code and is expanded when the output is evaluated. It is not read as a tag, so it does not match `Tagged`.

- Define it in a module with a different name (`UserAttr.@attr`).
- Import it under another name (`UserAttr.@attr` after `import .AspectJulia as UserAttr`, or `@userattr` after `using .AspectJulia: @attr as @userattr`).
- When generating an AST, use a `GlobalRef` to the user's module as the macro name.

An unqualified `@attr` is also read as AspectWeaver's attribute, so importing the macro under the same name with `using .AspectJulia: @attr` does not avoid this.
