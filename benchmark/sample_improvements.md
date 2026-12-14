# Fixed-input sample improvements checks

These scripts compare the ordinary and prepared-context APIs on the same current
AspectWeaver code. Historical `sample_performance*` files and raw outputs remain
unchanged. The 96-file inventory and six original representatives must have their
original content hashes. The timing cohort is fixed separately to CSV `tables.jl`,
DataFrames `groupeddataframe/show.jl`, and Optim `multivariate/precon.jl`; these are
not substitutes for unsuccessful representative inputs.

The runner uses the already resolved offline environment and depot from
`.tmp/2026-10-24-sample-performance/B01`. It does not install or resolve anything.
Use `--fallback-depot PATH` on both `prepare` and `run` to select one
existing resolved cache directory, including paths with spaces or Unicode.
Relative paths resolve from the current directory. The first depot remains
`OLD/depot`; the default second depot is `Path.home()/.julia`, and ambient
`JULIA_DEPOT_PATH` is ignored. Missing directories, files and paths containing
the platform depot separator are rejected before output changes or launch.
Offline mode, disabled automatic precompilation and one Julia/BLAS thread remain
in effect. This option adds no installation, cache copying or synchronization;
it does not enforce operating-system write protection on the fallback.

Each effective depot component is checked before the depot list is joined: the
first depot, the default home depot when used, and the resolved explicit cache.
The native separator is `;` on Windows and `:` on POSIX. A separator introduced
by a resolved parent directory is also rejected. An explicit cache does not use
the home depot, and the default home depot need not exist.

New `fixed-input.json` packets freeze a schema-version-1 `sample_environment`
with ordered depot paths and all four controlled settings. Runs require the same
effective configuration; equivalent resolved paths compare equally. Legacy
packets without the field allow only the omitted option and historical defaults.
Prepare in a fresh output directory to choose an explicit cache for legacy inputs
or change a frozen configuration. Existing fixed inputs remain unchanged.
Malformed, unknown or mismatched configuration fails before output writes or
launch. `summarize` rejects `--fallback-depot`; its three runs must still have
identical recorded effective environments and bound inputs. Records log selected
paths and controlled configuration, so avoid secrets in directory names.

Normal JIT, Julia 1.10.12, one Julia/BLAS thread and startup/history disabled
are required for new checks. Use the default compiled-module cache behavior.
Full test suites are out of scope.

Run `python -B -X utf8 benchmark/sample_improvements.py prepare`
for static inventory validation, then `run --label LABEL --julia ABSOLUTE_BIN_JULIA_EXE`
for each process. Optional `--project`, `--check-script` and repeatable `--input`
arguments add files to the recorded input hashes. Labels are
`census-1` through `census-3`, `representatives`, `timing-1` through `timing-3`,
and explicitly prepared `checks-*` scripts. Each process writes its PID to a
`start-LABEL.ready` file before imports and waits until the runner answers with
`start-LABEL.release`, so the runner knows the PID before any work starts. Run one
process at a time on an otherwise idle machine. The 300-second limit includes
startup; the runner kills the process when it is exceeded. Failure stops that run
and keeps all partial output. The runner refuses to overwrite the handshake files
or logs of an existing label, so use a new label to run again.

Census records ordinary exceptions and partial inspection stage statuses without
treating unknown counts as zero. Actual weave of the six fixed representatives
uses empty, absent, one matching and four matching Aspects. No third-party
program body is evaluated. Preparation may read includes and expand configured
attribute macros. Meaning checks compare ordinary/context outputs and ensure
returned AST mutation does not poison subsequent cached results.

Preview compares every component exactly except fresh generated symbols in the
`after` AST. Only `##sample_improvements#<decimal>#execution` and `#returntype`
symbols absent from original syntax are renamed by a bijection in first-use
order. Roles and every repeated binding use remain distinct. Original source
prefixes, arbitrary user names, literal QuoteNodes, strings and other AST values
are preserved. Negative controls reject changed literals, broken repeated uses,
collapsed identifiers and changed roles. Raw AST hashes remain in logs. This
handles `emit` calling `gensym(sym_prefix)` even with a fixed prefix; it does not
permit a source or Advice difference. The initial failed timing remains separate
from the repaired three-process timing lineage, which must be named explicitly
with three `--timing-label` arguments when summarizing.

Three independent sequential timing processes each retain seven trials, two
excluded warmups and excluded doubling calibration. Paired variants use equal
batch counts and deterministic rotated order. The target is 50ms per batch,
capped at 64 repetitions; raw actual duration, cap and short-batch flags remain
visible. Full GC precedes a batch; measured GC time is included. Creation and
fresh first-use costs are distinct from warm-context operations. Lifecycle
groups of 1, 5 and 20 calls include context creation once and compare the same
number of ordinary calls. No unrelated runtime workload matrix is replayed.

`summarize` requires complete census and all three timing processes, then reports
process medians/IQR and median/range across processes, allocations, GC and paired
context/ordinary ratios. Samples are not pooled across processes. Timing has no
correctness speed threshold. Short batches and host-load/frequency/thermal
observability gaps limit precision; no whole-library runtime claim follows.
