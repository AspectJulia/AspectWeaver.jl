# State model checking

[日本語](../ja/state-models.md)

The `formal/tla/` directory holds TLA+ models of the state that AspectWeaver's implementation keeps between calls and while code runs. This page says which state is covered, which types and functions of the implementation it corresponds to, what was checked, what the checks found, and how to run them.

## Division of work with the Lean proofs

The Lean proofs described in [Formal verification](formal-verification.md) cover the **meaning** of a woven program: on one thread, running the output of one `weave` gives the same result as the reference semantics. Registration lifetime, file loading, Tasks and `propagate_tasks=true`, and diagnostics are not part of the Lean model.

The TLA+ models cover this missing part: state that changes over time and the procedures that change it. For example, a module's registration is replaced again and again, `include_weaved` behaves differently before and after its marker, and the control-flow counters are inherited across Tasks. The model checker TLC explores every reachable state within fixed bounds and confirms that no state breaks a property.

## State covered

A survey of `src/` sorted the state into two kinds.

- **State with a protocol** (S01 to S19): state that spans several calls, or has guards and failure paths. The implementation makes it explicit as a state type and transition functions, and a TLA+ module models it.
- **Lazily filled caches** (M01 to M23): state that moves once from not computed to computed, or only grows, such as selection caches and indexes. It lives for one call or one context and assumes that its input does not change meanwhile. With effectively one transition, it is not modeled; its assumptions are recorded in the catalogue.

Every item and its place in the source is listed under "Catalogue of implicit state" in `formal/tla/README.md`.

## Models and checked properties

### Registration (`Registration`)

`setupasp` defines the methods of the generated API one at a time and, only when all of them are defined, makes the module's registration slot point to the new registration. The slot is in one of the three states of `RegistrationSlotState` (no registration `SlotAbsent`, registered `SlotPublished`, another value under the reserved name `SlotForeign`), and it changes only through `publish_registration!`.

The checked properties:

- The slot points only to a registration whose methods were all defined.
- The slot points to the latest registration.
- A registration with another header (`toolsetname_header`) never takes over a name that a header generated.
- No generated method is replaced during precompilation.
- Another value under the reserved name refuses every later registration.
- `@useasp` captures one defined registration and keeps it for the rest of the file.

### Loading a file (`IncludeWeaved`)

The state of `include_weaved` is held in `UseaspLoad`, with its phase in `UseaspPhase`.

```mermaid
stateDiagram-v2
    [*] --> UseaspPrefix
    UseaspPrefix --> UseaspPrefix: evaluate the statement as is and keep it in the prefix
    UseaspPrefix --> UseaspActive: @useasp (capture the registration, replay the prefix)
    UseaspActive --> UseaspActive: weave and evaluate the statement
    UseaspPrefix --> Failed: marker with arguments, no registration, changed source
    UseaspActive --> Failed: second marker, changed source
```

The model checked every file of four statements (every combination of nine statement kinds), with and without a registration, with each kind of `mapexpr` and with each length of the source read ahead. The statement kinds include a statement that throws, a syntax error, a nested marker and an `include` of a child file. The checked properties:

- Statements before the marker are evaluated as they are, and statements after it are woven.
- The marker replays exactly the statements kept before it, and fails without a registration.
- A file read to its end had at most one valid marker, and every statement was passed on.
- `SOURCE_PATH` names the innermost open file and is restored on every exit path.

### Saving and restoring task-local values (`TaskLocalSlot`)

The `SOURCE_PATH` of a child file, and the value that `joinpoint_location` reads while an Advice generator runs, are saved with `task_local_save` and restored with `task_local_restore!`. Whether the key was present and its value are both restored, also when settings nest and when an exception leaves them. `joinpoint_location` returns a location only for the join point that the running generator received.

### Control-flow counters (`CFlowRuntime`)

`CFlow` and `CFlowBelow` read counters at run time. A condition with `propagate_tasks=false` uses a table per Task. A condition with `propagate_tasks=true` uses a scoped value, which child Tasks inherit. `capture_cflow_context` and `with_cflow_context` take that state and apply it on another Task.

In the model, Tasks run interleaved in any order: they enter join points, leave them normally or by an exception, create child Tasks, and capture and apply contexts. The checks covered about 23.5 million states for two Tasks nesting three deep, and about 105.8 million states for three Tasks nesting two deep. The checked properties:

- Leaving never finds the counter key missing (`KeyError`).
- A per-Task table holds, for each condition, the number of active entries of that Task, and never holds a count of 0.
- The scoped table equals the inherited table with the active entries added in order.
- A Task that has left every entry keeps nothing.
- The woven `CFlow` and `CFlowBelow` tests always agree with their meaning on the chain of active entries.

### Weave steps and diagnostics (`WeavePipeline`, `PreviewPlans`)

`weave` goes through fixed steps, from checking its input to checking the size of its output. A step that records a failure throws the exception it recorded. The handler of `weave` records `:internal_error` only when `recorded_last` is false, that is, for a failure no step recorded.

The model raised every kind of failure at every step. It then confirmed the following.

- The failing operation preserves every earlier record and appends one for the same exception object that escapes. This includes a previous invocation that recorded the same exception.
- The stage that `try_preview_weave` reports only moves forward.
- That stage is the documented one for a failure at any step.

The `W_RejectedThenLimited` trace has one match and two rejections before an output-limit record. `W_PriorException` covers a previous record for the same exception. Throwing a different object in `WeavePipeline_OtherThrown` violates `RecordOnce`. The Julia counterparts are in `test/diagnostics.jl`.

The status of a preview's plans changes as the table `PLAN_TRANSITIONS` says. Only `:planned` and `:applied` change, each at most once.

### State of generated code (`CompletionMonitor`, `ExecutionFallthrough`, `EmitRetry`)

The code that `emit` generates has state of its own.

- The AfterCompletion monitor starts in `COMPLETION_TRANSFERRED` and moves to `COMPLETION_RETURNED` on the body's value or to `COMPLETION_THREW` on an exception. For every combination of body outcome, phase (`:layer` or `:setup`), condition and throwing notifications, the model confirmed that the outcome is notified exactly once, as its own kind.
- The exit state of an execution join point (`EXECUTION_RETURNED`, `EXECUTION_NORMAL`, `EXECUTION_RAW`) records whether the original body left by `return`. AppendBack code runs only after a call in which the body reached its last statement. This was checked for up to three `proceed` calls with every combination of endings.
- `EmitRetry` counts generator invocations per original layer and Advice kind. When generation and Rewrite reject different layers, `W_RetriedTwice` reaches two actual retries. Discarding surviving generated values in `EmitRetry_NoSeeds` invokes a generator twice and violates `GeneratorsOnce`. The corresponding Julia test in `test/scope_bounded_calls.jl` checks the retained layer's counts and result. The model omits variable bindings within generated expressions.

### Copy cache (`WorldCache`)

`WorldStampedCache` stores the copy strategy for a syntax leaf with its world number. The model checks that the value returned for a key equals `Truth(session, world, key)` for its recorded session and world. Flipping the computed value violates `AnswerMatchesTruth`. Omitting the reset on package load lets a lookup return a value from another session and violates `NoStaleAnswer`.

The returned world must be at least the world at the start of the call. Another thread can define a method after the stamp check. In `W_WorldAdvanced`, a lookup checks an entry at world 1 and returns it after the world advances to 2.

## Three kinds of check

Each model's configuration file (`*.cfg`) states one expected result.

- **Holds**: TLC is expected to find no error.
- **Breaks**: one assumption or mechanism is removed, and the named property is expected to break. This shows what the assumption protects.
- **Reached**: an expression that negates a state is expected to break, that is, the state is actually reached. This shows that a property does not hold vacuously, without ever reaching the states that matter.

`formal/tla/check.sh` checks 29 configurations and reports 42 judgments. These include 21 reachability witnesses, each checked in its own TLC run. The runner fails on an empty or invalid witness list or when TLC reports a different violation name.

## What the checks found

- **Fixed defect**: the copy cache kept the entries and world number of the precompilation run in the package image. Right after loading, an entry stamped with world 45037 was present while the session was at world 39175. A session reaching world 45037 could have used an answer from the precompilation's method table. The stamp is now cleared at load.
- **Remaining gap**: when `Base.eval` fails for an unforeseen reason during a re-registration, the methods defined before the failure belong to the new registration, while the slot that `@useasp` reads keeps the previous one. The other registration properties still hold in this case.
- **Assumptions for users**: do not call `setupasp` for one module from several Tasks at once, and do not call `proceed` of one execution from several Tasks at once in Around code. For both, a model without the assumption shows the property breaking.
- **Properties the implementation relies on**: `CFlowBelow` is decided correctly because `add_cflow_entry!` registers an entry at most once per position. A failure is recorded once because a step that records it throws the same exception.
- **Changed behavior**: restoring `SOURCE_PATH` after a child file keeps a key whose value is `nothing` instead of deleting it.

## Limits

The TLA+ models abstract the implementation; they are not the Julia code itself. The correspondence is kept by making the state explicit as types and transition functions in the implementation and by testing them in `test/state_models.jl` and the existing tests; it is not proved. Each check is exhaustive within the bounds written in its configuration, such as the number of Tasks, the nesting depth and the number of statements, and larger cases are not explored. Lazily filled caches are not modeled.

## Running the checks

TLC needs Java 11 or later and `tla2tools.jar`. These checks used TLC 2.19 (`tla2tools.jar` of v1.7.4) on Eclipse Temurin 21. In `formal/tla/`, run:

```sh
TLC="java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC" ./check.sh
```

Configuration files given as arguments are checked alone. Logs go to `logs/` (change it with `LOGS`). The script exits 1 when a result differs from its expectation. On a 32-core machine the whole run takes about 40 minutes, most of it `CFlowRuntime_ThreeTasks` (about 32 minutes).

The tests of the explicit models in the implementation run from the repository root:

```sh
julia --startup-file=no --project=. test/run_group.jl registration-state
julia --startup-file=no --project=. test/run_group.jl tools
julia --startup-file=no --project=. test/run_group.jl call-execution
```
