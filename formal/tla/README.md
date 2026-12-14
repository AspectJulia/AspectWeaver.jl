# State models of AspectWeaver (TLA+)

The Lean model in [`../lean/`](../lean/README.md) proves the meaning of a woven program on one
thread. This directory checks the state that the implementation keeps between and
during calls: registrations, file loading, task-local and scoped runtime state,
diagnostics, caches and the code `emit` generates around a layer. Each protocol below
is an explicit state type or transition function in the Julia source, and a TLA+
module here models it. TLC checks every reachable state within the stated bounds.

## Running the checks

TLC needs Java 11 or later and `tla2tools.jar`; the checks were run with TLC 2.19
(`tla2tools.jar` of release v1.7.4) on Eclipse Temurin 21. From this directory:

```
TLC="java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC" ./check.sh
```

`check.sh` runs every `*.cfg` (or the ones named as arguments) and compares the result
with the `\* expect:` line of the configuration, writing the TLC logs to `logs/`
(`LOGS` overrides it). It exits 1 when a result differs from its expectation.

- `expect: pass`: TLC finds no error.
- `expect: violate NAME`: TLC must report that invariant or property violated. These
  configurations remove an assumption or a mechanism and show what it protects.
- `expect: witness`: each listed `W_` invariant negates a state the model should
  reach; each must be violated in a run of its own, so the passing invariants are not
  satisfied vacuously.

The 29 configurations specify 42 judgments, including 21 named witnesses. Each
witness runs once. An empty or invalid list, a tool error or an unexpected
violation name fails the check. On a 32-core machine,
`CFlowRuntime_ThreeTasks` took about 32 minutes and `CFlowRuntime` took about 6 minutes.

## Modules

| Module | Julia source and explicit model | Checked properties |
| --- | --- | --- |
| `Registration` | `api/setupasp.jl`: `RegistrationSlotState`, `registration_slot`, `publish_registration!`, `registration_refusal`; `api/useasp.jl`: `registered_owner` | Only an installed registration is published; the slot names the latest one; a generated name never moves to another header; no replacement during precompilation; a foreign slot is final; `@useasp` captures one installed registration |
| `IncludeWeaved` | `api/useasp.jl`: `UseaspPhase`, `UseaspLoad`, `useasp_load!`, `useasp_activate!`, `useasp_finish`, `include_static_child` | Statements before the marker run natively and after it are woven; the marker replays exactly the prefix and needs a registration; a completed load had one valid marker and every statement; `SOURCE_PATH` names the innermost open file and is restored on every exit |
| `TaskLocalSlot` | `util.jl`: `TaskLocalSaved`, `task_local_save`, `task_local_restore!`; users in `useasp.jl` and `pipeline/emit.jl` (`call_generator`), reader `joinpoint_location` | Nested settings restore presence and value exactly; `joinpoint_location` answers only for the running generator's join point |
| `CFlowRuntime` | `pipeline/cflow_state.jl` and the frames `emit` generates (`cflow_enter!`, `cflow_exit!`, `cflow_scope`, `capture_cflow_context`, `with_cflow_context`); `adviceinfo.jl`: `add_cflow_entry!` | No `KeyError` on exit; per-Task counts equal the active frames of the Task; no zero count is stored; the scoped table equals the inherited one with the frames applied; idle Tasks hold no trace; every woven `CFlow` and `CFlowBelow` guard equals its meaning on the chain of active entries, across spawned Tasks and applied contexts |
| `WeavePipeline` | `api/weave.jl`, `pipeline/diagnostics.jl`: `recorded_last`; `tools/preview.jl`: `PREVIEW_STAGES`, `advance_stage`, `failure_stage` | A failure keeps all prior records and appends one for the escaping exception object; `:internal_error` exactly for unrecorded failures; the stage only advances, agrees with the former inference of `:full` previews, and `failure_stage` gives the documented stage for a failure at every step |
| `PreviewPlans` | `tools/preview.jl`: `PLAN_TRANSITIONS`, `plan_transition`, `withdraw!`, `reject_planned!` | Only `:planned` and `:applied` change, each at most once |
| `CompletionMonitor` | `pipeline/emit.jl`: `completed`, `COMPLETION_TRANSFERRED`, `COMPLETION_RETURNED`, `COMPLETION_THREW` | Each outcome is notified once, as its own kind, only through the gate (`condition`, `!entered`); what leaves the monitor is the body's outcome or a notification's exception; the monitor terminates |
| `ExecutionFallthrough` | `joinpoint/execfunction.jl`: `EXECUTION_*`, `execution_exit_state`; `pipeline/emit.jl`: `fallthrough`, `proceeds` | AppendBack code follows exactly the frame calls that fell through; the state is `NORMAL` between proceeds |
| `WorldCache` | `pipeline/preprocess.jl`: `WorldStampedCache`, `world_cached!`, `reset_world!`; `Weaving.__init__` | Answers match the recorded session, world and key, and use the current session and a world at least as recent as call start. Entries match the stamp and the lock provides mutual exclusion |
| `EmitRetry` | `pipeline/emit.jl`: `emit_node`, `retry_without_layers`, `EmitAgain`, `without_layers` | Each generator runs at most once across retries; each rejection is reported once and never in strict mode; the woven layers are exactly the accepted ones; the original code is kept only without layers and control-flow entries; emission terminates |

## Results

Bounds and expected results of `check.sh`. A mutant stops at its first violation, so the number of distinct states reached can vary with the worker schedule.

| Configuration | Bounds | Distinct states | Result |
| --- | --- | ---: | --- |
| `CFlowRuntime` | 2 Tasks, 3 frames each, 2 contexts, 5 positions | 23,527,971 | pass |
| `CFlowRuntime_ThreeTasks` | 3 Tasks, 2 frames each, 2 contexts | 105,828,514 | pass |
| `CFlowRuntime_NoDedup` | 1 Task, 2 frames, no entry idempotence | 152 | `GuardSemantics` violated, as expected |
| `Registration` | 4 registrations, 2 headers sharing a name, with and without precompilation | 392 | pass |
| `Registration_EvalFailure` | as above, `Base.eval` may fail after any definition | 11,564 | pass |
| `Registration_EvalFailureGap` | 3 registrations, `Base.eval` may fail | 2,483 | `CoherentWhenIdle` violated, as expected |
| `Registration_Concurrent` | 2 concurrent registrars | 975 | `NoReplacementDuringPrecompilation` violated, as expected |
| `IncludeWeaved` | every file of 4 statements over 9 kinds, children 2 deep | 860,206 | pass |
| `TaskLocalSlot` | 4 nested levels, 3 initial states | 15 | pass |
| `TaskLocalSlot_ValueRestore` | restore by value | 10 | `RestoresExactly` violated, as expected |
| `WeavePipeline` | a failure of every kind at every step, both detail modes and previous records | 236 | pass |
| `WeavePipeline_OtherThrown` | a step throws another exception than it recorded | varies | `RecordOnce` violated, as expected |
| `PreviewPlans` | every initial status and event sequence | 12 | pass |
| `CompletionMonitor` | every outcome, phase, gate and throwing notification | 1,024 | pass |
| `ExecutionFallthrough` | 3 sequential proceeds, every frame ending | 208 | pass |
| `ExecutionFallthrough_Concurrent` | 2 concurrent proceeds | 215 | `AppendedIffFell` violated, as expected |
| `WorldCache` | 2 threads, worlds up to 4, precompilation and a loaded session | 18,180 | pass |
| `WorldCache_NoReset` | without the reset at load | varies | `NoStaleAnswer` violated, as expected |
| `WorldCache_FlipValue` | flip the value computed on a miss | varies | `AnswerMatchesTruth` violated, as expected |
| `EmitRetry` | 3 layers, every rejection set, strict or not | 1,960 | pass |
| `EmitRetry_NoSeeds` | discard retained generated slots on retry | varies | `GeneratorsOnce` violated |

`AnswerMatchesTruth` compares the answer with `Truth(session, world, key)` at
its recorded generation. `NoStaleAnswer` requires the current session and a
world at least as recent as the world at call start. A concurrent definition
after the stamp check can advance the world before return. `W_WorldAdvanced`
reaches a hit checked in world 1 and returned in world 2.

Every witness of the `_Witness` configurations was violated, that is, reached.

`WeavePipeline_Witness` includes `W_RejectedThenLimited` (match, two rejections,
then an output-limit failure) and `W_PriorException` (the same exception object
was present in the incoming records). Their Julia counterparts are in
`test/diagnostics.jl` in the `tools` group. `EmitRetry_Witness` requires two
actual retry transitions, after rejections during generation and Rewrite.
`EmitRetry_NoSeeds` violates `GeneratorsOnce` by running Before twice for one
original layer. The `call-execution` group exercises the surviving layer in
`test/scope_bounded_calls.jl`. The model counts invocations and retained slots.
Bindings inside generated Julia code are outside its state.

## Findings

- Fixed: the copy cache of `preprocess.jl` kept the entries and the world stamp of the
  precompilation run in the package image. After loading, the cache held one entry
  stamped with world 45037 while the session was at world 39175, so a session that
  reached 45037 would have answered from the precompilation's method table.
  `Weaving.__init__` now resets the stamp (`WorldCache_NoReset` shows the failure
  without it).
- Unchanged: when `Base.eval` fails during a re-registration (an error that
  `registration_refusal` cannot foresee), the definitions evaluated before the failure
  keep the new owner while the slot that `@useasp` reads keeps the previous
  registration (`Registration_EvalFailureGap`). The other registration invariants
  still hold (`Registration_EvalFailure`).
- Assumption: registrations of one module do not run concurrently; two Tasks can both
  pass `registration_refusal` before either installs (`Registration_Concurrent`).
- Assumption: Around code does not call `proceed` of one execution from concurrent
  Tasks; the proceeds share the exit-state `Ref` of the invocation
  (`ExecutionFallthrough_Concurrent`).
- Reliance: `CFlowBelow` is correct because `add_cflow_entry!` keeps each id once per
  position (`CFlowRuntime_NoDedup`).
- Reliance: the record-once rule holds because a step that records an exception
  throws that same object (`WeavePipeline_OtherThrown`).
- Change: `include_static_child` restored `SOURCE_PATH` by value and deleted a key
  that held `nothing`; `task_local_restore!` keeps it (`TaskLocalSlot_ValueRestore`).

## Catalogue of implicit state

The survey of `src/` found the state below. "Model" entries are explicit in the source
and modeled here. "Memo" entries are lazily filled caches or per-call accumulators: they
move once from not computed to computed, or only grow, within one call or one context,
and have no other transition. Their correctness rests on the input not changing while
they live, which their comments state; they are listed so that the inventory is
complete.

| ID | State | Source | Kind |
| --- | --- | --- | --- |
| S01 | Registration slot of a module | `api/setupasp.jl` | Model: `Registration` |
| S02 | Owner and header of each generated method; refusal during precompilation | `api/setupasp.jl` | Model: `Registration` |
| S03 | `include_weaved` phase, position, owner, collision context, prefix | `api/useasp.jl` | Model: `IncludeWeaved` |
| S04 | `SOURCE_PATH` around an inherited child | `api/useasp.jl` | Model: `IncludeWeaved`, `TaskLocalSlot` |
| S05 | Generator location key | `pipeline/emit.jl`, `pipeline/diagnostics.jl` | Model: `TaskLocalSlot` |
| S06 | Static child framing (`StaticChildStart`/`End` stack) | `api/useasp.jl` | Model: `IncludeWeaved` (nesting) |
| S07 | Per-Task control-flow counters | `pipeline/cflow_state.jl` | Model: `CFlowRuntime` |
| S08 | Scoped control-flow table, `CFlowContext` | `pipeline/cflow_state.jl` | Model: `CFlowRuntime` |
| S09 | `CFlowBelow` threshold and entry idempotence | `pipeline/cflow_state.jl`, `adviceinfo.jl` | Model: `CFlowRuntime` |
| S10 | Weave step order and observer callbacks | `api/weave.jl` | Model: `WeavePipeline` |
| S11 | `DiagnosticContext.last_error` | `pipeline/diagnostics.jl` | Model: `WeavePipeline` |
| S12 | Preview stage | `tools/preview.jl` | Model: `WeavePipeline` |
| S13 | Occurrence and control-flow entry plan statuses | `tools/preview.jl` | Model: `PreviewPlans` |
| S14 | AfterCompletion monitor state | `pipeline/emit.jl` | Model: `CompletionMonitor` |
| S15 | `entered` flag (setup or layer failures) | `pipeline/emit.jl`, `joinpoint/callfunction.jl` | Model: `CompletionMonitor` |
| S16 | Execution exit state | `joinpoint/execfunction.jl`, `pipeline/emit.jl` | Model: `ExecutionFallthrough` |
| S17 | Emit retry: rejected layers, `origins`, `seeded` slots | `pipeline/emit.jl` | Model: `EmitRetry` |
| S18 | World-stamped copy cache | `pipeline/preprocess.jl` | Model: `WorldCache` |
| S19 | `applied_count` decremented on a rejected generated function | `epath/generated.jl`, `pipeline/weaver.jl` | Memo: one decrement per rejected position, which `delete!(selected, position)` makes once |
| M01 | `SelectionCache` results, memberships, `nodes_by_id`, counters | `tools/inspection.jl` | Memo: first kept, no eviction; one context at a time |
| M02 | `InspectionContext` opt-in indexes | `tools/inspection.jl` | Memo |
| M03 | `PreviewObserver` records and their order | `tools/preview.jl` | Memo: append-only; statuses in S13 |
| M04 | `outer_facts!` and suggestion thunks, dedup sets, `union_truncated`, `scoped` | `tools/inspection.jl`, `tools/suggestions.jl` | Memo |
| M05 | `SharedOccurrences`, `CopiedOccurrences` | `tools/inspection.jl`, `tools/preview.jl` | Memo |
| M06 | `GuardSelection` key, selection and ids | `pointcut/dynamic.jl` | Memo: first writer of the key wins |
| M07 | `IndexWalk` counters, arena, deferred ids, file caches | `epath/findpath.jl`, `epath/position.jl` | Memo: one walk |
| M08 | `WalkPlan` flags (monotone; dropped after a `false`) | `epath/select.jl` | Memo |
| M09 | Selection `queries`, `SelectionLookup`, `WithinFlags`, `DocumentRanks`, `DisplayPaths` | `epath/select.jl`, `epath/findpath.jl` | Memo: write-once entries |
| M10 | `PositionTrie` `selected` and `generated` slots | `epath/position.jl`, `pipeline/weaver.jl` | Memo |
| M11 | `AdviceInfoSet` shared empty vectors and `cflow_lookup` | `adviceinfo.jl` | Memo: copy on first write |
| M12 | `IntroductionCollisionContext` tables and key-group promotion | `introduction.jl` | Memo: grows over one load |
| M13 | `SharedSelection` index | `introduction.jl`, `api/weave.jl` | Memo: dropped when introductions change the input |
| M14 | DSL codec state, scanner stacks, keyword detector | `pointcut/codec*.jl` | Memo: one call |
| M15 | Precedence heap and search workspaces | `aspect.jl` | Memo: one call |
| M16 | Call-scope analysis phases | `pipeline/call_scope.jl` | Memo: fixed phase order in one function |
| M17 | Emit closure caches, `prefix_symbol`, `generating`, timing pre-pass | `pipeline/emit.jl` | Memo: one emit |
| M18 | Weaver caches, control-flow `registered` set, `emit_sites` | `pipeline/weaver.jl` | Memo: one weave |
| M19 | `IncludeResultName`, the module-free memo of one copy | `pipeline/preprocess.jl` | Memo |
| M20 | `GlobalTypedAssignment` marker | `pipeline/preprocess.jl`, `api/weave.jl` | Memo: applied once per weave |
| M21 | `@generated` marker memo | `epath/generated.jl` | Memo |
| M22 | `compare_run` phases | `tools/compare.jl` | Memo: one call |
| M23 | Load-time probes and the precompilation workload gate | `pipeline/preprocess.jl`, `pipeline/weaver.jl`, `pipeline/call_scope.jl`, `precompile.jl` | Constant per process |
