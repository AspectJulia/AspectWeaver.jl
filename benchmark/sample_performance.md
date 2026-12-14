# Supplied-library benchmark

`sample_performance.jl` and `run_sample_performance.py` benchmark the supplied
CSV 1.3.0, DataFrames 1.8.3 and Optim 2.3.2 on Julia 1.13.1. Dependency setup is
separate: the runner requires an already resolved `environment/Project.toml` and
`Manifest.toml` under its output directory, with path sources for all three
libraries and AspectWeaver. It never installs or resolves packages.

Python 3.11 or later, Julia 1.13.1 and all compatible transitive sources/artifacts
must already be cached locally. The scripts stop on any other Julia version. The preparation helper generates the inventory,
six fixed choices and isolated Project from the original local sources, then
resolves offline and checks library loads. It uses a temporary writable depot
with the existing user depot as fallback and disables automatic precompilation.
It does not copy third-party sources, update registries or download missing
packages. Missing prerequisites fail with saved logs. It refuses to replace a
different fixed input; use a fresh output directory for a new source snapshot.
Temporary results can expire, so keep this preparation helper and commands when
reproducing a new run. The sample versions are checked explicitly.
The examples run `python`; use any Python 3.11 or later interpreter.
The Python scripts use only the standard library, including `tomllib`; they do
not require an installer or a new virtual environment.

Pass `--fallback-depot PATH` to both preparation and the runner to select one
existing cache directory explicitly. The directory is resolved once; spaces,
Unicode and relative paths are supported. A missing directory, a file or a path
containing the platform depot separator is rejected before output changes or
launch. The first depot remains `OUTPUT/depot`; the default second depot is
`Path.home()/.julia`. Ambient `JULIA_DEPOT_PATH` is ignored. Offline mode,
disabled automatic precompilation and one Julia/BLAS thread remain in effect.
The option adds no installation, cache copying or synchronization, and does not
enforce operating-system write protection on the fallback.

Each effective depot component is checked before the depot list is joined: the
first depot, the default home depot when used, and the resolved explicit cache.
The native separator is `;` on Windows and `:` on POSIX. A separator introduced
by a resolved parent directory is also rejected. An explicit cache does not use
the home depot, and the default home depot need not exist.

New `inventory.json` packets freeze a schema-version-1 `sample_environment`
with ordered depot paths and all four controlled settings. The runner and
supplemental preparation require the same effective configuration, including
the same option when a custom cache was prepared. Equivalent resolved paths
are accepted. Legacy packets without this field work only with the omitted
option and historical defaults. Use a fresh output directory and prepare again
to select an explicit cache for legacy inputs or change a frozen configuration;
existing fixed inputs are never migrated in place. Malformed, unknown or
mismatched configuration is rejected before selected files or earlier outputs
change. Execution records include selected paths and controlled configuration;
avoid secrets in directory names because those paths are logged.

The output directory also contains a locked `inventory.json`, with every
production `src/**/*.jl` path, byte size, SHA-256 and `timing_selected` flag.
The original selection is the largest and lower size median of each library,
chosen before support outcomes. Failures retain their original selections.

```powershell
python -B -X utf8 benchmark/prepare_sample_performance.py .tmp/2026-10-24-sample-performance/B01
python -B -X utf8 benchmark/run_sample_performance.py .tmp/2026-10-24-sample-performance/B01 --stage internal
python -B -X utf8 benchmark/run_sample_performance.py .tmp/2026-10-24-sample-performance/B01 --stage census
python -B -X utf8 benchmark/run_sample_performance.py .tmp/2026-10-24-sample-performance/B01 --stage check
python -B -X utf8 benchmark/run_sample_performance.py .tmp/2026-10-24-sample-performance/B01 --stage measure
python -B -X utf8 benchmark/summarize_sample_performance.py .tmp/2026-10-24-sample-performance/B01
```

If the fixed primary files provide no successful matching weave for a library,
one separately labeled supplemental file may be chosen: the lower size median,
ordered by `(bytes,path)`, among that library's census-passing files with at least
one named function. Freeze eligibility and choices in `supplemental-inventory.json`
and paths in `supplemental.txt` before timing, then run the runner with
`--stage supplement`. Generate those choices with
`python -B -X utf8 benchmark/prepare_sample_performance.py .tmp/2026-10-24-sample-performance/B01 --supplement`;
summarize with `benchmark/summarize_sample_performance.py OUTPUT --supplement`.
This runs only those new files in three sequential
processes. It never replaces a failed primary file; supplemental failures remain
failures and do not trigger another choice. Selection-passing supplemental files
are not representative coverage of the library. `matching_weave_coverage` is true
only when one fixed primary file applied the same nonzero match in every trial of
all three processes, with no diagnostics record; successes of different files
never add up;
`matching_weave_inconsistent` names files whose runs or trials disagree, and each
record keeps its per-run `diagnostics`.

The census has 96 files × two strictness modes. Its fixed selector is
`PointcutExecutionFunction(nothing)`, which selects named function execution
occurrences. This is a support census for this selector, not every possible
AspectWeaver feature or a guarantee that library programs run after weaving.
Unsupported syntax is retained as data. The public selection API copies,
preprocesses, indexes, queries and materializes occurrences. It does not apply
Advice, so census applied counts are unavailable. Timing diagnostics come from
a separate actual weave and record selected/applied/issue counts.

Preparation recursively reads bare `include("literal")` calls, except within
quoted/inert syntax. It expands only the configured `@attr` macro. Other Julia
macros are retained, and source program bodies are not evaluated by the census.
These operations can perform file reads and macro expansion effects. Raw and
expanded AST node/macrocall counts are separate. Module entry files can include
other inventory files: never sum expanded file counts as unique library sites.

The six selected files use empty, one absent-name, one matching and four matching
Aspects with a no-op Before Advice. Timed probes are preloaded-string parsing;
copy/preparation/include/attr processing; public selection inclusive of its
preparation; full weave; and preview inclusive of a real weave plus observation
copies. Parsing, preparation and selection run independently of weave success
under the `independent` label; the selector remains the fixed census selector.
Applied counts for selection and all counts for parse/preparation are unavailable.
These overlapping
probes cannot be summed or subtracted to estimate internal stages. The
`strict=false` timing policy exposes unsupported diagnostics rather than hiding
them; strict census outcomes are also retained.

Five runtime operations exercise actual libraries: CSV in-memory read and write,
DataFrames group/combine and row transform, and Optim Nelder-Mead on a deterministic
quadratic. Each compares baseline, manual entry counter, woven entry no-op and
woven entry counter. Instrumentation is at the benchmark wrapper's execution
boundary, one event per operation. It does not weave whole libraries. No-op code
can be optimized away; a near-one ratio is not proof of universal zero overhead.
Meaningful woven/manual comparisons have the same counter effects.

Fresh IOBuffer, read tables, write arrays, DataFrames and Optim inputs/results are
created within each timed operation, as are runtime assertions on result shape
or invariants. The immutable CSV payload is prepared outside timing. The Counter
is created/reset outside each timed batch, and increment effects are inside.
Semantic checks compare all four returned values for four seeds and evolving
17-operation checksums, and verify zero/no-op versus one-per-operation counter
effects. The loop consumes its previous result through a nonlinear seed update;
all timed checksums and counters remain in raw CSV. There is no external I/O in
runtime loops. CSV's required in-memory buffer I/O is part of its operation.

Internal experiments separately extract the original declarations of CSV
`_unescapedlength`, DataFrames `split_indices` and Optim `Linfdist`. They retain
original function names in fresh modules, bind Base.Broadcast and the existing
DataFrames.split_to_chunks helper, and compare original, extracted baseline and
woven counter values. Exact file/span/excerpt hash and binding adaptations are
recorded. The same excerpts also have a separate `extracted_helper` runtime
category with baseline/manual/no-op/woven comparisons. Manual and woven variants
increment the same kind of module-global Ref, reset outside timing. Their original
values and evolving-input checksums agree with the supplied library function.
CSV allocates a fresh small byte vector, DataFrames varies its integer length,
and Optim allocates two small arrays inside each operation. These small isolated
helpers do not measure full library internal instrumentation.

Three independent measurement processes run sequentially, each limited to 300
seconds. The census is three predefined sequential chunks of 32 files, also with
a 300-second limit per process. Failure stops the runner and keeps partial outputs;
it does not retry. After launch, a parent interruption or unexpected exception
reaps the directly owned child before saving failure diagnostics and propagating
the original exception. KeyboardInterrupt and SystemExit are recorded as
`INTERRUPTED`; other parent exceptions are recorded as `ERROR`. Available logs,
PID, elapsed time, execution records and final input hashes are retained. A
cleanup failure is recorded explicitly; a diagnostic-write failure is attached to
the original exception. No subsequent job launches after an interruption.
Each source probe has two excluded warmups, excluded
calibration, seven samples and a 20ms batch target capped at 64 repetitions.
Runtime uses two excluded warmups, excluded doubling calibration capped at 65536
repetitions, nine samples and a 20ms target. Four variants rotate order across
samples. Source jobs rotate by trial plus process index; runtime rotates by
trial. This balances order across trials without choosing order from outcomes.
All variants in a case/process use the same repetition count. Actual
times, repetitions and under-target runtime samples are recorded; short or capped
batches are not silently represented as achieving the target.

Normal JIT remains enabled. `--compiled-modules=existing` avoids creating package
caches outside scratch while allowing existing caches. Startup/loading, method
creation/eval, first calls, semantic checks and warmups are excluded from steady
timings; process wall times are not cold-start benchmarks. One Julia thread and
one BLAS thread are used. Full GC occurs before each measured batch, and measured
GC time remains included. `@timed` supplies seconds, bytes and GC time;
`Base.gc_alloc_count(gcstats)` supplies allocation counts on Julia 1.13.1.

The summarizer checks complete census coverage, three processes and required
trial counts, equal paired repetitions/checksums and meaningful counter equality.
It reports per-operation process medians and inclusive-quartile IQR, then median
and range across three process medians. Ratios are computed within paired trials,
summarized within processes, then across processes. Baseline ratios include the
Advice's work; woven/manual ratios compare the same counter effect. Ratios near
one require the absolute time, allocation and observed spread alongside them.
No timing threshold is a correctness test.

The observed Julia 1.13.1 docstring failure has this small reproduction in the
already prepared environment:

```julia
using AspectWeaver
ex = Meta.parseall("\"minimal docstring\"\nf(x) = x\n")
select_joinpoints(ex, AspectWeaver.PointcutExecutionFunction(nothing); strict=false)
```

Parsing and preparation succeed. Index construction reaches a `Core.@doc`
macrocall whose name is a `GlobalRef`; `MacroCallNode` currently restricts its
name to `Union{Symbol,Expr}`. The resulting `MethodError` is distinct from an
official unsupported-syntax diagnostic and also occurs with `strict=true`.
An empty-Aspect weave bypasses indexing, so its success does not establish
matching-weave support for that source.
