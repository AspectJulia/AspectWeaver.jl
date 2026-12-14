# AST syntax support

[日本語](../ja/syntax.md)

AspectWeaver builds an index of joinpoints as XML from the input syntax tree, and a Pointcut selects positions from this index. The table on this page shows which XML element each Julia syntax becomes (the construct itself) and whether the expressions inside it are explored as selection targets (inner expressions). Use it when writing a `@PointcutXPath` and when finding out why some syntax is not selected. For the syntax that dedicated Pointcuts select, see [Kinds of Pointcut](pointcuts.md#Kinds-of-Pointcut).

XPath matches against syntax. It does not perform function dispatch or type inference.

The XML elements built from an input can be checked with the `path` of the results of `select_joinpoints`.

```julia
using AspectWeaver

code = quote
    total = add(1, 2)
end
paths = [o.path for o in select_joinpoints(code, @PointcutXPath("//assign | //call")).occurrences]
@assert paths == ["/assign[@name='total']", "/assign[@name='total']/call[@name='add'][@argc='2']"]
```

| Syntax | The construct itself | Inner expressions |
| :--- | :--- | :--- |
| Plain and updating assignment | `assign` / `assign[@op]` | Explores the reference on the left-hand side and the right-hand side |
| Non-empty `:ref` whose base is `T{...}`, such as `Vector{UInt8}[EMPTY_BYTES, col.extra, col.adopted...]` | No outer reference joinpoint, because it cannot be told apart from typed array construction. `T{X}.x` is not a reference joinpoint either | Explores the inside (type expression, elements, splat sources and so on) once each. Keeps the original AST |
| References whose base is not a variable name, such as `factory().field`, `factory()[i]` and `(a, b)[1]` | A `ref` without a `name` attribute; on the left-hand side of an assignment, an `assign` without a `name` attribute | Explores the base expression. Joinpoints in the base expression become children of the `ref`/`assign` |
| Non-empty `:ref` whose base is a Symbol, such as `T[x, ys...]` | Selected as a reference to the name `T` | Handled by syntax alone, without evaluating whether it is a type name or a variable name |
| `:ref` without an index, such as `r[]`, `Int[]` and `f()[]` | No joinpoint by default. A `zeroref` only in the index of a selection that includes `:reference_array` with `index_count = 0` (see `Pointcut` factory in [Pointcuts](pointcuts.md)) | Explores the base expression |
| `x && y`, `x \|\| y`, `a < b <= c` (undotted) | No joinpoint by default. `shortcircuit` (with `op`) or `comparison` only in the index of a selection that includes `:short_circuit` or `:chained_comparison` (see selecting short-circuit and chained comparison expressions in [Pointcuts](pointcuts.md)) | Explores the operands. The elements of the operands become children of the new element |
| `f.(xs)`, `xs .+ ys` | `call[@parallel='true']`. The name of a dotted operator is the undotted form, such as `+` | Explores the arguments. Intermediate expressions of a fusion can be selected, but applying Advice to them is rejected |
| `dest .= rhs`, `dest .+= rhs` | `assign[@parallel='true']`. Updating assignments also keep `op` | Explores the reference on the left-hand side and the right-hand side. Advice applies to the whole expression |
| function, short-form definition, where, return type annotation | The body is selected as `function` | Explores the body, excluding the signature |
| Argument defaults in the signature of a named function | Normally no joinpoint. Only in an index for a selection that includes `:default_argument`, a `defaultarg` child of `function` (with the `owner`, `name`, `keyword` and `position` attributes; see Selecting default argument values in [Pointcut](pointcuts.md)) | The default expression is not explored |
| Qualified method name | A `function` named `LocalMethods.work` | Explores the body |
| Parametric struct and inheritance | `struct` by its base name | Explores the declaration body and inner methods |
| Comprehension, generator | The generator is selected as `for` | Explores the body and each range once each |
| macro definition | The whole declaration is selected as `macro` | Explores the macro body. Advice on inner calls runs at macro expansion time |
| macro call | `macrocall` | Explores the syntax of the arguments. Does not explore the expansion result of arbitrary macros |
| `function f end` (declaration without methods) | No target | Not explored. No diagnostic even in strict mode |
| lambda, do, `function (args) ... end`, `function(x...) ... end` | Lambdas and anonymous `function` support execution Advice. A sole varargs is also treated as an anonymous function. do indexes the outer `call` and the body of the anonymous `function` | Explores the lambda body and the call arguments. The argument list (including default-value expressions) is not explored, as with a `function` signature |
| Assignment whose left-hand side is a macro call, such as `@. @view(Id[idxs]) = scale * true` | No assignment joinpoint. The macro call is selected as `macrocall` | Keeps the original macro syntax and explores the inside. Applying real Advice inside raw `@.` is rejected. With `expand_dot_macro=true`, `@.` is expanded before exploring |
| let and for variables, generator ranges, `global`/`local`/`const` declarations, named tuple elements | `=` declares a binding and is not selected as `assign` | The left-hand side is not explored. The value on the right-hand side is explored as ordinary code |
| quote, inert | No target | Quoted code is not explored |
| Containers such as block, try and if | No target | Explores each child once |

Syntax transformations such as `AdviceAround`, which receive the whole declaration, can be applied to a macro definition. To run Advice each time the macro is called, select the calls in its body. Before/After on the whole declaration acts on the evaluation of the declaration, so do not use it as a hook for macro execution.

Calls in the base expression are children of the `ref` in XML, so an XPath that selects such calls on a child axis, such as `/call`, must be rewritten as `//call` or `//ref/call`. typed hcat, vcat, ncat and typed comprehensions are also treated as containers whose inside is explored.

For an assignment with a macro on the left-hand side, Advice can be applied to a named function that encloses `@. @view(...) = ...`. For the restrictions on `@.`, see [Broadcast selection and Advice](pointcuts.md#Broadcast-selection-and-Advice).

Updating assignment handles `+= -= *= /= //= \= ^= ÷= %= |= &= ⊻= <<= >>= >>>=`. For the evaluation order, see [References and assignment](references.md); for dotted updating assignment, see [Broadcast selection and Advice](pointcuts.md#Broadcast-selection-and-Advice).

AST heads that have no joinpoint of their own are explored as transparent containers. If a definition, assignment or loop recognized as a supported joinpoint has an invalid or unsupported shape, an `ArgumentError` is thrown. For example, a function signature that is neither in call form nor in argument-tuple form and is not a declaration without methods, or a struct name that is not a Symbol, curly or inheritance form, is diagnosed. For constraints on callees and arguments, see also [calls](calls.md) and [signatures](signatures.md).
