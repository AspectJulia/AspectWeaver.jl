# AspectWeaver.jl documentation

[日本語](README.jp.md)

## Getting started

| Goal | Guide |
| --- | --- |
| Learn how to use the package and its basic concepts | [User guide](src/en/index.md) |
| Select where processing is added (kinds of Pointcut, conditions, composition) | [Selecting Pointcuts](src/en/pointcuts.md) |
| Write the processing to add (kinds of Advice, callback arguments, Around) | [Advice](src/en/advices.md) |
| Choose a weaving entry point (`@weave`, `@asp`, `weave`, loading files) | [Top-level weaving and AST transformation](src/en/weave.md), [Source input API](src/en/source-api.md) |
| Choose a working example | [Usage patterns by goal](src/en/usage-patterns.md) |
| Migrate code using the former package name | [Migrating from AspectJulia](src/en/migration.md) |
| Compare other approaches | [Comparison of AOP implementations](src/en/aop-comparison.md) |
| Check the development environment and verification methods | [Development guide](src/en/development.md) |

Each guide is also used for the Documenter build, and its Julia examples are run from the tests. AOP concept names are consistently the English `Aspect`, `Advice` and `Pointcut`.

## Specifications and inspection

| Goal | Guide |
| --- | --- |
| Check public APIs and supported scope | [Public API and support tables](src/en/api.md), [Pointcut supported scope](src/en/pointcuts.md#supported-scope), [type introductions](src/en/introductions.md), [diagnostics](src/en/diagnostics.md), [compatibility](src/en/compatibility.md) |
| Check exit Advice and the rules for exceptions | [Advice at exit](src/en/control-flow.md) |
| Check what Advice on references and assignments receives | [References and assignment](src/en/references.md) |
| Select targets by `@attr` marks | [Attribute tags](src/en/attributes.md) |
| Check the fields of `AspConfig` | [Configuration and errors](src/en/configuration.md) |
| Check the joinpoint and XML element for each syntax | [AST syntax support](src/en/syntax.md), [How AspectWeaver works](src/en/architecture.md) |
| Choose input for call WithArgs／Around | [When to use fragment input and complete scope](src/en/weave.md#call-advice-input-scope) |
| Find core and inspection API namespaces, compatibility with existing APIs, and where to add features | [Module structure within the package](src/en/modules.md) |
| Reuse named Pointcuts and Aspects in another module or project | [Reusing Pointcuts and Aspects across modules](src/en/aspect-bundles.md) |
| Inspect selected joinpoints, ASTs before and after weaving, reasons for selection and behavior differences | [Inspecting selection and generated code](src/en/debugging.md) |
| Obtain Pointcut candidates from marked expressions | [Getting Pointcut candidates from marked expressions](src/en/suggestions.md) |
| Inspect, filter and reorder an Aspect list and its configuration | [Inspecting and changing the configuration](src/en/aspect-configuration.md) |
| Turn inspection and diagnostic results into values for CI and editors | [Converting to data for CI and editors](src/en/report-data.md) |
| Find why an Introduction was rejected | [Introduction constraints and collision checks](src/en/introduction-constraints.md) |
| Inspect results including failed stages and inspect the same input repeatedly | [Partial-support inspection and reuse of prepared input](src/en/inspection.md) |
| Check type-preserving and mutable argument information | [WithArgs](src/en/calls.md) |
| Check anonymous function selection and destructured arguments | [Function argument conditions](src/en/signatures.md) |

The call input-scope guide covers the conditions under which the default `call_scope=:fragment` can be used, and the inputs, supported versions and reinsertion constraints required by `call_scope=:complete`. Argument information uses the type-preserving form (`:typed`) by default; the mutable form kept for compatibility requires an explicit `:mutable`.

## Performance and real sources

| Goal | Guide |
| --- | --- |
| Check the cost of added processing | [Performance comparison with plain Julia](src/en/runtime-performance-current.md) |
| Check the time and allocations of weaving, loading and the first weave | [Weaving performance](src/en/weave-performance.md) |
| Try selection, weaving and checking return values on real CSV, DataFrames and Optim sources | [Usage on real sources](src/en/sample-usage.md) |
