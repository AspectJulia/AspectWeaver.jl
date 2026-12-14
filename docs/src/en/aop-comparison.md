# Comparison of AOP implementations

[日本語](../ja/aop-comparison.md)

AspectWeaver is an AOP extension that selects targets from the syntax tree (AST) of the input Julia code and adds or replaces processing before execution. Recording selected calls, monitoring function execution and transforming return values can be written separately from the target code. When considering adoption, first check which targets can be selected and the range of code passed to weaving. [Usage patterns](usage-patterns.md) collects examples that check the run results.

In AOP (Aspect-Oriented Programming), the places where processing is added are selected with a Pointcut, and Advice is applied to them. The comparison below is based on official documentation and the current implementation.

## Comparison with representative AOP implementations

Direct AST rewriting means that a user-supplied generator receives the selected original expression and returns a replacement syntax tree.

○: supported, △: limited scope, ×: no dedicated API in this form, ？: not confirmed (not judged as unsupported), —: not applicable.

| Implementation | Language / environment | Target selection | `cflow` (dynamic control flow) | Weaving / application time | Direct AST rewriting | Before/After | Around/proceed | Type and member additions |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| AspectWeaver | Julia | names, syntax, attributes, XPath, runtime argument types and values | △ `CFlow` / `CFlowBelow` (call paths within woven code) | at AST transformation | ○ generate and replace `Expr` through a generator | △ supported syntax only | △ `proceed` for call and execution (argument replacement, one layer per Aspect) | △ methods, outer constructors, supertypes, fields with defaults |
| [AspectJ](https://eclipse.dev/aspectj/doc/latest/devguide/ltw.html) | Java | call／execution／field, `args`, `cflow` | ○ `cflow` / `cflowbelow` | compile time, post-compile／load time | × declare Advice | ○ | ○ `proceed` | ○ inter-type declarations |
| [AspectC++](https://www.aspectc.org/doc/ac-languageref.pdf) | C++ | call／execution／variables, `cflow` | ○ `cflow` (restricted arguments) | at source transformation | × declare Advice | ○ | ○ `tjp->proceed()` | ○ class slice |
| [Spring AOP](https://docs.spring.io/spring-framework/reference/core/aop/proxying.html) | Java / Spring | bean method execution | × unsupported | runtime proxies | × apply proxies | ○ | ○ `proceed` | △ introduction of interface implementations |
| [PostSharp](https://doc.postsharp.net/postsharp/introduction/overview/how-it-works) | C#, VB / .NET | target methods specified by attributes and similar means | ？ not confirmed | MSIL rewriting at build time | × rewrite MSIL | ○ boundary events | ○ `args.Proceed()` | ？ |
| [Cassette](https://julia.mit.edu/Cassette.jl/latest/contextualdispatch.html) | Julia | dispatch on context, function and argument types | × no dedicated Pointcut | IR transformation at compile time | × transform lowered IR | △ `prehook`／`posthook` | ○ `overdub`／`recurse` | — |

### Scope of AspectWeaver

- Target selection: static argument conditions and lexical scope can also narrow targets. Runtime argument types and values and cflow are decided as [dynamic conditions](pointcuts.md#Runtime-conditions) at woven calls, executions, assignments and references. Dynamic conditions can also be attached to AST-replacing Advice. With `propagate_tasks=true`, child Tasks inherit the cflow state (Julia 1.11 and later). [Pointcut](pointcuts.md), [argument conditions](signatures.md)
- Before/After: AspectJ and AspectC++ apply Advice at the joinpoints defined by their language. AspectWeaver targets supported syntax within the input AST, and cannot apply Advice to intermediate expressions in fused broadcasting. `@generated` functions accept Before and exit Advice, but not Around or the WithArgs forms. Before/After on a macro definition runs when the definition is evaluated, not on every invocation of the macro. WithArgs on calls requires an appropriate input scope. [Supported syntax](syntax.md), [Advice on `@generated` functions](advices.md#Advice-on-@generated-functions), [exit Advice](control-flow.md), [call Advice input scope](weave.md#Call-Advice-input-scope)
- Around/proceed: in AspectJ and AspectC++, Around can delegate to the original joinpoint and control whether lower-precedence Advice runs. AspectWeaver's Around applies to regular calls (including do-block calls) and function executions, including tuple- and property-destructured arguments. `proceed(args, kwargs)` replaces the arguments. Each Aspect forms a layer, and a higher layer's `proceed` runs the lower layers' Advice once per call. Order is specified by Aspect name and `precedence`. AST replacement through `@AdviceRewrite` does not receive a runtime `proceed`. [Advice](advices.md), [AspectJ precedence rules](https://eclipse.dev/aspectj/doc/latest/progguide/semantics.html), [AspectC++ language reference §7–9](https://www.aspectc.org/doc/ac-languageref.pdf)
- Type and member additions: AspectJ inter-type declarations and AspectC++ class slices also handle fields, members and inheritance relationships. AspectWeaver's `Introduction` adds regular methods (including positional defaults and varargs), outer constructors, supertypes and fields with defaults to the selected struct. Fields can also be added to a struct with inner constructors. It does not introduce inner constructors, change existing DataTypes or provide general interface introduction. [Introduction](introductions.md)

### Notes on the other implementations

| Implementation | Notes and sources |
| :--- | :--- |
| AspectJ | Dynamic conditions such as `this` and `target` also exist; order is specified with `declare precedence`. [Language semantics](https://eclipse.dev/aspectj/doc/latest/progguide/semantics.html), [LTW](https://eclipse.dev/aspectj/doc/latest/devguide/ltw.html) |
| AspectC++ 2.5 | References, accesses and more can also be selected, and order Advice exists. The existence of runtime conditions alone is not taken to mean that weaving can be changed at run time. [Language reference §4, §6.1, §7–9](https://www.aspectc.org/doc/ac-languageref.pdf) |
| Spring AOP | Self-invocation bypasses the proxy. Order is specified with `@Order`/`Ordered`, and `@DeclareParents` introduces interface implementations. [Pointcut](https://docs.spring.io/spring-framework/reference/core/aop/ataspectj/pointcuts.html), [proxies](https://docs.spring.io/spring-framework/reference/core/aop/proxying.html), [Advice](https://docs.spring.io/spring-framework/reference/core/aop/ataspectj/advice.html), [introductions](https://docs.spring.io/spring-framework/reference/core/aop/ataspectj/introductions.html) |
| PostSharp | Method boundary and method interception were checked. `OnInvoke` delegates to `args.Proceed()`, and boundary Advice is `OnEntry`/`OnSuccess`/`OnException`/`OnExit`. Other targets, introduction and the ordering rules for multiple Aspects are not confirmed. [How it works](https://doc.postsharp.net/postsharp/introduction/overview/how-it-works), [interception](https://doc.postsharp.net/postsharp/custompatterns/aspects/method-interception), [boundary Advice](https://doc.postsharp.net/postsharp/custompatterns/aspects/tutorials/method-decorator) |
| Cassette | `overdub` is a `@generated` function that returns lowered IR transformed from the input types. `prehook`/`posthook` run before and after the call, and the value of the call is the return value of `overdub`. [Contextual dispatch](https://julia.mit.edu/Cassette.jl/latest/contextualdispatch.html), [overdub](https://julia.mit.edu/Cassette.jl/latest/overdub.html) |

## Concrete benefits of using AspectWeaver

### Selecting Julia syntax and adding processing with ordinary code

Conditions of `PC` can be combined with `&` and `|` to narrow targets by function name, number of arguments, lexical scope or attributes. References, assignments and definitions can be selected as well as calls. [Pointcut](pointcuts.md), [syntax support](syntax.md), [example that records counts](usage-patterns.md#Counting-calls)

### Separating AST generation from program execution

A generator for `@AdviceRewrite` receives the original expression and returns a replacement `Expr`, so transformations of the input code itself can be written. `weave` returns the transformed AST without modifying the original, and `select_joinpoints` and `preview_weave` show the selected locations and the generated AST before evaluation. What runs at transformation time is listed in [What the inspection APIs run](debugging.md#What-the-inspection-APIs-run). [Advice](advices.md), [example that checks before running](usage-patterns.md#Checking-targets-and-the-generated-AST-before-execution)

### Combining execution control and configuration step by step

Around controls how many times the original processing runs and its result, and AfterThrowing/After separate processing on exception from processing on exit. AspectBundle, which groups named Pointcuts and Aspects, and the inspection, filtering and reordering of configuration snapshots let you compare combinations of Aspects on the same input. [example that changes the return value](usage-patterns.md#Running-the-original-processing-and-changing-the-return-value), [example that records exceptions](usage-patterns.md#Recording-exceptions-and-running-cleanup), [AspectBundle](aspect-bundles.md), [inspecting configuration](aspect-configuration.md#Inspecting-and-changing-the-configuration)

## Where limitations come from

| Feature or operation | AspectWeaver support | Classification | Alternatives and conditions in Julia |
| :--- | :--- | :--- | :--- |
| Around | Limited to ordinary calls and the corresponding function execution; not available for broadcast, assignment/reference and others ([Supported scope](pointcuts.md#Supported-scope)) | Implementation restriction | For broadcast, a transformation must preserve fusion and evaluation order. Julia does not prohibit Around-like processing |
| Conditions on types and values | Runtime checks through `RuntimeArgs` / `RuntimeIf`; no dedicated dispatch or subtype Pointcut. `AType(:Int)` matches the syntax of a type annotation in the definition and is not a runtime type condition like AspectJ's `args` | Implementation and transformation approach | Distinguish matching AST type annotations from testing runtime values and types ([Argument conditions](signatures.md)) |
| Instrumentation outside the supplied AST | Limited to supplied AST and source read by the weaving API. Exhaustive application to already loaded code or to entire dependency libraries is not guaranteed ([Source loading](source-api.md)) | Approach boundary | Other loading or IR transformation mechanisms require separate design and validation |
| cflow across Tasks | By default, state is not propagated to child Tasks. With `propagate_tasks=true`, a child Task inherits the state at its creation (Julia 1.11 or later) | Design choice | Propagation follows scoped-value inheritance: a child Task created while the entry was executing keeps the condition true after the parent leaves the entry |
| Adding fields to a struct definition | Fields with defaults only. With inner constructors, every `new(...)` must pass the original number of fields. `@kwdef` combined with inner constructors, and constructors that cannot be classified, are not supported ([Introduction](introductions.md)) | Implementation restriction | The AST is changed before evaluation. Positional constructors take more arguments |
| Adding fields to an existing DataType and its instances | No in-place extension preserving type identity and existing objects | Language and runtime constraint | Distinguish this from rewriting a definition before evaluation or creating a separate type |
| Defining a concrete subtype of another concrete type | Not provided | Language constraint | Julia concrete types are final and cannot be parents of user-defined types. Use abstract types or composition |
| Sharing CFlow state after DSL parsing | Parsing creates a new state identity | Design choice | Reuse the same `CFlow` / `CFlowBelow` value across weaves when sharing is required |
| Advice state and concurrency | Sharing and releasing state and synchronizing it between Tasks are managed by the user. There is no mechanism for creating an Aspect per target | Design choice | Design the state that Advice refers to on the user side |

Type redefinition depends on the Julia version. Julia 1.12 and later permit struct redefinition, but the old and new definitions are separate types. This differs from extending the layout of an existing type or instance in place. See [Types](https://docs.julialang.org/en/v1/manual/types/) and [type redefinition and world age](https://docs.julialang.org/en/v1/manual/worldage/#World-age-and-const-struct-redefinitions).

Calls generated by Advice are not selected again in the same weaving ([Adding expressions and composing Advice](advices.md#Adding-expressions-and-composing-Advice)). For how to read performance, see [Performance comparison with plain Julia](runtime-performance-current.md#Judging-for-your-use).

## Sources and verification scope

For external implementations, the statements in the linked official specifications, official repositories and author's paper were checked. For AspectC++ the language reference 2.5 (2026-01-16) is used; for web documents without a fixed version, the content at the time of reference is used. This is not the result of running the external implementations to verify compatibility.

For AspectWeaver, the public API was checked against the implementation and test definitions. For concrete examples and the scope of measurements, see [Usage patterns](usage-patterns.md) and the [current performance report](runtime-performance-current.md).
