# How AspectWeaver works

[日本語](../ja/architecture.md)

AspectWeaver transforms the syntax tree (AST) of Julia code before it runs and inserts Advice into it. `weave` performs the transformation and returns the result as a new AST. The woven code runs when the returned AST is evaluated.

## The overall flow

`weave(input, aspects)` processes its input in this order.

1. **Preprocessing**: the input is copied, and every later change is made to this copy. Files read by `include` are expanded. Tags added with `@attr` are kept as metadata for selection. Macros inside `@attr` are not expanded; they are expanded in the evaluating Module when the output is evaluated.
2. **Introduction**: if an Introduction selects a struct, declarations are added to that struct's definition. The added methods are also candidates for the next selection.
3. **Selection**: the AST is walked to build an index of joinpoints (the places where Advice can be added), and each Aspect's Pointcut selects positions. For each selected position, the Advice of each Aspect to use there is collected.
4. **Marking**: each selected expression is wrapped in an internal node (`:aj`) that holds the Advice information.
5. **Code generation (emit)**: for each marked node, the Advice generators are called and the returned expressions are combined into the code that runs.
6. **Postprocessing**: internal metadata is removed, and module names and line nodes are finished according to the configuration.

`weave` does not change its input. The cost of running woven code is shown in [Performance comparison with plain Julia](runtime-performance-current.md), and the cost of the transformation in [Weaving performance](weave-performance.md).

## Joinpoints and Pointcuts

A joinpoint is a place in the syntax where Advice can be added. Function calls, function body execution, assignments, references, loops, and module and struct definitions are joinpoints. A Pointcut is a value that says which joinpoints to select.

```text
 source                          joinpoints (kind, name, attributes)
 ------------------------------  -----------------------------------
 function work(x)                execution  name=work  argcount=1
     y = compute(x)              assign     name=y
                                 call       name=compute argc=1
     push!(log, y)               call       name=push!  argc=2
     y                           (a bare variable: no joinpoint)
 end

 @PointcutCallFunction(:push!)            -> call push!
 @PointcutExecutionFunction(:work)        -> execution work
 PC(:call_function) & Within(@PointcutExecutionFunction(:work))
                                          -> call compute, call push!
```

A Pointcut selects joinpoints by static conditions such as the name (a Symbol matches exactly, a String by substring), the number of arguments and type annotations. Pointcuts combine with `|` (union) and `&` (intersection). They can be narrowed further with `Within` (inside a given construct), `Tagged` (an `@attr` tag) and `ModulePath` (the module names from the root). All of these conditions are decided at transformation time.

[Runtime conditions](pointcuts.md#Runtime-conditions) such as `CFlow`, `RuntimeArgs`, `RuntimeIf` and `RuntimeTarget` do not narrow the selection at transformation time. They are built into the woven code as checks (guards) and evaluated on every run.

## Joinpoint matching

At transformation time, AspectWeaver builds an index of joinpoints from the input AST and uses the Pointcut of each Aspect to select joinpoints from the index. The kinds of Pointcut and their parameters are listed in [`Pointcut` factory](pointcuts.md#Pointcut-factory), and the conditions in [Combining conditions](pointcuts.md#Combining-conditions).

### Two ways to select

There are two ways to select: a walk of the AST and an XML index. Each call to `weave` uses exactly one of them, decided as follows.

```mermaid
flowchart TD
    q1{{"do all Pointcuts use only<br/>built-in kinds and conditions?<br/>(NamePrefix, Tagged, ModulePath,<br/>Within of built-ins, runtime conditions)"}}
    q2{{"input free of extension node types,<br/>and not inspected by<br/>select_joinpoints or preview_weave?"}}
    walk["AST walk<br/>number joinpoints as the walk meets them<br/>and record the nearest enclosing joinpoint<br/>Pointcut as a Julia predicate"]
    xml["XML index<br/>one XML element per joinpoint,<br/>nested as in the source<br/>built-in Pointcut as XPath (to_xpath),<br/>PointcutXPath as written"]
    q1 -->|yes| q2
    q1 -->|no| xml
    q2 -->|yes| walk
    q2 -->|no| xml
```

If the Pointcuts of all Aspects use only built-in kinds and conditions, joinpoints are selected by Julia predicates during one walk of the AST. The Pointcut passed as the entry of `CFlow` also takes part in this decision. The walk extracts as joinpoints only the expressions whose kind and name some Pointcut can select. For example, when only calls to `push!` are selected, calls with other names are not extracted. Unsupported syntax is still detected and reported as it would be if every joinpoint were extracted.

If even one `PointcutXPath`, Pointcut type of your own or condition of your own is present, every Aspect is selected with the XML index. The XML index has one element per joinpoint (`call`, `function`, `assign` and so on), nested as the source is nested. Built-in Pointcuts select elements with the XPath that `to_xpath` returns, and `PointcutXPath` with the XPath as written. The XML index is also used when the input AST holds values of a type that extends how joinpoints are extracted, and when `select_joinpoints` or `preview_weave` inspects the selection.

The predicates of built-in Pointcuts compare values by the same rules as their XPath compares element attributes. Both ways therefore select the same joinpoints in the same order. The number, XML path and kind of each selected joinpoint can be checked with `select_joinpoints`, as described in [Inspecting selection and generated code](debugging.md).

### The joinpoint index

The index is built by walking the AST from its root. The walk visits a parent before its children and the children from left to right, and numbers joinpoints in the order it finds them. For each joinpoint it records the position in the AST and the nearest enclosing joinpoint. Following the enclosing joinpoints gives a tree of nested joinpoints.

```text
 source                        #  joinpoint          enclosing
 ----------------------------  -  -----------------  ---------
 function work(x)              1  execution work     -
     y = compute(x)            2  assign y           1
                               3  call compute       2
     push!(log, y)             4  call push!         1
     y                            (none: a bare variable)
 end
 function other(v)             5  execution other    -
     push!(v, a.b[1])          6  call push!         5
                               7  ref a   (a.b[1])   6
                               8  ref a   (a.b)      7
 end
```

Following the enclosing joinpoints in the table gives this tree.

```mermaid
flowchart LR
    j1["1 execution work"] --> j2["2 assign y"]
    j2 --> j3["3 call compute"]
    j1 --> j4["4 call push!"]
    j5["5 execution other"] --> j6["6 call push!"]
    j6 --> j7["7 ref a (a.b[1])"]
    j7 --> j8["8 ref a (a.b)"]
```

The execution of a function has the body of the function as its position. The name of a reference is its base variable name, so in `a.b[1]` both the index reference and the field reference are joinpoints named `a`. A reference whose base is not a variable name, such as `factory().b`, is a reference without a name, and the call `factory()` in its base is a joinpoint inside it.

The index holds only expressions that are executed. The following parts are not walked or do not become joinpoints.

- Function signatures (argument names, type annotations, default values) are not walked. A call written in a default value is not a joinpoint. Argument conditions are matched against the signature information that the execution joinpoint holds. Only an index for a selection that includes `PC(:default_argument)` makes the right-hand side of each default of a named function one joinpoint, without walking inside it.
- Quoted code (`quote ... end`, `:(...)`), `using`, `import` and `export`, and the names of modules and structs are not walked.
- The `=` of `let` and `for` variables, comprehension ranges, and `global`, `local` and `const` declarations is not an assignment joinpoint. The right-hand side is walked.
- The left-hand side of `a[i] = v` or `p.x = v` is where a value is stored, and is not a reference joinpoint.
- A bare variable name or a literal is not a joinpoint.
- A macro call is a joinpoint, and its arguments are walked as written. Code that a macro not expanded in preprocessing would generate does not appear in the index.

One expression can be several joinpoints. `(a, b) = g(1)` is two assignments, to a and to b, and `x |> f` is two calls, to `|>` and to `f`. These joinpoints point to the same position in the AST. Only the first of them encloses the joinpoints inside the expression.

The body of an `@generated function` is an execution joinpoint, but the code inside the body is not walked. The body is code that builds the returned expression, not code that runs when the function is called. Selecting an `@generated` function written inside a struct definition, inside an unexpanded macro or inside another function, or a function whose body contains `@generated` (such as `if @generated`), is treated as unsupported. A docstring attached to a module does not count as an enclosing macro here. A docstring (`@doc`) or Base's `@inline` directly wrapping `@generated` does not count either. Weaving removes these wrappers, rewrites the inner definition and wraps it again in the same macros.

### Selection with the XML index

The XML index is an XML document built by the same walk as the joinpoint index. `weave` builds the XML index and selects joinpoints with XPath when any of the following holds.

- A Pointcut contains `@PointcutXPath` (`PC(:xpath; xpath=...)`). This includes the Pointcut passed as the entry of `CFlow`.
- A Pointcut contains a Pointcut type or a condition of your own. A Pointcut type of your own selects with the XPath that `to_xpath` returns, and a condition of your own narrows with the predicate that `condition_predicate` returns. A Pointcut type of your own need not carry a source location. Diagnostics read the location with `AspectWeaver.pointcut_source(pc)`, which returns the values of the `file` and `line` fields when the type has them and `nothing` otherwise. Without a location, messages show `unknown source`.
- The input AST holds a value of a type that defines its own `extract` method. Such a type can add any element to the XML, so the built-in predicates cannot select it.
- `select_joinpoints`, `inspect_support`, `suggest_pointcuts` or `preview_weave` inspects the selection. Their results contain the XML path.

The Pointcut of an Introduction is also selected with the XML index when one of the first three applies.

Each time the walk finds a joinpoint, it makes one element and adds it as a child of the element of the nearest enclosing joinpoint. The root is the `joinpoint` element. Syntax that is not a joinpoint, such as a `begin` block, an `if` or a literal, makes no element, and the joinpoints inside it go directly into the element of the enclosing joinpoint. The `_ajid` attribute of each element holds the joinpoint number. File names and line numbers are not attributes; they are recorded in a separate table by number. That table gives the locations in diagnostics and in the results of `select_joinpoints`.

| Element | Joinpoint | Main attributes |
| :--- | :--- | :--- |
| `function` | function execution | `name`, `syntax` (`arrow`, `anonymous-function`, `do`), `argcount`, and per argument `arg1_kind`, `arg1_name`, `arg1_hasname`, `arg1_type`, `arg1_variadic`, `arg1_default` |
| `call` | call | `name`, `argc` (absent for a call containing `...`), `parallel` (dotted call), `ref` (the rest of the name, such as `.m` in `obj.m(x)`) |
| `assign` | assignment, update assignment | `name`, `type` (type annotation), `op` (`+` of `+=`), `parallel` (`.=` and so on), `ref` |
| `ref` | array and field reference | `name` (base variable name), `ref` (the shape of the reference, such as `%.b[]` for `a.b[1]`) |
| `for` | for and generator | `iterc` (number of ranges), `comprehension` (for a generator) |
| `module` / `struct` | module and struct definitions | `name`, `bare` of a module (`baremodule`), `mutable` of a struct |
| `macro` / `macrocall` | macro definition and call | `name` |

On every element, the tags added with `@attr` go into the `attr` attribute, separated by spaces. Syntax such as a type annotation is stored as a string with a prefix for its kind, such as `s:Int`. As XML, the index example above is the following document. The per-argument attributes of the `function` elements are shortened to `...`.

```text
<joinpoint>
  <function name="work" argcount="1" ... _ajid="1">
    <assign name="y" _ajid="2">
      <call name="compute" argc="1" _ajid="3"/>
    </assign>
    <call name="push!" argc="2" _ajid="4"/>
  </function>
  <function name="other" argcount="1" ... _ajid="5">
    <call name="push!" argc="2" _ajid="6">
      <ref name="a" ref="%.b[]" _ajid="7">
        <ref name="a" ref="%.b" _ajid="8"/>
      </ref>
    </call>
  </function>
</joinpoint>
```

The nesting of the elements is the tree of nested joinpoints, so XPath axes follow how joinpoints enclose each other.

```text
 XPath                                                     selected _ajid
 --------------------------------------------------------  --------------
 //call[@name='push!']                                     4, 6
 //function[@name='work']//call[@name='push!']             4
 //call[@name='push!'][ancestor::function[@name='other']]  6
 //call[@name='push!']/ref                                 7
```

`//function[@name='work']//call` follows the descendants of the element of `work`, so it selects only calls in the body of `work`. `[ancestor::function[@name='other']]` is a predicate that keeps elements with an execution of `other` outside them. `/ref` follows direct children only, so it selects the reference `a.b[1]` (7) but not `a.b` (8) inside it.

The elements selected by an XPath lead back to AST positions by their `_ajid` numbers. For each number, the index records the position in the AST and the joinpoint value (a value holding the name, the argument expressions and so on). A position is the sequence of argument numbers followed from the root expression. The input of this example is a `:toplevel` expression of line number nodes and the two function definitions. `(4, 2, 3)` is the third argument of the second argument (the body) of the fourth argument (`function other`).

```text
 _ajid  position      joinpoint        expression at the position
 -----  ------------  ---------------  --------------------------
 1      (2, 2)        execution work   body of work
 4      (2, 2, 5)     call push!       push!(log, y)
 6      (4, 2, 3)     call push!       push!(v, a.b[1])
 7      (4, 2, 3, 3)  ref a            a.b[1]
```

An XPath must select only elements that have `_ajid`. Selecting the root `joinpoint` element (`/joinpoint`) or an attribute (`//call/@name`) is an `ArgumentError`. After selection the steps are the same as for the walk: the joinpoints are grouped by position as in [From selection to Advice layers](#From-selection-to-Advice-layers).

### Combining XPath with built-in Pointcuts

With the XML index, a combined Pointcut is evaluated part by part as sets of elements. It is not first merged into one XPath string.

- Built-in Pointcuts and Pointcut types of your own apply the XPath that `to_xpath` returns to the document. `@PointcutXPath` applies the XPath as written.
- `pc & condition` takes the elements of `pc` as candidates and evaluates `self::*[predicate]` at each candidate. The predicate is the string that `condition_predicate` returns; for `NamePrefix("pu")` it is `@name and starts-with(@name, 'pu')`. Runtime conditions count as satisfied here.
- `Within` selects its scope Pointcut once first and collects the numbers of the selected elements. A candidate remains when one of its ancestors has one of those numbers. The candidate itself is not part of the scope.
- `a | b` and `a & b` put the elements of both sides in `_ajid` number order and form the union or intersection.

The diagram evaluates the following Pointcut on the XML document above.

```julia
using AspectWeaver
using AspectWeaver.Weaving: PC, Within

pc = (PC(:call_function; pattern=:push!) &
      Within(@PointcutXPath("//function[@name='work']"))) |
     @PointcutXPath("//call[ref]")
```

```mermaid
flowchart TD
    u["union (|)<br/>merged in number order → 4, 6"]
    f["PC(:call_function; pattern=:push!)<br/>& Within(scope) → 4"]
    x2["@PointcutXPath<br/>//call[ref] → 6"]
    b["base Pointcut<br/>to_xpath: //call[@name='push!'] → 4, 6"]
    w["select the Within scope once<br/>@PointcutXPath: //function[@name='work'] → 1<br/>candidates with 1 as an ancestor → 4"]
    u --> f
    u --> x2
    f --> b
    f --> w
```

Within one `weave`, the same XPath string and a combination of the same shape are evaluated once, and the result is reused by other Aspects and by `Within` scopes. An `InspectionContext` made by `prepare_inspection_context` keeps the XML document and the evaluated results, and reuses them across calls to `suggest_pointcuts`, `select_joinpoints` and `preview_weave`. A `preview_weave` given Introductions, however, rebuilds the index from the AST after the structs are changed.

`to_xpath(pc)` converts a built-in Pointcut into one XPath string. This string is separate from the steps by which `weave` selects elements, and is used for [inspection](debugging.md) and for saving.

| Pointcut | Result of `to_xpath` |
| :--- | :--- |
| `pc = PC(:call_function; pattern=:push!)` | `//call[@name='push!']` |
| `PC(:assignment; pattern=:y)` | `//assign[@name='y']` |
| `pc & NamePrefix("pu")` | `(//call[@name='push!'])[@name and starts-with(@name, 'pu')]` |
| `pc \| @PointcutXPath("//ref[@name='a']")` | `(//call[@name='push!']) \| (//ref[@name='a'])` |
| `pc & Within(PC(:execution_function; pattern=:work))` | `(//call[@name='push!'])[ancestor::*[self::function[@name='work']]]` |
| `pc & PC(:execution_function; pattern=:work)` | `//*[(self::call[@name='push!']) and (self::function[@name='work'])]` |
| `pc & @PointcutXPath("//function//call")` | `ArgumentError` |
| `pc & Within(@PointcutXPath("//function[@name='work']"))` | `ArgumentError` |

A union, including nested `|`, is converted into one flat `(A) | (B) | (C)`. Operands with the same string are merged into one, so a union of identical operands becomes just that one clause. A union inside the predicate of an intersection is likewise joined with a flat `or`.

An intersection and `Within` are expressed as predicates on the candidate element itself. A built-in selector `//call[...]` is written as `self::call[...]` on the candidate element; inside the predicate an intersection is joined with `and` and a union with `or`, and `Within` places the predicate of its scope inside `ancestor::*[...]`. Each part appears only once, so even with deep nesting the string grows only in proportion to the depth. The string of `@PointcutXPath` or of a Pointcut type of your own cannot be rewritten as a predicate on an element. Testing membership in a set of elements with `count(. | (X)) = count((X))` evaluates `X` again at each candidate element, and an XPath written relative to the candidate, such as `.//call`, changes meaning from candidate to candidate, so nothing guarantees the same result as the selection of `weave`. For this reason, `to_xpath` raises `ArgumentError` when one side of an intersection is `@PointcutXPath` or a Pointcut type of your own, and when the scope of `Within` contains `@PointcutXPath`. `weave` and `select_joinpoints` evaluate part by part without converting to a string, so they can select with these Pointcuts.

### Checking one joinpoint

A built-in Pointcut checks each joinpoint in the following order and drops it at the first condition that fails. The scope of `Within` is selected once from the whole input before any candidate is checked. The diagram selects, in the index above, the calls to `push!` that are in the body of `work`.

```text
 pc = PC(:call_function; pattern=:push!) &
      Within(@PointcutExecutionFunction(:work))

 1. select the scope first: @PointcutExecutionFunction(:work) -> {1}
 2. check each joinpoint in walk order; stop at the first "no"

  #  kind is call?  name is push!?  argc  enclosing chain     result
  -  -------------  --------------  ----  ------------------  ------
  1  no (execution)                                           -
  2  no (assign)                                              -
  3  yes            no (compute)                              -
  4  yes            yes             any   4 -> 1: in {1}      SELECT
  5  no (execution)                                           -
  6  yes            yes             any   6 -> 5: not in {1}  -
  7  no (ref)                                                 -
  8  no (ref)                                                 -
```

1. **Kind**: only joinpoints of the Pointcut's kind are candidates.
2. **Name**: a Symbol matches exactly, a String by substring, and `nothing` matches any name. A dotted operator call such as `xs .+ ys` is matched by the name `+`. Calls, references and assignments without a name match only `nothing` and the empty String `""`. `PC(:execution_function)` does not select functions without a name. Anonymous functions are selected with the kinds in [Selecting anonymous functions by source syntax](pointcuts.md#Selecting-anonymous-functions-by-source-syntax).
3. **Syntax attributes**: the number of positional arguments passed in a call (`argc`), the argument conditions of an execution (`args`), the type annotation of an assignment and so on are compared. A call containing `...` has no fixed count and does not match a Pointcut that specifies `argc`.
4. **Conditions**: `NamePrefix` checks the start of the name and `Tagged` the `@attr` tag. `ModulePath` checks that the names of the selected module and its enclosing modules all match, in order from the root. `Within` follows the enclosing joinpoints and checks whether one of them is selected by the scope Pointcut. The joinpoint itself is not part of its scope. Runtime conditions count as satisfied at this stage.

### Combining with union, intersection and conditions

A combined Pointcut combines the results selected by its parts.

- `a | b` selects the joinpoints that either side selects. A joinpoint selected by both sides appears once in the result.
- `a & b` with a Pointcut on the right selects the joinpoints that both sides select. It compares the joinpoints themselves. The assignment to a and the assignment to b in `(a, b) = g(1)` are different joinpoints of the same expression, so `PC(:assignment; pattern=:a) & PC(:assignment; pattern=:b)` selects nothing.
- `pc & c` with a condition on the right narrows the result of `pc` by the condition. Chained `&` conditions form one list of conditions, and the joinpoints that satisfy all of them remain.
- `Except(base, exclude)` removes the numbers of the joinpoints that `exclude` selected from those that `base` selected. As with `&`, it compares the joinpoints themselves, and it evaluates `exclude` even when the result of `base` is empty. `exclude` is limited to static Pointcuts; one that contains runtime conditions is an `ArgumentError` at construction.
- Within one `weave`, the result of a Pointcut of the same shape is computed once and reused by other Aspects and by `Within` scopes.

The result of a single Pointcut is in the order in which the walk found the joinpoints. The result of `|`, `&` and `Except` is in joinpoint number order. The two differ only when one expression is several joinpoints and also contains joinpoints inside it.

In an `Except` whose `base` contains runtime conditions, the joinpoints that `exclude` selected are removed at transformation time, so neither a guard nor Advice is woven there. At the remaining joinpoints the guard of `base` is used as it is.

Because XPath 1.0 has no `except`, `to_xpath` expresses `Except` in the form `//*[(base) and not(exclude)]`, which joins the predicate of `base` and the negated predicate of `exclude` with `and`. For example, `Except(PC(:call_function), pc)` becomes `//*[(self::call[true()]) and not(self::call[@name='push!'])]`. As with an intersection, the conversion is done only when `base` and `exclude` both consist only of built-in selectors and conditions evaluated from the document root.

### Selection at transformation time and checks at run time

For a Pointcut with runtime conditions, selection uses the parts without those conditions, and a check (guard) is made for each selected joinpoint. The diagram applies `pc = (PC(:call_function) & RuntimeArgs(:Int)) | PC(:call_function; pattern=:g)` to `g(x); h(x)`.

```mermaid
flowchart TD
    subgraph weave["weave time"]
        sel["select with RuntimeArgs taken as true<br/>→ g(x), h(x)"]
        gg["guard of g(x)<br/>RuntimeArgs or true = true"]
        gh["guard of h(x)<br/>RuntimeArgs or false = RuntimeArgs(:Int)"]
        sel --> gg
        sel --> gh
    end
    subgraph run["run time (each entry to the layer)"]
        rg["g(x): no check<br/>Advice always runs"]
        rh{{"h(x): check RuntimeArgs(:Int)"}}
        yes["run this layer's Advice"]
        no["skip this layer's Advice, go inward"]
        rh -->|true| yes
        rh -->|false| no
    end
    gg --> rg
    gh --> rh
```

A guard is the structure of the Pointcut written as a logical expression: `|` becomes "or" and `&` becomes "and". A part that does not select the joinpoint at transformation time is false, and a part that selects it without runtime conditions is true. A joinpoint whose guard is decided as true gets no runtime check. The check runs each time the Aspect's layer is entered; when it is false, the Advice of that layer is skipped and execution goes inward.

The Pointcut passed as the entry of `CFlow` or `CFlowBelow` is also selected at transformation time. The selected entry calls and executions get code that counts that they are running, even when they have no Advice. The guards at the target positions read this count. The entries get this code even when the input has no target positions. Which syntax can take runtime conditions, and the limits, are in [Runtime conditions](pointcuts.md#Runtime-conditions).

### From selection to Advice layers

The selected joinpoints are grouped by their position in the AST before they become Advice layers. For example, suppose Aspects A and B come in precedence order; A selects joinpoints 3 and 4, and B selects joinpoint 4. The position of joinpoint 3 gets one layer, A, and the position of joinpoint 4 gets two layers, with A outside and B inside.

- Aspects are processed from the highest precedence, and for each position of a selected joinpoint the Advice, the Pointcut, the joinpoint information and the guard are added. An Aspect added earlier forms an outer layer.
- When one Aspect selects several joinpoints of the same expression (such as the two calls of `x |> f`), its Advice acts once for each joinpoint.
- Selecting joinpoints of different kinds at the same position is an error.
- When Advice cannot be applied to a selected joinpoint (such as WithArgs on a broadcast), strict mode raises an error, and non-strict mode records a [diagnostic](diagnostics.md) and leaves that position out.

Marking and code generation then use this information grouped by position.

## Advice and Aspect layers

An Aspect pairs one Pointcut with Advice. At a selected position each Aspect forms one layer, and an Aspect with higher precedence forms an outer layer. The diagram shows the layers when two Aspects select the call `compute(x)`.

```mermaid
sequenceDiagram
    participant S as call site
    participant A as layer of Aspect A (outer)
    participant B as layer of Aspect B (inner)
    participant F as original call compute(x)
    S->>A: enter the layer
    Note over A: Before A
    Note over A: Around A
    A->>B: proceed()
    Note over B: Before B
    B->>F: call
    F-->>B: return value or exception
    Note over B: AfterReturning B / AfterThrowing B / After B
    B-->>A: result of proceed()
    Note over A: AfterReturning A / AfterThrowing A / After A
    A-->>S: result
```

An Advice generator is called once at transformation time for each position where the Advice is applied. It receives the joinpoint information (the name, the argument expressions and so on) and returns an expression for the function that runs. WithArgs Advice receives the argument values at run time. The forms of argument information (`:typed` and `:mutable`) are described in [Calls](calls.md), and the composition rules in [Advice](advices.md) and [return and exceptions](control-flow.md).

Code generation builds the code so that the original evaluation order and scope are kept. For calls, the arguments are evaluated once, in their original place. For function bodies, the behavior at Julia's function boundary, such as return, finally and return-type conversion, is kept.

## Introduction

An Introduction adds declarations to the selected structs. What changes is the definition in the AST returned by `weave`; existing types (DataTypes) are not changed.

```text
 input                         Introduction(PC(:struct; pattern=:Point), gen)
 ---------------------------   ------------------------------------------------
 Base.@kwdef struct Point       gen(target) returns declarations, e.g.
     x::Int                       norm1(p::Point) = abs(p.x) + abs(p.y)
     y::Int                       IntroducedSupertype(:AbstractPoint)
 end                              IntroducedField(:(label::String = ""))

 output
 ------------------------------------------------
 Base.@kwdef struct Point <: AbstractPoint      (supertype and field added
     x::Int                                      where the rules allow them)
     y::Int
     label::String = ""
 end
 norm1(p::Point) = abs(p.x) + abs(p.y)          (methods placed beside it)
 Point(x, y), Point(x::Int, y::Int)            (original-arity constructors
                                                 fill the label default)
```

Introductions are applied before selection, so the added methods are also candidates for Advice within the same `weave`. The conditions for adding a supertype and fields, the handling of constructors and the conflict checks are described in [Introduction](introductions.md).

## Registration and loading sources

`setupasp` registers a list of Aspects in a module and creates transformation macros and functions such as `@asp` and `asp_src`. These also call the same `weave` and evaluate the result in that module. `@useasp` and `include_weaved` weave source files as they are loaded. The procedures are in [top-level weaving and AST transformation](weave.md) and [source loading](source-api.md).
