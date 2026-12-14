```@meta
CurrentModule = AspectWeaver
```

# AspectWeaver.jl

[日本語](../ja/index.md)

AspectWeaver weaves Advice into Julia syntax trees. It selects names and syntax statically and builds a new AST before execution. Selection is not based on runtime dispatch or type inference. For regular calls and supported function executions, Around, which calls the original processing zero or more times through `proceed`, is also available. For the boundary between selection and Advice application, see [Pointcut supported scope](pointcuts.md#Supported-scope); for the execution rules of Around, see the [Advice guide](advices.md#Around).

The former name is AspectJulia. Existing code that uses `using AspectJulia` keeps working with the compatibility package `lib/AspectJulia`. For installation and the differences to watch when migrating, see [Migrating from AspectJulia](migration.md).

## Installation and minimal example

AspectWeaver runs on Julia 1.x from 1.10 onward. To use it in your own project, add the package by its repository URL.

```sh
julia --project=. -e 'using Pkg; Pkg.add(url = "https://github.com/AspectJulia/AspectWeaver.jl")'
```

To try it inside a checkout of the repository, set up the dependencies at the repository root.

```sh
julia --project=. -e 'using Pkg; Pkg.instantiate()'
```

Wrapping target code in `@weave` weaves Advice into the caller's top level. Prepare the Aspect list beforehand as a global variable that is available at macro expansion time.

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]

@weave aspects begin
    function work(x)
        return x + 1
    end
end
@assert work(2) == 3
@assert events == [:enter]
```

## Basic concepts

A Pointcut says where processing is added, and an Advice says what is added. An Aspect pairs the two and is passed to weaving.

| Term | Meaning |
| :--- | :--- |
| joinpoint | A syntactic location where Advice can be added: a function call, the execution of a function body, an assignment, a reference, a loop, a module or struct definition, and so on |
| Pointcut | A value that selects joinpoints. `@PointcutExecutionFunction(:work)` selects the body of the function `work`. The kinds are listed in [Kinds of Pointcut](pointcuts.md#Kinds-of-Pointcut) |
| Advice | The processing added at the selected joinpoints. There is a macro for each point at which it runs, such as before (Before), after (the After family) and in place of the target (Around). The kinds are listed in [Kinds of Advice](advices.md#Kinds-of-Advice) |
| Aspect | One Pointcut paired with Advice, created with `Aspect(pointcut, advice)` |
| weaving | Transforming a syntax tree according to a list of Aspects |

Advice works in two stages, at weaving time and at run time. The `@AdviceBefore(jp -> :(() -> push!(events, :enter)))` of the example above consists of the following two parts.

| Part | In the example | When it is called | Information available |
| :--- | :--- | :--- | :--- |
| generator | `jp -> expression` | At weaving time, once for each selected joinpoint | What the syntax shows, such as the function name and the original expression (`jp`) |
| callback | The expression the generator returns, `:(() -> push!(events, :enter))` | At run time, each time execution passes that joinpoint | Runtime values such as arguments and return values |

The expression a generator returns is embedded in the woven code. A name in that expression (`events` in the example) is resolved where the woven code is evaluated, not where the Advice was written. For the ways to write it, see [Where the counter lives](usage-patterns.md#Where-the-counter-lives).

Weaving works on syntax. Only the joinpoints written in the code passed to weaving are targets. A call in another file, or in the body of a function that was not passed, is not a target.

## Weaving entry points

Choose the entry point by how the target code is given.

| Entry point | Target | See |
| :--- | :--- | :--- |
| `@weave aspects begin ... end` | The wrapped code, executed in place | [Top-level weaving](weave.md) |
| `@setupasp aspects` and `@asp begin ... end` | The wrapped code, with the same settings used in several places | [Registering the same settings](weave.md#Registering-the-same-settings-with-@setupasp) |
| `@useasp` and `include_weaved` | The part of a file after `@useasp` | [Source input API](source-api.md) |
| `weave(expr, aspects)` | An `Expr`; returns the transformed AST without executing it | [Getting only the AST](weave.md#Getting-only-the-AST-with-weave) |

To reuse the same settings repeatedly, register the tools in the caller's Module with `@setupasp aspects`, and use `@asp` in a separate top-level evaluation. For examples, constraints of expansion-time evaluation, and how return values and definitions are handled, see [Top-level weaving](weave.md).

When the arguments of a call with WithArgs／Around read surrounding bindings, pass complete input and specify `call_scope=:complete`. For the conditions, see [Call Advice input scope](weave.md#Call-Advice-input-scope).

To weave from the middle of a file, place `@useasp` after the settings and load the file with `AspectWeaver.include_weaved(Main, "app.jl")`. See [File execution examples](source-api.md).

The public transformation API that returns only the AST is `weave`. It does not execute the target code and does not modify the original AST.

```jldoctest
julia> using AspectWeaver

julia> input = :(identity(3)); output = weave(input);

julia> Core.eval(Module(:Preview), output)
3

julia> input == :(identity(3))
true
```

## User guides

If you are new to the package, read [Selecting Pointcuts](pointcuts.md), [Advice](advices.md) and [Usage patterns by goal](usage-patterns.md), in that order.

### Selecting targets and adding processing

| Page | Contents |
| :--- | :--- |
| [Selecting Pointcuts](pointcuts.md) | Kinds of Pointcut, name matching, conditions, composition, runtime conditions and supported scope |
| [Function argument conditions](signatures.md) | Selecting by the argument declarations of a function definition; anonymous functions and destructured arguments |
| [Attribute tags](attributes.md) | Marking expressions with `@attr` and selecting them with `Tagged` |
| [Advice](advices.md) | Kinds of Advice, generators and callbacks, Around, and Aspect precedence |
| [Advice at exit](control-flow.md) | AfterReturning, AfterThrowing and After, the rules for exceptions, and AfterCompletion |
| [Call Advice with WithArgs](calls.md) | Advice that receives the arguments of a call, and the forms of argument information |
| [References and assignment](references.md) | What Advice on references and assignments receives, and the evaluation order |
| [Introduction](introductions.md) | Adding methods, supertypes and fields to selected structs |
| [Introduction constraints and collision checks](introduction-constraints.md) | The rules for field introduction and constructors, and the method collision checks |

### Weaving and running

| Page | Contents |
| :--- | :--- |
| [Top-level weaving and AST transformation](weave.md) | `@weave`, `@setupasp` and `@asp`, `weave`, and `call_scope` |
| [Source input API](source-api.md) | `@useasp` and `include_weaved`, and transforming whole files |
| [Configuration and errors](configuration.md) | The fields of `AspConfig` |
| [Reusing Pointcuts and Aspects across modules](aspect-bundles.md) | Providing and using an `AspectBundle` |
| [Inspecting and changing the configuration](aspect-configuration.md) | Creating, filtering and reordering snapshots of an Aspect list and its configuration |
| [Usage patterns by goal](usage-patterns.md) | Examples such as recording, checking, caching, retrying and replacing dependencies in tests |
| [Usage on real sources](sample-usage.md) | An example that weaves into functions with three syntax forms, and the checking procedure on CSV, DataFrames and Optim sources |

### Checking results

| Page | Contents |
| :--- | :--- |
| [Diagnosing weave results](diagnostics.md) | Selected and applied counts, unsupported syntax, strict and lenient mode |
| [Inspecting selection and generated code](debugging.md) | Checking a selection, before-and-after comparison, reasons for selection, and behavior comparison |
| [Getting Pointcut candidates from marked expressions](suggestions.md) | Generating and narrowing Pointcut candidates from expressions marked with `@attr` |
| [Inspecting partial support and reusing prepared input](inspection.md) | Investigating failed stages and inspecting the same input repeatedly |
| [Converting to data for CI and editors](report-data.md) | Converting inspection and diagnostic results into versioned values and JSON |

### Reference and background

| Page | Contents |
| :--- | :--- |
| [Public API and reference tables](api.md) | Entry points and inspection APIs, and the Pointcut and Advice tables |
| [AST syntax support](syntax.md) | The joinpoint and XML element for each syntax |
| [How AspectWeaver works](architecture.md) | The stages of weaving, the selection methods, and the Advice layers |
| [Module structure within the package](modules.md) | The roles of `Weaving` and `Tools`, and importing only the APIs you need |
| [Supported environments and verification](compatibility.md) | Supported Julia versions |
| [Migrating from AspectJulia](migration.md) | Differences from the package under its former name |
| [Formal verification](formal-verification.md), [State model checking](state-models.md) | The scope of the proofs and model checking |
| [Comparison of AOP implementations](aop-comparison.md) | Feature comparison with other AOP implementations |
| [Performance comparison with plain Julia](runtime-performance-current.md), [Weaving performance](weave-performance.md) | Costs at run time and at weaving time |

The Julia examples on these pages are verified with `test/examples.jl` and Documenter doctests. For the local build procedure, see the [development guide](development.md#Documentation-checks).
