# AspectWeaver formal model

This directory holds a Lean 4 formal model of AspectWeaver and the proofs
about it. It is a self-contained Lake project: library `AspectWeaver`, root
module `AspectWeaver.lean`, no external dependencies (no Mathlib).

## Toolchain

Pinned in `lean-toolchain`: Lean `v4.36.0` (stable release, Lake 5.0.0).
Install [elan](https://github.com/leanprover/elan); it fetches the pinned
toolchain automatically on first use inside this directory.

## Commands

Run these commands from this directory (`formal/lean/`):

```
lake build
lake exe trustcheck
lake exe trustcheck --fixtures TrustCheckFixtures
lake env lean AspectWeaver/Audit.lean
```

- `lake build` builds the `AspectWeaver` library; it must exit 0.
- `lake exe trustcheck` scans `AspectWeaver.lean` and `AspectWeaver/**/*.lean`
  (comments, string literals and character literals ignored) and exits 1 if it
  finds `sorry`, `admit`, `axiom`, `native_decide`, `unsafe` or `implemented_by`. It is a
  Lean program and calls no shell commands. The default scan covers 29 files. It
  fails if the root file or model directory is missing, or the directory contains
  no Lean source files. Given file arguments
  (`lake exe trustcheck FILE...`), it scans those files instead.
- `lake exe trustcheck --fixtures TrustCheckFixtures` runs the lexer on 16 fixtures
  of `TrustCheckFixtures/` and compares the violation count and line numbers with
  the expectation in `TrustCheckFixtures/manifest.txt`; it exits 1 if any fixture
  disagrees. The fixtures are not part of the `AspectWeaver` library and are not
  built by `lake build`.

The lexer skips line comments, nested block comments, ordinary strings with
escapes, raw strings (`r"…"`, `r#"…"#`, ending only at `"` followed by the same
number of `#`) and character literals (`'a'`, `'"'`, `'\''`, `'\\'`, `'\x41'`),
and tells a character literal from a trailing apostrophe (`h'`, `x''`). It is not
a full Lean lexer. Known limit: an interpolated string `s!"…{e}…"` is ignored as a
whole, so a forbidden word inside an embedded term `{e}` is not found.

Build output goes to `.lake/`, which is git-ignored.

## Audit

The normal build checks the 56 listed theorems using Lean's environment. Each
target must resolve to a unique theorem. Its transitive axiom dependencies must
be a subset of `propext`, `Classical.choice` and `Quot.sound`. The audit imports
`AspectWeaver`, the public root, and examines declarations directly in
`AspectWeaver.Statements`. After opening the binders it checks whether the
result is `Prop`. A listed theorem must prove the proposition or its entire
family, with independently quantified indices and universes. A proof for one
input does not cover the family. The two named auxiliary relations
`OperandPrefix` and `CallerLocalsAt` are excluded.
`lake env lean AspectWeaver/Audit.lean` reruns the check and prints every target
with its dependencies. This also detects an untrusted proof reached through an
intermediate lemma.

## Statement index

Every statement of `AspectWeaver/Statements/` is proved by a theorem of the same name
(`theorem X : Statements.X`) in namespace `AspectWeaver.Proofs`, except the Precedence
theorems, which are in `AspectWeaver.Proofs.Precedence`. Proof files are under
`AspectWeaver/Proofs/`.
`AspectWeaver/Audit.lean` prints the axioms of every theorem listed here.

| Theorem | Proof file | Invariant or role |
| --- | --- | --- |
| `weave_correct` | `Headline.lean` | Headline: for a well-formed program and configuration with a valid precedence, woven and reference runs agree on outcome, trace and final globals |
| `weave_error_iff` | `Headline.lean` | `weave` fails exactly when the precedence is invalid |
| `weave_transfer` | `Headline.lean` | Every property of all terminating reference runs holds for the woven program |
| `woven_precedence_nesting` | `Corollaries.lean` | `precedence=[:A => :B]` makes A's layer wrap B's |
| `woven_completion_paths` | `Corollaries.lean` | Execution runs AfterReturning, AfterThrowing and After on their paths, including `return` |
| `woven_argument_monitoring` | `Corollaries.lean` | Call argument evaluation is inside exit-Advice exception monitoring |
| `woven_cflow_recursion` | `Corollaries.lean` | `CFlow` is decided per layer at run time, in recursion |
| `occs_docOrder` | `Pointcut.lean` | Occurrences of the original syntax in strict document order |
| `select_docOrder` | `Pointcut.lean` | A composite Pointcut selects once per join point, in document order |
| `select_or_mem` | `Pointcut.lean` | `a | b` selects what either selects |
| `select_and_mem` | `Pointcut.lean` | `a & b` selects what both select |
| `select_except_mem` | `Pointcut.lean` | `Except` is a static set difference |
| `select_or_comm` | `Pointcut.lean` | Union is commutative |
| `select_or_assoc` | `Pointcut.lean` | Union is associative |
| `select_and_comm` | `Pointcut.lean` | Intersection is commutative |
| `select_and_assoc` | `Pointcut.lean` | Intersection is associative |
| `select_and_or_distrib` | `Pointcut.lean` | Intersection distributes over union |
| `guard_or_and_eval` | `Pointcut.lean` | Static reduction keeps the Boolean meaning of runtime conditions |
| `within_strict` | `Pointcut.lean` | `Within(scope)` selects strictly inside `scope` |
| `static_guard_exact` | `Pointcut.lean` | Without runtime conditions selection is decided at weave time |
| `order_ok_iff` | `Precedence.lean` | Precedence is valid exactly when names are distinct and known and some permutation satisfies every constraint |
| `order_perm` | `Precedence.lean` | Every registered Aspect takes part in the order |
| `order_respects` | `Precedence.lean` | `precedence=[:A => :B]` gives A precedence over B |
| `order_lex_least` | `Precedence.lean` | The order is the lexicographically least valid permutation |
| `order_nil` | `Precedence.lean` | Without constraints the first registration is highest |
| `order_dup` | `Precedence.lean` | Repeating a constraint is allowed |
| `layersAt_sublist` | `Precedence.lean` | Matching Aspects are layered in the resolved order, highest outermost |
| `base_fuel_mono` | `Fuel.lean` | Infrastructure: base results are stable under more fuel |
| `ref_fuel_mono` | `Fuel.lean` | Infrastructure: reference results are stable under more fuel |
| `weave_nil` | `Layers.lean` | With no Aspects `weave` returns its input |
| `weave_unmatched` | `Layers.lean` | Unselected positions keep their code |
| `ref_before_order` | `Layers.lean` | Before runs before the lower layers of its layer |
| `ref_around_skip` | `Layers.lean` | An Around that never calls `proceed` skips the lower layers |
| `ref_framed_setup_first` | `Layers.lean` | Successful complete frame setup evaluates the original operand list with the same fuel, values and state before entering the layers |
| `ref_unframed_before_first` | `Layers.lean` | An unconditional outer Before of an unframed call runs before lower layers and native evaluation |
| `ref_exec_proceed_rebinds` | `Layers.lean` | Execution `proceed(args)` rebinds without re-dispatch |
| `weave_correct_BA` | `Layers.lean` | Weave correctness for Before and Around configurations |
| `ref_nil_equiv_base` | `Layers.lean` | With no Aspects the reference semantics is the base semantics |
| `finish_normal` | `Completion.lean` | Normal exit runs AfterReturning then After |
| `finish_target_throws` | `Completion.lean` | A failure runs AfterThrowing then After and keeps the exception |
| `finish_ar_throws` | `Completion.lean` | A failing AfterReturning runs AfterThrowing then After |
| `finish_at_throws` | `Completion.lean` | A failing AfterThrowing runs After |
| `finish_after_throws` | `Completion.lean` | A failing After takes precedence |
| `finish_ret` | `Completion.lean` | A `return` leaving a layer runs After, not AfterThrowing |
| `ref_exec_return_normal` | `Completion.lean` | An explicit `return` in an execution body is a normal return |
| `ref_setup_failure` | `Completion.lean` | A callee or argument failure is observed by exit Advice, inner first |
| `ref_exit_inner_first` | `Completion.lean` | Exit Advice of inner layers runs first |
| `ref_call_caller_locals` | `Completion.lean` | A terminating call preserves initial locals if operands are skipped, or retains the locals of the actual evaluated prefix, including its stopping operand |
| `weave_correct_exit` | `Completion.lean` | Weave correctness without runtime conditions, with exit Advice |
| `ref_cflow_recursion` | `Dynamic.lean` | `CFlow` includes and `CFlowBelow` excludes the entry, in recursion |
| `ref_guard_false_skips` | `Dynamic.lean` | A false runtime condition skips the whole layer |
| `ref_guard_current_args` | `Dynamic.lean` | Lower conditions see arguments replaced by `proceed` |
| `weave_cflow_restored` | `Dynamic.lean` | Woven runs restore the cflow counters on every exit |
| `weave_correct_from` | `Dynamic.lean` | Weave correctness for every well-formed configuration, from any initial globals |
| `countdown_sub` | `Dynamic.lean` | Subtracting one from a positive natural successor gives its predecessor |
| `Examples.countdown_fitsInt64` | `Statements/Examples.lean` | A natural countdown input fits signed 64 bits exactly up to 9223372036854775807 |

## Model

- `Syntax.lean`: the core calculus (values, variables, `let`, assignment,
  sequencing, conditionals, primitives, calls by name to top-level functions,
  `return`, `throw`, `try`/`catch`, `try`/`finally`, `emit` for the trace,
  `proceed`, control-flow counters).
- `Base.lean`: the base semantics, a definitional interpreter with fuel that
  returns an outcome (value, exception, `return`, out of fuel) and a state with
  the trace.
- `Pointcut.lean`, `Precedence.lean`, `Aspect.lean`: join point occurrences,
  Pointcuts with their runtime conditions, precedence order, Advice, layers and
  well-formedness.
- `Reference.lean`: the reference semantics, which interprets a program under a
  list of Aspects directly.
- `Weave.lean`: `weave` as a program transformation.
- `Statements/`: every theorem of the model as a named `Prop`.
- `Sanity.lean`: concrete cases, checked by the kernel, on which the reference
  semantics and the woven program agree with the expectations of the Julia tests.
- `Conformance.lean`: the conformance scenarios C01 to C40 (see below).

The headline statement (`Statements.weave_correct`): for a well-formed program and
Aspect list with a valid precedence, running `weave` output under the base
semantics gives the same outcome, trace and final globals as the reference
semantics, for every terminating run. Results are compared on terminating runs
because the woven program needs more fuel than the reference run.

## Conformance scenarios

The 40 scenarios compare small source programs in `test/model_conformance.jl`
(test group `call-execution`) with the reference and woven interpreters in
`AspectWeaver/Conformance.lean`. Each `cNN` theorem fixes the expected
observations and is checked during `lake build` with `decide +kernel`. C07
checks weave-time rejection. For terminating programs, `agree` compares result
and trace. `agreeGlobal` also compares a named global. Removing the assignment
from C23 or C24 leaves the result and trace unchanged and fails only the global
comparison. C33–C36 expose a caller local at exit. Julia reads that local
through a closure. The Lean program saves it in `seen` when leaving the scope.
The Julia checks distinguish `Bool` from `Int` in results, event entries and
observed globals. C37–C39 compare 18 operator inputs on Julia 1.10.12 and
1.13.1, including the exit Advice trace for every result and dispatch failure.

| ID | Covers | Area of the proof |
| --- | --- | --- |
| C01 | Union selects what either side selects | Pointcut composition |
| C02 | `Within` selects only inside its scope | Pointcut composition |
| C03 | `Except` is a set difference | Pointcut composition |
| C04 | A join point selected twice by a composite runs its Advice once | Pointcut composition |
| C05 | First registration has the highest precedence | Precedence |
| C06 | `precedence=[:a => :b]` overrides registration order | Precedence |
| C07 | A cyclic constraint is rejected | Precedence |
| C08 | Around without `proceed` skips the lower layers | Nested Around |
| C09 | `proceed` once runs each layer once | Nested Around |
| C10 | `proceed` twice runs lower layers and their callbacks twice | Nested Around |
| C11 | Call operands are evaluated once, with `proceed` twice | Single evaluation of arguments |
| C12 | Normal exit: AfterReturning, then After | Completion Advice |
| C13 | Failure: AfterThrowing, then After, exception kept | Completion Advice |
| C14 | Explicit `return` is a normal exit | Completion Advice |
| C15 | Failing AfterReturning reaches AfterThrowing, then After | Completion Advice |
| C16 | Failing AfterThrowing still runs After; its exception leaves | Completion Advice |
| C17 | Failing After takes precedence | Completion Advice |
| C18 | `RuntimeArgs` decided on each entry | Runtime conditions |
| C19 | `RuntimeIf` calls the predicate with the arguments | Runtime conditions |
| C20 | `CFlow` includes the entry, in recursion | Runtime conditions |
| C21 | `CFlowBelow` excludes the entry, in recursion | Runtime conditions |
| C22 | `RuntimeIf` decided again on the arguments replaced by an outer `proceed` | Runtime conditions |
| C23 | A global written before a normal exit keeps its final value | Final globals |
| C24 | A global written before an exception keeps its final value | Final globals |
| C25 | Typed numeric promotion, equality and failed negation | Scalar values |
| C26 | Signed 64-bit overflow and underflow | Scalar values |
| C27 | Error class or user string through catch, monitoring and rethrow | Scalar values |
| C28 | Int guard excludes Bool | Scalar values |
| C29 | Early or late unresolved name prevents replacing Around | Call setup |
| C30 | Bound wrong arity with skip or proceed | Call setup |
| C31 | Source + selected once through guards and repeated proceed | Source calls |
| C32 | Source > preserves left-to-right effects | Source calls |
| C33 | Unframed Before changes the global read by the operand | Caller locals |
| C34 | Framed operands precede Before | Caller locals |
| C35 | Local write survives a later operand failure | Caller locals |
| C36 | Throwing unframed Before skips operands | Caller locals |
| C37 | Unary signs promote Bool and preserve 64-bit wraparound | Source operators |
| C38 | A variadic sum selects one source call | Source operators |
| C39 | All operands run before a dispatch failure | Source operators |
| C40 | Two caught missing calls use the lookup order at their own source sites | Call setup |

## Correspondence

Each Lean concept, the Julia source file and the user page that define the same
concept, and the scenarios that exercise it. Julia files are under `src/weaving/`;
user pages are under `docs/src/en/` (Japanese: `docs/src/ja/`).

| Lean | Julia source | User page | Scenarios |
| --- | --- | --- | --- |
| `Occ`, `occs` (join point occurrences, document order) | `joinpoint/`, `pipeline/weaver.jl` | `pointcuts.md` | C01 to C04 |
| `Pointcut`, `SPointcut`, `select` (`call`, `exec`, `or`, `and`, `except`, `within`) | `pointcut/pointcut.jl`, `pointcut/algebra.jl`, `pointcut/callfunction.jl`, `pointcut/execfunction.jl` | `pointcuts.md` | C01 to C04 |
| `RCond.cflow`, `RCond.cflowBelow`, `cfEnter`, `cfExit` | `pointcut/dynamic.jl`, `pipeline/cflow_state.jl` | `pointcuts.md` | C20, C21 |
| `RCond.args`, `RCond.test` | `pointcut/dynamic.jl` | `pointcuts.md` | C18, C19, C22 |
| `Aspect`, `Config`, `Layer` | `aspect.jl`, `api/setupasp.jl` | `advices.md` | C05 to C11 |
| `precOrder`, `Config.order` (precedence) | `aspect.jl` (`aspect_order`) | `advices.md` | C05 to C07 |
| `Advice.before`, `Advice.afterReturning`, `Advice.afterThrowing`, `Advice.after` | `advice/advice.jl`, `pipeline/emit.jl` | `advices.md`, `control-flow.md` | C05, C08, C10, C12 to C17 |
| `Advice.around`, `Expr.proceed` | `advice/advicearound.jl`, `advice/runtimearound.jl` | `advices.md` | C05, C08 to C11, C22 |
| `weave`, `wovenRun` (the program transformation) | `api/weave.jl`, `pipeline/weaver.jl`, `pipeline/emit.jl` | `weave.md` | C01 to C40 |
| `refRun` (reference semantics) | the observable behavior of `weave` output | `control-flow.md` | C01 to C40 |

## Omissions

The model leaves out the following parts of AspectWeaver.

- Introductions: they add definitions, not Advice behavior.
- The XML and XPath representation of Pointcuts: selection is modeled directly on
  the syntax tree.
- `to_dsl`, `parse_pointcut` and the string form of Pointcuts: serialization only.
- Broadcast calls and fused expressions: not in the calculus.
- Macros, `@generated` functions and macro-call join points: the calculus has no
  macros.
- Keyword and splat arguments: calls take a fixed list of positional arguments.
- `Tools` (preview, inspection, diagnostics APIs): not part of weaving behavior.
- Performance and generated code size: not semantic.
- Registration lifetime and isolation of generators and entry points: the model
  has no registration state.
- Assignment, update-assignment, reference, `for`, generator, module and struct
  join points: Around does not apply to them, and their evaluation-order rules
  concern containers the calculus does not have.
- `@AdviceRewrite`, `@AdviceAppendFront`, `@AdviceAppendBack` and
  `@AdviceAfterCompletion`: AST replacement and completion events are outside the
  modeled Advice kinds.
- `RuntimeTarget`, `NamePrefix`, `Tagged`, `ModulePath`, `WithinModule`,
  `InSourceFile`, `AtSource`, `HasKeyword`, `HasWhereUpperBound`, `ReferenceKind`
  and argument signature conditions: they need syntax or source information the
  model does not have.
- Tasks, `propagate_tasks=true` and `CFlowContext`: the model is single-threaded.
  The TLA+ models in [`../tla/`](../tla/README.md) check these, registration lifetime and
  the other state protocols of the implementation by model checking.
- Return type annotations and conversion, default arguments, argument
  destructuring and `where` parameters: the calculus has no types or signatures.
- Diagnostics, strict mode, `selected_count` and `applied_count`, `call_scope`
  rejection and the output size limit: the model has no unsupported syntax, so
  every selected occurrence is woven.
- Positions with several join points (pipes): each position holds at most one
  join point, so walk order and join point number order coincide.
- Generator side effects, generator call counts and generator failures:
  generators are pure functions.
- Generated exceptions are projected to an error class. User-thrown strings keep
  their value. Fields, object identity and backtraces are outside the model.
- The conformance scenarios sample the correspondence with Julia on specific inputs.

- "`weave` does not mutate its input" holds by construction: Lean values are
  immutable and `weave` is a function.

## Simplifications

- A named positional call uses one fixed declaration per name, with dispatch by
  arity. In a framed call, a missing name fails before the layers. A bound name
  can enter replacing Around even if proceeding would raise `MethodError`.
  On Julia 1.10.12 an uncaptured global with effectful operands uses late lookup.
  A captured local example and inert literals use early lookup. On 1.13.1 these
  cases use early lookup. The model author labels each source call with a
  `LookupSite` (`ordinary` or `captured`) from the Julia source. The model
  uses that label together with the version's `Prog.timing`. The base,
  reference and woven executions preserve the site.
  General callee expressions, mutable callable bindings and full Julia method
  selection are outside this representation.
- Source calls to `+`, `-`, `<`, `<=`, `>`, `>=`, `==` and `!` preserve spelling,
  arity and operand order. Generated guards and continuation code are internal.
- Arithmetic on representable inputs wraps to signed 64 bits. Wider integer
  inputs and unbounded natural recursion depths belong to the mathematical model.
  The Julia countdown has initial values from 0 through 9223372036854775807.
- Advice code runs with fresh locals and cannot read or write the caller's local
  variables (Julia callbacks are closures that can).
- Assigning to a name without a local binding writes a global; Julia's rules for
  implicit local variables are not modeled.
- `proceed` with a different number of arguments raises an error at calls too
  (Julia allows any argument tuple for calls).
- Argument information is passed as positional parameters, not as typed tuples,
  and `refs` is not modeled; unknown information is `unit`.
- `RuntimeArgs` matches the value kinds unit, Boolean, integer and string.
