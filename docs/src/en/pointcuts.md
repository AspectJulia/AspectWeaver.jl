# Selecting Pointcuts

[日本語](../ja/pointcuts.md)

A Pointcut is a value that selects the joinpoints to which Advice is added. It selects by the kind of syntax (a call, a function body, an assignment and so on) and by name, and is narrowed with conditions and composition. Selection happens at weaving time, against the syntax as written. It does not look at the method chosen at run time or at the types of values. To narrow by runtime values, use [Runtime conditions](#Runtime-conditions).

This page explains the following, in this order.

1. [Kinds of Pointcut](#Kinds-of-Pointcut): the syntax that can be selected, name matching, and how to check a selection
2. [`Pointcut` factory](#Pointcut-factory): the arguments of each kind, and selecting macros, anonymous functions and broadcast
3. [Combining conditions](#Combining-conditions): narrowing by name, tag, scope, source location and runtime values
4. [Combining Pointcuts](#Combining-Pointcuts): union, intersection and difference
5. [Saving as a string and reading it back](#Saving-as-a-string-and-reading-it-back)
6. [Supported scope](#Supported-scope): syntax that cannot be selected, and syntax that can be selected but cannot take Advice

## Kinds of Pointcut

A Pointcut can be written in three ways, and all of them select the same joinpoints.

```julia
using AspectWeaver

code = :(load_item(1))
by_macro = @PointcutCallFunction(:load_item)
by_factory = PC(:call_function; pattern = :load_item)
by_xpath = @PointcutXPath("//call[@name='load_item']")
for pc in (by_macro, by_factory, by_xpath)
    @assert length(select_joinpoints(code, pc).occurrences) == 1
end
```

| Form | Characteristics |
| :--- | :--- |
| Dedicated macro `@PointcutCallFunction(:f)` | Short to write. Records the file and line where it was written as the declaration location for diagnostics |
| Factory `PC(:call_function; pattern = :f)` | Takes its settings as keywords. Also creates the kinds that have no dedicated macro ([`Pointcut` factory](#Pointcut-factory)) |
| XPath `@PointcutXPath("//call[@name='f']")` | Selects elements of the XML that represents the syntax tree directly. The shape of the XML is described in [AST syntax support](syntax.md) and [How AspectWeaver works](architecture.md#Selection-with-the-XML-index) |

The dedicated macros are as follows. Every argument other than the name can be omitted.

| Macro | Arguments | Selected syntax | Examples of selected code |
| :--- | :--- | :--- | :--- |
| `@PointcutCallFunction(name, argc)` | Name, number of positional arguments | Function calls, including operator calls and broadcast | `f(x)`, `x + y`, `f.(xs)` |
| `@PointcutExecutionFunction(name, args)` | Name, [argument conditions](signatures.md) | The body of a named function | `function f(x) ... end`, `f(x) = ...` |
| `@PointcutExecutionArrow(args)` | Argument conditions | The body of a function written with `->` | `x -> x + 1` |
| `@PointcutExecutionAnonymousFunction(args)` | Argument conditions | The body of an anonymous function written with `function` | `function (x) ... end` |
| `@PointcutExecutionDoBlock(args)` | Argument conditions | The body of a do block | `map(xs) do x ... end` |
| `@PointcutAssignment(name, type)` | Name, type annotation on the left-hand side | Assignments, including assignments to array elements and fields and updating assignments | `x = 1`, `x::Int = 1`, `x += 1` |
| `@PointcutAssignmentArray(name)` | Name | Assignments to array elements | `a[i] = v` |
| `@PointcutAssignmentStruct(name)` | Name | Assignments to fields | `obj.field = v` |
| `@PointcutUpdateAssignment(name, op)` | Name, operator | Updating assignments | `x += 1`, `a[i] *= 2` |
| `@PointcutReference(name)` | Name | Reads of indices and fields | `a[i]`, `obj.field` |
| `@PointcutReferenceArray(name)` | Name | Reads of indices | `a[i]` |
| `@PointcutReferenceStruct(name)` | Name | Reads of fields | `obj.field` |
| `@PointcutFor(iterc)` | Number of range clauses | for loops | `for i in xs ... end` |
| `@PointcutGenerator(iterc)` | Number of range clauses | Generator expressions and comprehensions | `(f(i) for i in xs)`, `[f(i) for i in xs]` |
| `@PointcutModule(name, notbare)` | Name, whether it is not a baremodule | Module definitions | `module M ... end` |
| `@PointcutStruct(name, mutable)` | Name, whether it is mutable | Struct definitions | `struct S ... end` |
| `@PointcutXPath(xpath)` | XPath string | XML elements | — |

- A call and the execution of a function body are different joinpoints. `@PointcutCallFunction(:f)` selects the places where `f(1)` is written, and the Advice runs at the call site. `@PointcutExecutionFunction(:f)` selects the definition of `f`, and the Advice runs when the body executes, wherever `f` is called from. Choose between them by whether the code passed to weaving contains the calls or the definition.
- The name of an assignment, reference, module or struct is the name of the base variable or of the declaration. For `obj.field` and `a[i]`, `obj` and `a` are matched, not the field name or the index.
- A variable name on its own (`x`) and a literal are not joinpoints.
- Macro calls and definitions, short-circuit evaluation, chained comparisons and default argument values have no dedicated macro and are selected with the factory, as in `PC(:macro_call)`.

The detailed rules for each macro and the list of all 22 kinds are in [`Pointcut` factory](#Pointcut-factory).

### Name matching

How a name is matched depends on the type of the value passed.

| Value passed | Matching | Example |
| :--- | :--- | :--- |
| Symbol | The whole name | `:load_item` selects only `load_item` |
| String | Substring | `"load"` selects `load_item` and `reload` |
| `NamePrefix("load")` | Prefix. Specified as the factory's `pattern` or with `&` | Selects `load_item` and not `reload` |
| `nothing`, or omitting `pattern` in the factory | No constraint on the name | Selects every joinpoint of that kind |

```julia
using AspectWeaver

code = quote
    load_item(1)
    reload(2)
    save_item(3)
end
selected(pc) = length(select_joinpoints(code, pc).occurrences)
@assert selected(@PointcutCallFunction(:load_item)) == 1   # Symbol: the whole name
@assert selected(@PointcutCallFunction("load")) == 2       # String: substring
@assert selected(PC(:call_function; pattern = NamePrefix("load"))) == 1
@assert selected(PC(:call_function)) == 3                  # no constraint on the name
```

What is matched is the name written in the code. Aliases and bindings made by `import` are not resolved. The name of a qualified call such as `Storage.load_item(1)` is the base `Storage` (see the table in [Call Advice with WithArgs](calls.md)).

### Narrowing and combining

A Pointcut selected by kind and name can be narrowed further with conditions and composition.

| Form | Meaning | See |
| :--- | :--- | :--- |
| `pc & Tagged(:tracked)` | Narrows to positions marked with `@attr tracked` | [Attribute tags](attributes.md) |
| `pc & Within(scope)` | Narrows to the inside of the functions or modules that `scope` selects | [Selecting inside functions and modules](#Selecting-inside-functions-and-modules) |
| `pc & AtSource(path; first_line, last_line)` | Narrows by source file and line | [Selecting by source file and line](#Selecting-by-source-file-and-line) |
| `pc & RuntimeArgs(:String)`, `pc & CFlow(entry)` | Narrows by the runtime types of arguments or by the call path being executed | [Runtime conditions](#Runtime-conditions) |
| `a \| b`, `a & b`, `Except(a, b)` | Union, intersection and difference of two Pointcuts | [Combining Pointcuts](#Combining-Pointcuts) |

The full list of conditions is in [Combining conditions](#Combining-conditions).

### Checking a selection

Before attaching Advice, you can check the positions a Pointcut selects. `select_joinpoints(code, pc)` performs only the selection, without calling Advice generators. The `occurrences` of the result are the selected positions (occurrences), and each has a `path` that shows the kind of syntax and a `location` with the file and line.

```julia
using AspectWeaver

code = Meta.parseall("""
load_item(1)
save_item(2)
"""; filename = "orders.jl")
result = select_joinpoints(code, PC(:call_function; pattern = "item"))
@assert [(o.location.line, o.path) for o in result.occurrences] == [
    (1, "/call[@name='load_item'][@argc='1']"),
    (2, "/call[@name='save_item'][@argc='1']")]
```

- To check the counts while weaving, pass `diagnostics` to `weave` and read `selected_count` and `applied_count` ([Diagnosing weave results](diagnostics.md)).
- Use `explain_selection` for the reasons a position is or is not selected, and `preview_weave` to compare the code before and after weaving ([Inspecting selection and generated code](debugging.md)).
- You can also mark the expressions you want to select and have Pointcut candidates generated ([Getting Pointcut candidates from marked expressions](suggestions.md#Getting-Pointcut-candidates-from-marked-expressions)).

## `Pointcut` factory

`Pointcut(kind; ...)` is a factory that creates the predefined Pointcuts from a function call. `PC` is a public alias that refers to the same factory, and like the dedicated macros it can be passed to `Aspect`. For kinds that match names, omitting `pattern` removes the name constraint. Kinds that select by syntax alone (anonymous-function syntax, for, generator) take no `pattern` and select the joinpoints that belong to that syntax.

```julia
using AspectWeaver

pc = PC(:call_function; pattern=:target, argc=1)
code = quote
    hits = Int[]
    target(x) = x + 1
    result = target(4)
    @assert result == 5
    copy(hits)
end
advice = @AdviceBefore(jp -> :(() -> push!(hits, 1)))
output = weave(code, [Aspect(pc, advice)])
@assert Core.eval(Module(gensym(:FactoryExample)), output) == [1]
```

The following 22 kinds can be specified as `kind`. Every `pattern` in the table is optional, and the defaults other than the name constraint do not change. `file` can be specified for every kind as any `String`, and `line` as an `Int` of 0 or more; when omitted they are `""` and `0`. The dedicated macros record the source position of the call site.

| `kind` | Keywords and defaults | Pointcut created |
| :--- | :--- | :--- |
| `:assignment` | `pattern`; `type=nothing` | Variable assignment. `type` matches the syntax of a type annotation written explicitly on the left-hand side |
| `:assignment_array` | `pattern` | Assignment to an array element |
| `:assignment_struct` | `pattern` | Assignment to a field |
| `:call_function` | `pattern`; `argc=nothing` | Function call. `argc` is a non-negative integer |
| `:execution_function` | `pattern`; `args=nothing` | Body of a named function |
| `:execution_do_block` | `args=nothing` | Body of a do callback |
| `:execution_arrow` | `args=nothing` | Body of an arrow function |
| `:execution_anonymous_function` | `args=nothing` | Body of an anonymous function written `function (...) ... end` |
| `:module` | `pattern`; `notbare=true` | Ordinary module. `false` means baremodule |
| `:struct` | `pattern`; `mutable=false` | struct declaration. `mutable` specifies the kind of declaration |
| `:reference` | `pattern` | A ref node created from a reference expression. Matched by the base variable name |
| `:reference_array` | `pattern`; `index_count=nothing` | Indexed reference. `index_count=0` selects only reads without an index, `r[]` |
| `:reference_struct` | `pattern` | Field reference |
| `:update_assignment` | `pattern`; `op=nothing` | Update assignment. `op` is one of `:+`, `:-`, `:*`, `:/`, `Symbol("//")`, `Symbol("\\")`, `:^`, `:÷`, `:%`, `:|`, `:&`, `:⊻`, `:<<`, `:>>`, `:>>>` |
| `:for` | `iterc=nothing` | Ordinary for. `iterc` is a positive integer that gives the number of range clauses |
| `:generator` | `iterc=nothing` | Generator expression or comprehension. `iterc` is a positive integer that gives the number of range clauses |
| `:macro_call` | `pattern` | Macro call. The name is written with `@` (`Symbol("@trace")`). There is no dedicated macro ([Selecting macro calls and definitions](#Selecting-macro-calls-and-definitions)) |
| `:macro_definition` | `pattern` | Macro definition. The name is written without `@` (`:trace`). There is no dedicated macro |
| `:short_circuit` | `op=nothing` | A whole undotted short-circuit expression `x && y`/`x \|\| y`. `op` is `Symbol("&&")`, `Symbol("\|\|")`, or `nothing` for both. There is no dedicated macro ([Selecting short-circuit and chained comparison expressions](#Selecting-short-circuit-and-chained-comparison-expressions)) |
| `:chained_comparison` | none | A whole undotted chained comparison `a < b <= c`. There is no dedicated macro |
| `:default_argument` | `owner=nothing`, `parameter=nothing`, `keyword=nothing`, `position=nothing` | The evaluation of the default value of an argument in a named function definition. `owner` is the function name, `parameter` the argument name, `keyword` is `true` for a keyword argument and `false` for a positional one, and `position` is the place of the declaration. There is no dedicated macro ([Selecting default argument values](#Selecting-default-argument-values)) |
| `:xpath` | `xpath` | A Pointcut that selects by an XPath string. It selects the same as `@PointcutXPath`, and `xpath` cannot be omitted |

The name of a `:call_function` comes from the syntax of the callee (for the names of `Module.f(x)` and `Ref{Int}(x)`, see [Call Advice with WithArgs](calls.md)). A call whose callee is a `GlobalRef`, such as a call to `GlobalRef(Base, :sin)` that a macro expansion or generated code inserts, has no name. So a Pointcut with `pattern` does not select that call. `PC(:call_function)` without `pattern` and the XPath `//call` select it.

An assignment without indices, such as `r[] = value` for a `Ref` or a 0-dimensional array, is selected by `:assignment_array` like `r[] += value`, and WithArgs passes its indices as an empty list. A read without an index, `r[]`, is selected only when `index_count = 0` is given, as in `PC(:reference_array; pattern = :r, index_count = 0)`. Without `index_count`, `:reference`, `:reference_array` and `:reference_struct` still do not select `r[]`. `index_count` accepts only `0` and the default `nothing`; other values raise `ArgumentError`. The dedicated macros have no corresponding argument.

Julia writes an empty typed array `T[]` with the same syntax as `r[]` and lowers both to `getindex(T)`. So without a `pattern`, `Int[]` is also selected, as a read of the name `Int`. The woven code calls the same `getindex`, so the value does not change. To leave out empty typed arrays, give the name in `pattern`. An expression whose base is `T{...}`, such as `Vector{Int}[]`, is not a reference, as for `T{...}[i]`. A read whose base is not a name, such as `f()[]`, is selected as a read without a `name` attribute. The outermost `[]` of `r[1][]` or `r.x[]` is not selected, because its `ref` attribute is not `%[]`. Around cannot be used, as for indexed references.

Reads without an index appear, as the XML element `zeroref`, only in an index built by a weave or inspection whose pointcuts select them. They are not `ref` elements, so `//ref` and the existing pointcuts select the same occurrences. In such an index, the other occurrences keep their ids, and the ids of `zeroref` follow them. An XPath on the same index such as `//*` also selects `zeroref`. `select_joinpoints`, `explain_selection` and `preview_weave` with an `InspectionContext` build a separate index only when given such a pointcut. `explain_selection` adds an `index_count` check to the checks of a reference.

### Selecting short-circuit and chained comparison expressions

`PC(:short_circuit)` selects a whole undotted short-circuit expression `x && y`/`x || y`, and `PC(:chained_comparison)` a whole undotted chained comparison `a < b <= c`. `PC(:short_circuit; op = Symbol("&&"))` selects only `&&`, and `op = Symbol("||")` only `||`. A chained comparison is Julia's syntax `Expr(:comparison, ...)`; a single comparison such as `a < b` is an ordinary call, selected by `PC(:call_function; pattern = :<)`. The dotted `x .&& y` and `a .< b .< c` are still selected as broadcast calls ([Broadcast selection and Advice](#Broadcast-selection-and-Advice)), not by these two kinds.

```julia
using AspectWeaver
code = quote
    events = Any[]
    rhs() = (push!(events, :rhs); 7)
    function early(flag)
        flag && return :early
        :late
    end
    (false && rhs(), true && rhs(), early(true), early(false), 1 < 2 <= 3)
end
returned = @AdviceAfterReturning(jp -> :(value -> push!(events, (:returned, value))))
output = weave(code, [Aspect(PC(:short_circuit; op = Symbol("&&")), returned)])
result = Core.eval(Module(gensym(:ShortCircuitExample)), output)
@assert result == (false, 7, :early, :late, true)
```

The Advice applies to the evaluation of the whole expression and does not evaluate the operands first. The right side of `false && error("rhs")` does not run, the value of `true && 7` stays `7`, and AfterReturning also receives `7`; the value is not converted to `Bool`. When the left side is not a `Bool`, as in `1 && rhs()`, a `TypeError` is thrown before the right side is evaluated, as in Julia, and AfterThrowing receives it. A chained comparison is kept as the original `Expr(:comparison, ...)`, and its lowering is left to Julia, so `mid()` in `lo() < mid() <= hi()` is evaluated only once. The evaluation order of the operands follows Julia's lowering and is not guaranteed by AspectWeaver. A `return` in an operand, as in `flag && return :early`, is not moved into a new closure, so it returns from the enclosing function; AfterReturning then does not run, and After does. Function calls and other children inside the operands can still be selected on their own.

Only Before, AfterReturning, AfterThrowing and After that receive no argument information can be applied. WithArgs, runtime Around, AppendFront, AppendBack and Rewrite raise `ArgumentError` when the Aspect is created. When selected by an XPath, they are treated as unsupported at weave time. Conditions decided at run time (such as `RuntimeIf`) cannot be used either.

These two kinds of expression appear, as the XML elements `shortcircuit` (with `op` set to `&&` or `||`) and `comparison`, only in an index built by a weave, inspection or preview whose pointcuts select them. As with `zeroref` for reads without an index, the other occurrences keep their ids, and the ids of the new elements follow them. The index and XML of a selection without these two kinds do not change, so existing XPath selections do not change either. An XPath in the same weave as these two kinds is evaluated on the index with the new elements. The elements of the operands become children of these elements, so an XPath with a parent-child axis such as `//function/call` may select differently. Writing `//shortcircuit` in an XPath alone does not build this index. `explain_selection` adds a kind check (`operation`) and, when `op` is given, an `op` check.

### Selecting default argument values

`PC(:default_argument)` selects the evaluation of the default value of an argument in a named function definition (`function f(...) ... end` and the short form `f(...) = ...`). The joinpoint is the right-hand side of the default, and Advice runs only when a call does not pass that argument and Julia evaluates the default. The final value of the argument does not tell whether the default was evaluated: `f()` and `f(1)` for `f(x = 1)` give the same value, but Advice runs only for `f()`.

```julia
using AspectWeaver
code = quote
    events = Any[]
    seed30() = (push!(events, :seed); 2)
    weight30(x) = (push!(events, (:weight, x)); 10x)
    function build30(x = seed30(); weight = weight30(x))
        x + weight
    end
    values = (build30(), build30(5), build30(5; weight = 7), build30(; weight = 7))
    (values, events)
end
before(label) = @AdviceBefore(jp -> :(() -> push!(events, $(QuoteNode(label)))))
aspects = [
    Aspect(PC(:default_argument; owner = :build30, parameter = :x), before(:x)),
    Aspect(PC(:default_argument; owner = :build30, parameter = :weight), before(:weight))
]
output = weave(code, aspects)
values, events = Core.eval(Module(gensym(:DefaultArgumentExample)), output)
@assert values == (22, 55, 12, 9)
@assert events == [:x, :seed, :weight, (:weight, 2), :weight, (:weight, 5), :x, :seed]
```

`build30()` evaluates both defaults, `build30(5)` only `weight`, and `build30(; weight = 7)` only `x`; `build30(5; weight = 7)` evaluates neither.

The keywords narrow the selection. `owner` is the function name as the definition writes it (a qualified name such as `Base.show` is `"Base.show"`), and `parameter` the declared argument name; for both, a Symbol matches exactly, a String by substring, and `nothing` imposes no constraint. `keyword` selects keyword arguments with `true`, positional arguments with `false`, and both with `nothing`. `position` is the 1-based place among the positional declarations, or among the keyword declarations, counted in the order written. For `f(a, b = 1; c = 2)`, `b` is `keyword = false, position = 2` and `c` is `keyword = true, position = 1`. The defaults of `@nospecialize(x = 1)` and `@nospecialize(x) = 1` are selected too, as they are with `where` or a return type annotation. Defaults of anonymous functions, arrows, do blocks and `@generated` definitions are not selected.

The right-hand side of the default stays where it is and is replaced by `begin callback(); original right-hand side end`. The default expression is not moved into the body or another closure, so the time of evaluation, the order of evaluation and the bindings are the native ones. A default can refer to the earlier arguments, and a name equal to a later argument refers to the outer variable. Keyword defaults are evaluated from left to right, only for the keywords not passed. When a default throws, the later defaults and the body do not run. The methods that Julia defines for optional positional arguments, and their dispatch, do not change either. Execution Advice of the same function runs after the defaults are evaluated. Calls inside a default are not selected by `PC(:call_function)` or the other kinds, even with this kind.

Only Before without argument information can be applied. The joinpoint is a `JoinPointDefault` whose `original_full_expr` is the right-hand side of the default (a right-hand side that is only a value or a name is wrapped in a block). After, AfterReturning, AfterThrowing, WithArgs, runtime Around, AppendFront, AppendBack and Rewrite would have to handle a `return`, an assignment or an exception inside the default, so they are an `ArgumentError` when the Aspect is created. When the default is selected by XPath, they are treated as unsupported at weave time. Conditions decided at runtime (`RuntimeIf` and so on) cannot be used either.

Defaults appear as XML elements `defaultarg` (with the `owner`, `name`, `keyword` and `position` attributes), children of the `function` element of their function, only in an index built by a weave, inspection or preview that includes this kind. As for `shortcircuit`, the ids of the other occurrences do not change, and the ids of the new elements follow them. The index and XML of a selection without this kind do not change. `Within(PC(:execution_function; pattern = :f))` also selects the defaults of the function `f`.

Keywords that are not permitted, keywords that do not apply to the kind, invalid values and unknown kinds are an `ArgumentError`. `args` accepts an iterable of existing argument conditions or of functions that return argument conditions. For the format of argument conditions, see [Function argument conditions](signatures.md).

`PC(:call_function)` also includes unnamed calls. `PC(:execution_function)` selects only named functions; anonymous functions are selected with the dedicated kinds in the table above. Unlike this default, an empty String (`pattern=""`) also matches positions without a name, so it also selects anonymous functions. `pattern=NamePrefix("")` matches only positions that have a name, so it selects only named functions. To select only anonymous functions, use `:execution_arrow`, `:execution_do_block` or `:execution_anonymous_function`. For the syntax Advice can be applied to, see [Supported scope](#Supported-scope).

A Pointcut macro behaves the same under any of the three names in the table below.

| Canonical name | Prefix-only name | Prefix-plus-term name |
| :--- | :--- | :--- |
| `@PointcutAssignment` | `@PCAssignment` | `@PCAssign` |
| `@PointcutAssignmentArray` | `@PCAssignmentArray` | `@PCAssignArr` |
| `@PointcutAssignmentStruct` | `@PCAssignmentStruct` | `@PCAssignStruct` |
| `@PointcutCallFunction` | `@PCCallFunction` | `@PCCallFunc` |
| `@PointcutExecutionFunction` | `@PCExecutionFunction` | `@PCExecFunc` |
| `@PointcutExecutionDoBlock` | `@PCExecutionDoBlock` | `@PCExecDoBlock` |
| `@PointcutExecutionArrow` | `@PCExecutionArrow` | `@PCExecArrow` |
| `@PointcutExecutionAnonymousFunction` | `@PCExecutionAnonymousFunction` | `@PCExecAnonFunc` |
| `@PointcutModule` | `@PCModule` | — |
| `@PointcutStruct` | `@PCStruct` | — |
| `@PointcutReference` | `@PCReference` | `@PCRef` |
| `@PointcutReferenceArray` | `@PCReferenceArray` | `@PCRefArr` |
| `@PointcutReferenceStruct` | `@PCReferenceStruct` | `@PCRefStruct` |
| `@PointcutUpdateAssignment` | `@PCUpdateAssignment` | `@PCUpdateAssign` |
| `@PointcutFor` | `@PCFor` | — |
| `@PointcutGenerator` | `@PCGenerator` | — |
| `@PointcutXPath` | `@PCXPath` | — |

Advice macros have short names of the same shape as in the table above (such as `@ADAfterReturningWithArgs` and `@ADAfterReturnArgs` for `@AdviceAfterReturningWithArgs`).

Select calls to `f` with `PC(:call_function; pattern = :f)` or `@PCCallFunc(:f)`.

The `pattern` of a reference Pointcut matches the base variable name of the reference expression, not the field name. A lone `a` does not become a reference node; `a[i]` is treated as a reference to `a`, and `obj.field` as a reference to `obj`. What is selected is each reference occurrence created by AST analysis, so in nested expressions several references may be selected. The outermost reference of `a[i][j]` is not a target of `:reference_array`, and references that start with an index, such as `a[i].field`, are not targets of `:reference_struct`. To select by the last operation, combine them with `ReferenceKind` ([Selecting by the last operation of a reference](#Selecting-by-the-last-operation-of-a-reference)).

The `op` of an update assignment is specified as a `Symbol` of the operator with the assignment part of operators such as `+=` removed. The ordinary `@PointcutAssignment` and update assignment are not separate conditions; the broad assignment selector also selects update assignments. `iterc` is the number of range clauses written in the source, not the number of iterations at run time. The generator selector also selects lazy generators.

In a generator with several `for` clauses, such as `[i + j for i = 1:2 for j = 1:i]`, Advice can be applied to the outer, the middle and the innermost generators. Advice on the outer generator runs once, when the generator is created, and Advice on an inner generator runs for each iteration of the outer one. On versions where Julia lowers such a generator with `Base.Flatten` and `collect` (verified on 1.10, 1.11, 1.12 and 1.13), the woven code calls them as well. This is decided at load time from what `Meta.lower` of the running Julia produces. On a version that lowers it differently, Advice on the outer and middle generators is rejected with an `ArgumentError`, even with `strict=false`. The innermost generator and the expressions inside it can still be selected there.

In a typed comprehension such as `T[f(i) for i in xs]`, when Advice is applied to the generator that is the direct argument of `T[...]`, the woven code builds the array with `collect(T, gen)`. Without a filter, the iterator expression is evaluated before the type expression, as in Julia's dedicated path. With a filter, the type expression is evaluated first, as in Julia's lowering. An Aspect without Advice leaves this generator unchanged. The order is decided at load time from what `Meta.lower` of the running Julia produces (verified on 1.10, 1.11, 1.12 and 1.13). On a version with a different order, Advice on this generator is rejected with an `ArgumentError`, even with `strict=false`. The expressions inside the generator can still be selected there. A comprehension with Advice does not use Julia's dedicated path, so the compilation on its first call is heavier (about four times on 1.13.1). Later calls are not affected.

A name passed as a Symbol is matched exactly, and as a String partially. For example, `@PointcutCallFunction(:f)` matches `f`, and `@PointcutCallFunction("foo")` matches `foobar`.

The second argument of `@PointcutCallFunction(:f, 2)` specifies the number of positional arguments. Keyword arguments are not counted. When the positional arguments include `xs...`, the count after expansion is not known statically, so the call does not match a Pointcut that specifies a count. If the count is omitted, the call is matched.

`@PointcutAssignment(:x, Int)` selects assignments whose left-hand side has `Int` written on it, such as `x::Int = rhs`. The macro's second argument is not evaluated; it is stored as the syntax of a type annotation. Type expressions such as `@PointcutAssignment(:x, Vector{Int})` can also be specified, as can explicitly quoted `:Int` and `:(Vector{Int})`. Omitting it, or `nothing`, means no type annotation constraint.

With the factory, pass a `Symbol` or an `Expr`, as in `PC(:assignment; pattern=:x, type=:Int)`. A type value such as `type=Int` is not accepted. Matching performs no name resolution, type inference or subtype checks, and `x = 1` does not match the `Int` condition either.

The following example selects only `x::Int = 1` and does not run the Advice at the later `x = 2`.

```julia
using AspectWeaver

pc = @PointcutAssignment(:x, Int)
code = quote
    hits = Int[]
    function annotated()
        x::Int = 1
        x = 2
        x
    end
    @assert annotated() == 2
    copy(hits)
end
before = @AdviceBefore(jp -> :(() -> push!(hits, 1)))
diagnostics = WeaveDiagnostic[]
output = weave(code, [Aspect(pc, before)]; diagnostics)
@assert only(diagnostics).selected_count == 1
@assert Core.eval(Module(gensym(:AnnotationExample)), output) == [1]
```

The second argument of `@PointcutModule(:M, notbare)` and `@PointcutStruct(:S, mutable)` has the same meaning as `notbare` and `mutable` in the table above, and each matches only the specified kind.

## Selecting macro calls and definitions

`PC(:macro_call; pattern=Symbol("@trace"))` selects macro calls, and `PC(:macro_definition; pattern=:trace)` selects macro definitions. They select the same elements as the XPaths `//macrocall[@name='@trace']` and `//macro[@name='trace']`, and combined with `Within` they select calls inside the arguments of a macro.

```julia
using AspectWeaver

scope = Module(gensym(:MacroExample))
Core.eval(scope, :(macro trace(ex)
    esc(ex)
end))
code = quote
    hits = Symbol[]
    load(x) = x + 1
    @trace load(1)
    load(2)
    copy(hits)
end
traced = PC(:call_function; pattern=:load) & Within(PC(:macro_call; pattern=Symbol("@trace")))
advice = @AdviceBefore(jp -> :(() -> push!(hits, :traced)))
@assert Core.eval(scope, weave(code, [Aspect(traced, advice)])) == [:traced]
@assert parse_pointcut(repr(traced)) == traced

definitions = select_joinpoints(:(macro trace(ex)
    esc(ex)
end), PC(:macro_definition; pattern=:trace))
@assert length(definitions.occurrences) == 1
```

Names are matched, like the XML `name` attribute, against the string of the macro name written in the AST. The name of a call includes `@`, and the name of a definition does not. The definition `macro trace(ex) ... end` is selected by `:trace`, and its call `@trace x` by `Symbol("@trace")`. A `Symbol` matches the whole name, and a `String` matches a substring.

The qualification of a qualified call is not removed from its name. The name of `Helpers.@trace x` is `Helpers.var"@trace"`, as Julia prints it, and does not match `Symbol("@trace")`. To select only the qualified call, specify `Symbol("Helpers.var\"@trace\"")`; to select it with or without qualification, specify `"@trace"`.

What is selected is the macro syntax that remains after preprocessing. A `@.` expanded by `AspConfig(expand_dot_macro=true)` does not remain, so it does not match `PC(:macro_call; pattern=Symbol("@__dot__"))`. A call that passes a do block, such as `@trace(xs) do x ... end`, is selected as one macro call that includes the do block. Code that the macro produces after expansion is not selected.

Both kinds always select through the XML route, also when weaving. Whether Advice can be applied is decided as when the same XPath selects the occurrence. For example, Before and After can be applied to a macro call, and Around and WithArgs are an `ArgumentError`.

## Selecting anonymous functions by source syntax

Three dedicated macros select bodies of anonymous functions according to their source syntax. They take no name condition, and a static argument condition is passed as the optional first argument. Omitting it, or `nothing`, means no argument constraint, and `[]` means zero declared arguments. For details of the conditions, see [Function argument conditions](signatures.md).

| Public macro | Body selected |
| :--- | :--- |
| `@PointcutExecutionDoBlock(args=nothing)` | The callback of a do block |
| `@PointcutExecutionArrow(args=nothing)` | A function defined with `->` |
| `@PointcutExecutionAnonymousFunction(args=nothing)` | Only anonymous functions defined with `function (...) ... end` |

These do not select named functions. `@PointcutExecutionAnonymousFunction` also does not select arrows or do blocks. The following XPaths, which use the `syntax` attribute of the XML `function` element, can also be used.

| XPath | Body selected |
| :--- | :--- |
| `//function[@syntax='do']` | The callback of a do block |
| `//function[@syntax='arrow']` | A function defined with `->` |
| `//function[@syntax='anonymous-function']` | An anonymous function defined with `function (...) ... end` |
| `//function[@syntax='arrow' or @syntax='anonymous-function']` | Both the arrow and the anonymous `function` above |

Named functions do not get a `syntax` attribute. `//function[not(@name)]` selects all three syntaxes. An arrow inside a do block, or an arrow passed as an argument of a call, keeps the attribute `arrow`. Nested do blocks are each selected as `do`. The `syntax` attribute can be matched in the XML, but it is not included in the display strings of `to_path` and `listepath`.

The following example transforms the same code with the three dedicated macros and two XPaths, and runs the Advice only for calls of the selected functions.

```julia
using AspectWeaver
code = quote
    seen = Int[]
    arrow = x -> x + 1
    anonymous = function (x)
        x * 2
    end
    named(x) = x + 10
    a = arrow(2)
    b = anonymous(3)
    c = map([4]) do x
        x - 1
    end
    @assert (a, b, c, named(1)) == (3, 6, [3], 11)
    copy(seen)
end
for (pointcut, expected) in (
    (@PointcutExecutionDoBlock([AAny(:x)]), [4]),
    (@PointcutExecutionArrow(), [2]),
    (@PointcutExecutionAnonymousFunction(nothing), [3]),
    (@PointcutXPath("//function[@syntax='arrow' or @syntax='anonymous-function']"), [2, 3]),
    (@PointcutXPath("//function[not(@name)]"), [2, 3, 4]),
)
    before = @AdviceBeforeWithArgs(:typed, jp -> :(info -> push!(seen, info.args[1])))
    output = weave(code, [Aspect(pointcut, before)])
    @assert Core.eval(Module(gensym(:SyntaxExample)), output) == expected
end
```

## Broadcast selection and Advice

`@PCCallFunc(:f)` selects `f.(xs)`, and `@PCCallFunc(:+)` selects `xs .+ ys`. Dotted operators are matched by the name without the dot. `dest .= rhs` is selected as an assignment, and `dest .+= rhs` as an update assignment with `op=:+`. For these call/assign elements, the XML `parallel` attribute is `true`.

A `.=`/`.+=` whose left-hand side is, for example, a function's return value and has no base variable name has no XML `name` attribute. Select it by omitting the name condition, as in `PC(:assignment)` or `PC(:update_assignment)`, or with the corresponding XPath. A Pointcut that specifies a name does not match that position.

Advice that does not receive argument information, such as Before/AfterReturning, is applied to the outermost part of the whole broadcast expression. The Before callback is called once per execution of the expression, not per element. Before runs once even for an empty array. For `f.(g.(xs))` the selection is `f`, and for `dest .= f.(xs)` it is the whole assignment.

```julia
using AspectWeaver

code = quote
    hits = Int[]
    f(x) = x + 1
    g(x) = x * 2
    result = f.(g.([1, 2]))
    @assert result == [3, 5]
    copy(hits)
end
before = @AdviceBefore(jp -> :(() -> push!(hits, 1)))
output = weave(code, [Aspect(@PCCallFunc(:f), before)])
@assert Core.eval(Module(gensym(:BroadcastCallExample)), output) == [1]
```

`g.(xs)` in the middle of a fusion, or `f.(xs)` on the right-hand side of an assignment, can be examined in the XML, but weaving Advice there would add evaluations of intermediate results and change Julia's fusion, so it is an `ArgumentError` with a reason at application time. Where Julia breaks fusion, as with ordinary calls, blocks, keyword arguments, splats, tuple construction or computed callee expressions, the broadcast inside can be selected separately.

Because the original dot syntax is preserved, the evaluation of indices, callee and right-hand side, writes into views, and BroadcastStyle follow Julia's rules. In the following update-assignment example as well, `dest` refers to the same object as the original array.

```julia
using AspectWeaver

code = quote
    hits = Int[]
    dest = [1, 2]
    original = dest
    dest .+= 3
    @assert dest === original
    @assert dest == [4, 5]
    copy(hits)
end
before = @AdviceBefore(jp -> :(() -> push!(hits, 1)))
output = weave(code, [Aspect(@PCUpdateAssign(:dest, :+), before)])
@assert Core.eval(Module(gensym(:BroadcastUpdateExample)), output) == [1]
```

WithArgs and Around cannot be used with broadcast. In the default strict mode this is an `ArgumentError` with a reason; with `strict=false` an unsupported diagnostic is kept and application to that position is skipped. Application to an expression in the middle of a fusion, or inside the arguments of an unexpanded `@.`, is rejected even with `strict=false`. To select inside `@.`, write the dot syntax explicitly, as in `f.(xs)` or `.=`, or use `expand_dot_macro`, described below.

Julia fuses dotted short-circuit evaluation `x .&& y`/`x .|| y`, and a chained comparison that contains a dotted comparison such as `a .< b .< c`, into one broadcast of the whole expression. The whole expression is therefore selected as one call element, and its `parallel` attribute is `true`. Its name is `&&`, `||`, or the undotted operator shared by every operator of the chained comparison (`<` for `a .< b .< c`); a chained comparison with mixed operators has no name. `argc` is the number of operands. Only Advice that does not receive argument information can be applied, and application to a fused operand is rejected. Undotted short-circuit evaluation and chained comparisons are selected by `:short_circuit` and `:chained_comparison` ([Selecting short-circuit and chained comparison expressions](#Selecting-short-circuit-and-chained-comparison-expressions)).

As with `x |> f`, `xs .|> f` is two calls, to `|>` and to the right-hand `f`. The right-hand `f` is selected as a broadcast call with one argument, and its `parallel` attribute is `true` (it matches `Broadcasting()`). `f` is called for each element, but Advice such as Before/AfterReturning acts once for each execution of the whole `xs .|> f`, not once per element. As with other broadcasts, WithArgs and Around cannot be used.

With `AspConfig(expand_dot_macro=true)`, Base's `@.` is replaced by the expansion from `Base.Broadcast.__dot__` before the index is created. The dot syntax after the expansion can be selected like explicit dot syntax. An XPath that selects `@.` itself, such as `//macrocall[@name='@__dot__']`, then no longer selects that macro call. An unqualified `@.` is taken to be Base's macro, and an `@.` qualified by a module other than `Base` is not expanded. The default is `false`, which leaves the behavior unchanged. A `@.` inside the arguments of another macro is expanded as well, so a macro that inspects its argument syntax receives the expanded expression.

## Combining conditions

`PC` determines the syntax to select, and `&` narrows it by name, tag and source scope. The following example selects, among the calls written inside `App.Storage`, the positions whose name starts with `load_` and that carry the `tracked` tag.

```julia
using AspectWeaver

calls = PC(:call_function)
storage = PC(:module) & ModulePath((:App, :Storage))
pc = calls & NamePrefix("load_") & Tagged(:tracked) & Within(storage)

code = quote
    module App
        module Storage
            load_item(x) = x
            @attr tracked load_item(1)
            load_item(2)
        end
    end
end
diagnostics = WeaveDiagnostic[]
output = weave(code, [Aspect(pc, @AdviceNothing())]; diagnostics)
@assert only(diagnostics).selected_count == 1
```

`Pointcut` represents a selection target, and `PointcutCondition` represents a condition that narrows that target. A condition is not passed to `Aspect` on its own; it is added to a Pointcut. Adding a condition does not change the original Pointcut.

| Condition | Range selected |
| :--- | :--- |
| `NamePrefix("load_")` | Positions whose XML `name` attribute starts with `load_` |
| `Tagged(:tracked)` | Positions whose XML `attr` attribute contains a whitespace-separated, exactly matching `tracked` tag |
| `ModulePath((:App, :Storage))` | Positions where the module names from the root of the given AST down to the selected module itself match exactly, in this order. Only for Pointcuts that select modules |
| `Broadcasting(true)` / `Broadcasting(false)` | With `true`, broadcast calls and assignments (`f.(xs)`, `xs .+ ys`, `x .&& y`, `a .< b .< c`, `dest .= rhs`, `dest .+= rhs`); with `false`, all other positions |
| `Within(scope)` | Positions that are inside, in the source, the positions selected by `scope`, excluding those positions themselves |
| `WithinModule((:App, :Storage))` | The same range as `Within(PC(:module) & ModulePath((:App, :Storage)))` |
| `InSourceFile(path)` | Positions whose recorded source file is `path` |
| `AtSource(path; first_line, last_line)` | Positions whose recorded source file is `path` and whose recorded line is at least `first_line` and at most `last_line` |
| `HasKeyword(:timeout; type=:Real)` | Function definitions that declare a keyword argument named `timeout`. With `type`, its annotation is compared too. Other arguments are not constrained |
| `HasWhereUpperBound(:Real; parameter=:T)` | Function definitions whose method `where` declaration writes the type parameter upper bound `Real`. With `parameter`, the name of the type parameter is compared too |
| `ReferenceKind(:index)` / `ReferenceKind(:field)` | Reference reads whose last operation is an index (`a[i][j]`) or a field (`a[i].field`) |

The name condition matches the same name as the existing XML `name` attribute. For example, for a reference `obj.field` the base variable `obj` is used, and for a qualified call `Storage.load_item(1)` the base name `Storage` is used. Calls and references through an unnamed computed expression (`factory()(x)`, `factory().field`) are selected by `PC(:call_function)` and `PC(:reference)`, but not by a Symbol name or `NamePrefix`.

When only a name prefix is specified, the following shorthand can also be used. Both select the same targets.

```julia
using AspectWeaver
pc = PC(:call_function; pattern=NamePrefix("load_"))
explicit_pc = PC(:call_function) & NamePrefix("load_")
```

### Selecting inside functions and modules

Across nested functions and modules, the scope of `Within` includes the descendants that ordinary syntax traversal can select.

```julia
using AspectWeaver

calls = PC(:call_function)
work = PC(:execution_function; pattern=:work)
pc = calls & Within(work)
```

This `pc` selects the calls written in the body of `work`. The body of another function defined outside `work` is not part of this containment, even if it is called from `work` at run time.

The `Within` scope can also be specified with `@PointcutXPath`; the XPath is evaluated against the same input XML document as the weaving target.

`ModulePath` specifies every module name that appears in the woven AST, in order from the root. In the example above, specifying `(:Storage,)` does not match `App.Storage`. If the root of the AST is changed to `module Storage ... end`, `(:Storage,)` matches. `WithinModule` selects ordinary modules, like the default `PC(:module)`. To select inside a baremodule, specify something like `Within(PC(:module; notbare=false) & ModulePath((:Storage,)))`.

### Selecting by source file and line

`InSourceFile` and `AtSource` select by the file and line where the woven code is written. The following example selects the calls on lines 2 to 3 of `app/orders.jl`.

```julia
using AspectWeaver

file = joinpath(pwd(), "app", "orders.jl")
code = Meta.parseall("""
load_order(1)
save_order(2)
load_order(3)
"""; filename = file)
pc = PC(:call_function) & AtSource("app/orders.jl"; base = pwd(), first_line = 2, last_line = 3)
diagnostics = WeaveDiagnostic[]
weave(code, [Aspect(pc, @AdviceNothing())]; diagnostics)
@assert only(diagnostics).selected_count == 2
@assert parse_pointcut(repr(pc)) == pc
```

The target position is the file and line of a `LineNumberNode` recorded in the AST, chosen for each occurrence by the following rules.

1. An expression whose arguments include a `LineNumberNode` takes the first such `LineNumberNode` as its own position.
2. Any other occurrence uses the last `LineNumberNode` before it among the arguments of the enclosing expression. When there is none before it, it uses the enclosing expression's position. When the enclosing expression got its position by rule 1, that position can be a line after the occurrence.
3. When no `LineNumberNode` applies, the file and line are unknown.

`weave` first flattens the `:block` and `:toplevel` statements nested at top level into one sequence and then determines positions. Therefore the first statement inside a top-level `:block` uses the top-level `LineNumberNode` before it. In the result of `Meta.parseall`, every statement is preceded by a `LineNumberNode`, so a statement's position is the line where it is written. A block tagged with `@attr`, and a block with a `local` declaration directly inside it, stay one statement.

A statement with no `LineNumberNode` before it can be selected by a later line. In the next example, the first `start_job(0)` has no line number before it, so its position is line 2, the first top-level `LineNumberNode`, and `AtSource` selects both calls.

```julia
using AspectWeaver

file = joinpath(pwd(), "app", "jobs.jl")
code = Expr(:toplevel, :(start_job(0)), LineNumberNode(2, Symbol(file)), :(start_job(1)))
pc = PC(:call_function; pattern=:start_job) & AtSource(file; first_line = 2)
diagnostics = WeaveDiagnostic[]
weave(code, [Aspect(pc, @AdviceNothing())]; diagnostics)
@assert only(diagnostics).selected_count == 2
```

Even when an expression spans several lines, only this one representative line is compared; overlap with the expression's extent is not checked. For example, a function definition is compared at its `function` line, without the lines of its body. The Pointcut's `file` and `line` record where the Pointcut was declared and are unrelated to these conditions.

Pass the file name as an absolute path, or as a relative path with an absolute `base`. It is never resolved against the working directory. The condition's path and the recorded file are both compared as strings normalized by `normpath`. Symbolic links are not resolved, and case is significant. Positions without a recorded file, positions with a relative file (such as `"none"` from `Meta.parse`), and, for `AtSource`, positions without a line never match.

In the string form, the normalized absolute path and the integer lines are stored (`AtSource("/app/orders.jl"; first_line = 2, last_line = 3)`). In the XPath conversion, they are compared with the internal attributes `_ajfile` and `_ajline` of the occurrence elements. These attributes do not appear in display paths (`listepath` and the `path` of selection results).

### Selecting by keyword declaration

`HasKeyword(name)` selects function definitions that declare a keyword argument named `name`. Other positional and keyword arguments are allowed. Argument conditions (`args`, [Function argument conditions](signatures.md)) match every argument declaration by count and order, whereas `HasKeyword` only requires that one keyword declaration exists.

```julia
using AspectWeaver

code = quote
    fetch_page(url; timeout::Real = 10, retries = 3) = url
    send_message(msg; timeout) = msg
    log_message(msg; opts...) = msg
    run_task(f, timeout) = f()
end
selected(pc) = length(select_joinpoints(code, pc).occurrences)
functions = PC(:execution_function)
@assert selected(functions & HasKeyword(:timeout)) == 2
@assert selected(functions & HasKeyword(:timeout; type = :Real)) == 1
@assert selected(functions & HasKeyword(:timeout; hasdefault = false)) == 1
@assert selected(functions & HasKeyword(:opts; variadic = true)) == 1
pc = functions & HasKeyword(:timeout; type = :Real, hasdefault = true)
@assert parse_pointcut(repr(pc)) == pc
```

The `timeout` of `run_task` is a positional argument, so it is not selected. `type` is compared as the syntax of the type annotation, as for `KAType`, and accepts a Symbol, quoted syntax (`:(Vector{Int})`) or a type expressible by one name (`Real`). `type = :Real` matches `timeout::Real` and does not match `timeout::Float64`, `timeout::Base.Real` or an unannotated `timeout`. Subtype relations are not checked.

`hasdefault` requires that a default value is present or absent, and `variadic` that the keyword argument is variadic (`opts...`) or not. Omitting either, or passing `nothing`, leaves that field unconstrained. This differs from argument conditions such as `KAAny`, which require `false` when omitted.

Only function definition positions match (`execution_function` and the execution kinds for anonymous functions); calls that pass the keyword (`f(x; timeout = 1)`) are not selected. To select inside the body, combine it with `Within`, as in `PC(:call_function) & Within(functions & HasKeyword(:timeout))`. In the string form, the name and only the given fields are stored (`HasKeyword(:timeout; type = :Real, hasdefault = true)`). In the XPath conversion, it is compared with the internal attribute `_ajkeywords` of the function elements. This attribute is present only on definitions that declare keywords, and does not appear in display paths.

### Selecting by the upper bound of a type parameter

`HasWhereUpperBound(bound)` selects function definitions whose method `where` declaration writes the upper bound `bound` for a type parameter. With `parameter`, only the upper bound of the type parameter of that name counts. The argument condition `AType(:T)` compares the `::T` written on the argument and does not look at the `where` outside the signature. It therefore selects both `number28` and `text28` below. `HasWhereUpperBound` tells them apart by the upper bound of that `where` declaration.

```julia
using AspectWeaver

code = quote
    number28(x::T) where {T <: Real} = x
    text28(x::T) where {T <: AbstractString} = x
    plain28(x::T) where {T} = x
    range28(x::T) where {Int <: T <: Real} = x
    nested28(x::S) where {S <: Vector{T}} where {T <: Real} = x
    container28(x::(Vector{T} where {T <: Real})) = x
end
selected(pc) = length(select_joinpoints(code, pc).occurrences)
functions = PC(:execution_function)
@assert selected(PC(:execution_function; args = [AType(:T)])) == 4
@assert selected(functions & HasWhereUpperBound(:Real)) == 3
@assert selected(functions & HasWhereUpperBound(:AbstractString)) == 1
@assert selected(functions & HasWhereUpperBound(:(Vector{T}); parameter = :S)) == 1
@assert selected(functions & HasWhereUpperBound(:Number)) == 0
pc = functions & HasWhereUpperBound(:Real; parameter = :T)
@assert selected(pc) == 3
@assert parse_pointcut(repr(pc)) == pc
```

`bound` is compared as type syntax, as in `AType`, and accepts a Symbol, quoted syntax (`:(Vector{T})`) or a type expressible as a single name (`Real`). Aliases are not resolved and subtyping is not checked. `HasWhereUpperBound(:Number)` does not match `T <: Real`, and neither does `:(Base.Real)`.

Only declarations that write an upper bound match. `where T` (no upper bound) and `where {T >: Int}` (a lower bound only) do not match. `where {Int <: T <: Real}` matches its upper bound `Real`. When declarations are stacked, as in `where {S <: Vector{T}} where {T <: Real}`, the upper bound of each type parameter is read, so both `Vector{T}` for `S` and `Real` for `T` match. A `where` inside an argument type (`x::(Vector{T} where {T <: Real})` of `container28`) is not the method's own declaration and does not match. The short form `f(x)::T where {T <: Real} = x` does not match either, because Julia reads this `where` as part of the return type `T where {T <: Real}`. The long form `function f(x)::T where {T <: Real}` is read as the method's declaration.

Only function definition positions match (`execution_function` and the execution kinds for anonymous functions). In the string form, the bound and only a given `parameter` are stored (`HasWhereUpperBound(:Real; parameter = :T)`). In the XPath conversion, it is compared with the internal attribute `_ajwherebounds` of the function elements. This attribute is present only on definitions that write an upper bound, and does not appear in display paths.

### Selecting by the last operation of a reference

`ReferenceKind(kind)` selects reference reads by the operation they perform last (the outermost step of the reference chain). `:index` selects index reads (`a[i]`, `a[i][j]`, `obj.field[i]`, `f()[1]`), and `:field` selects field reads (`obj.field`, `a[i].field`, `f().x`). The steps inside it are not constrained.

```julia
using AspectWeaver

code = quote
    a[i][j]
    a[i].field
    obj.field
end
selected(pc) = length(select_joinpoints(code, pc).occurrences)
@assert selected(PC(:reference)) == 5
@assert selected(PC(:reference) & ReferenceKind(:index)) == 3
@assert selected(PC(:reference) & ReferenceKind(:field)) == 2
@assert selected(PC(:reference_array)) == 2
@assert selected(PC(:reference_struct)) == 1
pc = PC(:reference; pattern = :a) & ReferenceKind(:field)
@assert selected(pc) == 1
@assert parse_pointcut(repr(pc)) == pc
```

`a[i][j]` gives two references, the outer `a[i][j]` and the inner `a[i]`, and so does `a[i].field`. `:reference_array` selects only references whose `@ref` text is `%[]`, and `:reference_struct` only those whose text contains `%.`, so the outer `a[i][j]` matches neither, and `obj.field[i]` matches `:reference_struct`. What these selectors select does not change. `ReferenceKind` looks only at the last step rather than the text, so the outer `a[i][j]` matches `:index`, and `a[i].field` matches `:field`. It can also be combined, as in `PC(:reference_struct) & ReferenceKind(:index)`.

A read without an index, `r[]`, is treated as an index read and is selected only in combination with `:reference_array` with `index_count = 0` (see [`Pointcut` factory](#Pointcut-factory)). Positions other than reference reads, such as assignments (`a[i] = v`, `obj.field = v`), update assignments and destructuring targets, are not matched. In the string form, only the kind is stored (`ReferenceKind(:index)`). In the XPath conversion, it is compared with the internal attribute `_ajrefkind` of the reference elements. This attribute does not appear in display paths.

### Condition inputs and composition constraints

| Input | Contract |
| :--- | :--- |
| `NamePrefix(prefix)` | Pass a `String`. An empty string matches every position that has a name |
| `Tagged(tag)` | Pass a non-empty `Symbol` that contains no whitespace. Partial matches are not used |
| `ModulePath(path)` / `WithinModule(path)` | Pass a non-empty Tuple whose elements are non-empty module-name `Symbol`s |
| `Within(scope)` | Pass an ordinary, conditional or composite Pointcut |
| `InSourceFile(path; base=nothing)` | Pass a non-empty `path`. A relative path needs an absolute `base` |
| `AtSource(path; base=nothing, first_line, last_line=first_line)` | `path` and `base` are as for `InSourceFile`. Lines are `Int`s with `1 <= first_line <= last_line` |
| `HasKeyword(name; type=nothing, hasdefault=nothing, variadic=nothing)` | `name` is a non-empty `Symbol`. `type` is a type condition as for `KAType`, and `hasdefault` and `variadic` are `Bool` or `nothing` |
| `HasWhereUpperBound(bound; parameter=nothing)` | `bound` is a type condition as for `AType` and must not be `nothing`. `parameter` is a non-empty `Symbol` or `nothing` |
| `ReferenceKind(kind)` | Pass `:index` or `:field` |
| `pointcut & condition` | Adds a condition to an ordinary or composite Pointcut |

Invalid tags or paths, and `ModulePath` on a Pointcut that cannot be determined to select only modules, are errors. For a composition, `ModulePath` can be added if both sides of a union, or at least one side of an intersection, are module-only. For module/struct and other constraints, see [Supported scope](#Supported-scope). Judgments based on runtime values, types and call paths use the dynamic conditions in the next section.

### Runtime conditions

A dynamic condition is decided at a statically selected call, execution, assignment (including update assignment) or reference position, every time the Advice would run. Attach it with `pointcut & condition`.

| Condition | True when |
| :--- | :--- |
| `CFlow(entry; propagate_tasks=false)` | The current Task is executing a call/execution selected by `entry`, including `entry` itself |
| `CFlowBelow(entry; propagate_tasks=false)` | Like `CFlow`, but excluding `entry` itself. In recursion, the outer call is false and the inner calls are true |
| `RuntimeArgs(types...; keywords...)` | Argument values match the types (`isa`). `:_` matches any type and a trailing `:...` matches any remaining positional arguments. Calls match the actual arguments after splatting; executions match one value per declared positional argument (a variadic one as a Tuple); assignments and update assignments match the single right-hand-side value. A reference has no positional values |
| `RuntimeIf(name)` | `name(info)` returns `true`. `info` is the typed `(args, kargs)`. For assignments and references, `info` also holds `refs` from the [reference and assignment information](references.md), `value` for assignments and `op` for update assignments. A non-`Bool` result raises a `TypeError` |
| `RuntimeTarget(name)` | The callee that the call frame resolved is `===` the value of `name`. Only ordinary calls and do-block calls can take it |

```julia
using AspectWeaver
code = quote
    seen = Any[]
    target(x) = x
    entry() = target(1)
    entry()
    target(2)
    target("text")
    copy(seen)
end
mark = @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, info.args[1])))
calls = @PointcutCallFunction(:target)
aspects = [
    Aspect(calls & CFlow(@PointcutExecutionFunction(:entry)), mark),
    Aspect(calls & RuntimeArgs(:String), mark)
]
output = weave(code, aspects; call_scope=:complete)
@assert Core.eval(Module(gensym(:DynamicExample)), output) == [1, "text"]
```

- A condition is decided per Aspect layer, each time that layer is entered. When it is false, all Advice of that layer is skipped and control continues inward. If an outer `proceed` replaced the arguments, the replaced values are used. Argument expressions are not evaluated again.
- A condition on an assignment or reference evaluates the object, the indices and the right-hand side once each, in Julia's order, before the Advice layers. This is the same preparation as for WithArgs Advice; unlike a plain Before without a condition, the right-hand side is evaluated before the Advice. In a destructuring assignment with an indexed element, the condition receives the index that is not yet evaluated as `nothing`. Broadcast assignments cannot take conditions.
- Conditions can also guard AST replacement (`@AdviceRewrite`, AppendFront, AppendBack). The condition is decided once on entry to the layer. `@AdviceRewrite` generates `if condition; replacement else original end`; AppendFront and AppendBack wrap only the added code in the condition. A replacement copies the inner layers and the original expression into both branches. Arguments and indices are already evaluated before the layers, so the copies use the evaluated values and evaluate nothing twice. Stacking conditional replacements at one position roughly doubles the generated code per layer. Declaring an upper limit on the generated code with `max_output_nodes` of `weave` and `preview_weave` stops the weave while the layers are built, as soon as the limit is passed, and throws an `ArgumentError` with a diagnostic ([Output size limit](diagnostics.md#Output-size-limit)).
- Type and predicate names are stored as restricted syntax (a name, `A.B`, `T{...}` with literal type parameters) and resolve as globals of the module that evaluates the woven code. Local variables never shadow them. Function values are rejected.
- A `RuntimeIf` predicate can also be a binding in a provider module, as in `RuntimeIf(GlobalRef(provider, :pred))`. The generated code keeps this `GlobalRef` and reads `pred` of `provider` by the usual Julia rules each time the layer is entered. The condition therefore works even when the module that evaluates the woven code has no name for `provider`, and a global or local of the same name in that module never shadows it. Two such values are `==` only when the module objects are identical (`===`) and the names are the same, so same-named modules stay distinct. `RuntimeArgs` and `RuntimeTarget` do not accept a `GlobalRef`. `show` displays the value, as in `RuntimeIf(GlobalRef(Main.Provider, :pred))`, but it cannot be written to the DSL: the identity of a module object does not survive as text, and reading it back would change how the name resolves, so the strict writer raises an `ArgumentError` that says so. A `RuntimeIf` with a Symbol or `A.B` round-trips through the DSL as before.
- A `RuntimeArgs` type parameter may be a bound, as in `:(AbstractVector{<:Real})` or `:(Vector{>:Int})`. The operand of `<:` and `>:` is also restricted type syntax and resolves as a global. For example, `AbstractVector{<:Real}` matches `Int[1, 2]`, `Float64[0.5]` and `Real[1, 2.5]`, but not `String["a"]` or `Any[1, 2]`. Bounds are accepted only in type parameter positions; a top-level bound such as `:(<:Real)` and `:(Vector{T <: Real})` raise an `ArgumentError`.
- A type parameter may also be a tuple, as in `:(NamedTuple{(:x, :y)})`, `:(NamedTuple{(:x, :y), Tuple{Int, Int}})` or `:(Val{(1, 2)})`. Tuple elements are limited to quoted Symbols, `Int`, `Bool`, `Char` and floating-point literals, types, and nested tuples. A bare name in an element (`N` in `:(Val{(N,)})`) resolves as a global, while a quoted `:x` stays a name value. Matching follows `isa`: `NamedTuple{(:x, :y)}` matches `(x = 1, y = "a")`, but not `(x = 1, z = 2)` or `(y = 2, x = 1)`. Bounds, splats, keywords and calls inside a tuple, and a top-level tuple such as `:((:x, :y))`, raise an `ArgumentError`. `Char` and floating-point literals are also accepted as type parameters outside a tuple (`:(Val{'a'})`).
- By default, cflow state is a per-Task counter that is restored by `finally` after a `return` or an exception. It does not propagate to child Tasks. State belongs to each condition value, so Aspects that use the same `CFlow` value share state even across separately woven files. A value read back from the DSL has new state. `==` and `hash` of built-in Pointcuts and conditions compare the type and the stored contents (including the definition location for a Pointcut made by a macro). `CFlow`/`CFlowBelow` compare the entry and `propagate_tasks`, not the state. A value whose entry was made with `PC` and the value read back from its DSL are therefore `==`, but they do not share state.
- With `propagate_tasks=true`, the state lives in a `Base.ScopedValues` scoped value. A child Task created with `Threads.@spawn`, `@async`, `Threads.@threads` and similar inherits the state from the moment it was created: if the entry was executing then, the condition holds in the child even after the parent left the entry. It requires Julia 1.11 or later; on Julia 1.10 it raises an `ArgumentError`. Each entry allocates a scope, so it is slower than the default per-Task table. To pass the state to a Task that is already running, see [Passing the state to existing Tasks](pointcuts.md#Passing-the-state-to-existing-Tasks).
- Both the entry and the target must be inside woven code. Calls that are not woven are not counted.
- cflow checks and entry counting look up a per-Task table. At frequently executed positions, check the cost before use.
- Dynamic conditions cannot appear in a `Within` scope, a cflow entry or the exclusion of `Except`.
- `select_joinpoints` and preview return the static candidates and list the IDs of positions decided at run time in `guarded`. The diagnostic `applied_count` is the static application count and does not count runtime suppression.

#### Passing the state to existing Tasks

The `propagate_tasks=true` state moves to a child Task when that Task is created. When jobs are sent over a Channel to worker Tasks created at startup, the state of the entry that sent the job does not move to the worker. `capture_cflow_context()` saves the state at the call as an immutable `CFlowContext` value. `with_cflow_context(f, context)` calls `f()` with that state applied and returns its value.

```julia
using AspectWeaver
code = quote
    seen = Any[]
    jobs = Channel{Any}(Inf)
    target(x) = x
    entry(x) = put!(jobs, (capture_cflow_context(), x))
    function drain()
        for (context, x) in jobs
            with_cflow_context(() -> target(x), context)
        end
    end
    worker = schedule(Task(drain))
    entry(1)
    put!(jobs, (capture_cflow_context(), 2))
    close(jobs)
    wait(worker)
    copy(seen)
end
mark = @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, info.args[1])))
# Julia 1.10 has no propagate_tasks=true, and the context carries nothing there.
propagate = isdefined(Base, :ScopedValues)
flow = CFlow(@PointcutExecutionFunction(:entry); propagate_tasks=propagate)
output = weave(code, [Aspect(@PointcutCallFunction(:target) & flow, mark)]; call_scope=:complete)
@assert Core.eval(@__MODULE__, output) == (propagate ? [1] : [])
```

- Only `CFlow` and `CFlowBelow` with `propagate_tasks=true` are covered. The state of per-Task conditions (`propagate_tasks=false`) is not saved, and inside `with_cflow_context` it stays the state of the worker Task.
- `capture_cflow_context()` saves the state at the call. Entering or leaving an entry later does not change the saved context. The state ids are the same as those of the original conditions, so every Aspect that uses the same condition value is decided by that context.
- `with_cflow_context` replaces only the cflow scoped value while `f` runs, not the whole scope of the worker. Scoped values of other libraries, such as logging, keep the worker's values. Whether `f` returns or throws, the worker's original state comes back. A following job run without a context keeps no state from the previous job.
- Entering an entry inside `f` adds one count to the applied state. Child Tasks created inside `f` inherit the applied context. The same context can be applied to several jobs and several workers, and entering or leaving an entry in one worker affects neither the other workers nor the saved context.
- Use a context only in the same process. Sending it to another process or serializing and reading it back is not covered.
- A saved context refers to an immutable array of the entry ids active at the capture and their counts. While the context is kept, that array is not freed. Drop the context when the job ends.
- On Julia 1.10, where `propagate_tasks=true` conditions cannot be created, `capture_cflow_context()` returns an empty context and `with_cflow_context(f, context)` calls `f()` unchanged. The same code runs on 1.10, but no state moves.

#### Deciding by the callee

`RuntimeTarget(name)` separates calls with the same syntax by the value they actually call. For example, `f(x)` inside a higher-order function is statically the same candidate for every call; with `RuntimeTarget(:(Base.sin))` the Advice layer runs only when `f` is `sin`.

```julia
using AspectWeaver
code = quote
    seen = Any[]
    apply29(f, x) = f(x)
    apply29(sin, 0.5)
    apply29(cos, 0.5)
    copy(seen)
end
mark = @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, info.args[1])))
pc = PC(:call_function; pattern=:f) & RuntimeTarget(:(Base.sin))
output = weave(code, [Aspect(pc, mark)]; call_scope=:complete)
@assert Core.eval(Module(gensym(:TargetExample)), output) == [0.5]
```

- The comparison uses the callee that the call frame resolved. The callee is not evaluated again: `f(x)` compares the `f` the frame read, `factory()(x)` the result of evaluating `factory()` once, and `handlers[i](x)` the element read after evaluating the index once. A call that rebinds `f` inside its arguments compares the callee fixed by Julia's evaluation order.
- When an outer Around `proceed` replaces the arguments, the callee is not replaced. `RuntimeArgs` and `RuntimeIf` decide on the replaced arguments, and `RuntimeTarget` on the saved callee.
- The dynamic conditions of an Aspect without Advice (`@AdviceNothing()`) are not run.
- `name` is stored as a name or `A.B` syntax and, when decided, resolves as a global of the module that evaluates the woven code. Local variables never shadow it. Function values and closures are rejected with an `ArgumentError`.
- The comparison is `===`; it does not select the method that dispatch chooses. It can tell whether `f` is `sin`, but not which method of `sin` is called.
- Only ordinary calls and do-block calls can take it. An execution, assignment or reference position whose statically reduced condition still contains `RuntimeTarget` is unsupported: `ArgumentError` with `strict=true`, an `:unsupported` diagnostic with `strict=false`. A composition with an unconditional execution, such as `PC(:execution_function; pattern=:work) | (calls & RuntimeTarget(:sin))`, is accepted. As with the other runtime conditions, broadcast and pipe calls cannot take it.
- Static selection returns the position as a candidate and lists it in `guarded`, like the other runtime conditions. `explain_selection` reports `status` `"runtime"`.

## Combining Pointcuts

`a | b` selects the positions that either one selects, and `a & b` selects the positions that both select. The following example groups the calls of `load_item` and `save_item` and applies Advice only to the positions that carry the `tracked` tag.

```julia
using AspectWeaver

loads = PC(:call_function; pattern=:load_item)
saves = PC(:call_function; pattern=:save_item)
pc = (loads | saves) & Tagged(:tracked)
code = quote
    load_item(x) = x
    save_item(x) = x
    @attr tracked load_item(1)
    @attr tracked save_item(2)
    load_item(3)
end
diagnostics = WeaveDiagnostic[]
output = weave(code, [Aspect(pc, @AdviceNothing())]; diagnostics)
@assert only(diagnostics).selected_count == 2
```

Even if one composite Pointcut selects the same joinpoint several times, the Advice is applied once. The set of selected joinpoints is determined by the union or intersection of the parts, but the order in which they are returned can differ from that of a single Pointcut. A single Pointcut returns joinpoints in the order in which the walk found them, and `|`, `&` and `Except` return them in joinpoint number order. The two differ only when one expression is several joinpoints and also contains joinpoints inside it. For example, for `f(1) |> g`, `PC(:call_function)` returns the calls in the order `|>`, `f(1)`, `g`, and `PC(:call_function) | PC(:call_function; pattern=:h)` returns them in the order `|>`, `g`, `f(1)`. For details, see [Combining with union, intersection and conditions](architecture.md#Combining-with-union,-intersection-and-conditions).

`&` binds tighter than `|`. `a | b & c` is the same as `a | (b & c)`; to form the union first, write `(a | b) & c`. Because `a & condition` still means adding a condition, make the scope explicit with parentheses when attaching a condition to a whole composite Pointcut as well.

### Set difference

`Except(base, exclude)` selects the joinpoints that `base` selects and `exclude` does not. As with `&`, the joinpoints themselves are compared, and the result is in joinpoint number order. The following example applies Advice to every call except those of `log_debug`.

```julia
using AspectWeaver

pc = Except(PC(:call_function), PC(:call_function; pattern=:log_debug))
code = quote
    log_debug(x) = x
    work(x) = x
    work(log_debug(1))
    work(2)
end
diagnostics = WeaveDiagnostic[]
output = weave(code, [Aspect(pc, @AdviceNothing())]; diagnostics)
@assert only(diagnostics).selected_count == 2
```

- `exclude` cannot contain [runtime conditions](#Runtime-conditions); constructing one that does is an `ArgumentError`. The exclusion is decided when weaving, and an exclusion decided at run time cannot be expressed. `base` can contain runtime conditions, and at the joinpoints that are not excluded the decision of `base` remains as it is.
- No operator is provided. `|` and `&` are bitwise operators that correspond to set union and intersection, but there is no operator that corresponds to set difference, and assigning `-` or `!` would be easy to misread.
- Negation (the complement) is not provided. To exclude from everything, write the whole range in `base`, as in `Except(PC(:call_function), pc)`.
- The value of `Except` has type `ExceptPointcut`, and `Except` is an alias of that type. The declaration location (`file`, `line`) is that of `base`.

### Advice and Introduction constraints

The Advice constraints of each Pointcut remain after composition. For example, Before can be applied to the union of a module and a call, but applying After is an `ArgumentError` because of the constraint on the module side. With `Except`, only the joinpoints that `base` selects receive Advice, so only the constraints of `base` remain, and those of `exclude` do not. The constraints in [Supported scope](#Supported-scope) also apply to the syntax that is actually selected.

Around can be used with a composition that can be determined to yield only call or function execution. A narrowing such as `PC(:call_function) & @PointcutXPath("//call")` can be used, but a union with an arbitrary XPath is rejected because the kind of syntax on the XPath side cannot be guaranteed. The kind of result of `Except` is determined from the kind of `base`, so Around can be used with `Except(PC(:call_function), PC(:module))` but is rejected when `base` is an arbitrary XPath.

`Introduction` accepts a composition that can be determined to select only structs. It accepts `Except` when `base` can be determined to select only structs. For the conditions, see [Information the generator receives](introductions.md#Information-the-generator-receives).

### Converting to an XPath string

`to_xpath(pc)` returns a string when an XPath that selects the same set of joinpoints can be expressed. Because XPath 1.0 has no `except`, `Except` is expressed with a predicate that negates the predicate of `exclude` with `not(...)`. A union is not nested: all its operands form one flat list, as in `(A) | (B) | (C)`. Inside the predicate of an intersection or `Except`, a union becomes a list of the form `(p1) or (p2)`. Operands whose text is identical collapse to one clause. Because XPath results are in document order, for a composite Pointcut the returned order can differ from that of `weave` and `select_joinpoints`. The following Pointcuts cannot be converted and are an `ArgumentError`. This restriction applies only to string conversion and does not affect selection by `weave` or `Introduction`.

- Custom Pointcut types
- An intersection or `Except` that contains an arbitrary XPath
- A `Within` whose scope contains `@PointcutXPath`, including through a conditional Pointcut or a nested `Within`
- [Runtime conditions](#Runtime-conditions)
- Those whose names, prefixes or type syntax contain a character outside the XML 1.0 character range (a control character other than tab, newline and carriage return, U+FFFE, U+FFFF) or invalid UTF-8. For this item alone, because the name cannot be made an XML string, selection by `select_joinpoints`, `preview_weave` and `weave` raises the same `ArgumentError`

The converted string must be evaluable within libxml2's recursion limit. Because a union becomes a flat list, it stays below that limit up to about 900 distinct operands, whatever way they were nested when written. A chain of intersections or `Except` is still subject to the limit. Selection by `weave` and `select_joinpoints` does not convert a composite Pointcut to this string, so the limit does not affect it.

## Saving as a string and reading it back

`string(pc)` and `repr(pc)` write a Pointcut as Julia code, and `parse_pointcut(text)::Pointcut` reads the string back without evaluating it. Displaying a Pointcut in the REPL or with `print` shows the same string. Evaluating the written string in Julia after `using AspectWeaver` also gives the same Pointcut.

```julia
using AspectWeaver

pc = (PC(:call_function; pattern=:load_item) |
      PC(:call_function; pattern=:save_item)) & Tagged(:tracked)
text = string(pc)
restored = parse_pointcut(text)
@assert string(restored) == text
println(text)
```

### Reading the output string

The string that `println(text)` prints in the example above is as follows. If `text` is shown directly in the REPL, the outer quotes and escapes of the String display are added. Use `println` to read the contents of the format.

```text
((PC(:call_function; pattern=:load_item, argc=nothing, file="", line=0) | PC(:call_function; pattern=:save_item, argc=nothing, file="", line=0)) & Tagged(:tracked))
```

| Notation | How to read it |
| :--- | :--- |
| `PC(:call_function; ...)` | A Pointcut that selects function calls. The leading Symbol is the [kind](#Pointcut-factory), and what follows `;` is its settings |
| `pattern=:load_item` | Matches the name exactly as a Symbol. `pattern="load"` is a partial match by String, and `pattern=nothing` means no name constraint |
| `argc=nothing` | Does not restrict the number of positional arguments of the call. `argc=2` selects calls with two positional arguments |
| `file="", line=0` | The declaration position of the Pointcut is unspecified. If set, the declaration position is stored for diagnostics. It is not a condition that narrows the file or line being woven. To narrow by the target's position, use `InSourceFile` and `AtSource` ([Selecting by source file and line](#Selecting-by-source-file-and-line)) |
| `(a \| b)` / `(a & b)` | The union/intersection of two Pointcuts. The parentheses represent the combined structure |
| `Except(a, b)` | The set difference of `a` minus `b` |
| `(pc & Tagged(:tracked))` | Narrows the selection result of `pc` with a tag condition. This distinguishes an intersection whose right side is a Pointcut from adding a condition |

`NamePrefix("load_")`, `ModulePath((:App, :Storage))` and `Within(scope)` are also conditions that appear on the right side of `&`. For their meaning, see [Combining conditions](#Combining-conditions). A Pointcut made with XPath is printed as, for example, `PC(:xpath; xpath="//call", file="", line=0)`.

The output is a canonical form that uses a fixed notation, including omitted settings.

### Reading argument conditions and syntax data

When an argument condition is attached to a Pointcut that selects function bodies, an `ArgumentSpec` is printed in `args`. The following example selects a function with the argument declaration `work(x::Vector{Int})`.

```julia
using AspectWeaver

pc = PC(:execution_function; pattern=:work, args=[AType(:(Vector{Int}), :x)])
println(pc)
```

```text
PC(:execution_function; pattern=:work, args=ArgumentSpec[ArgumentSpec(:normal, :x, :(Vector{Int}), false, false, nothing)], file="", line=0)
```

The six values of `ArgumentSpec` represent the argument condition in the following order. For matching details, see [Function argument conditions](signatures.md).

| Position and field | Value in the example | Meaning |
| :--- | :--- | :--- |
| 1. `kind` | `:normal` | A positional argument. A keyword argument is `:kw` |
| 2. `symbol` | `:x` | The argument name. `nothing` means no name constraint |
| 3. `type` | `:(Vector{Int})` | The syntax of the type `Vector{Int}`. `nothing` means no type constraint |
| 4. `isvariadic` | `false` | An ordinary argument without `...`. `true` means a varargs argument |
| 5. `hasdefault` | `false` | An argument without a default value. `true` means it has a default. The default value itself is not compared |
| 6. `expression` | `nothing` | A field that stores the original argument syntax. `nothing` when created from a condition helper such as `AType` |

Values such as type expressions are written as Julia expressions, as follows. Reading them back neither resolves names nor runs expressions.

| Notation | Data stored |
| :--- | :--- |
| `ArgumentSpec[...]` | A Vector whose element type is `ArgumentSpec`. A Vector with element type `Any` is written `Any[...]`, and other element types are written the same way, as in `Symbol[...]` |
| `:(Vector{Int})` | Syntax such as a type expression. It is written as a quoted expression and restored as data exactly as written |
| `Symbol("load!")` | A Symbol whose name cannot be written in the form `:name` |
| `UInt8(2)`, `Float32(1.5)` | Numbers other than `Int` and `Float64`. `Int` and `Float64` are written as plain numbers such as `2` and `1.5` |

`args=nothing` means no argument constraint, and `args=ArgumentSpec[]` means zero declared arguments. Values not in the table above, such as custom objects, can still be displayed, but `parse_pointcut` raises `ArgumentError` when reading them back. So does a block that contains line number information. A number such as `Int8(1)` inside a quoted expression is displayed as `1` and reads back as an `Int`. A Symbol inside a quoted expression that is neither an identifier nor an operator (the `:var"a b"` of `Val{:var"a b"}`) is written in the form `:var"..."` and reads back as the same Symbol. A left-nested chain of one operator and a chain of conditions are written without nested parentheses, as `(a | b | c)` or `(pc & Tagged(:x) & Tagged(:y))`. An expression that cannot be written so that it reads back as the same expression, such as a Symbol the parser normalizes to another name (`:·`, `:µ`), is displayed in the form `:($(…))`, and `parse_pointcut` rejects that text with an `ArgumentError`.

### Reading back and limits

`parse_pointcut` parses the string as Julia syntax but does not evaluate it. It reads only the following:

- `PC` (or `Pointcut`) with keywords
- `&`, `|`, `Except`
- conditions
- `Symbol("...")`, `ArgumentSpec(...)`
- quoted expressions, tuples, Vectors
- numbers and their conversions

Arbitrary function calls, macros, name resolution and `eval` are not performed. Invalid syntax and unsupported values are an `ArgumentError`. Pass the string to `parse_pointcut(text)`, not to `PC(text)`.

The input size is limited to 1 MiB, the number of nodes in the syntax to 100000, and the nesting depth to 128. A handwritten string that contains any of the following is rejected before parsing:

- comments
- interpolation inside strings
- keywords such as `begin` and `end` outside strings
- the adjoint `'`
- `@` or `?`

The string written for a Pointcut that `parse_pointcut` can read back contains none of these.

When reading from an editor input field or a shared configuration file, pass a `PointcutDSLLimits` as `limits` to tighten the limits for that call only. The limits are `max_bytes` for the input size in bytes, `max_nodes` for the node count, `max_depth` for the depth of interpretation, and `max_parse_depth` for the nesting depth estimated before parsing. Omitted items keep their defaults (1048576, 100000, 128 and 512). Each value must be at least 1 and at most its default; a value above the default is an `ArgumentError`. `max_bytes` counts UTF-8 bytes, not characters. `max_parse_depth` is checked before the text is passed to `Meta.parse`. Pointcut trees are also bounded during construction. An over-deep subtree is rejected when detected, so its depth error may precede a type error in the enclosing syntax. The value read back is checked to be writable under the same limits, so a value that is read successfully also fits those limits when written. The limits apply only to that call and do not affect other reads running at the same time.

```julia
using AspectWeaver

limits = PointcutDSLLimits(max_bytes = 64 * 1024, max_nodes = 5000, max_depth = 64)
text = string(PC(:call_function; pattern=:load_item))
@assert parse_pointcut(text; limits) == parse_pointcut(text)
tight = PointcutDSLLimits(max_bytes = ncodeunits(text) - 1)
@assert try
    parse_pointcut(text; limits = tight)
    false
catch error
    error isa ArgumentError
end
```

For a value `pc` returned by `parse_pointcut`, `string(parse_pointcut(string(pc))) == string(pc)` holds. A handwritten string is written out with whitespace and abbreviated forms normalized to the canonical form.

### Saving a condition on its own

A built-in condition is also written in the same format by `string(c)` and `repr(c)`, and `parse_condition(text)::PointcutCondition` reads the string back without evaluating it. A condition shared by several Pointcuts can be saved without joining it to a placeholder Pointcut. The syntax it reads, the limits on input size, node count and depth together with `limits`, and the check that the value read back can be written again are the same as for `parse_pointcut`. `parse_condition` rejects a Pointcut or any other value that is not a condition, and `parse_pointcut` rejects a string that is only a condition, such as `Tagged(:x)`; both raise `ArgumentError`.

```julia
using AspectWeaver

shared = Tagged(:tracked)
text = string(shared)
restored = parse_condition(text)
@assert restored == shared && string(restored) == text
loads = PC(:call_function; pattern=:load_item) & restored
saves = PC(:call_function; pattern=:save_item) & restored
@assert parse_condition("Within(PC(:module))") == Within(PC(:module))
```

`CFlow` and `CFlowBelow` own a new state each time they are read back (see [Runtime conditions](#Runtime-conditions)). To share the state between several Pointcuts, read the string back once and join that same value to each Pointcut.

## Supported scope

The targets selected by Pointcuts include syntax with a dedicated Pointcut, syntax that can be selected from the XML with XPath, and syntax to which Advice cannot be applied even when selected. XPath selects elements from the XML that represents the original syntax tree. Using XPath does not add conditions based on runtime information, nor does it make it possible to apply Advice to unsupported syntax.

### Dedicated Pointcuts and XML

The targets of the dedicated Pointcuts include call, execution, assignment, reference, update assignment, for, generator, module and struct. `@PointcutXPath` is not limited to these kinds and can select the elements and attributes of the XML that AspectWeaver builds from the syntax tree.

There is no dedicated XML element that represents the whole of the following syntax. Selectable children can be selected individually.

| Syntax | What can be selected individually |
| :--- | :--- |
| `if`/`elseif`, `while` | The control construct itself cannot be selected. Children that became XML elements, such as function calls in the condition, can be selected. A whole short-circuit expression or chained comparison can be selected only by the explicit `:short_circuit` and `:chained_comparison` |
| `try`/`catch`/`finally`, `let`, `return`/`break`/`continue` | The control construct itself cannot be selected. Children that became XML elements, such as expressions and function calls, can be selected |
| tuple, vector, concatenation, comprehension | The whole cannot be selected. Elements and range clauses that became XML elements can be selected |
| local/global, `const`, type assertion | The construct itself cannot be selected. Children that became XML elements can be selected |

Quoted syntax is handled separately. The contents of `quote` and `inert` are not added to the XML as children to be executed, so nothing inside a quoted expression can be selected.

`using`, `import`, abstract type declarations and an empty `function f end` have no XML element. Being able to select a child of a parent construct does not mean that Advice has been applied to the whole parent construct.

Macro calls and macro definitions have XML elements, and they can also be selected with `PC(:macro_call)` and `PC(:macro_definition)` ([Selecting macro calls and definitions](#Selecting-macro-calls-and-definitions)). When a macro call is selected, the selection target is the original call. Syntax that the macro generates later is not a target merely because the original call was selected.

### Runtime information that cannot be selected from the XML

What XPath can select is what is written in the original syntax tree: containment, names, declared arguments and so on. The following information, determined at run time, cannot be selected.

| Information | Limit of static selection |
| :--- | :--- |
| The method chosen at call time (multiple dispatch) | The call name and argument syntax are known, but the method chosen by the types of the actual arguments is not |
| The callee, argument values and types | The results of evaluating expressions are not part of Pointcut matching before execution |
| `cflow`/`cflowbelow`, call history across Tasks | XPath ancestor shows parent-child relations in the syntax tree, not execution history |
| Conditions based on subtypes or object state | The runtime type or state of the receiver cannot be made an XPath condition |
| The number of arguments after `...` expansion | For a call containing `...`, the count cannot be determined before execution, so it does not match a Pointcut that specifies an `argc` condition |

To narrow targets by runtime conditions, use [Runtime conditions](#Runtime-conditions).

### When an XML element can be selected but Advice cannot be applied

| Selection target | What Pointcuts can select | Constraints on applying Advice |
| :--- | :--- | :--- |
| Macros and macro calls | Selectable with `PC(:macro_call)`, `PC(:macro_definition)` and XPath. No dedicated macro | Not a feature that captures, at run time, the processing generated after expansion. Macro arguments are explored as written, so a macro that turns its argument's syntax into text, such as `@assert`, shows the inserted Advice in that text |
| The direct argument of `@view`, `@simd`, `Threads.@threads` or `@kwdef` | The reference (`@view`), the for loop (`@simd`, `Threads.@threads`) or the struct (`@kwdef`) can be selected with dedicated Pointcuts or XPath. On Julia versions whose `Threads.@threads` accepts a comprehension, the comprehension (typed too) and the generator inside it (the `:flatten` and the inner generator for a multi-`for` comprehension) are treated the same way. Qualified names such as `Base.@view` behave the same | Because the macro requires an expression of a fixed shape there, Advice and CFlow entries that wrap the direct argument raise an `ArgumentError` at weave time. This is rejected even with `strict=false`. Expressions inside the argument, such as a call in the body of `@simd for` or of a `@threads` comprehension, can be selected. `outer_constraints` reports the constraint on a selected position (see [Checking the constraints of outer macros](inspection.md#Checking-the-constraints-of-outer-macros)) |
| The direct argument of `Base.@invoke` or `Base.@invokelatest` | Calls, property/index references and property/index assignments can be selected | Advice and CFlow entries that wrap the direct argument raise an `ArgumentError` at weave time, even with `strict=false`, to preserve its syntax. Advice on the whole macro call is supported. Unqualified names and same-named bindings to Base’s macros in other modules have the same constraint |
| module/struct | Have dedicated Pointcuts and can also be selected from the XML | Besides AST replacement and Append, structs accept Before and exit Advice (AfterReturning receives `nothing`) and modules accept only Before. Because a module cannot leave top level, exit Advice on a module raises an `ArgumentError` when the `Aspect` is created. WithArgs and Around with `proceed` are not applicable |
| Broadcast calls, operations and assignments | `f.(xs)`, `xs .+ ys`, `dest .= rhs` and `dest .+= rhs` can be selected with the existing call/assignment/update assignment Pointcuts | Advice that does not receive argument information can be applied to the outermost part of the whole fused expression. Application to an expression in the middle of a fusion, WithArgs and Around are unsupported ([Broadcast selection and Advice](#Broadcast-selection-and-Advice)) |
| Tuple/property destructuring execution arguments | There is an XML representation of function arguments. Both kinds of destructured argument are recorded as unnamed positional arguments (`kind="normal"`, `name=""`) | WithArgs and Around can be used. WithArgs receives the whole argument before destructuring, and Around destructures it on every `proceed` |
| Cases where one syntax position becomes several joinpoints, such as pipes | XPath or individual Pointcuts may select several joinpoints | Rejected when WithArgs argument information cannot be tied to a single joinpoint |

The number of selected positions and the number of positions where Advice was applied can be distinguished by `selected_count` and `applied_count` in the [diagnostics](diagnostics.md), which also describes how strict and lenient modes treat unsupported syntax. For the targets Around can be applied to, see [Around](advices.md#Around).
