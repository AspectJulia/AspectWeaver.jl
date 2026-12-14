# Inspecting and Weaving Real CSV, DataFrames, and Optim Sources

[日本語](../ja/sample-usage.md)

This page has two parts. The first is an example that weaves into functions containing three syntax forms found in real sources, and it runs with AspectWeaver alone. The second is a procedure that checks selection, weaving and return values on the sources of CSV.jl, DataFrames.jl and Optim.jl. The second part needs `.sample/`, which holds the sources of the three libraries, and an environment whose dependencies are already resolved. `.sample/` is not part of the repository, so you prepare it yourself.

## Weaving into functions with three syntax forms

This example turns three constructs found in the real sources (a non-empty typed array literal, an anonymous function with sole varargs, and an assignment with a macro on the left-hand side) into small functions that run with Base alone. It runs in the existing root project and does not require importing the sample packages. The plain Advice used here is `@AdviceBefore`, which does not receive argument information through WithArgs.

```julia
using AspectWeaver

input = quote
    function sample_bytes(EMPTY_BYTES, col)
        Vector{UInt8}[EMPTY_BYTES, col.extra, col.adopted...]
    end
    function sample_varargs()
        f = function(x...)
            sum(x)
        end
        f(1, 2, 3)
    end
    function sample_view!(Id, idxs, scale)
        @. @view(Id[idxs]) = scale * true
        Id
    end
end
before = @AdviceBefore(jp -> :(() -> (sample_count[] += 1)))
names = (:sample_bytes, :sample_varargs, :sample_view!)
aspects = [Aspect(AspectWeaver.PointcutExecutionFunction(name), before)
           for name in names]

for strict in (false, true)
    report = inspect_support(input, [AspectWeaver.PointcutExecutionFunction(nothing)]; strict=strict)
    @assert report.indexing.status == :success
    @assert only(report.selections).stage.status == :success
    preview = preview_weave(input, aspects; strict=strict)
    @assert preview.summary.selected_count == 3
    @assert preview.summary.applied_count == 3
    println((strict=strict, summary=preview.summary))
    output = weave(input, aspects; strict=strict)
    for (code, expected_count) in ((input, 0), (output, 3))
        mod = Module(gensym(:SyntaxExample))
        Core.eval(mod, :(sample_count = Ref(0)))
        Core.eval(mod, code)
        bytes = Base.invokelatest(getfield, mod, :sample_bytes)
        varargs = Base.invokelatest(getfield, mod, :sample_varargs)
        view! = Base.invokelatest(getfield, mod, :sample_view!)
        col = (extra=UInt8[2], adopted=[UInt8[3], UInt8[4]])
        @assert Base.invokelatest(bytes, UInt8[], col) == [UInt8[], UInt8[2], UInt8[3], UInt8[4]]
        @assert Base.invokelatest(varargs) == 6
        Id = zeros(2, 2)
        @assert Base.invokelatest(view!, Id, [1, 4], 2.0) === Id
        @assert Id == [2.0 0.0; 0.0 2.0]
        count = Base.invokelatest(getfield, mod, :sample_count)
        @assert count[] == expected_count
    end
end
```

```text
(strict = false, summary = (selected_count = 3, applied_count = 3, issue_count = 0, kinds = Dict(:matched => 3)))
(strict = true, summary = (selected_count = 3, applied_count = 3, issue_count = 0, kinds = Dict(:matched => 3)))
```

For each strict setting, selection and application cover the three outer named functions. The return values and updated arrays are compared between the uninstrumented and woven versions, and the counter is expected to be 0 when uninstrumented and 3 after weaving.

`Vector{UInt8}[...]` has no outer reference joinpoint, and the executable expressions inside it are searched. A Symbol base such as `T[...]` is selected as a reference. To select `function(x...)` itself, use `PC(:execution_anonymous_function)`. An assignment with a macro on the left-hand side has no assignment joinpoint, and applying a real Advice inside a raw `@.` is rejected before the generator runs. The example above selects the outer functions, so it does not hit this restriction. For details, see [AST syntax support](syntax.md). Advice on `@generated` functions is described in [Advice](advices.md#Advice-on-@generated-functions).

## Checking on real sources

This page selects functions from the sources of CSV.jl, DataFrames.jl, and Optim.jl, weaves Advice into them, and confirms that a counter increases while the original return values are preserved. The implementation of the whole procedure is in `scripts/check_sample_usage.jl`.

The target is one function extracted from each library. Because the function declarations are evaluated into new modules, the already imported `CSV`, `DataFrames`, and `Optim` and the original source files are not modified. The file-level support inspection and the execution check of the extracted functions are carried out separately.

### Run in an existing environment

This example requires a root project whose AspectWeaver dependencies are already resolved, and a resolved project and depot that can load the three libraries and their dependencies. Run the following at the repository root.

```powershell
$sampleEnv = '<sample environment directory>'
$sampleJulia = '<Julia executable>'
$sampleDepot = (Resolve-Path '<sample depot directory>').Path
$env:JULIA_DEPOT_PATH = "$sampleDepot;$env:USERPROFILE/.julia"
$env:JULIA_LOAD_PATH = '@;@v#.#;@stdlib'
$env:JULIA_PKG_OFFLINE = 'true'
$env:JULIA_PKG_PRECOMPILE_AUTO = '0'
$env:JULIA_NUM_THREADS = '1'
$env:OPENBLAS_NUM_THREADS = '1'
& $sampleJulia --startup-file=no --history-file=no --compiled-modules=existing `
  --project=. scripts/check_sample_usage.jl $sampleEnv
```

Replace the `<...>` values of `$sampleJulia`, `$sampleEnv`, and `$sampleDepot` with the paths of your existing Julia executable and resolved sample environment and depot. Because `--compiled-modules=existing` is used, the caches for the dependencies must also be prepared. This procedure does not install or download dependencies. The script checks that AspectWeaver was loaded from this repository and the three libraries from `.sample/`, and stops if a package with the same name is loaded from another location.

The final `SAMPLE_USAGE_PASS` marks completion. `PASS` on each `EXAMPLE` line means one selection and one application, matching return values from the original package, the uninstrumented function, and the woven function, and the counter increasing from 0 to 1. The `SUPPORT` and `FAILURE` lines are the file-level inspection results; even if one fails, the checks of the three independent functions continue.

### Check the target sources and snapshot

The script reads the source of each library from `.sample/` at the repository root and prints the version from its `Project.toml`. All of them are the latest releases as of November 4, 2026. Because the source can change even within the same version, the script also prints the SHA-256 of the files used and of the extracted ranges.

| Library | Source file | Function declaration | Version |
| :--- | :--- | :--- | :--- |
| CSV | `.sample/CSV.jl/src/tables.jl` | `_unescapedlength`, lines 89–98 | 1.3.0 |
| DataFrames | `.sample/DataFrames.jl/src/other/utils.jl` | `split_indices`, lines 152–158 | 1.8.2 |
| Optim | `.sample/Optim.jl/src/utilities/assess_convergence.jl` | `Linfdist`, lines 17–26 | 2.3.2 |

The whole-file SHA-256 values checked on November 4, 2026 are listed below. The line numbers are positions in this snapshot; the extraction reads one declaration with `Meta.parse` starting at `function <name>(`.

| Path relative to `.sample/` | SHA-256 |
| :--- | :--- |
| `CSV.jl/src/tables.jl` | `6b70b9d1c32b0af68491acdde6595fc2a5c0c19a75c24d70e81a9bde69cb5890` |
| `DataFrames.jl/src/other/utils.jl` | `aa61dc4260660501ab8245d9547a0bbc51ba13004e65f76928a370a20dcca647` |
| `Optim.jl/src/utilities/assess_convergence.jl` | `d35bc85d3c52fbe5a4434dd8207a1463506db570d4f836e3422c1beb950b4fac` |
| `CSV.jl/src/core.jl` | `b1df333e4029c3510fc191a019f264795e313ac495e644c85735e6670f0ccca6` |

The script prints the hashes of the environment, packages, files and extracted ranges. When comparing results, align these inputs as well as the version names.

### Inspect file-level support and selection targets

The source string is parsed into an AST, and the execution points of named functions are inspected. The following uses the API in the same way as the script's `inspect_file`.

```julia
using AspectWeaver
root = pkgdir(AspectWeaver)
path = joinpath(root, ".sample", "CSV.jl", "src", "tables.jl")
input = Meta.parseall(read(path, String); filename=path)
pc = AspectWeaver.PointcutExecutionFunction(nothing)
report = inspect_support(input, [pc]; dir=dirname(path), strict=false)
println(report.preparation.status)
println(report.indexing.status)
println(only(report.selections).stage.status)
```

```text
success
success
success
```

`dir=dirname(path)` is passed so that literal `include` calls in the source are resolved from the location of the original file. If a stage fails, check `failure.stage`, `exception_type`, and `message`, and decide whether to proceed to weaving that input. For how to read stage results, see [Partial support inspection](inspection.md).

The table in [What the inspection APIs run](debugging.md#What-the-inspection-APIs-run) lists what inspection and preview run internally. Check the source and the generator before using them.

### Set a Pointcut and Advice on the extracted declaration

The execution example extracts only the function declarations in the table above from the original files. With the AST extracted from CSV's `_unescapedlength` as `input`, a Pointcut that specifies the name and a counter Advice look like this.

```julia
using AspectWeaver

root = pkgdir(AspectWeaver)
path = joinpath(root, ".sample", "CSV.jl", "src", "tables.jl")
text = read(path, String)
start = findfirst("function _unescapedlength(", text)
@assert !isnothing(start)
input, next = Meta.parse(text, first(start); greedy=true)
pc = AspectWeaver.PointcutExecutionFunction(:_unescapedlength)
advice = @AdviceBefore(jp -> :(() -> (sample_count[] += 1)))
aspects = [Aspect(pc, advice)]
preview = preview_weave(input, aspects; strict=false)
@assert preview.summary.selected_count == 1
@assert preview.summary.applied_count == 1
println(preview.summary)
output = weave(input, aspects; strict=false)
```

```text
(selected_count = 1, applied_count = 1, issue_count = 0, kinds = Dict(:matched => 1))
```

`PointcutExecutionFunction` selects the execution points of function definitions. For DataFrames, change the name to `:split_indices`; for Optim, to `:Linfdist`. The Advice generator returns an AST that represents a callback, and the callback increments `sample_count[]` when the target function is called. Preview and weave alone do not increment that counter.

### Check return values and counters in an isolated module

The uninstrumented declaration and the woven declaration are each evaluated with `Core.eval` into a new `Module(gensym(...))`. The names needed at run time are supplied as follows.

| Target | Explicit bindings | Input and return value checked |
| :--- | :--- | :--- |
| CSV `_unescapedlength` | Names from Base, `Ref(0)` for the counter | Byte sequence of `a""bc`, start 1, length 5, escape and quote `UInt8('"')` → `4` |
| DataFrames `split_indices` | `split_to_chunks` from the local DataFrames, `Ref(0)` for the counter | `(64, 8)` → 8 ranges from `1:8` to `57:64` |
| Optim `Linfdist` | `Broadcast = Base.Broadcast`, `Ref(0)` for the counter | `([1., 3.], [2., 1.])` → `2.0` |

The DataFrames return value is a generator, so it is `collect`ed before the ranges are compared. Each call receives a copy of the input, and the return values of the original package function, the uninstrumented extracted function, and the woven extracted function are compared. Functions created after `Core.eval` are called, and bindings in the new module are read, with `Base.invokelatest` to handle world age.

If the three values match, the counter in the uninstrumented module is 0, and the counter in the woven module is 1, the effect of the Before Advice and the return value have been confirmed for this input. The supplied bindings do not reproduce all dependencies of the original libraries. Weaving entire packages, replacing imported modules, and semantic equivalence for all inputs are outside the scope of this check.

To extend this to another function, first check the original source and the names it depends on, and use `inspect_support` to examine failing stages and diagnostics. Then create a narrowly targeted Pointcut and proceed to preview and comparison in an isolated module. The contracts for each operation are in [the inspection API](debugging.md), [Advice return values and execution order](advices.md), and [source loading](source-api.md).
