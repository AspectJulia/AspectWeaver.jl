import AspectWeaver.Reference
import AspectWeaver.Weave
import AspectWeaver.Statements.Examples

/-!
# Statements: runtime conditions

Each statement is a `Prop` definition; its proof is given separately under the
same name.
-/

namespace AspectWeaver.Statements

open AspectWeaver AspectWeaver.Examples

/-- Invariant: a condition is decided per Aspect layer, each time that layer is
entered; when it is false, all Advice of that layer is skipped and control continues
inward (docs: pointcuts.md, "Runtime conditions"). -/
def ref_guard_false_skips : Prop :=
  ∀ (E : REnv) (fr : Frame) (σ σ1 : St) (l : Layer) (ls : List Layer) (t : Target)
    (vs : List Val),
    (∃ n, evalGuard E n fr σ l.guard vs = (.inl false, σ1)) →
      FuelEq (fun n => runLayers E n fr σ (l :: ls) t vs)
        (fun n => runLayers E n fr σ1 ls t vs)

/-- Invariant: if an outer `proceed` replaced the arguments, the conditions of the lower
layers are decided on the replaced values (docs: pointcuts.md, "Runtime conditions"). -/
def ref_guard_current_args : Prop :=
  ∀ (E : REnv) (s : List Occ) (fr : Frame) (σ : St) (l : Layer) (ls : List Layer)
    (t : Target) (vs vs' : List Val),
    FuelEq
      (fun n => evalR E n ⟨none, s, some (⟨l :: ls, t, fr⟩, vs)⟩ σ
        (.proceed (some (vs'.map .lit))))
      (fun n => if vs'.length = fr.occ.argc then runLayers E n fr σ (l :: ls) t vs'
        else (.exn arityError, σ))

/-- Invariant: `CFlow(entry)` holds while an occurrence selected by `entry` is executing,
including `entry` itself; `CFlowBelow` excludes the entry itself; a call entry is a
different join point from the execution it reaches (docs: pointcuts.md, "Runtime
conditions"; test/cflow.jl, "CFlow includes and CFlowBelow excludes the entry"). -/
def ref_cflow_recursion : Prop :=
  ∀ k : Nat,
    (∃ n o, refRun (cflowConfig (.cflow 0 (.exec (some "f")))) (recursionProg k) n = some o ∧
      o.view = (.val .unit, countdown k)) ∧
    (∃ n o, refRun (cflowConfig (.cflowBelow 0 (.exec (some "f")))) (recursionProg k) n =
        some o ∧ o.view = (.val .unit, (countdown k).drop 1)) ∧
    (∃ n o, refRun (cflowConfig (.cflowBelow 0 (.call (some "f") none))) (recursionProg k) n =
        some o ∧ o.view = (.val .unit, countdown k))

/-- Invariant: cflow state is restored by `finally` after a normal exit, a `return` or
an exception (docs: pointcuts.md, "Runtime conditions"). Every terminating run of a
woven program ends with the counters it started with. -/
def weave_cflow_restored : Prop :=
  ∀ (cfg : Config) (p q : Prog),
    WFProg p → WFConfig cfg → weave cfg p = .ok q →
      ∀ (n : Nat) (σ : St), (eval q n σ q.main).1 ≠ .oof → (eval q n σ q.main).2.cflow = σ.cflow

/-- Invariant: dynamic conditions are decided per layer at run time and cflow state is
kept by counters restored on every exit (docs: pointcuts.md, "Runtime conditions").
The weave preserves the reference semantics for every well-formed configuration, from
any initial globals. -/
def weave_correct_from : Prop :=
  ∀ (cfg : Config) (p : Prog) (ord : List Nat) (g : Name → Option Val),
    WFProg p → WFConfig cfg → cfg.order = .ok ord →
      ObsEquiv (refRunFrom cfg p g) (wovenRunFrom cfg p g)

end AspectWeaver.Statements
