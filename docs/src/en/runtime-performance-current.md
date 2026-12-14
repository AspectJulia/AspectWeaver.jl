# Performance comparison with plain Julia

[日本語](../ja/runtime-performance-current.md)

To examine the cost of adding Advice to the current implementation, we compared Julia code that implements the same effects by hand with code woven by AspectWeaver.

## Run-time results

With the variable form of WithArgs, time and allocation were added even in cases that only receive argument information. With the type-preserving form, that cost is small in some cases. For how to read the ratios, see [Judging for your use](#Judging-for-your-use).

| Case | Time ns/op handwritten → woven | Ratio woven ÷ handwritten [range over 3 processes] |
| :--- | ---: | ---: |
| execution Before, small workload | 1.64 → 1.65 | 1.01 [0.99〜1.01] |
| execution Before, computation | 70.70 → 70.84 | 1.00 [1.00〜1.00] |
| execution AfterReturning | 1.66 → 1.67 | 1.01 [1.00〜1.01] |
| execution After/finally | 1.65 → 1.65 | 1.00 [0.99〜1.02] |
| execution syntactic-replacement Around | 1.67 → 1.67 | 1.00 [1.00〜1.01] |
| call Before | 1.65 → 1.65 | 1.00 [1.00〜1.00] |
| call WithArgs, receive only, variable | 1.68 → 12.60 | 7.49 [7.44〜8.45] |
| call WithArgs, consume, variable | 1.69 → 25.86 | 15.32 [15.25〜15.32] |
| call WithArgs, receive only, type-preserving | 1.64 → 1.64 | 1.00 [1.00〜1.00] |
| call WithArgs, consume, type-preserving | 1.67 → 1.67 | 1.00 [1.00〜1.00] |
| call on-exit WithArgs, variable | 1.68 → 51.29 | 30.58 [30.53〜30.66] |
| call on-exit WithArgs, type-preserving | 1.65 → 1.65 | 1.00 [1.00〜1.00] |
| scalar assignment | 0.55 → 0.55 | 1.00 [1.00〜1.01] |
| array assignment WithArgs, variable | 0.75 → 6.65 | 8.92 [8.36〜9.79] |
| array assignment WithArgs, type-preserving | 0.74 → 0.75 | 1.00 [0.99〜1.00] |
| array reference WithArgs, variable | 0.60 → 7.24 | 12.05 [11.11〜13.02] |
| array reference WithArgs, type-preserving | 0.60 → 0.60 | 1.00 [1.00〜1.00] |
| exception path | 2165.99 → 2162.17 | 1.00 [1.00〜1.00] |
| execution empty Before | 1.65 → 1.66 | 1.00 [1.00〜1.01] |
| call empty Before | 1.65 → 1.65 | 1.00 [1.00〜1.00] |

### Observed allocation

| Case | B/op・allocations/op handwritten → woven |
| :--- | ---: |
| call WithArgs, receive only, variable | 0・0 → 64・2 |
| call WithArgs, consume, variable | 0・0 → 64・2 |
| call WithArgs, receive only, type-preserving | 0・0 → 0・0 |
| call WithArgs, consume, type-preserving | 0・0 → 0・0 |
| call on-exit WithArgs, variable | 0・0 → 64・2 |
| call on-exit WithArgs, type-preserving | 0・0 → 0・0 |
| array assignment WithArgs, variable | 0・0 → 48・1 |
| array assignment WithArgs, type-preserving | 0・0 → 0・0 |
| array reference WithArgs, variable | 0・0 → 48・1 |
| array reference WithArgs, type-preserving | 0・0 → 0・0 |
| exception path | 16・1 → 16・1 |

## The 20 compared pairs

The targets are function execution, call, scalar and array assignment, and array reference. They include Before, AfterReturning, After/finally, syntactic-replacement Around, the type-preserving and variable forms of WithArgs, empty Advice, and the exception path. For WithArgs, examples that only receive the information are separated from examples that consume the values.

The handwritten side also updates the trace and the accumulated value in the same order. In examples that do not use argument information, frame construction is not added to the handwritten side; only the same observable effects are reproduced. Therefore, the cost of building the frame is included in the cost of the measured mechanism.

| Scope | Cases |
| :--- | :--- |
| execution | Before small workload/computation, AfterReturning, After, syntactic-replacement Around, empty Before |
| call | Before, WithArgs receive only/consume, on-exit WithArgs, empty Before |
| assignment and reference | scalar assignment, array assignment WithArgs, array reference WithArgs |
| exception | throw and catch the same exception and check the on-exit effect |

This set is not an exhaustive test of all syntax. Around, callees computed at run time, external retention of frames, the various forms of closures, field and nested references, and so on are not included in this measurement. The existing sample investigation of 96 files is also separate from the runtime measurement of these 20 pairs.

## Measurement conditions and aggregation

We used Julia 1.13.1 on Windows x86_64 with an AMD Ryzen 9 7950X (16 cores / 32 logical CPUs). Julia ran with 1 thread, and the commands in the next section were run in the existing offline environment.

We started a new process 3 times and, in each process, measured 9 sets with the execution order of the handwritten and woven sides alternating. The time in the table is the median of the per-process medians, the ratio is the ratio of those times, and the range is the minimum to maximum across the 3 processes. For each pair, semantic agreement was confirmed first with 4 UInt64 inputs (including overflow boundaries) and 257 consecutive calls, and during timing we checked that the return-value checksum, trace, accumulated value, array and field values and exception identity agree. For empty Advice and the type-preserving/variable argument-consuming examples, the LLVM output of the actual loops was also saved. Allocation, including that inside the loop, was recorded with `@timed.bytes` and `Base.gc_alloc_count(@timed.gcstats)`.

The number of iterations was increased until the handwritten batch reached 20 ms (upper limit 2²⁴; when the woven side exceeds 100 ms both sides use the same shorter count, lower limit 1024). Positive timing values exceed 1000 times the observed `time_ns` granularity of 100 ns. A value below 1 ns per operation is an average over a long loop. For the details of the procedure, see [benchmark/README.md](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/benchmark/README.md).

## Preparation and first run

Package loading, fixture preparation, weave and `Core.eval`, the first semantic check, and the preparation of warmup and measurement barriers were recorded separately and are not in the run-time table. Julia ran with the normal JIT; preparation and evaluation include code generation and so on, and the first semantic check includes JIT and assertion processing. No warnings were recorded at load time in any of the 3 runs.

## Re-measuring

The measurement code is in [benchmark/runtime_current.jl](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/benchmark/runtime_current.jl), and the handwritten and woven definitions are in [benchmark/runtime.jl](https://github.com/AspectJulia/AspectWeaver.jl/blob/main/benchmark/runtime.jl). Run them at the root of a repository where the existing dependencies are available. The procedure does not install or resolve dependencies.

1. Set the following environment variables in the PowerShell used for measurement. For a new measurement, prepare the same Julia 1.13.1 as for the table and an existing dependency environment that refers to this checkout.

```powershell
$env:JULIA_NUM_THREADS = "1"
$env:OPENBLAS_NUM_THREADS = "1"
$env:JULIA_PKG_OFFLINE = "true"
$env:JULIA_PKG_PRECOMPILE_AUTO = "0"
New-Item -ItemType Directory -Force .tmp/runtime-current | Out-Null
```

2. Run each command as a new process. Use a separate output location for each run.

```powershell
julia --startup-file=no --history-file=no --project=. benchmark/runtime_current.jl .tmp/runtime-current/run1.csv .tmp/runtime-current/ir1
julia --startup-file=no --history-file=no --project=. benchmark/runtime_current.jl .tmp/runtime-current/run2.csv .tmp/runtime-current/ir2
julia --startup-file=no --history-file=no --project=. benchmark/runtime_current.jl .tmp/runtime-current/run3.csv .tmp/runtime-current/ir3
```

3. Aggregate the results of the 3 processes with the existing Python environment.

```powershell
python benchmark/runtime_summary.py .tmp/runtime-current/run1.csv .tmp/runtime-current/run2.csv .tmp/runtime-current/run3.csv .tmp/runtime-current/summary.csv
```

When re-measuring, run 3 times in new processes, and save the Julia version, startup options, CPU and OS, source and dependency environment, iteration counts, the results of each process and the load-time diagnostics together.

## Judging for your use

Compare against your actual use in terms of the Advice body, how argument information is used, and the amount of original work. For small workloads, additional frame construction and calls tend to make the ratio large; for computation-heavy work, the same additional time changes the ratio. Do not conclude a speedup or a general "zero overhead" only from differences close to the measurement granularity or from variation between processes.

This measurement is limited to a single development environment and small workloads. I/O, concurrent execution, the performance of whole real applications, and speed differences from other AOP implementations were not measured. For how to apply it, see [Usage patterns](usage-patterns.md); for API limitations, see [Pointcut supported scope](pointcuts.md#Supported-scope) and [Advice](advices.md).
