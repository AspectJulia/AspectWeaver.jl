import AspectWeaver.Proofs.Headline

/-!
# Proofs: corollaries of the headline theorem

Each `woven_*` statement fixes the trace of a woven program family. It is proved on
the reference semantics, by evaluation or by a theorem of `Proofs.Dynamic`, and moved to the woven
program by `weave_correct`, after checking that the program and the configuration are
well formed and that the precedence is valid.
-/

namespace AspectWeaver.Proofs

open AspectWeaver AspectWeaver.Examples

/-! ### Moving a reference result to the woven program -/

theorem view_of_map {r : Option Obs} {x : Outcome × List Val} (h : r.map Obs.view = some x) :
    ∃ o, r = some o ∧ o.view = x := by
  cases r with
  | none => cases h
  | some o => exact ⟨o, rfl, Option.some.inj h⟩

/-- A terminating reference run with view `x` gives a terminating woven run with view `x`. -/
theorem woven_of_ref {cfg : Config} {p : Prog} {x : Outcome × List Val}
    (hp : WFProg p) (hc : WFConfig cfg) (ho : ∃ ord, cfg.order = .ok ord)
    (h : ∃ n o, refRun cfg p n = some o ∧ o.view = x) :
    ∃ n o, wovenRun cfg p n = some o ∧ o.view = x := by
  obtain ⟨ord, ho⟩ := ho
  obtain ⟨n, o, hr, hv⟩ := h
  obtain ⟨m, hm⟩ := (weave_correct cfg p ord hp hc ho o).1 ⟨n, hr⟩
  exact ⟨m, o, hm, hv⟩

theorem woven_of_ref_map {cfg : Config} {p : Prog} {x : Outcome × List Val} (n : Nat)
    (hp : WFProg p) (hc : WFConfig cfg) (ho : ∃ ord, cfg.order = .ok ord)
    (h : (refRun cfg p n).map Obs.view = some x) :
    ∃ n o, wovenRun cfg p n = some o ∧ o.view = x :=
  woven_of_ref hp hc ho (⟨n, view_of_map h⟩)

/-! ### Well-formedness of the example families -/

theorem cflowTable_unique {l : List (Nat × SPointcut)} (hl : l.length ≤ 1) :
    ∀ i e e', (i, e) ∈ l → (i, e') ∈ l → e = e' := by
  intro i e e' h1 h2
  match l, hl with
  | [x], _ =>
    simp only [List.mem_singleton] at h1 h2
    rw [← h2] at h1
    exact (Prod.mk.inj h1).2

theorem wf_workProg (v : Int) : WFProg (workProg v) := by
  refine ⟨?_, by simp [workProg, fn], rfl⟩
  intro d hd
  simp only [workProg, List.mem_singleton] at hd
  subst hd
  exact ⟨rfl, by simp [fn], by simp [fn], rfl⟩

theorem wf_bodyProg_throw (e : Val) : WFProg (bodyProg (.throw (.lit e))) := by
  refine ⟨?_, by simp [bodyProg, fn], rfl⟩
  intro d hd
  simp only [bodyProg, List.mem_singleton] at hd
  subst hd
  exact ⟨rfl, by simp [fn], by simp [fn], rfl⟩

theorem wf_bodyProg_ret (v : Val) : WFProg (bodyProg (.seq (.ret (.lit v)) (.lit .unit))) := by
  refine ⟨?_, by simp [bodyProg, fn], rfl⟩
  intro d hd
  simp only [bodyProg, List.mem_singleton] at hd
  subst hd
  exact ⟨rfl, by simp [fn], by simp [fn], rfl⟩

theorem wf_originProg (e : Val) : WFProg (originProg e) := by
  refine ⟨?_, by simp [originProg, fn, u], rfl⟩
  intro d hd
  simp only [originProg, List.mem_cons, List.not_mem_nil, or_false] at hd
  rcases hd with rfl | rfl
  · exact ⟨rfl, by simp [fn], by simp [fn], rfl⟩
  · exact ⟨rfl, by simp [fn, u, Name.isUser], by simp [fn, u], rfl⟩

theorem wf_recursionProg (k : Nat) : WFProg (recursionProg k) := by
  refine ⟨?_, by simp [recursionProg, fn], rfl⟩
  intro d hd
  simp only [recursionProg, List.mem_singleton] at hd
  subst hd
  exact ⟨rfl, by simp [fn, u, Name.isUser], by simp [fn, u], rfl⟩

theorem wf_nestConfig : WFConfig ⟨[labeledAspect "b", labeledAspect "a"], [("a", "b")]⟩ := by
  refine ⟨?_, cflowTable_unique (by decide)⟩
  intro a ha
  simp only [List.mem_cons, List.not_mem_nil, or_false] at ha
  rcases ha with rfl | rfl <;>
    exact ⟨fun _ => rfl, fun _ => rfl, fun _ => rfl, fun _ => rfl, fun _ => rfl⟩

theorem wf_exitConfig : WFConfig exitConfig := by
  refine ⟨?_, cflowTable_unique (by decide)⟩
  intro a ha
  simp only [exitConfig, List.mem_singleton] at ha
  subst ha
  exact ⟨trivial, trivial, fun _ => rfl, fun _ => rfl, fun _ => rfl⟩

theorem wf_monitorConfig (b : Bool) : WFConfig (monitorConfig b) := by
  refine ⟨?_, cflowTable_unique (by cases b <;> decide)⟩
  intro a ha
  simp only [monitorConfig, List.mem_singleton] at ha
  subst ha
  exact ⟨trivial, trivial, trivial, fun _ => rfl, fun _ => rfl⟩

theorem wf_cflowConfig : WFConfig (cflowConfig (.cflow 0 (.exec (some "f")))) := by
  refine ⟨?_, cflowTable_unique (by decide)⟩
  intro a ha
  simp only [cflowConfig, List.mem_singleton] at ha
  subst ha
  exact ⟨fun _ => rfl, trivial, trivial, trivial, trivial⟩

/-! ### Reference runs of the example families -/

set_option maxHeartbeats 4000000 in
theorem ref_nesting (v : Int) :
    (refRun ⟨[labeledAspect "b", labeledAspect "a"], [("a", "b")]⟩ (workProg v) 40).map
      Obs.view = some (.val (.int v), nestTrace ["a", "b"]) := by
  rfl

theorem ref_completion_throw (e : Val) :
    (refRun exitConfig (bodyProg (.throw (.lit e))) 40).map Obs.view =
      some (.exn e, [e, s "after"]) := by
  rfl

theorem ref_completion_ret (v : Val) :
    (refRun exitConfig (bodyProg (.seq (.ret (.lit v)) (.lit .unit))) 40).map Obs.view =
      some (.val v, [v, s "after"]) := by
  rfl

theorem ref_monitoring (e : Val) (b : Bool) :
    (refRun (monitorConfig b) (originProg e) 40).map Obs.view =
      some (.exn e, [s "origin", e, s "after"]) := by
  cases b <;> rfl

/-! ### The corollaries -/

/-- Invariant: "`precedence=[:A => :B]`
makes Aspect A take precedence over B, and A's layer wraps B's layer." -/
theorem woven_precedence_nesting : Statements.woven_precedence_nesting := by
  intro v
  exact woven_of_ref_map 40 (wf_workProg v) wf_nestConfig ⟨_, rfl⟩ (ref_nesting v)

/-- Invariant: "An execution runs
AfterReturning on normal exit and AfterThrowing on an exception, runs After on both
paths, and keeps `return`, `finally` and rethrow at the function boundary." -/
theorem woven_completion_paths : Statements.woven_completion_paths := by
  intro e v
  exact ⟨woven_of_ref_map 40 (wf_bodyProg_throw e) wf_exitConfig ⟨_, rfl⟩
      (ref_completion_throw e),
    woven_of_ref_map 40 (wf_bodyProg_ret v) wf_exitConfig ⟨_, rfl⟩ (ref_completion_ret v)⟩

/-- Invariant: "The evaluation of the callee
and arguments of a call is also inside the exception monitoring of exit Advice." -/
theorem woven_argument_monitoring : Statements.woven_argument_monitoring := by
  intro e b
  exact woven_of_ref_map 40 (wf_originProg e) (wf_monitorConfig b) ⟨_, rfl⟩
    (ref_monitoring e b)

/-- Invariant: "Dynamic conditions (`CFlow`,
`CFlowBelow`, `RuntimeArgs`, `RuntimeIf`) are decided at run time for each statically
selected layer, and the cflow state is restored by `finally`." -/
theorem woven_cflow_recursion : Statements.woven_cflow_recursion := by
  intro k
  exact woven_of_ref (wf_recursionProg k) wf_cflowConfig ⟨_, rfl⟩ (ref_cflow_recursion k).1

end AspectWeaver.Proofs
