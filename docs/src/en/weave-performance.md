# Weaving performance

[日本語](../ja/weave-performance.md)

## Weaving time and allocation

| Case | Input | AST nodes | Selected | Unit of measurement | Time ms | Excl. GC ms | Allocated MiB | ms per call | MiB per call |
| :--- | :--- | ---: | ---: | :--- | ---: | ---: | ---: | ---: | ---: |
| `weaving_call_push` | `src/weaving` (78 files) | 44,990 | 130 | 1 `weave` | 15.4 | 15.4 | 13.0 | 15.4 | 13.0 |
| `weaving_exec_all` | `src/weaving` | 44,990 | 520 | 1 `weave` | 24.1 | 24.1 | 21.3 | 24.1 | 21.3 |
| `CSV_call_push` | CSV.jl (6 files) | 71,015 | 56 | 1 `weave` | 25.0 | 25.0 | 18.5 | 25.0 | 18.5 |
| `CSV_exec_all` | CSV.jl | 71,015 | 718 | 1 `weave` | 38.9 | 38.9 | 31.6 | 38.9 | 31.6 |
| `DataFrames_call_push` | DataFrames.jl (36 files) | 91,505 | 76 | 1 `weave` | 31.5 | 31.5 | 24.2 | 31.5 | 24.2 |
| `DataFrames_exec_all` | DataFrames.jl | 91,505 | 1,292 | 1 `weave` | 55.2 | 55.2 | 45.3 | 55.2 | 45.3 |
| `Optim_call_push` | Optim.jl (54 files) | 56,223 | 3 | 1 `weave` | 16.3 | 16.3 | 13.9 | 16.3 | 13.9 |
| `Optim_exec_all` | Optim.jl | 56,223 | 644 | 1 `weave` | 30.0 | 30.0 | 25.2 | 30.0 | 25.2 |
| `nested_20x10` | synthetic (20×10 nesting) | 421 | 200 | 1 `weave` | 1.8 | 1.8 | 1.9 | 1.8 | 1.9 |
| `worst_select_all` | `src/weaving` | 44,990 | 9,038 | 1 `weave` | 166.5 | 166.5 | 99.5 | 166.5 | 99.5 |
| `tools_preview_reuse` | `src/weaving` | 44,990 | 520 | 5 `preview_weave` | 254.7 | 226.3 | 184.2 | 50.9 | 36.8 |
| `tools_select_reuse` | `src/weaving` | 44,990 | 520 | 5 `select_joinpoints` and 1 formatting | 30.3 | 30.3 | 34.2 | 6.1 | 6.8 |

`*_call_push` weaves Before into calls of `push!`, and `*_exec_all` weaves Before into the bodies of all named functions. `worst_select_all` selects every call (except dotted calls), function definition, assignment, reference, loop, comprehension, module and struct. `nested_20x10` selects nested `identity` calls. `tools_*` are preview and selection that reuse a prepared input.

Time, time excluding GC and allocation are totals for the unit of measurement. A `weave` case is 1 `weave`. `tools_preview_reuse` is 5 `preview_weave` calls. `tools_select_reuse` is 5 `select_joinpoints` calls and 1 formatting that turns the occurrences of the last result into text. Per-call values are the totals divided by the number of `weave`, `preview_weave` or `select_joinpoints` calls; in `tools_select_reuse` the formatting cost is spread over the 5 calls. In the measurement CSV, `ops_per_sample` is the number of calls, and `ms_per_operation` and `bytes_per_operation` are the per-call values.

With only built-in Pointcuts, selection happens during one walk of the AST; `worst_select_all`, which uses `PointcutXPath`, and the inspection `tools_*` build the XML index. The `src/weaving` input is a fixed copy.

| Library | Latest release at the time of measurement |
| :--- | :--- |
| [CSV.jl](https://github.com/JuliaData/CSV.jl) | 1.3.0 |
| [DataFrames.jl](https://github.com/JuliaData/DataFrames.jl) | 1.8.2 |
| [Optim.jl](https://github.com/JuliaNLSolvers/Optim.jl) | 2.3.2 |

## Loading and the first weave

`using AspectWeaver` took 0.16 s. In a new process, the first weave of `src/weaving` took 0.08–0.09 s, and the first weave of DataFrames after it took 0.04 s (3 processes each). Later weaves are close to the values in the table above.

## Conditions and reproduction

We measured on Windows x86_64 with an AMD Ryzen 9 7950X, Julia 1.13.1 and 1 thread. Each case was warmed up 3 times and then measured 9 times, and this was repeated in 3 new processes. Table values are medians of all 27 samples. The measurement code is [benchmark/weave_source.jl](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/benchmark/weave_source.jl); the procedure and inputs are described in [benchmark/README.md](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/benchmark/README.md).

```sh
julia --startup-file=no --project=. benchmark/weave_source.jl out.csv --weaving-src <fixed src/weaving>
```

These are values from a single development environment. Whether a GC falls inside a sample changes the time including GC from process to process.
