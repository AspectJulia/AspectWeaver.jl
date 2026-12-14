# AspectWeaver.jl

[日本語](README.jp.md)

[![Documentation][archive-badge-1-image]][archive-badge-1-link]
[![PDF][archive-badge-2-image]][archive-badge-2-link]
[![Build Status][archive-badge-3-image]][archive-badge-3-link]
[![Coverage][archive-badge-4-image]][archive-badge-4-link]

AspectWeaver (formerly AspectJulia) is an aspect-oriented programming (AOP) package under development that weaves Advice into Julia syntax trees. It selects where to add processing by name, syntax, attributes or XPath, then inserts Advice such as Before and After at those locations. For regular function calls and supported function executions, Around lets Advice call the original operation zero or more times through `proceed`, allowing replacement and delegation.

Weaving transforms the syntax tree into a new AST before execution. A generator for `@AdviceRewrite` receives the selected original expression and returns its replacement syntax tree as an `Expr`. The package provides public macros for weaving enclosed code, `setupasp` and `@asp` for reusing a configuration, and `weave` for obtaining the transformed AST without executing the code. The [documentation entry point](docs/README.md) leads to the supported targets and input-scope conditions for each kind of Advice.

## Getting started

Julia 1.x from 1.10 onward is supported. CI requires verification on Windows／Linux for the minimum series 1.10 and the current release, and treats pre-release versions as reference jobs. Logging uses the 1.x bundled with Julia, and EzXML uses 1.x from 1.2 onward.

WithArgs／Around for calls have application conditions that depend on the input scope and the Julia version. The evaluation order of arguments that involve evaluation is supported on Julia 1.10 and 1.11–1.14, and fragment input can also be used under conditions. See [Call Advice input scope](docs/src/en/weave.md#call-advice-input-scope).

Install the dependencies in a checked-out repository.

```sh
julia --project=. -e 'using Pkg; Pkg.instantiate()'
```

Start Julia in the same project to use the public macros and `setupasp`.

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutCallFunction(:identity),
    @AdviceBefore(jp -> :(() -> push!(events, :before))))]
setupasp(aspects; scope=@__MODULE__)
@asp begin
    value = identity(3)
end
@assert value == 3
@assert events == [:before]
```

To get only the AST without registering anything, use `weave`.

```julia
using AspectWeaver
input = :(identity(3))
output = weave(input)
@assert input == :(identity(3))
@assert Core.eval(Module(:Preview), output) == 3
```

## Comparison with other AOP implementations

○: supported, △: limited scope, ×: no dedicated API in this form, ？: not confirmed (not judged as unsupported), —: not applicable.

| Implementation | Language / environment | Target selection | `cflow` (dynamic control flow) | Weaving / application time | Direct AST rewriting | Before/After | Around/proceed | Type and member additions |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| AspectWeaver | Julia | names, syntax, attributes, XPath, runtime argument types and values | △ `CFlow` / `CFlowBelow` (call paths within woven code) | at AST transformation | ○ generate and replace `Expr` through a generator | △ supported syntax only | △ `proceed` for call and execution (argument replacement, one layer per Aspect) | △ methods, outer constructors, supertypes, fields with defaults |
| [AspectJ](https://eclipse.dev/aspectj/doc/latest/devguide/ltw.html) | Java | call／execution／field, `args`, `cflow` | ○ `cflow` / `cflowbelow` | compile time, post-compile／load time | × declare Advice | ○ | ○ `proceed` | ○ inter-type declarations |
| [AspectC++](https://www.aspectc.org/doc/ac-languageref.pdf) | C++ | call／execution／variables, `cflow` | ○ `cflow` (restricted arguments) | at source transformation | × declare Advice | ○ | ○ `tjp->proceed()` | ○ class slice |
| [Spring AOP](https://docs.spring.io/spring-framework/reference/core/aop/proxying.html) | Java / Spring | bean method execution | × unsupported | runtime proxies | × apply proxies | ○ | ○ `proceed` | △ introduction of interface implementations |
| [PostSharp](https://doc.postsharp.net/postsharp/introduction/overview/how-it-works) | C#, VB / .NET | target methods specified by attributes and similar means | ？ not confirmed | MSIL rewriting at build time | × rewrite MSIL | ○ boundary events | ○ `args.Proceed()` | ？ |
| [Cassette](https://julia.mit.edu/Cassette.jl/latest/contextualdispatch.html) | Julia | dispatch on context, function and argument types | × no dedicated Pointcut | IR transformation at compile time | × transform lowered IR | △ `prehook`／`posthook` | ○ `overdub`／`recurse` | — |

See the [comparison of AOP implementations](docs/src/en/aop-comparison.md) for the scope of each item and the sources.

## Documentation

- [Documentation entry point](docs/README.md)
- [User guide and basic concepts](docs/src/en/index.md)
- [Selecting Pointcuts](docs/src/en/pointcuts.md)
- [Advice](docs/src/en/advices.md)
- [Migrating from AspectJulia](docs/src/en/migration.md)
- [Usage patterns by goal](docs/src/en/usage-patterns.md)
- [Try it on real CSV, DataFrames and Optim sources](docs/src/en/sample-usage.md)
- [Comparison of AOP implementations](docs/src/en/aop-comparison.md)
- [Performance comparison with plain Julia](docs/src/en/runtime-performance-current.md)
- [Weaving performance](docs/src/en/weave-performance.md)
- [Module structure within the package](docs/src/en/modules.md)
- [Reusing Pointcuts and Aspects through modules](docs/src/en/aspect-bundles.md)
- [Development and verification](docs/src/en/development.md)
- [Changelog](CHANGELOG.md)

[archive-badge-1-image]: https://img.shields.io/badge/docs-README-blue.svg
[archive-badge-1-link]: docs/README.md
[archive-badge-2-image]: https://img.shields.io/badge/docs-PDF-blue.svg
[archive-badge-2-link]: https://github.com/AspectJulia/AspectWeaver.jl/releases/download/v1.1.0/AspectWeaver-documentation.pdf
[archive-badge-3-image]: https://github.com/AspectJulia/AspectWeaver.jl/actions/workflows/CI.yml/badge.svg?branch=v1.1.0
[archive-badge-3-link]: https://github.com/AspectJulia/AspectWeaver.jl/actions/workflows/CI.yml
[archive-badge-4-image]: https://codecov.io/gh/AspectJulia/AspectWeaver.jl/branch/main/graph/badge.svg
[archive-badge-4-link]: https://codecov.io/gh/AspectJulia/AspectWeaver.jl
