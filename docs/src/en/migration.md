# Migrating from AspectJulia

[日本語](../ja/migration.md)

The former name is **AspectJulia**. The compatibility package `AspectJulia` ([package definition](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/lib/AspectJulia/Project.toml)) supports existing code that uses `using AspectJulia`, including code from papers. It re-exports every public name of AspectWeaver with the same definitions, so existing code keeps working. Use `using AspectWeaver` in new code. The old URL `github.com/AspectJulia/AspectJulia` redirects to this repository.

Until AspectWeaver is registered in General, add the main package first with `Pkg.add(url = "https://github.com/AspectJulia/AspectWeaver.jl")`, then add the compatibility package with the following command.

```sh
julia -e 'using Pkg; Pkg.add(url = "https://github.com/AspectJulia/AspectWeaver.jl", subdir = "lib/AspectJulia")'
```

## Differences from AspectJulia

When rewriting existing code, watch for the following differences.

- In AspectJulia, `@AdviceAround` was an AST replacement at transformation time; that is now `@AdviceRewrite`. The current `@AdviceAround` is Advice that receives `proceed` at run time ([Advice](advices.md)).
- The default WithArgs form is the type-preserving `:typed`. To use the Vector／Dict form from AspectJulia, specify `:mutable` explicitly, as in `@AdviceBeforeWithArgs :mutable (jp -> ...)` ([Type-preserving argument information](calls.md#Type-preserving-argument-information)).
- Call WithArgs／Around checks whether the evaluation order can be determined from the input passed in. Do not declare fragments as complete input across the board; prepare input that contains the bindings, assignments and captures. A call that cannot be confirmed stops weaving in strict mode; with `strict=false`, the Advice is removed from that call and a located `:unsupported` diagnostic is recorded ([Reasons for rejection and workarounds](diagnostics.md#When-the-call-evaluation-order-cannot-be-determined)).
- Types and functions are defined in submodules such as `AspectWeaver.Weaving`. Matching AspectJulia-era display strings or serialized type paths is not guaranteed.
- `AspectJulia.@useasp` and `AspectJulia.Weaving.@useasp` written in source files to be woven are also recognized as markers for `include_weaved`.
