import AspectWeaver.Proofs.Fuel
import AspectWeaver.Proofs.RefCflow

/-!
# Simulation between the reference semantics and the woven program

This module holds the single simulation argument behind `weave_correct_BA`,
`weave_correct_exit`, `weave_correct_from` and `weave_correct`. It is written once
and extended in place, by removing one hypothesis at each step:

1. Before and Around layers. Content: fuel monotonicity of both semantics
   (`Proofs.Fuel`); lookup of the helpers `aux pos j role` in the woven program (`AuxAt`,
   `wFuns_aux`, `wE_aux`, `wovenProg_nodup`); the relation between
   `runLayers E n fr σ ls t vs` and a call of the continuation `K_j` (`FLs`/`BLs`);
   `proceed` against the defunctionalized continuation (`PrRel`); unframed calls against
   `unframedCode` (`FU`/`BU`); executions against the moved body `aux pos 0 body`
   (`TgtOK`, `FT`/`BT`).
2. Exit Advice. `NoExitAdvice` is no longer a hypothesis of `Setting`
   or `setting_weave`; see extension A.
3. Runtime conditions. `NoRuntimeCond` is no longer a hypothesis of
   `Setting` or `setting_weave`; see extension B. `weave_correct_from`
   (`Proofs.Dynamic`) is the instance for any initial globals.

**Abstract setting.** The simulation is proved once for any reference environment `E`,
weave environment `W` and woven program `q` that satisfy `Setting E W q`: the same layers
and control-flow entries on both sides, entries without duplicates, well-formed Advice in
every layer, and each program function `f` of `E.prog` found in `q` as its woven version
with its helpers (`InQ`). `setting_weave` shows that `wovenProg cfg p ord` (the output of
`weave`, `weave_eq`) satisfies it under `WFProg` and `WFConfig`.

**Invariant.** A woven state `σw` corresponds to the reference state `strip σw`, which
drops the locals named by `Name.gen` (operand temporaries, the entered flag of framed
calls, and the value and exception bound around exit Advice calls); helper bodies run
in their own frames on `Name.arg` parameters. Along the run the two states have equal
globals, trace and counters (`SameHeap`), and the woven locals list differs from the
reference one only by those temporaries (`LocRel`, equal values at program names).
Reference contexts and woven code are related through `Mode`: program code at `π` runs as
`wE W π e`, Advice code as `tr`, with the reference continuation `some (k, vs)` matched
by a helper `K_j` of the same frame whose `proceed` arguments are bound in the state
(`PrRel`, `ArgsP`).

**Outcomes.** The forward (`fwd_all`, induction on reference fuel) and backward
(`bwd_all`, induction on woven fuel) directions relate every outcome except running out
of fuel: values, exceptions and `ret` alike. `simulation` states the result for program
code from a state without temporaries and with all counters at zero.

**Extension A (exit Advice).** `LayerOK` no longer contains `NoExitA`.
`layerCode_eq` splits the woven layer into `afW (atW (befW (arW inner)))`, and
`umWrap_cons` splits the operand-failure monitor into the same `atW`/`afW` guarded by the
entered flag (`guardW`). Each wrapper is related to one step of `finish` (`fin1`, `fin2`,
`fin3`): forwards by `fwd_arW`/`fwd_atW`/`fwd_afW` from the Advice-call simulation
`AdvF` (built from `FA` by `exitF_of_FA`), backwards by `bwd_arW`/`bwd_atW`/`bwd_afW` from
`AdvB` (built from `BA` by `exitB_of_BA`), with fuel-indexed reference results that are
eventually constant (`Evt`). `runLayers_cons_fin` and `runU_cons_fin` unfold a layer of
the reference into `finish` around `layerStep`/`uStep`; `fwd_ls`, `bwd_ls`, `fwd_u`,
`bwd_u_aux` use them. Operand failures of framed calls use `fwd_umWrap_false`,
`bwd_umWrap` against `unresolvedR` (`rv_call_framed_evt`), and `fwd_umWrap_true` (the
flag is set once the operands are bound). The lemmas `finish_noExit`, `layerCode_noExit`,
`umWrap_noExit`, `unresolvedR_noExit`, `rvls_cons_*`, `rvu_*`, `runLayers_cons_tt`,
`runU_cons` and `rv_call_framed_nv` remain true for layers without exit Advice but the
simulation no longer uses them.

**Extension B (runtime conditions and control-flow state).** The reference
ignores the counters (`ref_setCf` in `Proofs.RefCflow`: every reference function commutes
with replacing `cflow`), and the woven program keeps them balanced (`Proofs.Balance`).
The simulation relates them by `CfOK W s σ`: each counter `cflow id` equals the number of
activations on the reference stack `s` whose entries contain `id` (`cnt`). `CfOK` replaces
the former empty-stack hypotheses of `FE`/`FL`/`FT`/`FLs`/`FU`/`FA` and their backward
versions, `FrOK` relates a frame to its pushed occurrence, and `PrRel` carries the stack of
the continuation's frame. A runtime guard is matched against its code by `fwd_guard` and
`bwd_guard` (`guardCode` against `evalGuard`, `CFlow` and `CFlowBelow` read as counter
tests). A framed call or a program function with entries runs `K_0` inside `cfWrap`; the
reference frame pushes the occurrence, and `cfok_enter` with `ref_setCf` (`rvls_setCf`)
moves between the counters before and after the entry (`ev_cfWrap`, `inv_cfWrap`).
`runLayers` unfolds through `evalGuard` and `runLayer_fin`, and the Advice runners of
`exitF_of_FA`/`exitB_of_BA`, `evt_layerStep_*`/`evt_uStep_*` and `unresolvedR` use the
stack of the frame or context.
-/

namespace AspectWeaver.Proofs

open AspectWeaver

/-! ## Big-step views of the fuel-indexed interpreters -/

/-- Base evaluation of `e` from `σ` terminates with `r`. -/
def Ev (p : Prog) (σ : St) (e : Expr) (r : Outcome × St) : Prop :=
  r.1 ≠ .oof ∧ ∃ n, eval p n σ e = r

def EvL (p : Prog) (σ : St) (es : List Expr) (r : (List Val ⊕ Outcome) × St) : Prop :=
  r.1 ≠ .inr .oof ∧ ∃ n, evalList p n σ es = r

def EvC (p : Prog) (σ : St) (f : FName) (vs : List Val) (r : Outcome × St) : Prop :=
  r.1 ≠ .oof ∧ ∃ n, callFun p n σ f vs = r

theorem Ev.get {p σ e r} (h : Ev p σ e r) : ∃ n, ∀ m, n ≤ m → eval p m σ e = r := by
  obtain ⟨hr, n, hn⟩ := h
  exact ⟨n, fun m hm => by rw [(base_mono_all p n).1 m σ e hm (by rw [hn]; exact hr), hn]⟩

theorem EvL.get {p σ es r} (h : EvL p σ es r) : ∃ n, ∀ m, n ≤ m → evalList p m σ es = r := by
  obtain ⟨hr, n, hn⟩ := h
  exact ⟨n, fun m hm => by rw [(base_mono_all p n).2.1 m σ es hm (by rw [hn]; exact hr), hn]⟩

theorem EvC.get {p σ f vs r} (h : EvC p σ f vs r) :
    ∃ n, ∀ m, n ≤ m → callFun p m σ f vs = r := by
  obtain ⟨hr, n, hn⟩ := h
  exact ⟨n, fun m hm => by rw [(base_mono_all p n).2.2 m σ f vs hm (by rw [hn]; exact hr), hn]⟩

/-- The function boundary: `ret v` becomes the value `v`. -/
def conv : Outcome → Outcome
  | .ret v => .val v
  | o => o

/-- Not a normal value. -/
def NV (o : Outcome) : Prop := o ≠ .oof ∧ ∀ v, o ≠ .val v

theorem nv_cases {o : Outcome} (h : NV o) : (∃ v, o = .exn v) ∨ (∃ v, o = .ret v) := by
  cases o with
  | val v => exact absurd rfl (h.2 v)
  | exn v => exact .inl ⟨v, rfl⟩
  | ret v => exact .inr ⟨v, rfl⟩
  | oof => exact absurd rfl h.1

section BaseIntro

variable {p : Prog}

theorem ev_lit (σ : St) (v : Val) : Ev p σ (.lit v) (.val v, σ) := ⟨by simp, 1, rfl⟩

theorem ev_var {σ : St} {x : Name} {v : Val} (h : σ.read x = some v) :
    Ev p σ (.var x) (.val v, σ) := ⟨by simp, 1, by simp [eval, h]⟩

theorem ev_assign {σ σ1 : St} {x : Name} {a : Expr} {v : Val} (h : Ev p σ a (.val v, σ1)) :
    Ev p σ (.assign x a) (.val v, σ1.write x v) := by
  obtain ⟨n, e⟩ := h.get
  exact ⟨by simp, n + 1, by simp only [eval]; rw [e n (Nat.le_refl _)]⟩

theorem ev_assign_nv {σ : St} {x : Name} {a : Expr} {r : Outcome × St} (h : Ev p σ a r)
    (hv : NV r.1) : Ev p σ (.assign x a) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [eval]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem ev_letIn {σ σ1 : St} {x : Name} {a b : Expr} {v : Val} {r : Outcome × St}
    (h1 : Ev p σ a (.val v, σ1)) (h2 : Ev p (σ1.push x v) b r) :
    Ev p σ (.letIn x a b) (r.1, r.2.pop) := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [eval]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem ev_letIn_nv {σ : St} {x : Name} {a b : Expr} {r : Outcome × St} (h : Ev p σ a r)
    (hv : NV r.1) : Ev p σ (.letIn x a b) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [eval]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem ev_seq {σ σ1 : St} {a b : Expr} {v : Val} {r : Outcome × St}
    (h1 : Ev p σ a (.val v, σ1)) (h2 : Ev p σ1 b r) : Ev p σ (.seq a b) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [eval]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem ev_seq_nv {σ : St} {a b : Expr} {r : Outcome × St} (h : Ev p σ a r)
    (hv : NV r.1) : Ev p σ (.seq a b) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [eval]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem ev_ite_true {σ σ1 : St} {c a b : Expr} {r : Outcome × St}
    (h1 : Ev p σ c (.val (.bool true), σ1)) (h2 : Ev p σ1 a r) : Ev p σ (.ite c a b) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [eval]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem ev_ite_false {σ σ1 : St} {c a b : Expr} {r : Outcome × St}
    (h1 : Ev p σ c (.val (.bool false), σ1)) (h2 : Ev p σ1 b r) : Ev p σ (.ite c a b) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [eval]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem ev_ite_nb {σ σ1 : St} {c a b : Expr} {v : Val} (h1 : Ev p σ c (.val v, σ1))
    (hb : ∀ b, v ≠ .bool b) : Ev p σ (.ite c a b) (.exn typeError, σ1) := by
  obtain ⟨n1, e1⟩ := h1.get
  refine ⟨by simp, n1 + 1, ?_⟩
  simp only [eval]; rw [e1 _ (by omega)]
  cases v with
  | bool bb => exact absurd rfl (hb bb)
  | _ => rfl

theorem ev_ite_nv {σ : St} {c a b : Expr} {r : Outcome × St} (h : Ev p σ c r)
    (hv : NV r.1) : Ev p σ (.ite c a b) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [eval]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem ev_prim {σ σ1 : St} {op : Prim} {es : List Expr} {vs : List Val}
    (h : EvL p σ es (.inl vs, σ1)) :
    Ev p σ (.intrinsic op es) (match op.apply vs with | .ok v => (.val v, σ1) | .error x => (.exn x, σ1)) := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨by cases op.apply vs <;> simp, n + 1, ?_⟩
  simp only [eval]; rw [e n (Nat.le_refl _)]; rfl

theorem ev_prim_nv {σ σ1 : St} {op : Prim} {es : List Expr} {o : Outcome}
    (h : EvL p σ es (.inr o, σ1)) : Ev p σ (.intrinsic op es) (o, σ1) := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨fun h' => h.1 (by simp only at h'; simp [h']), n + 1, ?_⟩
  simp only [eval]; rw [e n (Nat.le_refl _)]

theorem ev_call {σ σ1 : St} {f : FName} {site : LookupSite} {es : List Expr} {vs : List Val} {r : Outcome × St}
    (h1 : EvL p σ es (.inl vs, σ1)) (h2 : EvC p σ1 f vs r)
    (hready : p.resolve f site ≠ .missingEarly := by first | assumption | exact fun h => NameResolution.noConfusion h) : Ev p σ (.call f es site) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [eval, hready, ↓reduceIte]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem ev_call_missing {σ : St} {f : FName} {site : LookupSite} (es : List Expr)
    (h : p.resolve f site = .missingEarly) : Ev p σ (.call f es site) (.exn undefError, σ) :=
  ⟨by simp, 2, by simp [eval, h, callFun, Prog.missingEarly_find h, Prog.missingEarly_outcome h]⟩

theorem ev_call_pure {σ : St} {f : FName} {site : LookupSite} {es : List Expr} {vs : List Val} {r : Outcome × St}
    (h1 : EvL p σ es (.inl vs, σ)) (h2 : EvC p σ f vs r) : Ev p σ (.call f es site) r := by
  by_cases h : p.resolve f site = .missingEarly
  · obtain ⟨hr, n, hn⟩ := h2
    cases n with
    | zero => subst r; exact absurd rfl hr
    | succ n => simp only [callFun, Prog.missingEarly_find h, Prog.missingEarly_outcome h] at hn; subst r; exact ev_call_missing es h
  · exact ev_call h1 h2 h

theorem ev_call_nv {σ σ1 : St} {f : FName} {site : LookupSite} {es : List Expr} {o : Outcome}
    (h : EvL p σ es (.inr o, σ1))
    (hready : p.resolve f site ≠ .missingEarly := by first | assumption | exact fun h => NameResolution.noConfusion h) : Ev p σ (.call f es site) (o, σ1) := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨fun h' => h.1 (by simp only at h'; simp [h']), n + 1, ?_⟩
  simp only [eval, hready, ↓reduceIte]; rw [e n (Nat.le_refl _)]

theorem ev_ret {σ σ1 : St} {a : Expr} {v : Val} (h : Ev p σ a (.val v, σ1)) :
    Ev p σ (.ret a) (.ret v, σ1) := by
  obtain ⟨n, e⟩ := h.get
  exact ⟨by simp, n + 1, by simp only [eval]; rw [e n (Nat.le_refl _)]⟩

theorem ev_ret_nv {σ : St} {a : Expr} {r : Outcome × St} (h : Ev p σ a r)
    (hv : NV r.1) : Ev p σ (.ret a) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [eval]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem ev_throw {σ σ1 : St} {a : Expr} {v : Val} (h : Ev p σ a (.val v, σ1)) :
    Ev p σ (.throw a) (.exn v, σ1) := by
  obtain ⟨n, e⟩ := h.get
  exact ⟨by simp, n + 1, by simp only [eval]; rw [e n (Nat.le_refl _)]⟩

theorem ev_throw_nv {σ : St} {a : Expr} {r : Outcome × St} (h : Ev p σ a r)
    (hv : NV r.1) : Ev p σ (.throw a) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [eval]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem ev_emit {σ σ1 : St} {a : Expr} {v : Val} (h : Ev p σ a (.val v, σ1)) :
    Ev p σ (.emit a) (.val .unit, σ1.emit v) := by
  obtain ⟨n, e⟩ := h.get
  exact ⟨by simp, n + 1, by simp only [eval]; rw [e n (Nat.le_refl _)]⟩

theorem ev_emit_nv {σ : St} {a : Expr} {r : Outcome × St} (h : Ev p σ a r)
    (hv : NV r.1) : Ev p σ (.emit a) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [eval]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem ev_tryCatch {σ σ1 : St} {a b : Expr} {x : Name} {v : Val} {r : Outcome × St}
    (h1 : Ev p σ a (.exn v, σ1)) (h2 : Ev p (σ1.push x v) b r) :
    Ev p σ (.tryCatch a x b) (r.1, r.2.pop) := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [eval]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem ev_tryCatch_ne {σ : St} {a b : Expr} {x : Name} {r : Outcome × St} (h : Ev p σ a r)
    (hv : ∀ v, r.1 ≠ .exn v) : Ev p σ (.tryCatch a x b) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [eval]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  cases o with
  | exn w => exact absurd rfl (hv w)
  | oof => exact absurd rfl h.1
  | _ => rfl

theorem ev_tryFinally {σ σ1 σ2 : St} {a b : Expr} {o : Outcome} {v : Val}
    (h1 : Ev p σ a (o, σ1)) (h2 : Ev p σ1 b (.val v, σ2)) : Ev p σ (.tryFinally a b) (o, σ2) := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h1.1, n1 + n2 + 1, ?_⟩
  simp only [eval]; rw [e1 _ (by omega)]
  cases o with
  | oof => exact absurd rfl h1.1
  | _ => simp only []; rw [e2 _ (by omega)]

theorem ev_tryFinally_nv {σ σ1 : St} {a b : Expr} {o : Outcome} {r : Outcome × St}
    (h1 : Ev p σ a (o, σ1)) (h2 : Ev p σ1 b r) (hv : NV r.1) : Ev p σ (.tryFinally a b) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [eval]; rw [e1 _ (by omega)]
  obtain ⟨o2, s2⟩ := r
  cases o with
  | oof => exact absurd rfl h1.1
  | _ =>
    simp only []; rw [e2 _ (by omega)]
    rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem evl_nil (σ : St) : EvL p σ [] (.inl [], σ) := ⟨by simp, 1, rfl⟩

theorem evl_cons {σ σ1 σ2 : St} {e : Expr} {es : List Expr} {v : Val} {vs : List Val}
    (h1 : Ev p σ e (.val v, σ1)) (h2 : EvL p σ1 es (.inl vs, σ2)) :
    EvL p σ (e :: es) (.inl (v :: vs), σ2) := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨by simp, n1 + n2 + 1, ?_⟩
  simp only [evalList]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem evl_cons_nv2 {σ σ1 σ2 : St} {e : Expr} {es : List Expr} {v : Val} {o : Outcome}
    (h1 : Ev p σ e (.val v, σ1)) (h2 : EvL p σ1 es (.inr o, σ2)) :
    EvL p σ (e :: es) (.inr o, σ2) := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [evalList]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem evl_cons_nv {σ σ1 : St} {e : Expr} {es : List Expr} {o : Outcome}
    (h : Ev p σ e (o, σ1)) (hv : NV o) : EvL p σ (e :: es) (.inr o, σ1) := by
  obtain ⟨n, e1⟩ := h.get
  refine ⟨by simp [hv.1], n + 1, ?_⟩
  simp only [evalList]; rw [e1 n (Nat.le_refl _)]
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem evc_body {σ σ' : St} {f : FName} {vs : List Val} {d : FunDef} {o : Outcome}
    (hf : findFun p f = some d) (hl : d.params.length = vs.length)
    (h : Ev p { σ with locals := d.params.zip vs } d.body (o, σ')) :
    EvC p σ f vs (conv o, { σ' with locals := σ.locals }) := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨?_, n + 1, ?_⟩
  · have := h.1; cases o <;> simp_all [conv]
  · simp only [callFun, hf, hl, ↓reduceIte]; rw [e n (Nat.le_refl _)]; cases o <;> rfl

theorem evc_arity {σ : St} {f : FName} {vs : List Val} {d : FunDef}
    (hf : findFun p f = some d) (hl : d.params.length ≠ vs.length) :
    EvC p σ f vs (.exn f.arityFailure, σ) :=
  ⟨by simp, 1, by simp [callFun, hf, hl]⟩

theorem evc_none {σ : St} {f : FName} {vs : List Val} (hf : findFun p f = none) :
    EvC p σ f vs (f.builtinOutcome vs, σ) :=
  ⟨by simp, 1, by simp [callFun, hf]⟩

end BaseIntro

/-! ## The counter wrapper `cfWrap` in the base semantics -/

section CfWrap

variable {p : Prog}

theorem ev_enters : ∀ (ids : List Nat) (σ : St) (B : Expr) (r : Outcome × St),
    Ev p { σ with cflow := entF ids σ.cflow } B r → Ev p σ (seqAll (ids.map .cfEnter) B) r
  | [], σ, B, r, h => by simpa [entF, seqAll] using h
  | a :: as, σ, B, r, h => by
    simp only [List.map_cons, seqAll]
    exact ev_seq (v := .unit) ⟨by simp, 1, rfl⟩ (ev_enters as (σ.enter a) B r h)

theorem ev_exits : ∀ (ids : List Nat) (σ : St),
    Ev p σ (seqAll (ids.map .cfExit) (.lit .unit)) (.val .unit, { σ with cflow := extF ids σ.cflow })
  | [], σ => by simpa [extF, seqAll] using ev_lit (p := p) σ .unit
  | a :: as, σ => by
    simp only [List.map_cons, seqAll]
    exact ev_seq (v := .unit) ⟨by simp, 1, rfl⟩ (ev_exits as (σ.exit a))

theorem ev_cfWrap {σ σ1 : St} {ids : List Nat} {c : Expr} {o : Outcome}
    (h : Ev p { σ with cflow := entF ids σ.cflow } c (o, σ1)) :
    Ev p σ (cfWrap ids c) (o, { σ1 with cflow := extF ids.reverse σ1.cflow }) := by
  unfold cfWrap
  split
  · rename_i hid
    rw [List.isEmpty_iff.1 hid] at h ⊢
    simpa [entF, extF] using h
  · exact ev_enters ids σ _ _ (ev_tryFinally h (ev_exits ids.reverse σ1))

theorem inv_exits : ∀ (ids : List Nat) (m : Nat) (σ : St) (r : Outcome × St),
    eval p m σ (seqAll (ids.map .cfExit) (.lit .unit)) = r → r.1 ≠ .oof →
      r = (.val .unit, { σ with cflow := extF ids σ.cflow })
  | [], m, σ, r, h, hr => by
    match m, h with
    | 0, h => simp [eval] at h; subst h; exact absurd rfl hr
    | m + 1, h => simp [seqAll, eval] at h; subst h; cases σ; rfl
  | a :: as, m, σ, r, h, hr => by
    match m, h with
    | 0, h => simp [eval] at h; subst h; exact absurd rfl hr
    | 1, h => simp [eval, seqAll] at h; subst h; exact absurd rfl hr
    | m + 2, h =>
      simp only [List.map_cons, seqAll, eval] at h
      rw [inv_exits as (m + 1) (σ.exit a) r h hr]; rfl

theorem inv_cfWrap {m : Nat} {σ : St} {ids : List Nat} {c : Expr} {r : Outcome × St}
    (h : eval p m σ (cfWrap ids c) = r) (hr : r.1 ≠ .oof) :
    ∃ m' σ1, m' ≤ m ∧ eval p m' { σ with cflow := entF ids σ.cflow } c = (r.1, σ1) ∧
      r.2 = { σ1 with cflow := extF ids.reverse σ1.cflow } := by
  unfold cfWrap at h
  split at h
  · rename_i hid
    rw [List.isEmpty_iff.1 hid]
    refine ⟨m, r.2, Nat.le_refl _, ?_, by cases r.2; rfl⟩
    have : ({ σ with cflow := entF [] σ.cflow } : St) = σ := by cases σ; rfl
    rw [this, h]
  · obtain ⟨m', hm', he⟩ := eval_enters ids m σ _ r h hr
    match m', he with
    | 0, he => simp [eval] at he; subst he; exact absurd rfl hr
    | m'' + 1, he =>
      simp only [eval] at he
      rcases h1 : eval p m'' { σ with cflow := entF ids σ.cflow } c with ⟨o1, σ1⟩
      rw [h1] at he
      cases o1 with
      | oof => simp only at he; subst he; exact absurd rfl hr
      | _ =>
        simp only at he
        rcases h2 : eval p m'' σ1 (seqAll (ids.reverse.map .cfExit) (.lit .unit)) with ⟨o2, σ2⟩
        rw [h2] at he
        have ho2 : o2 ≠ .oof := by
          intro h; subst h; simp only at he; subst he; exact hr rfl
        have := inv_exits ids.reverse m'' σ1 _ h2 ho2
        simp only [Prod.mk.injEq] at this
        obtain ⟨rfl, rfl⟩ := this
        simp only at he
        subst he
        exact ⟨m'', σ1, by omega, h1, rfl⟩

end CfWrap

/-! ## Reference semantics: big-step views, introduction rules, restored locals -/

section RefIntro

variable {E : REnv}

def Rv (E : REnv) (c : Ctx) (σ : St) (e : Expr) (r : Outcome × St) : Prop :=
  r.1 ≠ .oof ∧ ∃ n, evalR E n c σ e = r

def RvL (E : REnv) (c : Ctx) (σ : St) (es : List Expr) (i : Nat)
    (r : (List Val ⊕ Outcome) × St) : Prop :=
  r.1 ≠ .inr .oof ∧ ∃ n, evalListR E n c σ es i = r

def RvC (E : REnv) (s : List Occ) (σ : St) (f : String) (vs : List Val) (r : Outcome × St) :
    Prop :=
  r.1 ≠ .oof ∧ ∃ n, callR E n s σ f vs = r

def RvT (E : REnv) (fr : Frame) (σ : St) (t : Target) (vs : List Val) (r : Outcome × St) :
    Prop :=
  r.1 ≠ .oof ∧ ∃ n, runTarget E n fr σ t vs = r

def RvLs (E : REnv) (fr : Frame) (σ : St) (ls : List Layer) (t : Target) (vs : List Val)
    (r : Outcome × St) : Prop :=
  r.1 ≠ .oof ∧ ∃ n, runLayers E n fr σ ls t vs = r

def RvU (E : REnv) (c : Ctx) (σ : St) (L : List Layer) (f : NamedCall) (es : List Expr) (o : Occ)
    (r : Outcome × St) : Prop :=
  r.1 ≠ .oof ∧ ∃ n, runU E n c σ L f es o = r

def RvA (E : REnv) (s : List Occ) (σ : St) (g : Gen) (o : Occ) (lead : List Name)
    (lv vs : List Val) (pr : Option (Cont × List Val)) (r : Outcome × St) : Prop :=
  r.1 ≠ .oof ∧ ∃ n, runAdvice E n s σ g o lead lv vs pr = r

theorem Rv.get {c σ e r} (h : Rv E c σ e r) : ∃ n, ∀ m, n ≤ m → evalR E m c σ e = r := by
  obtain ⟨hr, n, hn⟩ := h
  exact ⟨n, fun m hm => by rw [(ref_mono_all E n).1 m c σ e hm (by rw [hn]; exact hr), hn]⟩

theorem RvL.get {c σ es i r} (h : RvL E c σ es i r) :
    ∃ n, ∀ m, n ≤ m → evalListR E m c σ es i = r := by
  obtain ⟨hr, n, hn⟩ := h
  exact ⟨n, fun m hm => by
    rw [(ref_mono_all E n).2.1 m c σ es i hm (by rw [hn]; exact hr), hn]⟩

theorem RvC.get {s σ f vs r} (h : RvC E s σ f vs r) :
    ∃ n, ∀ m, n ≤ m → callR E m s σ f vs = r := by
  obtain ⟨hr, n, hn⟩ := h
  exact ⟨n, fun m hm => by
    rw [(ref_mono_all E n).2.2.1 m s σ f vs hm (by rw [hn]; exact hr), hn]⟩

theorem RvT.get {fr σ t vs r} (h : RvT E fr σ t vs r) :
    ∃ n, ∀ m, n ≤ m → runTarget E m fr σ t vs = r := by
  obtain ⟨hr, n, hn⟩ := h
  exact ⟨n, fun m hm => by
    rw [(ref_mono_all E n).2.2.2.1 m fr σ t vs hm (by rw [hn]; exact hr), hn]⟩

theorem RvLs.get {fr σ ls t vs r} (h : RvLs E fr σ ls t vs r) :
    ∃ n, ∀ m, n ≤ m → runLayers E m fr σ ls t vs = r := by
  obtain ⟨hr, n, hn⟩ := h
  exact ⟨n, fun m hm => by
    rw [(ref_mono_all E n).2.2.2.2.1 m fr σ ls t vs hm (by rw [hn]; exact hr), hn]⟩

theorem RvU.get {c σ L f es o r} (h : RvU E c σ L f es o r) :
    ∃ n, ∀ m, n ≤ m → runU E m c σ L f es o = r := by
  obtain ⟨hr, n, hn⟩ := h
  exact ⟨n, fun m hm => by
    rw [(ref_mono_all E n).2.2.2.2.2.2.1 m c σ L f es o hm (by rw [hn]; exact hr), hn]⟩

theorem RvA.get {s σ g o lead lv vs pr r} (h : RvA E s σ g o lead lv vs pr r) :
    ∃ n, ∀ m, n ≤ m → runAdvice E m s σ g o lead lv vs pr = r := by
  obtain ⟨hr, n, hn⟩ := h
  exact ⟨n, fun m hm => by
    rw [(ref_mono_all E n).2.2.2.2.2.2.2.2.2 m s σ g o lead lv vs pr hm (by rw [hn]; exact hr),
      hn]⟩

theorem rv_lit (c : Ctx) (σ : St) (v : Val) : Rv E c σ (.lit v) (.val v, σ) := ⟨by simp, 1, rfl⟩

theorem rv_var {c : Ctx} {σ : St} {x : Name} {v : Val} (h : σ.read x = some v) :
    Rv E c σ (.var x) (.val v, σ) := ⟨by simp, 1, by simp [evalR, h]⟩

theorem rv_var_undef {c : Ctx} {σ : St} {x : Name} (h : σ.read x = none) :
    Rv E c σ (.var x) (.exn undefError, σ) := ⟨by simp, 1, by simp [evalR, h]⟩

theorem rv_assign {c : Ctx} {σ σ1 : St} {x : Name} {a : Expr} {v : Val}
    (h : Rv E (c.child 0) σ a (.val v, σ1)) : Rv E c σ (.assign x a) (.val v, σ1.write x v) := by
  obtain ⟨n, e⟩ := h.get
  exact ⟨by simp, n + 1, by simp only [evalR]; rw [e n (Nat.le_refl _)]⟩

theorem rv_assign_nv {c : Ctx} {σ : St} {x : Name} {a : Expr} {r : Outcome × St}
    (h : Rv E (c.child 0) σ a r) (hv : NV r.1) : Rv E c σ (.assign x a) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [evalR]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rv_letIn {c : Ctx} {σ σ1 : St} {x : Name} {a b : Expr} {v : Val} {r : Outcome × St}
    (h1 : Rv E (c.child 0) σ a (.val v, σ1)) (h2 : Rv E (c.child 1) (σ1.push x v) b r) :
    Rv E c σ (.letIn x a b) (r.1, r.2.pop) := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [evalR]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem rv_letIn_nv {c : Ctx} {σ : St} {x : Name} {a b : Expr} {r : Outcome × St}
    (h : Rv E (c.child 0) σ a r) (hv : NV r.1) : Rv E c σ (.letIn x a b) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [evalR]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rv_seq {c : Ctx} {σ σ1 : St} {a b : Expr} {v : Val} {r : Outcome × St}
    (h1 : Rv E (c.child 0) σ a (.val v, σ1)) (h2 : Rv E (c.child 1) σ1 b r) :
    Rv E c σ (.seq a b) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [evalR]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem rv_seq_nv {c : Ctx} {σ : St} {a b : Expr} {r : Outcome × St}
    (h : Rv E (c.child 0) σ a r) (hv : NV r.1) : Rv E c σ (.seq a b) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [evalR]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rv_ite_true {c : Ctx} {σ σ1 : St} {i a b : Expr} {r : Outcome × St}
    (h1 : Rv E (c.child 0) σ i (.val (.bool true), σ1)) (h2 : Rv E (c.child 1) σ1 a r) :
    Rv E c σ (.ite i a b) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [evalR]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem rv_ite_false {c : Ctx} {σ σ1 : St} {i a b : Expr} {r : Outcome × St}
    (h1 : Rv E (c.child 0) σ i (.val (.bool false), σ1)) (h2 : Rv E (c.child 2) σ1 b r) :
    Rv E c σ (.ite i a b) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [evalR]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem rv_ite_nb {c : Ctx} {σ σ1 : St} {i a b : Expr} {v : Val}
    (h1 : Rv E (c.child 0) σ i (.val v, σ1)) (hb : ∀ b, v ≠ .bool b) :
    Rv E c σ (.ite i a b) (.exn typeError, σ1) := by
  obtain ⟨n1, e1⟩ := h1.get
  refine ⟨by simp, n1 + 1, ?_⟩
  simp only [evalR]; rw [e1 _ (by omega)]
  cases v with
  | bool bb => exact absurd rfl (hb bb)
  | _ => rfl

theorem rv_ite_nv {c : Ctx} {σ : St} {i a b : Expr} {r : Outcome × St}
    (h : Rv E (c.child 0) σ i r) (hv : NV r.1) : Rv E c σ (.ite i a b) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [evalR]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rv_prim {c : Ctx} {σ σ1 : St} {op : Prim} {es : List Expr} {vs : List Val}
    (h : RvL E c σ es 0 (.inl vs, σ1)) :
    Rv E c σ (.intrinsic op es)
      (match op.apply vs with | .ok v => (.val v, σ1) | .error x => (.exn x, σ1)) := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨by cases op.apply vs <;> simp, n + 1, ?_⟩
  simp only [evalR]; rw [e n (Nat.le_refl _)]; rfl

theorem rv_prim_nv {c : Ctx} {σ σ1 : St} {op : Prim} {es : List Expr} {o : Outcome}
    (h : RvL E c σ es 0 (.inr o, σ1)) : Rv E c σ (.intrinsic op es) (o, σ1) := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨fun h' => h.1 (by simp only at h'; simp [h']), n + 1, ?_⟩
  simp only [evalR]; rw [e n (Nat.le_refl _)]

theorem rv_ret {c : Ctx} {σ σ1 : St} {a : Expr} {v : Val}
    (h : Rv E (c.child 0) σ a (.val v, σ1)) : Rv E c σ (.ret a) (.ret v, σ1) := by
  obtain ⟨n, e⟩ := h.get
  exact ⟨by simp, n + 1, by simp only [evalR]; rw [e n (Nat.le_refl _)]⟩

theorem rv_ret_nv {c : Ctx} {σ : St} {a : Expr} {r : Outcome × St}
    (h : Rv E (c.child 0) σ a r) (hv : NV r.1) : Rv E c σ (.ret a) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [evalR]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rv_throw {c : Ctx} {σ σ1 : St} {a : Expr} {v : Val}
    (h : Rv E (c.child 0) σ a (.val v, σ1)) : Rv E c σ (.throw a) (.exn v, σ1) := by
  obtain ⟨n, e⟩ := h.get
  exact ⟨by simp, n + 1, by simp only [evalR]; rw [e n (Nat.le_refl _)]⟩

theorem rv_throw_nv {c : Ctx} {σ : St} {a : Expr} {r : Outcome × St}
    (h : Rv E (c.child 0) σ a r) (hv : NV r.1) : Rv E c σ (.throw a) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [evalR]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rv_emit {c : Ctx} {σ σ1 : St} {a : Expr} {v : Val}
    (h : Rv E (c.child 0) σ a (.val v, σ1)) : Rv E c σ (.emit a) (.val .unit, σ1.emit v) := by
  obtain ⟨n, e⟩ := h.get
  exact ⟨by simp, n + 1, by simp only [evalR]; rw [e n (Nat.le_refl _)]⟩

theorem rv_emit_nv {c : Ctx} {σ : St} {a : Expr} {r : Outcome × St}
    (h : Rv E (c.child 0) σ a r) (hv : NV r.1) : Rv E c σ (.emit a) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [evalR]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rv_tryCatch {c : Ctx} {σ σ1 : St} {a b : Expr} {x : Name} {v : Val} {r : Outcome × St}
    (h1 : Rv E (c.child 0) σ a (.exn v, σ1)) (h2 : Rv E (c.child 1) (σ1.push x v) b r) :
    Rv E c σ (.tryCatch a x b) (r.1, r.2.pop) := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [evalR]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem rv_tryCatch_ne {c : Ctx} {σ : St} {a b : Expr} {x : Name} {r : Outcome × St}
    (h : Rv E (c.child 0) σ a r) (hv : ∀ v, r.1 ≠ .exn v) : Rv E c σ (.tryCatch a x b) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [evalR]; rw [e n (Nat.le_refl _)]
  obtain ⟨o, s⟩ := r
  cases o with
  | exn w => exact absurd rfl (hv w)
  | oof => exact absurd rfl h.1
  | _ => rfl

theorem rv_tryFinally {c : Ctx} {σ σ1 σ2 : St} {a b : Expr} {o : Outcome} {v : Val}
    (h1 : Rv E (c.child 0) σ a (o, σ1)) (h2 : Rv E (c.child 1) σ1 b (.val v, σ2)) :
    Rv E c σ (.tryFinally a b) (o, σ2) := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h1.1, n1 + n2 + 1, ?_⟩
  simp only [evalR]; rw [e1 _ (by omega)]
  cases o with
  | oof => exact absurd rfl h1.1
  | _ => simp only []; rw [e2 _ (by omega)]

theorem rv_tryFinally_nv {c : Ctx} {σ σ1 : St} {a b : Expr} {o : Outcome} {r : Outcome × St}
    (h1 : Rv E (c.child 0) σ a (o, σ1)) (h2 : Rv E (c.child 1) σ1 b r) (hv : NV r.1) :
    Rv E c σ (.tryFinally a b) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [evalR]; rw [e1 _ (by omega)]
  obtain ⟨o2, s2⟩ := r
  cases o with
  | oof => exact absurd rfl h1.1
  | _ =>
    simp only []; rw [e2 _ (by omega)]
    rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rvl_nil (c : Ctx) (σ : St) (i : Nat) : RvL E c σ [] i (.inl [], σ) := ⟨by simp, 1, rfl⟩

theorem rvl_cons {c : Ctx} {σ σ1 σ2 : St} {e : Expr} {es : List Expr} {i : Nat} {v : Val}
    {vs : List Val} (h1 : Rv E (c.child i) σ e (.val v, σ1))
    (h2 : RvL E c σ1 es (i + 1) (.inl vs, σ2)) : RvL E c σ (e :: es) i (.inl (v :: vs), σ2) := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨by simp, n1 + n2 + 1, ?_⟩
  simp only [evalListR]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem rvl_cons_nv2 {c : Ctx} {σ σ1 σ2 : St} {e : Expr} {es : List Expr} {i : Nat} {v : Val}
    {o : Outcome} (h1 : Rv E (c.child i) σ e (.val v, σ1))
    (h2 : RvL E c σ1 es (i + 1) (.inr o, σ2)) : RvL E c σ (e :: es) i (.inr o, σ2) := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [evalListR]; rw [e1 _ (by omega)]; simp only []; rw [e2 _ (by omega)]

theorem rvl_cons_nv {c : Ctx} {σ σ1 : St} {e : Expr} {es : List Expr} {i : Nat} {o : Outcome}
    (h : Rv E (c.child i) σ e (o, σ1)) (hv : NV o) : RvL E c σ (e :: es) i (.inr o, σ1) := by
  obtain ⟨n, e1⟩ := h.get
  refine ⟨by simp [hv.1], n + 1, ?_⟩
  simp only [evalListR]; rw [e1 n (Nat.le_refl _)]
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rva {s : List Occ} {σ σ' : St} {g : Gen} {o : Occ} {lead : List Name} {lv vs : List Val}
    {pr : Option (Cont × List Val)} {out : Outcome}
    (h : Rv E ⟨none, s, pr⟩ { σ with locals := (lead ++ (if g.withArgs || pr.isSome then argNames o.argc else [])).zip (lv ++ (if g.withArgs || pr.isSome then vs else [])) } (g.code o) (out, σ')) :
    RvA E s σ g o lead lv vs pr (conv out, { σ' with locals := σ.locals }) := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨?_, n + 1, ?_⟩
  · have := h.1; cases out <;> simp_all [conv]
  · simp only [runAdvice]; rw [e n (Nat.le_refl _)]; cases out <;> rfl

theorem rvt_call {fr : Frame} {σ : St} {f : String} {vs : List Val} {r : Outcome × St}
    (h : RvC E fr.stack σ f vs r) : RvT E fr σ (.call f) vs r := by
  obtain ⟨n, e⟩ := h.get
  exact ⟨h.1, n + 1, by simp only [runTarget]; rw [e n (Nat.le_refl _)]⟩

theorem rvt_exec {fr : Frame} {σ σ' : St} {i : Nat} {d : FunDef} {vs : List Val} {out : Outcome}
    (h : Rv E ⟨some [0, i, 0], fr.stack, none⟩ { σ with locals := d.params.zip vs } d.body
      (out, σ')) :
    RvT E fr σ (.exec i d) vs (conv out, { σ' with locals := σ.locals }) := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨?_, n + 1, ?_⟩
  · have := h.1; cases out <;> simp_all [conv]
  · simp only [runTarget]; rw [e n (Nat.le_refl _)]; cases out <;> rfl

theorem rvls_nil {fr : Frame} {σ : St} {t : Target} {vs : List Val} {r : Outcome × St}
    (h : RvT E fr σ t vs r) : RvLs E fr σ [] t vs r := by
  obtain ⟨n, e⟩ := h.get
  exact ⟨h.1, n + 1, by simp only [runLayers]; rw [e n (Nat.le_refl _)]⟩

theorem rvc_none {s : List Occ} {σ : St} {f : String} {vs : List Val}
    (h : findUser E.prog f = none) : RvC E s σ f vs ((FName.user f).builtinOutcome vs, σ) :=
  ⟨by simp, 1, by simp [callR, h]⟩

theorem rvc_arity {s : List Occ} {σ : St} {f : String} {vs : List Val} {i : Nat} {d : FunDef}
    (h : findUser E.prog f = some (i, d)) (hl : d.params.length ≠ vs.length) :
    RvC E s σ f vs (.exn noFunction, σ) :=
  ⟨by simp, 1, by simp [callR, h, hl]⟩

theorem rvc_ok {s : List Occ} {σ : St} {f : String} {vs : List Val} {i : Nat} {d : FunDef}
    {r : Outcome × St} (h : findUser E.prog f = some (i, d)) (hl : d.params.length = vs.length)
    (h2 : RvLs E ⟨⟨.exec, [0, i], f, d.params.length⟩,
      !(E.entries ⟨.exec, [0, i], f, d.params.length⟩).isEmpty,
      pushIf (!(E.entries ⟨.exec, [0, i], f, d.params.length⟩).isEmpty)
        ⟨.exec, [0, i], f, d.params.length⟩ s⟩ σ
      (E.layers ⟨.exec, [0, i], f, d.params.length⟩) (.exec i d) vs r) :
    RvC E s σ f vs r := by
  obtain ⟨n, e⟩ := h2.get
  refine ⟨h2.1, n + 1, ?_⟩
  simp only [callR, h]
  split
  · rw [e n (Nat.le_refl _)]
  · contradiction

end RefIntro

/-! ## Layers without exit Advice

The special case without exit Advice, kept for `ref_before_order`; the simulation now
handles exit Advice (see extension A). -/

/-- The layer has no AfterReturning, AfterThrowing or After. -/
def NoExitA (a : Advice) : Prop :=
  a.afterReturning = none ∧ a.afterThrowing = none ∧ a.after = none

theorem finish_noExit (run : RunF) {adv : Advice} (h : NoExitA adv) (σ : St) (o : Outcome) :
    finish run adv σ o = (o, σ) := by
  obtain ⟨h1, h2, h3⟩ := h
  cases o <;> simp [finish, h1, h2, h3]

theorem unresolvedR_noExit (E : REnv) (s : List Occ) (o : Occ) (out : Outcome) :
    ∀ (ls : List Layer) (n : Nat) (σ : St), (∀ l ∈ ls, NoExitA l.adv) →
      unresolvedR E n s σ ls o out = (if ls.length < n then out else .oof, σ)
  | _, 0, σ, _ => by simp [unresolvedR]
  | [], n + 1, σ, _ => by simp [unresolvedR]
  | l :: ls, n + 1, σ, h => by
    simp only [unresolvedR]
    rw [finish_noExit _ (h l (List.mem_cons_self ..))]
    rw [unresolvedR_noExit E s o out ls n σ (fun l' hl' => h l' (List.mem_cons_of_mem _ hl'))]
    simp

section RefIntro2

variable {E : REnv}

theorem rvls_cons_b {fr : Frame} {σ σ1 : St} {l : Layer} {ls : List Layer} {t : Target}
    {vs : List Val} {g : Gen} {v : Val} {r : Outcome × St} (hgt : l.guard = .tt)
    (hnx : NoExitA l.adv) (hb : l.adv.before = some g)
    (h1 : RvA E fr.stack σ g fr.occ [] [] vs none (.val v, σ1))
    (h2 : (∃ ga, l.adv.around = some ga ∧
            RvA E fr.stack σ1 ga fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs)) r) ∨
          (l.adv.around = none ∧ RvLs E fr σ1 ls t vs r)) :
    RvLs E fr σ (l :: ls) t vs r := by
  obtain ⟨n1, e1⟩ := h1.get
  rcases h2 with ⟨ga, ha, h2⟩ | ⟨ha, h2⟩
  · obtain ⟨n2, e2⟩ := h2.get
    refine ⟨h2.1, n1 + n2 + 3, ?_⟩
    simp only [runLayers, hgt, evalGuard, runLayer, hb, ha]
    rw [finish_noExit _ hnx, e1 _ (by omega)]
    (try simp only [])
    rw [e2 _ (by omega)]
  · obtain ⟨n2, e2⟩ := h2.get
    refine ⟨h2.1, n1 + n2 + 3, ?_⟩
    simp only [runLayers, hgt, evalGuard, runLayer, hb, ha]
    rw [finish_noExit _ hnx, e1 _ (by omega)]
    (try simp only [])
    rw [e2 _ (by omega)]

theorem rvls_cons_bnv {fr : Frame} {σ σ1 : St} {l : Layer} {ls : List Layer} {t : Target}
    {vs : List Val} {g : Gen} {o : Outcome} (hgt : l.guard = .tt)
    (hnx : NoExitA l.adv) (hb : l.adv.before = some g)
    (h1 : RvA E fr.stack σ g fr.occ [] [] vs none (o, σ1)) (hv : NV o) :
    RvLs E fr σ (l :: ls) t vs (o, σ1) := by
  obtain ⟨n1, e1⟩ := h1.get
  refine ⟨hv.1, n1 + 3, ?_⟩
  simp only [runLayers, hgt, evalGuard, runLayer, hb]
  rw [finish_noExit _ hnx, e1 _ (by omega)]
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rvls_cons_nob {fr : Frame} {σ : St} {l : Layer} {ls : List Layer} {t : Target}
    {vs : List Val} {r : Outcome × St} (hgt : l.guard = .tt)
    (hnx : NoExitA l.adv) (hb : l.adv.before = none)
    (h2 : (∃ ga, l.adv.around = some ga ∧
            RvA E fr.stack σ ga fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs)) r) ∨
          (l.adv.around = none ∧ RvLs E fr σ ls t vs r)) :
    RvLs E fr σ (l :: ls) t vs r := by
  rcases h2 with ⟨ga, ha, h2⟩ | ⟨ha, h2⟩
  · obtain ⟨n2, e2⟩ := h2.get
    refine ⟨h2.1, n2 + 3, ?_⟩
    simp only [runLayers, hgt, evalGuard, runLayer, hb, ha]
    rw [finish_noExit _ hnx]
    (try simp only [])
    rw [e2 _ (by omega)]
  · obtain ⟨n2, e2⟩ := h2.get
    refine ⟨h2.1, n2 + 3, ?_⟩
    simp only [runLayers, hgt, evalGuard, runLayer, hb, ha]
    rw [finish_noExit _ hnx]
    (try simp only [])
    rw [e2 _ (by omega)]

theorem rvu_nil {c : Ctx} {σ σ1 : St} {f : NamedCall} {es : List Expr} {o : Occ} {vs : List Val}
    {r : Outcome × St} (h1 : RvL E c σ es 0 (.inl vs, σ1)) (h2 : RvC E c.stack σ1 f vs r)
    (hready : E.prog.resolve (.user f.name) f.site ≠ .missingEarly) :
    RvU E c σ [] f es o r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [runU, hready, ↓reduceIte]; rw [e1 _ (by omega)]; (try simp only []); rw [e2 _ (by omega)]

theorem rvu_nil_nv {c : Ctx} {σ σ1 : St} {f : NamedCall} {es : List Expr} {o : Occ} {out : Outcome}
    (h1 : RvL E c σ es 0 (.inr out, σ1))
    (hready : E.prog.resolve (.user f.name) f.site ≠ .missingEarly) : RvU E c σ [] f es o (out, σ1) := by
  obtain ⟨n1, e1⟩ := h1.get
  refine ⟨fun h' => h1.1 (by simp only at h'; simp [h']), n1 + 1, ?_⟩
  simp only [runU, hready, ↓reduceIte]; rw [e1 _ (by omega)]

theorem rvu_cons_b {c : Ctx} {σ σ1 : St} {l : Layer} {ls : List Layer} {f : NamedCall}
    {es : List Expr} {o : Occ} {g : Gen} {v : Val} {r : Outcome × St}
    (hnx : NoExitA l.adv) (hb : l.adv.before = some g)
    (h1 : RvA E c.stack σ g o [] [] [] none (.val v, σ1)) (h2 : RvU E c σ1 ls f es o r) :
    RvU E c σ (l :: ls) f es o r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [runU, hb]
  rw [finish_noExit _ hnx, e1 _ (by omega)]
  (try simp only [])
  rw [e2 _ (by omega)]

theorem rvu_cons_bnv {c : Ctx} {σ σ1 : St} {l : Layer} {ls : List Layer} {f : NamedCall}
    {es : List Expr} {o : Occ} {g : Gen} {out : Outcome}
    (hnx : NoExitA l.adv) (hb : l.adv.before = some g)
    (h1 : RvA E c.stack σ g o [] [] [] none (out, σ1)) (hv : NV out) :
    RvU E c σ (l :: ls) f es o (out, σ1) := by
  obtain ⟨n1, e1⟩ := h1.get
  refine ⟨hv.1, n1 + 1, ?_⟩
  simp only [runU, hb]
  rw [finish_noExit _ hnx, e1 _ (by omega)]
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rvu_cons_nob {c : Ctx} {σ : St} {l : Layer} {ls : List Layer} {f : NamedCall}
    {es : List Expr} {o : Occ} {r : Outcome × St}
    (hnx : NoExitA l.adv) (hb : l.adv.before = none) (h2 : RvU E c σ ls f es o r) :
    RvU E c σ (l :: ls) f es o r := by
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n2 + 1, ?_⟩
  simp only [runU, hb]
  rw [finish_noExit _ hnx]
  (try simp only [])
  rw [e2 _ (by omega)]

theorem rv_call_adv {c : Ctx} {σ σ1 : St} {s : NamedCall} {es : List Expr} {vs : List Val}
    {r : Outcome × St} (hp : c.pos = none) (h1 : RvL E c σ es 0 (.inl vs, σ1))
    (h2 : RvC E c.stack σ1 s vs r)
    (hready : E.prog.resolve (.user s.name) s.site ≠ .missingEarly) : Rv E c σ (.call (.user s.name) es s.site) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [evalR, hp, hready, ↓reduceIte]; rw [e1 _ (by omega)]; (try simp only []); rw [e2 _ (by omega)]

theorem rv_call_adv_nv {c : Ctx} {σ σ1 : St} {s : NamedCall} {es : List Expr} {o : Outcome}
    (hp : c.pos = none) (h1 : RvL E c σ es 0 (.inr o, σ1))
    (hready : E.prog.resolve (.user s.name) s.site ≠ .missingEarly) :
    Rv E c σ (.call (.user s.name) es s.site) (o, σ1) := by
  obtain ⟨n1, e1⟩ := h1.get
  refine ⟨fun h' => h1.1 (by simp only at h'; simp [h']), n1 + 1, ?_⟩
  simp only [evalR, hp, hready, ↓reduceIte]; rw [e1 _ (by omega)]

theorem rv_call_framed {c : Ctx} {σ σ1 : St} {π : Pos} {s : NamedCall} {es : List Expr}
    {vs : List Val} {r : Outcome × St} (hp : c.pos = some π)
    (hfr : framed (E.layers ⟨.call, π, s, es.length⟩) (E.entries ⟨.call, π, s, es.length⟩) = true)
    (h1 : RvL E c σ ((E.prog.resolve (.user s.name) s.site).frameArgs es) 0 (.inl vs, σ1))
    (h2 : RvLs E ⟨⟨.call, π, s, es.length⟩, !(E.entries ⟨.call, π, s, es.length⟩).isEmpty,
      pushIf (!(E.entries ⟨.call, π, s, es.length⟩).isEmpty) ⟨.call, π, s, es.length⟩ c.stack⟩
      σ1 (E.layers ⟨.call, π, s, es.length⟩) (.call s) vs r) :
    Rv E c σ (.call (.user s.name) es s.site) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [evalR, hp, hfr, ↓reduceIte]; rw [e1 _ (by omega)]; (try simp only [])
  rw [e2 _ (by omega)]

theorem rv_call_framed_nv {c : Ctx} {σ σ1 : St} {π : Pos} {s : NamedCall} {es : List Expr}
    {out : Outcome} (hp : c.pos = some π)
    (hfr : framed (E.layers ⟨.call, π, s, es.length⟩) (E.entries ⟨.call, π, s, es.length⟩) = true)
    (hnx : ∀ l ∈ E.layers ⟨.call, π, s, es.length⟩, NoExitA l.adv)
    (h1 : RvL E c σ ((E.prog.resolve (.user s.name) s.site).frameArgs es) 0 (.inr out, σ1)) :
    Rv E c σ (.call (.user s.name) es s.site) (out, σ1) := by
  obtain ⟨n1, e1⟩ := h1.get
  have hout : out ≠ .oof := fun h' => h1.1 (by rw [h'])
  refine ⟨hout, n1 + (E.layers ⟨.call, π, s, es.length⟩).length + 2, ?_⟩
  simp only [evalR, hp, hfr, ↓reduceIte]; rw [e1 _ (by omega)]; (try simp only [])
  rw [unresolvedR_noExit]
  · have : ((E.layers ⟨.call, π, s, es.length⟩).filter (·.guard.isTT)).reverse.length <
        n1 + (E.layers ⟨.call, π, s, es.length⟩).length + 1 := by
      have hle := List.length_filter_le (fun l : Layer => l.guard.isTT)
        (E.layers ⟨.call, π, s, es.length⟩)
      simp only [List.length_reverse]; omega
    simp only [this, ↓reduceIte]
  · intro l hl
    simp only [List.mem_reverse, List.mem_filter] at hl
    exact hnx l hl.1

theorem rv_call_unframed {c : Ctx} {σ : St} {π : Pos} {s : NamedCall} {es : List Expr}
    {r : Outcome × St} (hp : c.pos = some π)
    (hfr : framed (E.layers ⟨.call, π, s, es.length⟩) (E.entries ⟨.call, π, s, es.length⟩) = false)
    (h : RvU E c σ (E.layers ⟨.call, π, s, es.length⟩) s es ⟨.call, π, s, es.length⟩ r) :
    Rv E c σ (.call (.user s.name) es s.site) r := by
  obtain ⟨n, e⟩ := h.get
  refine ⟨h.1, n + 1, ?_⟩
  simp only [evalR, hp, hfr]
  rw [e _ (by omega)]
  rfl

theorem rv_proceed_none {c : Ctx} {σ : St} {k : Cont} {vs : List Val} {r : Outcome × St}
    (hp : c.proceed = some (k, vs)) (h : RvLs E k.frame σ k.rest k.target vs r) :
    Rv E c σ (.proceed none) r := by
  obtain ⟨n, e⟩ := h.get
  exact ⟨h.1, n + 1, by simp only [evalR, hp]; rw [e _ (by omega)]⟩

theorem rv_proceed_some {c : Ctx} {σ σ1 : St} {k : Cont} {vs0 vs : List Val} {es : List Expr}
    {r : Outcome × St} (hp : c.proceed = some (k, vs0)) (h1 : RvL E c σ es 0 (.inl vs, σ1))
    (hl : vs.length = k.frame.occ.argc) (h2 : RvLs E k.frame σ1 k.rest k.target vs r) :
    Rv E c σ (.proceed (some es)) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n2, e2⟩ := h2.get
  refine ⟨h2.1, n1 + n2 + 1, ?_⟩
  simp only [evalR, hp]; rw [e1 _ (by omega)]; simp only [hl, ↓reduceIte]
  rw [e2 _ (by omega)]

theorem rv_proceed_some_bad {c : Ctx} {σ σ1 : St} {k : Cont} {vs0 vs : List Val}
    {es : List Expr} (hp : c.proceed = some (k, vs0)) (h1 : RvL E c σ es 0 (.inl vs, σ1))
    (hl : vs.length ≠ k.frame.occ.argc) :
    Rv E c σ (.proceed (some es)) (.exn arityError, σ1) := by
  obtain ⟨n1, e1⟩ := h1.get
  refine ⟨by simp, n1 + 1, ?_⟩
  simp only [evalR, hp]; rw [e1 _ (by omega)]; simp [hl]

theorem rv_proceed_some_nv {c : Ctx} {σ σ1 : St} {k : Cont} {vs0 : List Val}
    {es : List Expr} {o : Outcome} (hp : c.proceed = some (k, vs0))
    (h1 : RvL E c σ es 0 (.inr o, σ1)) : Rv E c σ (.proceed (some es)) (o, σ1) := by
  obtain ⟨n1, e1⟩ := h1.get
  refine ⟨fun h' => h1.1 (by simp only at h'; simp [h']), n1 + 1, ?_⟩
  simp only [evalR, hp]; rw [e1 _ (by omega)]

end RefIntro2

/-! ## The reference restores the caller's locals at every layer boundary -/

theorem finish_locals {run : RunF} (hrun : ∀ g lead vals σ, (run g lead vals σ).2.locals = σ.locals)
    (adv : Advice) (σ : St) (o : Outcome) : (finish run adv σ o).2.locals = σ.locals := by
  rw [finish_eq]
  have h1 : (fin1 run adv.afterReturning σ o).2.locals = σ.locals := by
    unfold fin1
    cases o <;> cases adv.afterReturning <;> try rfl
    rename_i v g
    have := hrun g [.result] [v] σ
    (try simp only [])
    rcases hx : run g [.result] [v] σ with ⟨o', s⟩
    rw [hx] at this
    cases o' <;> exact this
  have h2 : ∀ r : Outcome × St, (fin2 run adv.afterThrowing r).2.locals = r.2.locals := by
    intro r
    obtain ⟨o, s⟩ := r
    unfold fin2
    cases o <;> cases adv.afterThrowing <;> try rfl
    rename_i v g
    have := hrun g [.exn] [v] s
    (try simp only [])
    rcases hx : run g [.exn] [v] s with ⟨o', s'⟩
    rw [hx] at this
    cases o' <;> exact this
  have h3 : ∀ r : Outcome × St, (fin3 run adv.after r).2.locals = r.2.locals := by
    intro r
    obtain ⟨o, s⟩ := r
    unfold fin3
    cases o <;> cases adv.after <;> try rfl
    all_goals
      rename_i g
      have := hrun g [] [] s
      (try simp only [])
      rcases hx : run g [] [] s with ⟨o', s'⟩
      rw [hx] at this
      cases o' <;> exact this
  rw [h3, h2, h1]

theorem ref_restore (E : REnv) : ∀ n,
    (∀ s σ f vs, (callR E n s σ f vs).2.locals = σ.locals) ∧
    (∀ fr σ t vs, (runTarget E n fr σ t vs).2.locals = σ.locals) ∧
    (∀ fr σ ls t vs, (runLayers E n fr σ ls t vs).2.locals = σ.locals) ∧
    (∀ fr σ l ls t vs, (runLayer E n fr σ l ls t vs).2.locals = σ.locals) ∧
    (∀ s σ g o lead lv vs pr, (runAdvice E n s σ g o lead lv vs pr).2.locals = σ.locals) ∧
    (∀ s σ ls o out, (unresolvedR E n s σ ls o out).2.locals = σ.locals) ∧
    (∀ fr σ g vs, (evalGuard E n fr σ g vs).2.locals = σ.locals)
  | 0 => by
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> intros <;>
      simp [callR, runTarget, runLayers, runLayer, runAdvice, unresolvedR, evalGuard]
  | n + 1 => by
    obtain ⟨hC, hT, hLs, hL1, hA, hU, hG⟩ := ref_restore E n
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro s σ f vs
      simp only [callR]
      split
      · rfl
      · split
        · exact hLs _ _ _ _ _
        · rfl
    · intro fr σ t vs
      cases t with
      | call f => exact hC _ _ _ _
      | exec i d => rfl
    · intro fr σ ls t vs
      cases ls with
      | nil => exact hT _ _ _ _
      | cons l ls =>
        simp only [runLayers]
        have := hG fr σ l.guard vs
        rcases hx : evalGuard E n fr σ l.guard vs with ⟨b | o, s⟩
        · rw [hx] at this
          cases b
          · simp only []; rw [hLs]; exact this
          · simp only []; rw [hL1]; exact this
        · rw [hx] at this; exact this
    · intro fr σ l ls t vs
      simp only [runLayer]
      rw [finish_locals (fun g lead vals σ' => hA _ _ _ _ _ _ _ _)]
      cases hb : l.adv.before with
      | none =>
        (try simp only [])
        cases l.adv.around
        · rw [hLs]
        · rw [hA]
      | some g =>
        (try simp only [])
        have h1 := hA fr.stack σ g fr.occ [] [] vs none
        rcases hx : runAdvice E n fr.stack σ g fr.occ [] [] vs none with ⟨o1, s1⟩
        rw [hx] at h1
        cases o1 <;> (try simp only []) <;> try exact h1
        cases l.adv.around
        · rw [hLs]; exact h1
        · rw [hA]; exact h1
    · intro s σ g o lead lv vs pr
      rfl
    · intro s σ ls o out
      cases ls with
      | nil => rfl
      | cons l ls =>
        simp only [unresolvedR]
        rw [hU, finish_locals (fun g lead vals σ' => hA _ _ _ _ _ _ _ _)]
    · intro fr σ g vs
      cases g with
      | tt => rfl
      | ff => rfl
      | atom rc =>
        cases rc with
        | test pred =>
          simp only [evalGuard]
          have := hC fr.stack σ pred vs
          rcases hx : callR E n fr.stack σ pred vs with ⟨o, s⟩
          rw [hx] at this
          cases o with
          | val v => cases v <;> exact this
          | _ => exact this
        | _ => rfl
      | and g1 g2 =>
        simp only [evalGuard]
        have := hG fr σ g1 vs
        rcases hx : evalGuard E n fr σ g1 vs with ⟨b | o, s⟩
        · rw [hx] at this
          cases b
          · exact this
          · simp only []; rw [hG]; exact this
        · rw [hx] at this; exact this
      | or g1 g2 =>
        simp only [evalGuard]
        have := hG fr σ g1 vs
        rcases hx : evalGuard E n fr σ g1 vs with ⟨b | o, s⟩
        · rw [hx] at this
          cases b
          · simp only []; rw [hG]; exact this
          · exact this
        · rw [hx] at this; exact this

/-! ## States: temporaries of the weave and the caller's frame -/

/-- A temporary introduced by the weave. -/
def isGenName : Name → Bool
  | .gen .. => true
  | _ => false

theorem isGenName_of_isUser {x : Name} (h : x.isUser = true) : isGenName x = false := by
  cases x <;> simp_all [Name.isUser, isGenName]

def stripL (l : List (Name × Val)) : List (Name × Val) := l.filter (fun b => !isGenName b.1)

/-- The reference state of a woven state: the weave's temporaries removed. -/
def strip (σ : St) : St := { σ with locals := stripL σ.locals }

/-- Same globals, trace and control-flow counters. -/
def SameHeap (σ σ' : St) : Prop :=
  σ.globals = σ'.globals ∧ σ.trace = σ'.trace ∧ σ.cflow = σ'.cflow

theorem SameHeap.refl (σ : St) : SameHeap σ σ := ⟨rfl, rfl, rfl⟩

theorem SameHeap.symm {σ σ' : St} (h : SameHeap σ σ') : SameHeap σ' σ :=
  ⟨h.1.symm, h.2.1.symm, h.2.2.symm⟩

theorem sameHeap_strip (σ : St) : SameHeap (strip σ) σ := ⟨rfl, rfl, rfl⟩

theorem st_eq {σ σ' : St} (h : SameHeap σ σ') (hl : σ.locals = σ'.locals) : σ = σ' := by
  obtain ⟨g, l, t, c⟩ := σ
  obtain ⟨g', l', t', c'⟩ := σ'
  obtain ⟨h1, h2, h3⟩ := h
  simp_all

theorem stripL_cons_gen {x : Name} (v : Val) (l : List (Name × Val)) (h : isGenName x = true) :
    stripL ((x, v) :: l) = stripL l := by
  simp [stripL, h]

theorem stripL_cons_ngen {x : Name} (v : Val) (l : List (Name × Val)) (h : isGenName x = false) :
    stripL ((x, v) :: l) = (x, v) :: stripL l := by
  simp [stripL, h]

theorem stripL_append (l l' : List (Name × Val)) : stripL (l ++ l') = stripL l ++ stripL l' := by
  simp [stripL]

theorem stripL_nogen {l : List (Name × Val)} (h : ∀ b ∈ l, isGenName b.1 = false) :
    stripL l = l := by
  unfold stripL
  rw [List.filter_eq_self]
  intro b hb; simp [h b hb]

theorem lookupLocal_stripL {x : Name} (hx : isGenName x = false) :
    ∀ l, lookupLocal x (stripL l) = lookupLocal x l
  | [] => rfl
  | (y, v) :: l => by
    cases hy : isGenName y
    · rw [stripL_cons_ngen v l hy]
      simp only [lookupLocal]
      rw [lookupLocal_stripL hx l]
    · rw [stripL_cons_gen v l hy]
      simp only [lookupLocal]
      have : x ≠ y := by rintro rfl; rw [hx] at hy; cases hy
      simp only [this, ↓reduceIte]
      exact lookupLocal_stripL hx l

theorem read_strip {σ : St} {x : Name} (hx : isGenName x = false) :
    (strip σ).read x = σ.read x := by
  simp only [St.read, strip, lookupLocal_stripL hx]

theorem updateLocal_stripL {x : Name} (v : Val) (hx : isGenName x = false) :
    ∀ l, updateLocal x v (stripL l) = (updateLocal x v l).map stripL
  | [] => rfl
  | (y, w) :: l => by
    cases hy : isGenName y
    · rw [stripL_cons_ngen w l hy]
      simp only [updateLocal]
      by_cases hxy : x = y
      · simp [hxy, stripL_cons_ngen _ _ hy]
      · simp only [hxy, ↓reduceIte, updateLocal_stripL v hx l]
        cases updateLocal x v l <;> simp [stripL_cons_ngen _ _ hy]
    · rw [stripL_cons_gen w l hy]
      simp only [updateLocal]
      have : x ≠ y := by rintro rfl; rw [hx] at hy; cases hy
      simp only [this, ↓reduceIte, updateLocal_stripL v hx l]
      cases updateLocal x v l <;> simp [stripL_cons_gen _ _ hy]

theorem strip_write {σ : St} {x : Name} (v : Val) (hx : isGenName x = false) :
    strip (σ.write x v) = (strip σ).write x v := by
  simp only [St.write, strip, updateLocal_stripL v hx]
  cases updateLocal x v σ.locals <;> rfl

theorem strip_write_gen {σ : St} {x : Name} (v : Val) (hx : isGenName x = true)
    (hb : (updateLocal x v σ.locals).isSome = true) : strip (σ.write x v) = strip σ := by
  have key : ∀ l, (updateLocal x v l).isSome = true →
      (updateLocal x v l).map stripL = some (stripL l) := by
    intro l
    induction l with
    | nil => simp [updateLocal]
    | cons b l ih =>
      obtain ⟨y, w⟩ := b
      simp only [updateLocal]
      by_cases hxy : x = y
      · subst hxy; simp [stripL_cons_gen _ _ hx]
      · simp only [hxy, ↓reduceIte]
        cases hu : updateLocal x v l with
        | none => simp
        | some l' =>
          intro _
          have := ih (by simp [hu])
          rw [hu] at this
          simp only [Option.map_some, Option.some.injEq] at this
          cases hy : isGenName y
          · simp [stripL_cons_ngen _ _ hy, this]
          · simp [stripL_cons_gen _ _ hy, this]
  have := key σ.locals hb
  simp only [St.write, strip]
  cases hu : updateLocal x v σ.locals with
  | none => rw [hu] at hb; cases hb
  | some l' =>
    rw [hu] at this
    simp only [Option.map_some, Option.some.injEq] at this
    simp [this]

theorem strip_push_ngen {σ : St} {x : Name} (v : Val) (hx : isGenName x = false) :
    strip (σ.push x v) = (strip σ).push x v := by
  simp [strip, St.push, stripL_cons_ngen v _ hx]

theorem strip_push_gen {σ : St} {x : Name} (v : Val) (hx : isGenName x = true) :
    strip (σ.push x v) = strip σ := by
  simp [strip, St.push, stripL_cons_gen v _ hx]

theorem strip_emit (σ : St) (v : Val) : strip (σ.emit v) = (strip σ).emit v := rfl

/-- Two local stacks with the same names, equal at every non-program name. -/
inductive LocRel : List (Name × Val) → List (Name × Val) → Prop
  | nil : LocRel [] []
  | cons {x : Name} {v w : Val} {l l' : List (Name × Val)} :
      (x.isUser = false → v = w) → LocRel l l' → LocRel ((x, v) :: l) ((x, w) :: l')

theorem LocRel.refl : ∀ l, LocRel l l
  | [] => .nil
  | (_, _) :: l => .cons (fun _ => rfl) (LocRel.refl l)

theorem LocRel.trans {l1 l2 l3 : List (Name × Val)} (h1 : LocRel l1 l2) (h2 : LocRel l2 l3) :
    LocRel l1 l3 := by
  induction h1 generalizing l3 with
  | nil => cases h2; exact .nil
  | cons hab _ ih =>
    cases h2 with
    | cons hbc h2' => exact .cons (fun hu => (hab hu).trans (hbc hu)) (ih h2')

theorem LocRel.drop {l l' : List (Name × Val)} (h : LocRel l l') (k : Nat) :
    LocRel (l.drop k) (l'.drop k) := by
  induction k generalizing l l' with
  | zero => exact h
  | succ k ih =>
    cases h with
    | nil => exact .nil
    | cons _ h => exact ih h

theorem LocRel.append {l1 l2 l1' l2' : List (Name × Val)} (h1 : LocRel l1 l1')
    (h2 : LocRel l2 l2') : LocRel (l1 ++ l2) (l1' ++ l2') := by
  induction h1 with
  | nil => exact h2
  | cons hab _ ih => exact .cons hab ih

theorem LocRel.head {x : Name} {v : Val} {l l' : List (Name × Val)}
    (h : LocRel ((x, v) :: l) l') (hx : x.isUser = false) :
    ∃ l'', l' = (x, v) :: l'' ∧ LocRel l l'' := by
  cases h with
  | cons hv h => exact ⟨_, by rw [hv hx], h⟩

theorem LocRel.head' {x : Name} {v : Val} {l l' : List (Name × Val)}
    (h : LocRel ((x, v) :: l) l') : ∃ w l'', l' = (x, w) :: l'' ∧ LocRel l l'' := by
  cases h with
  | cons _ h => exact ⟨_, _, rfl, h⟩

theorem LocRel.names {l l' : List (Name × Val)} (h : LocRel l l') :
    l.map Prod.fst = l'.map Prod.fst := by
  induction h with
  | nil => rfl
  | cons _ _ ih => simp [ih]

theorem LocRel.lookup {l l' : List (Name × Val)} (h : LocRel l l') {x : Name}
    (hx : x.isUser = false) : lookupLocal x l' = lookupLocal x l := by
  induction h with
  | nil => rfl
  | @cons y v w _ _ hv _ ih =>
    simp only [lookupLocal]
    by_cases hxy : x = y
    · subst hxy; simp [hv hx]
    · simp [hxy, ih]

theorem LocRel.update {l l' : List (Name × Val)} {x : Name} {v : Val} (hx : x.isUser = true)
    (h : updateLocal x v l = some l') : LocRel l l' := by
  induction l generalizing l' with
  | nil => simp [updateLocal] at h
  | cons b l ih =>
    obtain ⟨y, w⟩ := b
    simp only [updateLocal] at h
    by_cases hxy : x = y
    · subst hxy
      simp only [↓reduceIte, Option.some.injEq] at h
      subst h
      exact .cons (fun hu => by rw [hx] at hu; cases hu) (LocRel.refl l)
    · simp only [hxy, ↓reduceIte] at h
      cases hu : updateLocal x v l with
      | none => rw [hu] at h; cases h
      | some l'' =>
        rw [hu] at h
        simp only [Option.some.injEq] at h
        subst h
        exact .cons (fun _ => rfl) (ih hu)

theorem LocRel.write {σ : St} {x : Name} (v : Val) (hx : x.isUser = true) :
    LocRel σ.locals (σ.write x v).locals := by
  simp only [St.write]
  cases hu : updateLocal x v σ.locals with
  | none => exact LocRel.refl _
  | some l' => exact LocRel.update hx hu

/-- The leading names of the arguments are bound to `vs`. -/
def ArgsInv (l : List (Name × Val)) (vs : List Val) : Prop :=
  ∀ i (h : i < vs.length), lookupLocal (.arg i) l = some vs[i]

theorem lookupLocal_zip : ∀ (xs : List Name) (vs : List Val), xs.Nodup →
    xs.length = vs.length → ∀ i (h : i < xs.length) (h' : i < vs.length),
      lookupLocal xs[i] (xs.zip vs) = some vs[i]
  | [], _, _, _, i, h, _ => by simp at h
  | _ :: _, [], _, hl, _, _, _ => by simp at hl
  | x :: xs, v :: vs, hn, hl, i, h, h' => by
    cases i with
    | zero => simp [lookupLocal]
    | succ i =>
      have hi : i < xs.length := by simpa using h
      simp only [List.zip_cons_cons, lookupLocal, List.getElem_cons_succ]
      have hne : xs[i] ≠ x := by
        intro he
        rw [List.nodup_cons] at hn
        exact hn.1 (he ▸ List.getElem_mem _)
      simp only [hne, ↓reduceIte]
      exact lookupLocal_zip xs vs (List.nodup_cons.1 hn).2 (by simpa using hl) i
        (by simpa using h) (by simpa using h')

theorem argNames_nodup (n : Nat) : (argNames n).Nodup := by
  unfold argNames
  exact List.Pairwise.map _ (fun a b h h' => h (by cases h'; rfl)) List.nodup_range

theorem argsInv_zip (vs : List Val) : ArgsInv ((argNames vs.length).zip vs) vs := by
  intro i h
  have := lookupLocal_zip (argNames vs.length) vs (argNames_nodup _) (by simp [argNames]) i
    (by simp [argNames, h]) h
  simpa [argNames] using this

/-! ## The setting of the simulation

The simulation is stated for any reference environment `E`, weave environment `W` and
program `q` that satisfy `Setting`; `weave_correct_BA` instantiates it with the
reference environment of `p`, the weave environment of `p` and `weave cfg p`. -/

/-- `ds` are definitions of `q`: looking up each name finds it. -/
def InQ (q : Prog) (ds : List FunDef) : Prop := ∀ d ∈ ds, findFun q d.name = some d

theorem InQ.append {q : Prog} {a b : List FunDef} (h : InQ q (a ++ b)) : InQ q a ∧ InQ q b :=
  ⟨fun d hd => h d (List.mem_append_left _ hd), fun d hd => h d (List.mem_append_right _ hd)⟩

/-- A layer without runtime condition whose Advice code is well-formed: the layers of an
unframed call. -/
def LayerOK (l : Layer) : Prop := l.guard = .tt ∧ l.adv.WF

/-- What the innermost continuation calls. -/
def tgtName (o : Occ) : Target → FName
  | .call f => .user f
  | .exec _ _ => .aux o.pos 0 .body

def tgtCode (o : Occ) (t : Target) : Expr := .call (tgtName o t) (argVars o.argc)

/-- The execution target's body helper is in `q`, with the woven body. -/
def TgtOK (W : WEnv) (q : Prog) (o : Occ) : Target → Prop
  | .call _ => True
  | .exec i d => o.pos = [0, i] ∧ d.params.length = o.argc ∧ (∀ x ∈ d.params, x.isUser = true) ∧
      d.body.userOK = true ∧
      findFun q (.aux o.pos 0 .body) = some ⟨.aux o.pos 0 .body, d.params, (wE W [0, i, 0] d.body).1⟩ ∧
      InQ q (wE W [0, i, 0] d.body).2

/-- The continuation helpers `K_j ..` of the layers `ls` with target `t` are in `q`. -/
def KOK (W : WEnv) (q : Prog) (o : Occ) (j : Nat) (ls : List Layer) (t : Target) : Prop :=
  InQ q (kDefs o (W.entries o) (tgtCode o t) j ls) ∧ (∀ l ∈ ls, l.adv.WF) ∧ TgtOK W q o t

/-- A program function of `p` and its woven version in `q`. -/
def FunOK (W : WEnv) (q : Prog) (f : String) (i : Nat) (d : FunDef) : Prop :=
  d.name = .user f ∧ (∀ x ∈ d.params, x.isUser = true) ∧ d.params.Nodup ∧ d.body.userOK = true ∧
    findFun q (.user f) = some (wFun W i d).1 ∧ InQ q (wFun W i d).2

structure Setting (E : REnv) (W : WEnv) (q : Prog) : Prop where
  layers : ∀ o, E.layers o = W.layers o
  entries : ∀ o, E.entries o = W.entries o
  resolveW : ∀ f site, W.resolve f site = E.prog.resolve f site
  resolveQ : ∀ f site, q.resolve (.user f) site = E.prog.resolve (.user f) site
  entriesNodup : ∀ o, (W.entries o).Nodup
  layerOK : ∀ o, ∀ l ∈ W.layers o, l.adv.WF
  funNone : ∀ f, findUser E.prog f = none → findFun q (.user f) = none
  funSome : ∀ f i d, findUser E.prog f = some (i, d) → FunOK W q f i d

/-- Where code is: program code at a position, or Advice code with an optional
continuation helper for `proceed`. -/
inductive Mode where
  | user (π : Pos)
  | adv (pk : Option (FName × Nat))

def Mode.child : Mode → Nat → Mode
  | .user π, k => .user (π ++ [k])
  | .adv pk, _ => .adv pk

/-- The code that runs in the woven program for `e`. -/
def tr (W : WEnv) : Mode → Expr → Expr
  | .user π, e => (wE W π e).1
  | .adv none, e => e
  | .adv (some (K, a)), e => substProceed K a e

def trL (W : WEnv) : Mode → Nat → List Expr → List Expr
  | .user π, i, es => (wL W π i es).1
  | .adv none, _, es => es
  | .adv (some (K, a)), _, es => substProceedL K a es

/-- The number of active entries of the control-flow condition `id` on the stack `s`. -/
def cnt (W : WEnv) (s : List Occ) (id : Nat) : Nat :=
  (s.filter (fun x => (W.entries x).contains id)).length

/-- Extension B: the counters of a state count the entries on the stack. -/
def CfOK (W : WEnv) (s : List Occ) (σ : St) : Prop := σ.cflow = cnt W s

/-- A frame pushes its occurrence exactly when that occurrence is a control-flow entry. -/
def FrOK (W : WEnv) (fr : Frame) : Prop :=
  fr.pushed = !(W.entries fr.occ).isEmpty ∧ (fr.pushed = true → ∃ rest, fr.stack = fr.occ :: rest)

/-- The continuation of `proceed` and the helper it calls; `s` is the stack of the Advice
code that calls `proceed`, the stack of the continuation's frame. -/
def PrRel (W : WEnv) (q : Prog) (s : List Occ) :
    Option (Cont × List Val) → Option (FName × Nat) → Prop
  | none, none => True
  | some (k, vs), some (K, a) => ∃ j, K = kName k.frame.occ j ∧ a = k.frame.occ.argc ∧
      (k.frame.stack = s ∧ FrOK W k.frame) ∧ KOK W q k.frame.occ j k.rest k.target ∧ vs.length = a
  | _, _ => False

/-- The second component, formerly an empty stack, is kept as `True`: the stack of the
context is related to the state by `CfOK` in the simulation statements. -/
def MOK (W : WEnv) (q : Prog) : Mode → Ctx → Expr → Prop
  | .user π, c, e => c.pos = some π ∧ True ∧ c.proceed = none ∧ e.userOK = true ∧
      InQ q (wE W π e).2
  | .adv pk, c, e => c.pos = none ∧ True ∧ PrRel W q c.stack c.proceed pk ∧
      e.adviceOK pk.isSome = true

def MOKL (W : WEnv) (q : Prog) : Mode → Ctx → List Expr → Nat → Prop
  | .user π, c, es, i => c.pos = some π ∧ True ∧ c.proceed = none ∧
      Expr.userOKL es = true ∧ InQ q (wL W π i es).2
  | .adv pk, c, es, _ => c.pos = none ∧ True ∧ PrRel W q c.stack c.proceed pk ∧
      Expr.adviceOKL pk.isSome es = true

/-- The arguments of the current `proceed` continuation are bound in the state. -/
def ArgsP (c : Ctx) (σ : St) : Prop := ∀ k vs, c.proceed = some (k, vs) → ArgsInv σ.locals vs

/-! ### Counters against the stack -/

section CfOK

variable {E : REnv} {W : WEnv} {q : Prog}

theorem Setting.refOK (S : Setting E W q) : RefOK E where
  funs f i d h := (S.funSome f i d h).2.2.2.1
  layers o := by rw [S.layers]; exact S.layerOK o

theorem tgtWF_of {o : Occ} {t : Target} (h : TgtOK W q o t) : TgtWF t := by
  cases t with
  | call _ => trivial
  | exec _ _ => exact h.2.2.2.1

theorem prOK_of {s : List Occ} : ∀ {pr : Option (Cont × List Val)} {pk : Option (FName × Nat)},
    PrRel W q s pr pk → PrOK pr
  | none, _, _ => trivial
  | some _, none, h => h.elim
  | some (_, _), some (_, _), h => by
    obtain ⟨_, _, _, _, hk, _⟩ := h
    exact ⟨hk.2.1, tgtWF_of hk.2.2⟩

theorem mok_cf {md : Mode} {c : Ctx} {e : Expr} (h : MOK W q md c e) :
    PrOK c.proceed ∧ noEE e = true := by
  rcases md with π | pk
  · obtain ⟨_, _, hp, hu, _⟩ := h
    rw [hp]; exact ⟨trivial, noEE_of_userOK _ hu⟩
  · obtain ⟨_, _, hpr, ha⟩ := h
    exact ⟨prOK_of hpr, noEE_of_adviceOK _ _ ha⟩

theorem mokl_cf {md : Mode} {c : Ctx} {es : List Expr} {i : Nat} (h : MOKL W q md c es i) :
    PrOK c.proceed ∧ noEEL es = true := by
  rcases md with π | pk
  · obtain ⟨_, _, hp, hu, _⟩ := h
    rw [hp]; exact ⟨trivial, noEEL_of_userOKL _ hu⟩
  · obtain ⟨_, _, hpr, ha⟩ := h
    exact ⟨prOK_of hpr, noEEL_of_adviceOKL _ _ ha⟩

theorem cflow_of_mapCf {α : Type} {r : α × St} {cf : Nat → Nat} (h : r = mapCf cf r) :
    r.2.cflow = cf := by rw [h]; rfl

theorem cfok_e (S : Setting E W q) {md : Mode} {c : Ctx} {e : Expr} (hm : MOK W q md c e)
    {s : List Occ} {σ : St} {n : Nat} {r : Outcome × St} (hcf : CfOK W s σ)
    (h : evalR E n c σ e = r) : CfOK W s r.2 := by
  subst h
  exact (cflow_of_mapCf ((ref_setCf E S.refOK n).1 c σ e σ.cflow (mok_cf hm).1 (mok_cf hm).2)).trans hcf

theorem cfok_l (S : Setting E W q) {md : Mode} {c : Ctx} {es : List Expr} {i : Nat}
    (hm : MOKL W q md c es i) {s : List Occ} {σ : St} {n : Nat} {r : (List Val ⊕ Outcome) × St}
    (hcf : CfOK W s σ) (h : evalListR E n c σ es i = r) : CfOK W s r.2 := by
  subst h
  exact (cflow_of_mapCf ((ref_setCf E S.refOK n).2.1 c σ es i σ.cflow (mokl_cf hm).1
    (mokl_cf hm).2)).trans hcf

theorem cfok_c (S : Setting E W q) {s s' : List Occ} {σ : St} {n : Nat} {f : String}
    {vs : List Val} {r : Outcome × St} (hcf : CfOK W s' σ) (h : callR E n s σ f vs = r) :
    CfOK W s' r.2 := by
  subst h
  exact (cflow_of_mapCf ((ref_setCf E S.refOK n).2.2.1 s σ f vs σ.cflow)).trans hcf

theorem cfok_ls (S : Setting E W q) {fr : Frame} {ls : List Layer} {t : Target} {s : List Occ}
    {σ : St} {n : Nat} {vs : List Val} {r : Outcome × St} (hls : LsOK ls) (ht : TgtWF t)
    (hcf : CfOK W s σ) (h : runLayers E n fr σ ls t vs = r) : CfOK W s r.2 := by
  subst h
  exact (cflow_of_mapCf ((ref_setCf E S.refOK n).2.2.2.2.1 fr σ ls t vs σ.cflow hls ht)).trans hcf

theorem cfok_g (S : Setting E W q) {fr : Frame} {g : Guard} {s : List Occ} {σ : St} {n : Nat}
    {vs : List Val} {r : (Bool ⊕ Outcome) × St} (hcf : CfOK W s σ)
    (h : evalGuard E n fr σ g vs = r) : CfOK W s r.2 := by
  subst h
  exact (cflow_of_mapCf ((ref_setCf E S.refOK n).2.2.2.2.2.2.2.2.1 fr σ g vs σ.cflow)).trans hcf

theorem cfok_a (S : Setting E W q) {st s : List Occ} {σ : St} {n : Nat} {g : Gen} {o : Occ}
    {lead : List Name} {lv vs : List Val} {pr : Option (Cont × List Val)} {r : Outcome × St}
    (hg : noEE (g.code o) = true) (hpr : PrOK pr) (hcf : CfOK W s σ)
    (h : runAdvice E n st σ g o lead lv vs pr = r) : CfOK W s r.2 := by
  subst h
  exact (cflow_of_mapCf ((ref_setCf E S.refOK n).2.2.2.2.2.2.2.2.2 st σ g o lead lv vs pr σ.cflow
    hg hpr)).trans hcf

theorem cfok_of_sameHeap {s : List Occ} {σ σ' : St} (hh : SameHeap σ σ') (h : CfOK W s σ) :
    CfOK W s σ' := hh.2.2.symm.trans h

theorem cnt_nil (W : WEnv) : cnt W [] = fun _ => 0 := rfl

theorem cnt_cons (W : WEnv) (o : Occ) (s : List Occ) (id : Nat) :
    cnt W (o :: s) id = cnt W s id + (if (W.entries o).contains id then 1 else 0) := by
  unfold cnt
  rw [List.filter_cons]
  split <;> simp_all

theorem any_cnt (W : WEnv) (s : List Occ) (id : Nat) :
    s.any (fun x => (W.entries x).contains id) = decide (1 ≤ cnt W s id) := by
  induction s with
  | nil => rfl
  | cons o s ih =>
    rw [List.any_cons, cnt_cons, ih]
    cases (W.entries o).contains id <;> simp <;> omega

theorem entF_apply : ∀ (ids : List Nat) (f : Nat → Nat) (k : Nat),
    entF ids f k = f k + ids.count k
  | [], _, _ => by simp [entF]
  | a :: as, f, k => by
    rw [entF, entF_apply as, List.count_cons]
    by_cases h : k = a
    · subst h; simp; omega
    · simp [h, Ne.symm h]

theorem entF_cnt (W : WEnv) (o : Occ) (s : List Occ) (hnd : (W.entries o).Nodup) :
    entF (W.entries o) (cnt W s) = cnt W (o :: s) := by
  funext k
  rw [entF_apply, cnt_cons]
  by_cases h : k ∈ W.entries o
  · rw [List.Nodup.count_of_mem hnd h]; simp [h]
  · rw [List.count_eq_zero_of_not_mem h]; simp [h]

end CfOK

section Translation

variable {W : WEnv}

theorem tr_lit (md : Mode) (v : Val) : tr W md (.lit v) = .lit v := by
  rcases md with π | _ | ⟨K, a⟩ <;> rfl

theorem tr_var (md : Mode) (x : Name) : tr W md (.var x) = .var x := by
  rcases md with π | _ | ⟨K, a⟩ <;> rfl

theorem tr_assign (md : Mode) (x : Name) (e : Expr) :
    tr W md (.assign x e) = .assign x (tr W (md.child 0) e) := by
  rcases md with π | _ | ⟨K, a⟩ <;> simp [tr, wE, Mode.child, substProceed]

theorem tr_ret (md : Mode) (e : Expr) : tr W md (.ret e) = .ret (tr W (md.child 0) e) := by
  rcases md with π | _ | ⟨K, a⟩ <;> simp [tr, wE, Mode.child, substProceed]

theorem tr_throw (md : Mode) (e : Expr) : tr W md (.throw e) = .throw (tr W (md.child 0) e) := by
  rcases md with π | _ | ⟨K, a⟩ <;> simp [tr, wE, Mode.child, substProceed]

theorem tr_emit (md : Mode) (e : Expr) : tr W md (.emit e) = .emit (tr W (md.child 0) e) := by
  rcases md with π | _ | ⟨K, a⟩ <;> simp [tr, wE, Mode.child, substProceed]

theorem tr_letIn (md : Mode) (x : Name) (a b : Expr) :
    tr W md (.letIn x a b) = .letIn x (tr W (md.child 0) a) (tr W (md.child 1) b) := by
  rcases md with π | _ | ⟨K, a⟩ <;> simp [tr, wE, Mode.child, substProceed]

theorem tr_seq (md : Mode) (a b : Expr) :
    tr W md (.seq a b) = .seq (tr W (md.child 0) a) (tr W (md.child 1) b) := by
  rcases md with π | _ | ⟨K, a⟩ <;> simp [tr, wE, Mode.child, substProceed]

theorem tr_tryCatch (md : Mode) (a : Expr) (x : Name) (b : Expr) :
    tr W md (.tryCatch a x b) = .tryCatch (tr W (md.child 0) a) x (tr W (md.child 1) b) := by
  rcases md with π | _ | ⟨K, a⟩ <;> simp [tr, wE, Mode.child, substProceed]

theorem tr_tryFinally (md : Mode) (a b : Expr) :
    tr W md (.tryFinally a b) = .tryFinally (tr W (md.child 0) a) (tr W (md.child 1) b) := by
  rcases md with π | _ | ⟨K, a⟩ <;> simp [tr, wE, Mode.child, substProceed]

theorem tr_ite (md : Mode) (c a b : Expr) :
    tr W md (.ite c a b) = .ite (tr W (md.child 0) c) (tr W (md.child 1) a) (tr W (md.child 2) b) := by
  rcases md with π | _ | ⟨K, a⟩ <;> simp [tr, wE, Mode.child, substProceed]

theorem tr_prim (md : Mode) (op : Prim) (es : List Expr) :
    tr W md (.intrinsic op es) = .intrinsic op (trL W md 0 es) := by
  rcases md with π | _ | ⟨K, a⟩ <;> simp [tr, trL, wE, substProceed]

theorem trL_nil (md : Mode) (i : Nat) : trL W md i [] = [] := by
  rcases md with π | _ | ⟨K, a⟩ <;> rfl

theorem trL_cons (md : Mode) (i : Nat) (e : Expr) (es : List Expr) :
    trL W md i (e :: es) = tr W (md.child i) e :: trL W md (i + 1) es := by
  rcases md with π | _ | ⟨K, a⟩ <;> simp [tr, trL, wL, Mode.child, substProceedL]

theorem trL_length (md : Mode) : ∀ (i : Nat) (es : List Expr), (trL W md i es).length = es.length
  | _, [] => by rw [trL_nil]
  | i, e :: es => by rw [trL_cons]; simp [trL_length md (i + 1) es]

end Translation

section ModeOK

variable {W : WEnv} {q : Prog}

theorem child_pos_user {c : Ctx} {π : Pos} (h : c.pos = some π) (k : Nat) :
    (c.child k).pos = some (π ++ [k]) := by simp [Ctx.child, h]

theorem child_pos_none {c : Ctx} (h : c.pos = none) (k : Nat) : (c.child k).pos = none := by
  simp [Ctx.child, h]

/-- Unary constructs. -/
theorem mok_un {md : Mode} {c : Ctx} {e a : Expr}
    (hshape : ∀ π, (wE W π e).2 = (wE W (π ++ [0]) a).2)
    (hu : e.userOK = true → a.userOK = true)
    (ha : ∀ b, e.adviceOK b = true → a.adviceOK b = true)
    (h : MOK W q md c e) : MOK W q (md.child 0) (c.child 0) a := by
  rcases md with π | pk
  · obtain ⟨h1, h2, h3, h4, h5⟩ := h
    exact ⟨child_pos_user h1 0, h2, h3, hu h4, by rw [← hshape]; exact h5⟩
  · obtain ⟨h1, h2, h3, h4⟩ := h
    exact ⟨child_pos_none h1 0, h2, h3, ha _ h4⟩

/-- Binary constructs. -/
theorem mok_bin {md : Mode} {c : Ctx} {e a b : Expr} (i j : Nat)
    (hshape : ∀ π, (wE W π e).2 = (wE W (π ++ [i]) a).2 ++ (wE W (π ++ [j]) b).2)
    (hu : e.userOK = true → a.userOK = true ∧ b.userOK = true)
    (ha : ∀ bb, e.adviceOK bb = true → a.adviceOK bb = true ∧ b.adviceOK bb = true)
    (h : MOK W q md c e) : MOK W q (md.child i) (c.child i) a ∧ MOK W q (md.child j) (c.child j) b := by
  rcases md with π | pk
  · obtain ⟨h1, h2, h3, h4, h5⟩ := h
    rw [hshape] at h5
    exact ⟨⟨child_pos_user h1 i, h2, h3, (hu h4).1, h5.append.1⟩,
      ⟨child_pos_user h1 j, h2, h3, (hu h4).2, h5.append.2⟩⟩
  · obtain ⟨h1, h2, h3, h4⟩ := h
    exact ⟨⟨child_pos_none h1 i, h2, h3, (ha _ h4).1⟩, ⟨child_pos_none h1 j, h2, h3, (ha _ h4).2⟩⟩

theorem mokl_nil_cons {md : Mode} {c : Ctx} {e : Expr} {es : List Expr} {i : Nat}
    (h : MOKL W q md c (e :: es) i) : MOK W q (md.child i) (c.child i) e ∧ MOKL W q md c es (i + 1) := by
  rcases md with π | pk
  · obtain ⟨h1, h2, h3, h4, h5⟩ := h
    simp only [Expr.userOKL, Bool.and_eq_true] at h4
    simp only [wL] at h5
    exact ⟨⟨child_pos_user h1 i, h2, h3, h4.1, h5.append.1⟩, ⟨h1, h2, h3, h4.2, h5.append.2⟩⟩
  · obtain ⟨h1, h2, h3, h4⟩ := h
    simp only [Expr.adviceOKL, Bool.and_eq_true] at h4
    exact ⟨⟨child_pos_none h1 i, h2, h3, h4.1⟩, ⟨h1, h2, h3, h4.2⟩⟩

theorem argsP_child {c : Ctx} {σ : St} (h : ArgsP c σ) (k : Nat) : ArgsP (c.child k) σ := h

theorem argsP_loc {c : Ctx} {σw σw' : St} (h : ArgsP c (strip σw))
    (hl : LocRel σw.locals σw'.locals) : ArgsP c (strip σw') := by
  intro k vs hp i hi
  have := h k vs hp i hi
  simp only [strip] at this ⊢
  rw [lookupLocal_stripL rfl] at this ⊢
  rw [hl.lookup rfl]; exact this

theorem argsP_push {c : Ctx} {σ : St} (h : ArgsP c σ) {x : Name} (hx : ∀ i, x ≠ .arg i)
    (v : Val) : ArgsP c (σ.push x v) := by
  intro k vs hp i hi
  simp only [St.push, lookupLocal, Ne.symm (hx i), ↓reduceIte]
  exact h k vs hp i hi

end ModeOK

/-! ## Woven code in this fragment -/

section WovenCode

theorem layerCode_noExit (o : Occ) (j : Nat) {adv : Advice} (h : NoExitA adv) (args : List Expr)
    (inner : Expr) : layerCode o j adv args inner =
      match adv.before with
      | some g => .seq (advCall o j .before g [] args) inner
      | none => inner := by
  obtain ⟨h1, h2, h3⟩ := h
  simp only [layerCode, h1, h2, h3]
  cases adv.before <;> rfl

theorem umWrap_noExit (o : Occ) (flag : Name) :
    ∀ (ums : List (Nat × Layer)) (b : Expr), (∀ jl ∈ ums, NoExitA jl.2.adv) → umWrap o flag ums b = b
  | [], _, _ => rfl
  | (j, l) :: rest, b, h => by
    have hl : NoExitA l.adv := h (j, l) (List.mem_cons_self ..)
    obtain ⟨h1, h2, h3⟩ := hl
    simp only [umWrap, h2, h3]
    exact umWrap_noExit o flag rest b (fun jl hjl => h jl (List.mem_cons_of_mem _ hjl))

theorem cfWrap_nil (c : Expr) : cfWrap [] c = c := rfl

variable {q : Prog}

theorem kDefs_nil_find {o : Occ} {ids : List Nat} {tgt : Expr} {j : Nat}
    (h : InQ q (kDefs o ids tgt j [])) :
    findFun q (kName o j) = some ⟨kName o j, argNames o.argc, tgt⟩ :=
  h ⟨kName o j, argNames o.argc, tgt⟩ (by simp [kDefs])

theorem kDefs_cons_find {o : Occ} {ids : List Nat} {tgt : Expr} {j : Nat} {l : Layer}
    {ls : List Layer} (h : InQ q (kDefs o ids tgt j (l :: ls))) :
    findFun q (kName o j) = some ⟨kName o j, argNames o.argc,
      .ite (guardCode ids l.guard (argVars o.argc))
        (layerCode o j l.adv (argVars o.argc)
          (match l.adv.around with
            | some _ => .call (.aux o.pos j .around) (argVars o.argc)
            | none => .call (kName o (j + 1)) (argVars o.argc)))
        (.call (kName o (j + 1)) (argVars o.argc))⟩ ∧
      InQ q (layerDefs o j l.adv) ∧ InQ q (kDefs o ids tgt (j + 1) ls) := by
  simp only [kDefs] at h
  refine ⟨h _ (List.mem_cons_self ..), ?_, ?_⟩
  · intro d hd; exact h d (List.mem_cons_of_mem _ (List.mem_append_left _ hd))
  · intro d hd; exact h d (List.mem_cons_of_mem _ (List.mem_append_right _ hd))

theorem layerDefs_before {o : Occ} {j : Nat} {adv : Advice} {g : Gen}
    (h : InQ q (layerDefs o j adv)) (hb : adv.before = some g) :
    findFun q (.aux o.pos j .before) = some (advDef o j .before g []) :=
  h (advDef o j .before g []) (by simp [layerDefs, hb])

theorem layerDefs_around {o : Occ} {j : Nat} {adv : Advice} {g : Gen}
    (h : InQ q (layerDefs o j adv)) (ha : adv.around = some g) :
    findFun q (.aux o.pos j .around) = some ⟨.aux o.pos j .around, argNames o.argc,
      substProceed (kName o (j + 1)) o.argc (g.code o)⟩ :=
  h ⟨.aux o.pos j .around, argNames o.argc, substProceed (kName o (j + 1)) o.argc (g.code o)⟩
    (by simp [layerDefs, ha])

theorem unframedDefs_cons {o : Occ} {j : Nat} {l : Layer} {ls : List Layer}
    (h : InQ q (unframedDefs o j (l :: ls))) :
    InQ q (layerDefs o j l.adv) ∧ InQ q (unframedDefs o (j + 1) ls) := by
  simp only [unframedDefs] at h
  exact h.append

end WovenCode

/-! ## Base evaluation of variables and arguments -/

theorem evl_vars {p : Prog} {σ : St} : ∀ (xs : List Name) (vs : List Val),
    xs.length = vs.length → (∀ i (h : i < xs.length) (h' : i < vs.length), σ.read xs[i] = some vs[i]) →
      EvL p σ (xs.map .var) (.inl vs, σ)
  | [], [], _, _ => evl_nil σ
  | [], _ :: _, hl, _ => by simp at hl
  | _ :: _, [], hl, _ => by simp at hl
  | x :: xs, v :: vs, hl, h => by
    simp only [List.map_cons]
    refine evl_cons (ev_var (h 0 (by simp) (by simp))) ?_
    exact evl_vars xs vs (by simpa using hl) (fun i hi hi' => by
      have := h (i + 1) (by simpa using hi) (by simpa using hi')
      simp only [List.getElem_cons_succ] at this
      exact this)

theorem evl_argVars {p : Prog} {σ : St} {vs : List Val} {n : Nat} (hn : vs.length = n)
    (h : ArgsInv σ.locals vs) : EvL p σ (argVars n) (.inl vs, σ) := by
  unfold argVars
  apply evl_vars
  · simp [argNames, hn]
  · intro i hi hi'
    simp only [argNames, List.getElem_map, List.getElem_range, St.read]
    rw [h i hi']

theorem read_zip {xs : List Name} {vs : List Val} (hn : xs.Nodup) (hl : xs.length = vs.length)
    (σ : St) (i : Nat) (h : i < xs.length) (h' : i < vs.length) :
    ({ σ with locals := xs.zip vs } : St).read xs[i] = some vs[i] := by
  simp only [St.read, lookupLocal_zip xs vs hn hl i h h']

/-! ## Small facts used by the simulation -/

theorem ev_var_undef {p : Prog} {σ : St} {x : Name} (h : σ.read x = none) :
    Ev p σ (.var x) (.exn undefError, σ) := ⟨by simp, 1, by simp [eval, h]⟩

theorem callFun_locals (p : Prog) (n : Nat) (σ : St) (f : FName) (vs : List Val) :
    (callFun p n σ f vs).2.locals = σ.locals := by
  cases n with
  | zero => rfl
  | succ n =>
    simp only [callFun]
    split
    · rfl
    · split <;> rfl

theorem callFun_noret (p : Prog) (n : Nat) (σ : St) (f : FName) (vs : List Val) (v : Val) :
    (callFun p n σ f vs).1 ≠ .ret v := by
  cases n with
  | zero => simp [callFun]
  | succ n =>
    simp only [callFun]
    split
    · unfold FName.builtinOutcome
      split
      · simp
      · split <;> simp
    · split
      · generalize (eval p n _ _).1 = o
        cases o <;> simp
      · simp

theorem EvC.noret {p : Prog} {σ : St} {f : FName} {vs : List Val} {r : Outcome × St}
    (h : EvC p σ f vs r) (v : Val) : r.1 ≠ .ret v := by
  obtain ⟨_, n, hn⟩ := h
  rw [← hn]; exact callFun_noret p n σ f vs v

theorem EvC.locals {p : Prog} {σ : St} {f : FName} {vs : List Val} {r : Outcome × St}
    (h : EvC p σ f vs r) : r.2.locals = σ.locals := by
  obtain ⟨_, n, hn⟩ := h
  rw [← hn]; exact callFun_locals p n σ f vs

theorem conv_of_noret {o : Outcome} (h : ∀ v, o ≠ .ret v) : conv o = o := by
  cases o with
  | ret v => exact absurd rfl (h v)
  | _ => rfl

theorem strip_pop_ngen {σ : St} {x : Name} {w : Val} {rest : List (Name × Val)}
    (h : σ.locals = (x, w) :: rest) (hx : isGenName x = false) : strip σ.pop = (strip σ).pop := by
  simp only [strip, St.pop, h, stripL_cons_ngen w rest hx]
  rfl

theorem strip_pop_gen {σ : St} {x : Name} {w : Val} {rest : List (Name × Val)}
    (h : σ.locals = (x, w) :: rest) (hx : isGenName x = true) : strip σ.pop = strip σ := by
  simp only [strip, St.pop, h, stripL_cons_gen w rest hx]
  rfl

theorem updateLocal_mid {x : Name} (v : Val) : ∀ (pre : List (Name × Val)) (w : Val)
    (rest : List (Name × Val)), (∀ b ∈ pre, b.1 ≠ x) →
      updateLocal x v (pre ++ (x, w) :: rest) = some (pre ++ (x, v) :: rest)
  | [], w, rest, _ => by simp [updateLocal]
  | (y, u) :: pre, w, rest, h => by
    have hy : x ≠ y := fun e => h (y, u) (List.mem_cons_self ..) e.symm
    simp only [List.cons_append, updateLocal, hy, ↓reduceIte]
    rw [updateLocal_mid v pre w rest (fun b hb => h b (List.mem_cons_of_mem _ hb))]

theorem lookupLocal_append_notin {x : Name} : ∀ (pre rest : List (Name × Val)),
    (∀ b ∈ pre, b.1 ≠ x) → lookupLocal x (pre ++ rest) = lookupLocal x rest
  | [], _, _ => rfl
  | (y, u) :: pre, rest, h => by
    have hy : x ≠ y := fun e => h (y, u) (List.mem_cons_self ..) e.symm
    simp only [List.cons_append, lookupLocal, hy, ↓reduceIte]
    exact lookupLocal_append_notin pre rest (fun b hb => h b (List.mem_cons_of_mem _ hb))

theorem lookupLocal_append_in {x : Name} {v : Val} : ∀ (pre rest : List (Name × Val)),
    lookupLocal x pre = some v → lookupLocal x (pre ++ rest) = some v
  | [], _, h => by simp [lookupLocal] at h
  | (y, u) :: pre, rest, h => by
    simp only [List.cons_append, lookupLocal] at h ⊢
    split
    · rename_i hxy; simp only [hxy, ↓reduceIte] at h; exact h
    · rename_i hxy; simp only [hxy, ↓reduceIte] at h; exact lookupLocal_append_in pre rest h

theorem lookupLocal_rev_zip : ∀ (ts : List Name) (vs : List Val), ts.Nodup →
    ts.length = vs.length → ∀ i (h : i < ts.length) (h' : i < vs.length),
      lookupLocal ts[i] (ts.zip vs).reverse = some vs[i]
  | [], _, _, _, i, h, _ => by simp at h
  | _ :: _, [], _, hl, _, _, _ => by simp at hl
  | t :: ts, v :: vs, hn, hl, i, h, h' => by
    rw [List.nodup_cons] at hn
    simp only [List.zip_cons_cons, List.reverse_cons]
    cases i with
    | zero =>
      simp only [List.getElem_cons_zero]
      rw [lookupLocal_append_notin]
      · simp [lookupLocal]
      · intro b hb
        simp only [List.mem_reverse] at hb
        have := List.of_mem_zip hb
        intro he; rw [he] at this; exact hn.1 this.1
    | succ i =>
      have hi : i < ts.length := by simpa using h
      simp only [List.getElem_cons_succ]
      exact lookupLocal_append_in _ _
        (lookupLocal_rev_zip ts vs hn.2 (by simpa using hl) i hi (by simpa using h'))

theorem indexed_mem_snd {α : Type} : ∀ (l : List α) (k : Nat) (x : Nat × α),
    x ∈ indexed l k → x.2 ∈ l
  | [], _, _, h => by simp [indexed] at h
  | a :: l, k, x, h => by
    simp only [indexed, List.mem_cons] at h
    rcases h with rfl | h
    · exact List.mem_cons_self ..
    · exact List.mem_cons_of_mem _ (indexed_mem_snd l (k + 1) x h)

theorem framed_false {L : List Layer} (h : framed L [] = false) :
    ∀ l ∈ L, l.adv.around = none ∧ l.adv.readsArgs = false := by
  intro l hl
  simp only [framed, List.isEmpty_nil, Bool.not_true, Bool.false_or, List.any_eq_false] at h
  have := h l hl
  cases ha : l.adv.around <;> cases hr : l.adv.readsArgs <;> simp_all

theorem st_with_locals_eq {σ σ' : St} (h : SameHeap σ σ') (l : List (Name × Val)) :
    ({ σ with locals := l } : St) = { σ' with locals := l } := by
  obtain ⟨h1, h2, h3⟩ := h
  cases σ; cases σ'; simp_all

/-! ## Unfolding lemmas -/

/-- The locals of Advice code: leading parameters, then the arguments when read. -/
def advLocals (g : Gen) (o : Occ) (lead : List Name) (lv vs : List Val)
    (pr : Option (Cont × List Val)) : List (Name × Val) :=
  (lead ++ (if g.withArgs || pr.isSome then argNames o.argc else [])).zip
    (lv ++ (if g.withArgs || pr.isSome then vs else []))

theorem runAdvice_succ (E : REnv) (k : Nat) (s : List Occ) (σ : St) (g : Gen) (o : Occ)
    (lead : List Name) (lv vs : List Val) (pr : Option (Cont × List Val)) :
    runAdvice E (k + 1) s σ g o lead lv vs pr =
      (conv (evalR E k ⟨none, s, pr⟩ { σ with locals := advLocals g o lead lv vs pr } (g.code o)).1,
       { (evalR E k ⟨none, s, pr⟩ { σ with locals := advLocals g o lead lv vs pr } (g.code o)).2 with
          locals := σ.locals }) := rfl

theorem runTarget_exec (E : REnv) (k : Nat) (fr : Frame) (σ : St) (i : Nat) (d : FunDef)
    (vs : List Val) :
    runTarget E (k + 1) fr σ (.exec i d) vs =
      (conv (evalR E k ⟨some [0, i, 0], fr.stack, none⟩ { σ with locals := d.params.zip vs } d.body).1,
       { (evalR E k ⟨some [0, i, 0], fr.stack, none⟩ { σ with locals := d.params.zip vs } d.body).2 with
          locals := σ.locals }) := rfl

theorem callFun_found (p : Prog) (k : Nat) (σ : St) (f : FName) (vs : List Val) {d : FunDef}
    (hf : findFun p f = some d) (hl : d.params.length = vs.length) :
    callFun p (k + 1) σ f vs =
      (conv (eval p k { σ with locals := d.params.zip vs } d.body).1,
       { (eval p k { σ with locals := d.params.zip vs } d.body).2 with locals := σ.locals }) := by
  simp only [callFun, hf, hl, ↓reduceIte]
  rfl

/-- One layer without runtime condition and exit Advice. -/
def layerStep (E : REnv) (k : Nat) (fr : Frame) (σ : St) (l : Layer) (ls : List Layer)
    (t : Target) (vs : List Val) : Outcome × St :=
  match l.adv.before with
  | some g =>
    match runAdvice E k fr.stack σ g fr.occ [] [] vs none with
    | (.val _, σ1) =>
      match l.adv.around with
      | some ga => runAdvice E k fr.stack σ1 ga fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs))
      | none => runLayers E k fr σ1 ls t vs
    | r => r
  | none =>
    match l.adv.around with
    | some ga => runAdvice E k fr.stack σ ga fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs))
    | none => runLayers E k fr σ ls t vs

theorem runLayers_cons_tt (E : REnv) (k : Nat) (fr : Frame) (σ : St) {l : Layer}
    (ls : List Layer) (t : Target) (vs : List Val) (hgt : l.guard = .tt) (hnx : NoExitA l.adv) :
    runLayers E (k + 2) fr σ (l :: ls) t vs = layerStep E k fr σ l ls t vs := by
  simp only [runLayers, hgt, evalGuard, runLayer]
  rw [finish_noExit _ hnx]
  unfold layerStep
  cases l.adv.before with
  | none => cases l.adv.around <;> rfl
  | some g =>
    simp only []
    rcases runAdvice E k fr.stack σ g fr.occ [] [] vs none with ⟨o, s⟩
    cases o <;> cases l.adv.around <;> rfl

/-- One unframed layer without exit Advice. -/
def uStep (E : REnv) (k : Nat) (c : Ctx) (σ : St) (l : Layer) (ls : List Layer) (f : NamedCall)
    (es : List Expr) (o : Occ) : Outcome × St :=
  match l.adv.before with
  | some g =>
    match runAdvice E k c.stack σ g o [] [] [] none with
    | (.val _, σ1) => runU E k c σ1 ls f es o
    | r => r
  | none => runU E k c σ ls f es o

theorem runU_cons (E : REnv) (k : Nat) (c : Ctx) (σ : St) {l : Layer} (ls : List Layer)
    (f : NamedCall) (es : List Expr) (o : Occ) (hnx : NoExitA l.adv) :
    runU E (k + 1) c σ (l :: ls) f es o = uStep E k c σ l ls f es o := by
  simp only [runU]
  rw [finish_noExit _ hnx]
  unfold uStep
  cases l.adv.before with
  | none => rfl
  | some g =>
    simp only []
    rcases runAdvice E k c.stack σ g o [] [] [] none with ⟨o', s⟩
    cases o' <;> rfl

theorem zip_nogen {xs : List Name} (h : ∀ x ∈ xs, isGenName x = false) (vs : List Val) :
    stripL (xs.zip vs) = xs.zip vs :=
  stripL_nogen (fun b hb => h b.1 (List.of_mem_zip hb).1)

theorem advLocals_nogen (g : Gen) (o : Occ) {lead : List Name} (lv vs : List Val)
    (pr : Option (Cont × List Val)) (h : ∀ x ∈ lead, isGenName x = false) :
    stripL (advLocals g o lead lv vs pr) = advLocals g o lead lv vs pr := by
  unfold advLocals
  apply zip_nogen
  intro x hx
  rcases List.mem_append.1 hx with hx | hx
  · exact h x hx
  · split at hx
    · simp only [argNames, List.mem_map] at hx
      obtain ⟨_, _, rfl⟩ := hx; rfl
    · simp at hx

theorem strip_with_nogen {σw σr : St} (hh : SameHeap σr σw) {l : List (Name × Val)}
    (hl : stripL l = l) : strip { σw with locals := l } = { σr with locals := l } := by
  simp only [strip, hl]
  exact (st_with_locals_eq hh l).symm

/-! ## Forward simulation: a terminating reference run is matched by the woven program -/

section Forward

variable {E : REnv} {W : WEnv} {q : Prog}

/-- Expressions. The reference state is `strip σw`. -/
def FE (E : REnv) (W : WEnv) (q : Prog) (n : Nat) : Prop :=
  ∀ md c σw e r, MOK W q md c e → ArgsP c (strip σw) → CfOK W c.stack (strip σw) →
    evalR E n c (strip σw) e = r →
    r.1 ≠ .oof →
    ∃ σw', Ev q σw (tr W md e) (r.1, σw') ∧ strip σw' = r.2 ∧ LocRel σw.locals σw'.locals

def FL (E : REnv) (W : WEnv) (q : Prog) (n : Nat) : Prop :=
  ∀ md c σw es i r, MOKL W q md c es i → ArgsP c (strip σw) → CfOK W c.stack (strip σw) →
    evalListR E n c (strip σw) es i = r → r.1 ≠ .inr .oof →
    ∃ σw', EvL q σw (trL W md i es) (r.1, σw') ∧ strip σw' = r.2 ∧ LocRel σw.locals σw'.locals

/-- Calls of program functions (execution layers). -/
def FC (E : REnv) (W : WEnv) (q : Prog) (n : Nat) : Prop :=
  ∀ s σr σw f vs r, CfOK W s σr → SameHeap σr σw → callR E n s σr f vs = r → r.1 ≠ .oof →
    ∃ σw', EvC q σw (.user f) vs (r.1, σw') ∧ SameHeap r.2 σw'

def FT (E : REnv) (W : WEnv) (q : Prog) (n : Nat) : Prop :=
  ∀ fr σr σw t vs r, CfOK W fr.stack σr → TgtOK W q fr.occ t → vs.length = fr.occ.argc →
    SameHeap σr σw → runTarget E n fr σr t vs = r → r.1 ≠ .oof →
    ∃ σw', EvC q σw (tgtName fr.occ t) vs (r.1, σw') ∧ SameHeap r.2 σw'

/-- The layers `ls` against the continuation helper `K_j`. -/
def FLs (E : REnv) (W : WEnv) (q : Prog) (n : Nat) : Prop :=
  ∀ fr σr σw ls t vs j r, CfOK W fr.stack σr ∧ FrOK W fr → KOK W q fr.occ j ls t →
    vs.length = fr.occ.argc →
    SameHeap σr σw → runLayers E n fr σr ls t vs = r → r.1 ≠ .oof →
    ∃ σw', EvC q σw (kName fr.occ j) vs (r.1, σw') ∧ SameHeap r.2 σw'

def UOK (q : Prog) (o : Occ) (j : Nat) (L : List Layer) : Prop :=
  InQ q (unframedDefs o j L) ∧
    ∀ l ∈ L, LayerOK l ∧ l.adv.around = none ∧ l.adv.readsArgs = false

def FU (E : REnv) (W : WEnv) (q : Prog) (n : Nat) : Prop :=
  ∀ π c σw L (s : NamedCall) es j r, c.pos = some π → CfOK W c.stack (strip σw) → c.proceed = none →
    UOK q ⟨.call, π, s, es.length⟩ j L → MOKL W q (.user π) c es 0 →
    runU E n c (strip σw) L s es ⟨.call, π, s, es.length⟩ = r → r.1 ≠ .oof →
    ∃ σw', Ev q σw (unframedCode ⟨.call, π, s, es.length⟩ s (trL W (.user π) 0 es) j L)
      (r.1, σw') ∧ strip σw' = r.2 ∧ LocRel σw.locals σw'.locals

/-- Advice code against its helper `d`. -/
def FA (E : REnv) (W : WEnv) (q : Prog) (n : Nat) : Prop :=
  ∀ s σr σw g o lead lv vs pr pk d r, CfOK W s σr → SameHeap σr σw → findFun q d.name = some d →
    d.params = lead ++ (if g.withArgs || pr.isSome then argNames o.argc else []) →
    d.body = tr W (.adv pk) (g.code o) → PrRel W q s pr pk → (g.code o).adviceOK pk.isSome = true →
    lv.length = lead.length → ((g.withArgs || pr.isSome) = true → vs.length = o.argc) →
    (∀ x ∈ lead, isGenName x = false) → (∀ k vs', pr = some (k, vs') → vs' = vs ∧ lead = []) →
    runAdvice E n s σr g o lead lv vs pr = r → r.1 ≠ .oof →
    ∃ σw', EvC q σw d.name (lv ++ (if g.withArgs || pr.isSome then vs else [])) (r.1, σw') ∧
      SameHeap r.2 σw'

structure FP (E : REnv) (W : WEnv) (q : Prog) (n : Nat) : Prop where
  e : FE E W q n
  l : FL E W q n
  c : FC E W q n
  t : FT E W q n
  ls : FLs E W q n
  u : FU E W q n
  a : FA E W q n

theorem fwd_a {n : Nat} (ih : ∀ k < n, FP E W q k) : FA E W q n := by
  intro st σr σw g o lead lv vs pr pk d r hcf hh hf hp hb hpr hok hlv hvs hlead hpr' hr hro
  match n, ih, hr with
  | 0, _, hr => subst hr; exact absurd rfl hro
  | k + 1, ih, hr =>
    rw [runAdvice_succ] at hr
    rcases h0 : evalR E k ⟨none, st, pr⟩ { σr with locals := advLocals g o lead lv vs pr }
      (g.code o) with ⟨o0, s0⟩
    rw [h0] at hr
    subst hr
    have ho0 : o0 ≠ .oof := by intro h; subst h; exact hro rfl
    have hs0 := strip_with_nogen hh (advLocals_nogen g o lv vs pr hlead)
    have hargs : ArgsP ⟨none, st, pr⟩ (strip { σw with locals := advLocals g o lead lv vs pr }) := by
      intro k' vs' hk
      simp only at hk
      obtain ⟨rfl, rfl⟩ := hpr' k' vs' hk
      rw [hs0]
      have hlv0 : lv = [] := List.eq_nil_of_length_eq_zero (by simpa using hlv)
      subst hlv0 hk
      have hl := hvs (by simp)
      simp only [Option.isSome_some, Bool.or_true, ↓reduceIte, advLocals, List.nil_append]
      rw [← hl]
      exact argsInv_zip _
    obtain ⟨σw1, ev1, hs1, _⟩ := (ih k (by omega)).e (.adv pk) ⟨none, st, pr⟩
      { σw with locals := advLocals g o lead lv vs pr } (g.code o) (o0, s0)
      ⟨rfl, trivial, hpr, hok⟩ hargs (by rw [hs0]; exact hcf) (by rw [hs0]; exact h0) ho0
    have hlen : d.params.length = (lv ++ (if g.withArgs || pr.isSome then vs else [])).length := by
      rw [hp]
      by_cases hw : (g.withArgs || pr.isSome) = true
      · simp only [hw, ↓reduceIte, List.length_append, argNames, List.length_map,
          List.length_range, hlv, hvs hw]
      · simp only [Bool.not_eq_true] at hw
        simp [hw, hlv]
    have ev1' : Ev q { σw with locals := d.params.zip (lv ++ (if g.withArgs || pr.isSome then vs else [])) }
        d.body (o0, σw1) := by
      rw [hp, hb]; exact ev1
    refine ⟨_, evc_body hf hlen ev1', ?_⟩
    rw [← hs1]
    exact ⟨rfl, rfl, rfl⟩

theorem fwd_t {n : Nat} (ih : ∀ k < n, FP E W q k) : FT E W q n := by
  intro fr σr σw t vs r hcf htg hvs hh hr hro
  match n, ih, hr with
  | 0, _, hr => subst hr; exact absurd rfl hro
  | k + 1, ih, hr =>
    cases t with
    | call f =>
      simp only [runTarget] at hr
      exact (ih k (by omega)).c fr.stack σr σw f vs r hcf hh hr hro
    | exec i d =>
      obtain ⟨hpos, hlen, hpu, hbody, hfd, hin⟩ := htg
      rw [runTarget_exec] at hr
      rcases h0 : evalR E k ⟨some [0, i, 0], fr.stack, none⟩
        { σr with locals := d.params.zip vs } d.body with ⟨o0, s0⟩
      rw [h0] at hr
      subst hr
      have ho0 : o0 ≠ .oof := by intro h; subst h; exact hro rfl
      have hs0 := strip_with_nogen hh (l := d.params.zip vs)
        (zip_nogen (fun x hx => isGenName_of_isUser (hpu x hx)) vs)
      obtain ⟨σw1, ev1, hs1, _⟩ := (ih k (by omega)).e (.user [0, i, 0])
        ⟨some [0, i, 0], fr.stack, none⟩ { σw with locals := d.params.zip vs } d.body (o0, s0)
        ⟨rfl, trivial, rfl, hbody, hin⟩ (fun _ _ h => by cases h) (by rw [hs0]; exact hcf)
        (by rw [hs0]; exact h0) ho0
      refine ⟨_, evc_body hfd (by simp [hlen, hvs]) ev1, ?_⟩
      rw [← hs1]
      exact ⟨rfl, rfl, rfl⟩

end Forward

theorem wFun_user (W : WEnv) (i : Nat) {d : FunDef} {f : String} (hname : d.name = .user f) :
    wFun W i d =
      if (W.layers ⟨.exec, [0, i], f, d.params.length⟩).isEmpty &&
          (W.entries ⟨.exec, [0, i], f, d.params.length⟩).isEmpty then
        (⟨d.name, d.params, (wE W [0, i, 0] d.body).1⟩, (wE W [0, i, 0] d.body).2)
      else
        (⟨d.name, d.params, cfWrap (W.entries ⟨.exec, [0, i], f, d.params.length⟩)
            (.call (kName ⟨.exec, [0, i], f, d.params.length⟩ 0) (d.params.map .var))⟩,
         (wE W [0, i, 0] d.body).2 ++
           kDefs ⟨.exec, [0, i], f, d.params.length⟩ (W.entries ⟨.exec, [0, i], f, d.params.length⟩)
             (.call (.aux [0, i] 0 .body) (argVars d.params.length)) 0
             (W.layers ⟨.exec, [0, i], f, d.params.length⟩) ++
           [⟨.aux [0, i] 0 .body, d.params, (wE W [0, i, 0] d.body).1⟩]) := by
  simp only [wFun, hname]

theorem evl_advArgs {p : Prog} {σ : St} {g : Gen} {vs : List Val} {n : Nat}
    (hvs : g.withArgs = true → vs.length = n) (h : g.withArgs = true → ArgsInv σ.locals vs) :
    EvL p σ ([] ++ if g.withArgs then argVars n else [])
      (.inl ([] ++ if g.withArgs then vs else []), σ) := by
  cases hw : g.withArgs
  · exact evl_nil σ
  · simp only [↓reduceIte, List.nil_append]
    exact evl_argVars (hvs hw) (h hw)

section Forward2

variable {E : REnv} {W : WEnv} {q : Prog}

/-- A Before helper call in the woven code against `runAdvice`. -/
theorem fwd_before_call {k : Nat} (ha : FA E W q k) {o : Occ} {j : Nat} {adv : Advice} {g : Gen}
    (hLD : InQ q (layerDefs o j adv)) (hb : adv.before = some g) (hwf : adv.WF)
    {s : List Occ} {σr σw : St} {xs : List Expr} {vs : List Val} (hcf : CfOK W s σr)
    (hh : SameHeap σr σw)
    (hvs : g.withArgs = true → vs.length = o.argc)
    (hxs : EvL q σw ([] ++ if g.withArgs then xs else []) (.inl ([] ++ if g.withArgs then vs else []), σw))
    {r : Outcome × St} (hr : runAdvice E k s σr g o [] [] vs none = r) (hro : r.1 ≠ .oof) :
    ∃ σw', Ev q σw (advCall o j .before g [] xs) (r.1, σw') ∧ SameHeap r.2 σw' ∧
      σw'.locals = σw.locals ∧ ∀ v, r.1 ≠ .ret v := by
  have hd := layerDefs_before hLD hb
  have hok : (g.code o).adviceOK false = true := by
    have := hwf.1; rw [hb] at this; exact this o
  obtain ⟨σw', ev, hh'⟩ := ha s σr σw g o [] [] vs none none (advDef o j .before g []) r hcf hh hd
    (by simp [advDef]) rfl trivial hok rfl (by simpa using hvs) (by simp) (by simp) hr hro
  simp only [Option.isSome_none, Bool.or_false, List.nil_append] at ev
  refine ⟨σw', ev_call (by simpa using hxs) ev, hh', ev.locals, ev.noret⟩

/-- An Around helper call in the woven code against `runAdvice` with a continuation. -/
theorem fwd_around_call {k : Nat} (ha : FA E W q k) {fr : Frame} {j : Nat} {adv : Advice}
    {g : Gen} {ls : List Layer} {t : Target}
    (hLD : InQ q (layerDefs fr.occ j adv)) (hga : adv.around = some g) (hwf : adv.WF)
    (hfr : FrOK W fr) (hk' : KOK W q fr.occ (j + 1) ls t)
    {σr σw : St} {vs : List Val} (hcf : CfOK W fr.stack σr) (hh : SameHeap σr σw)
    (hvs : vs.length = fr.occ.argc)
    (hargs : ArgsInv σw.locals vs)
    {r : Outcome × St} (hr : runAdvice E k fr.stack σr g fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs)) = r)
    (hro : r.1 ≠ .oof) :
    ∃ σw', Ev q σw (.call (.aux fr.occ.pos j .around) (argVars fr.occ.argc)) (r.1, σw') ∧
      SameHeap r.2 σw' ∧ σw'.locals = σw.locals ∧ ∀ v, r.1 ≠ .ret v := by
  have hd := layerDefs_around hLD hga
  have hok : (g.code fr.occ).adviceOK true = true := by
    have := hwf.2.1; rw [hga] at this; exact this fr.occ
  obtain ⟨σw', ev, hh'⟩ := ha fr.stack σr σw g fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs))
    (some (kName fr.occ (j + 1), fr.occ.argc))
    ⟨.aux fr.occ.pos j .around, argNames fr.occ.argc,
      substProceed (kName fr.occ (j + 1)) fr.occ.argc (g.code fr.occ)⟩ r hcf hh hd (by simp) rfl
    ⟨j + 1, rfl, rfl, ⟨rfl, hfr⟩, hk', hvs⟩ hok rfl (fun _ => hvs) (by simp)
    (by intro k' vs' h; simp only [Option.some.injEq, Prod.mk.injEq] at h; exact ⟨h.2.symm, rfl⟩)
    hr hro
  simp only [Option.isSome_some, Bool.or_true, ↓reduceIte, List.nil_append] at ev
  exact ⟨σw', ev_call (evl_argVars hvs hargs) ev, hh', ev.locals, ev.noret⟩

theorem cfok_enter {W : WEnv} {o : Occ} (hnd : (W.entries o).Nodup) {s : List Occ} {σ : St}
    (hcf : CfOK W s σ) :
    CfOK W (pushIf (!(W.entries o).isEmpty) o s) (setCf (entF (W.entries o) σ.cflow) σ) := by
  unfold CfOK setCf
  simp only []
  rw [hcf]
  cases h : (W.entries o).isEmpty
  · simp only [Bool.not_false, pushIf, ↓reduceIte]
    exact entF_cnt W o s hnd
  · rw [List.isEmpty_iff.1 h]; rfl

theorem fwd_c (S : Setting E W q) {n : Nat} (ih : ∀ k < n, FP E W q k) : FC E W q n := by
  intro st σr σw f vs r hcf hh hr hro
  match n, ih, hr with
  | 0, _, hr => subst hr; exact absurd rfl hro
  | k + 1, ih, hr =>
    simp only [callR] at hr
    rcases hfu : findUser E.prog f with _ | ⟨i, d⟩
    · rw [hfu] at hr
      subst hr
      exact ⟨σw, evc_none (S.funNone f hfu), hh⟩
    · rw [hfu] at hr
      obtain ⟨hname, hpu, hnd, hbody, hfd, hin⟩ := S.funSome f i d hfu
      rw [wFun_user W i hname] at hfd hin
      have hlay := S.layers ⟨.exec, [0, i], f, d.params.length⟩
      have hent := S.entries ⟨.exec, [0, i], f, d.params.length⟩
      simp only [hlay, hent] at hr
      split at hr
      · rename_i hl
        by_cases hB : ((W.layers ⟨.exec, [0, i], f, d.params.length⟩).isEmpty &&
            (W.entries ⟨.exec, [0, i], f, d.params.length⟩).isEmpty) = true
        · simp only [hB, ↓reduceIte] at hfd hin
          simp only [Bool.and_eq_true] at hB
          rw [List.isEmpty_iff.1 hB.1, List.isEmpty_iff.1 hB.2] at hr
          simp only [List.isEmpty_nil, Bool.not_true, pushIf, Bool.false_eq_true, ↓reduceIte] at hr
          match k, ih, hr with
          | 0, _, hr => subst hr; exact absurd rfl hro
          | 1, _, hr => simp [runLayers, runTarget] at hr; subst hr; exact absurd rfl hro
          | k + 2, ih, hr =>
            simp only [runLayers] at hr
            rw [runTarget_exec] at hr
            simp only [] at hr
            rcases h0 : evalR E k ⟨some [0, i, 0], st, none⟩
              { σr with locals := d.params.zip vs } d.body with ⟨o0, s0⟩
            rw [h0] at hr
            subst hr
            have ho0 : o0 ≠ .oof := by intro h; subst h; exact hro rfl
            have hs0 := strip_with_nogen hh (l := d.params.zip vs)
              (zip_nogen (fun x hx => isGenName_of_isUser (hpu x hx)) vs)
            obtain ⟨σw1, ev1, hs1, _⟩ := (ih k (by omega)).e (.user [0, i, 0])
              ⟨some [0, i, 0], st, none⟩ { σw with locals := d.params.zip vs } d.body (o0, s0)
              ⟨rfl, trivial, rfl, hbody,
                InQ.append (a := (wE W [0, i, 0] d.body).2) (b := []) (by simpa using hin) |>.1⟩
              (fun _ _ h => by cases h) (by rw [hs0]; exact hcf) (by rw [hs0]; exact h0) ho0
            refine ⟨_, evc_body hfd hl ev1, ?_⟩
            rw [← hs1]
            exact ⟨rfl, rfl, rfl⟩
        · simp only [hB, Bool.false_eq_true, ↓reduceIte] at hfd hin
          obtain ⟨hin1, hin2⟩ := InQ.append hin
          obtain ⟨hin1, hin3⟩ := InQ.append hin1
          have hkok : KOK W q ⟨.exec, [0, i], f, d.params.length⟩ 0
              (W.layers ⟨.exec, [0, i], f, d.params.length⟩) (.exec i d) :=
            ⟨hin3, S.layerOK _, rfl, rfl, hpu, hbody, hin2 _ (List.mem_singleton_self _), hin1⟩
          have hfr : FrOK W ⟨⟨.exec, [0, i], f, d.params.length⟩,
              !(W.entries ⟨.exec, [0, i], f, d.params.length⟩).isEmpty,
              pushIf (!(W.entries ⟨.exec, [0, i], f, d.params.length⟩).isEmpty)
                ⟨.exec, [0, i], f, d.params.length⟩ st⟩ :=
            ⟨rfl, fun h => ⟨st, by simp only at h; simp [pushIf, h]⟩⟩
          have hcnt := cfok_enter (S.entriesNodup ⟨.exec, [0, i], f, d.params.length⟩) hcf
          have hpres : r.2.cflow = σr.cflow := by
            rw [← hr]
            exact cflow_of_mapCf ((ref_setCf E S.refOK k).2.2.2.2.1 _ σr _ (.exec i d) vs σr.cflow
              (S.layerOK _) hbody)
          have hrr := congrArg (mapCf (entF (W.entries ⟨.exec, [0, i], f, d.params.length⟩) σr.cflow)) hr
          rw [← (ref_setCf E S.refOK k).2.2.2.2.1 _ _ _ (.exec i d) _ _ (S.layerOK _) hbody] at hrr
          obtain ⟨σK, evK, hhK⟩ := (ih k (by omega)).ls _
            (setCf (entF (W.entries ⟨.exec, [0, i], f, d.params.length⟩) σr.cflow) σr)
            ({ ({ σw with locals := d.params.zip vs } : St) with
              cflow := entF (W.entries ⟨.exec, [0, i], f, d.params.length⟩) σw.cflow } : St)
            _ (.exec i d) vs 0 _ ⟨hcnt, hfr⟩ hkok hl.symm
            ⟨hh.1, hh.2.1, by simp only [setCf]; rw [hh.2.2]⟩ hrr hro
          have evv := evl_vars (p := q) (σ := ({ ({ σw with locals := d.params.zip vs } : St) with
              cflow := entF (W.entries ⟨.exec, [0, i], f, d.params.length⟩) σw.cflow } : St))
            d.params vs hl (read_zip hnd hl ({ σw with
              cflow := entF (W.entries ⟨.exec, [0, i], f, d.params.length⟩) σw.cflow } : St))
          have evw := ev_cfWrap (σ := { σw with locals := d.params.zip vs })
            (ids := W.entries ⟨.exec, [0, i], f, d.params.length⟩) (ev_call (site := .ordinary) evv evK)
          have ev := evc_body hfd hl evw
          rw [conv_of_noret evK.noret] at ev
          refine ⟨_, ev, hhK.1, hhK.2.1, ?_⟩
          show r.2.cflow = extF (W.entries ⟨.exec, [0, i], f, d.params.length⟩).reverse σK.cflow
          rw [← hhK.2.2]
          simp only [mapCf, setCf]
          rw [extF_entF, hpres, hh.2.2]
      · rename_i hl
        subst hr
        exact ⟨σw, evc_arity hfd (by split <;> exact hl), hh⟩

end Forward2

/-! ## Exit Advice in the woven code (extension A)

The woven layer code `layerCode` is `afW (atW (befW (arW inner)))`: AfterReturning
binds the value and calls its helper, Before runs ahead, AfterThrowing catches and
rethrows, After is a final block. The same AfterThrowing and After wrappers, guarded by
the entered flag, form `umWrap`. The lemmas relate each wrapper to the matching step
`fin1`, `fin2`, `fin3` of `finish`, forwards (`AdvF`) and backwards (`AdvB`). -/

section ExitA

variable {q : Prog}



/-! ## Exit Advice in the woven code -/

/-- AfterReturning around `inner`. -/
def arW (o : Occ) (j : Nat) (ar : Option Gen) (args : List Expr) (inner : Expr) : Expr :=
  match ar with
  | some g => .letIn (Name.gen o.pos 0 j) inner
      (.seq (advCall o j .afterReturning g [.var (Name.gen o.pos 0 j)] args)
        (.var (Name.gen o.pos 0 j)))
  | none => inner

/-- Before ahead of `core`. -/
def befW (o : Occ) (j : Nat) (bf : Option Gen) (args : List Expr) (core : Expr) : Expr :=
  match bf with
  | some g => .seq (advCall o j .before g [] args) core
  | none => core

/-- An exit Advice call, skipped when the flag `f` is set. -/
def guardW : Option Name → Expr → Expr
  | none, c => c
  | some f, c => .ite (.var f) (.lit .unit) c

/-- AfterThrowing: catch, run the Advice, rethrow. -/
def atW (o : Occ) (j : Nat) (gd : Option Name) (x : Name) (at' : Option Gen)
    (args : List Expr) (b : Expr) : Expr :=
  match at' with
  | some g => .tryCatch b x
      (.seq (guardW gd (advCall o j .afterThrowing g [.var x] args)) (.throw (.var x)))
  | none => b

/-- After: a final block. -/
def afW (o : Occ) (j : Nat) (gd : Option Name) (af : Option Gen) (args : List Expr)
    (b : Expr) : Expr :=
  match af with
  | some g => .tryFinally b (guardW gd (advCall o j .after g [] args))
  | none => b

theorem layerCode_eq (o : Occ) (j : Nat) (adv : Advice) (args : List Expr) (inner : Expr) :
    layerCode o j adv args inner =
      afW o j none adv.after args (atW o j none (Name.gen o.pos 1 j) adv.afterThrowing args
        (befW o j adv.before args (arW o j adv.afterReturning args inner))) := by
  unfold layerCode afW atW befW arW
  cases adv.after <;> cases adv.afterThrowing <;> cases adv.before <;>
    cases adv.afterReturning <;> rfl

theorem umWrap_cons (o : Occ) (flag : Name) (j : Nat) (l : Layer) (rest : List (Nat × Layer))
    (b : Expr) :
    umWrap o flag ((j, l) :: rest) b =
      umWrap o flag rest (afW o j (some flag) l.adv.after (List.replicate o.argc (.lit .unit))
        (atW o j (some flag) (Name.gen o.pos 4 j) l.adv.afterThrowing
          (List.replicate o.argc (.lit .unit)) b)) := by
  simp only [umWrap]
  cases l.adv.afterThrowing <;> cases l.adv.after <;> rfl

/-- The guard flag, if any, is `false`. -/
def GOK : Option Name → List (Name × Val) → Prop
  | none, _ => True
  | some f, l => lookupLocal f l = some (.bool false)

theorem gok_push {gd : Option Name} {x : Name} {l : List (Name × Val)} (v : Val)
    (hx : ∀ f, gd = some f → x ≠ f) (h : GOK gd l) : GOK gd ((x, v) :: l) := by
  cases gd with
  | none => trivial
  | some f =>
    simp only [GOK, lookupLocal] at h ⊢
    have : f ≠ x := fun e => hx f rfl e.symm
    simp [this, h]

theorem flag_push {f x : Name} {l : List (Name × Val)} {w : Val} (v : Val) (hx : x ≠ f)
    (h : lookupLocal f l = some w) : lookupLocal f ((x, v) :: l) = some w := by
  have : f ≠ x := fun e => hx e.symm
  simp [lookupLocal, this, h]

/-! ### Fuel-indexed results that are eventually constant -/

def Evt {α : Type} (f : Nat → α) (a : α) : Prop := ∃ n0, ∀ N, n0 ≤ N → f N = a

theorem Evt.const {α : Type} (a : α) : Evt (fun _ => a) a := ⟨0, fun _ _ => rfl⟩

/-! ### Small facts on `finish` -/

theorem fin1_none (run : RunF) (σ : St) (o : Outcome) : fin1 run none σ o = (o, σ) := by
  cases o <;> rfl

theorem fin1_nv (run : RunF) (ar : Option Gen) (σ : St) {o : Outcome} (h : ∀ v, o ≠ .val v) :
    fin1 run ar σ o = (o, σ) := by
  cases o with
  | val v => exact absurd rfl (h v)
  | _ => cases ar <;> rfl

theorem fin2_none (run : RunF) (r : Outcome × St) : fin2 run none r = r := by
  obtain ⟨o, σ⟩ := r; cases o <;> rfl

theorem fin2_ne (run : RunF) (at' : Option Gen) {o : Outcome} (σ : St) (h : ∀ v, o ≠ .exn v) :
    fin2 run at' (o, σ) = (o, σ) := by
  cases o with
  | exn v => exact absurd rfl (h v)
  | _ => cases at' <;> rfl

theorem fin3_none (run : RunF) (r : Outcome × St) : fin3 run none r = r := by
  obtain ⟨o, σ⟩ := r; cases o <;> rfl

theorem fin3_some (run : RunF) (g : Gen) {o : Outcome} (σ : St) (h : o ≠ .oof) :
    fin3 run (some g) (o, σ) =
      match run g [] [] σ with
      | (.val _, σ') => (o, σ')
      | r => r := by
  cases o with
  | oof => exact absurd rfl h
  | _ => rfl

theorem fin3_oof (run : RunF) (af : Option Gen) (σ : St) : fin3 run af (.oof, σ) = (.oof, σ) := by
  cases af <;> rfl

/-- Non-value outcomes stay non-values through AfterThrowing and After. -/
theorem fin23_nv (run : RunF) (at' af : Option Gen) {o : Outcome} (σ : St) (h : NV o)
    (h' : (fin3 run af (fin2 run at' (o, σ))).1 ≠ .oof) :
    NV (fin3 run af (fin2 run at' (o, σ))).1 := by
  refine ⟨h', fun v hv => ?_⟩
  have h2 : ∀ v, (fin2 run at' (o, σ)).1 ≠ .val v := by
    intro w hw
    cases o with
    | val u => exact h.2 u rfl
    | oof => exact h.1 rfl
    | ret u => cases at' <;> simp [fin2] at hw
    | exn u =>
      cases at' with
      | none => simp [fin2] at hw
      | some g =>
        simp only [fin2] at hw
        revert hw
        rcases run g [.exn] [u] σ with ⟨o', s'⟩
        cases o' <;> simp
  revert hv
  generalize hr2 : fin2 run at' (o, σ) = r2 at h2
  obtain ⟨o2, s2⟩ := r2
  cases af with
  | none => rw [fin3_none]; exact h2 v
  | some g =>
    cases o2 with
    | val u => exact absurd rfl (h2 u)
    | oof => simp [fin3]
    | _ =>
      simp only [fin3]
      rcases run g [] [] s2 with ⟨o', s'⟩
      cases o' <;> simp

theorem ev_guardW_true {p : Prog} {σ : St} {f : Name} {c : Expr}
    (hg : lookupLocal f σ.locals = some (.bool true)) :
    Ev p σ (guardW (some f) c) (.val .unit, σ) := by
  have hx : σ.read f = some (.bool true) := by simp only [St.read, hg]
  exact ev_ite_true (ev_var hx) (ev_lit σ .unit)

theorem ev_guardW {p : Prog} {gd : Option Name} {σ : St} {c : Expr} {r : Outcome × St}
    (hg : GOK gd σ.locals) (h : Ev p σ c r) : Ev p σ (guardW gd c) r := by
  cases gd with
  | none => exact h
  | some f =>
    simp only [GOK] at hg
    have hx : σ.read f = some (.bool false) := by simp only [St.read, hg]
    exact ev_ite_false (ev_var hx) h

/-! ### Advice helper calls against the reference runner -/

/-- Forward: a woven helper call simulates the reference runner `run`. -/
def AdvF (q : Prog) (run : RunF) (o : Occ) (j : Nat) (role : Role) (g : Gen)
    (lead : List Name) (args : List Expr) (P : List (Name × Val) → Prop) (Q : St → Prop) : Prop :=
  ∀ σr σw (leadE : List Expr) (lv : List Val) (r : Outcome × St), Q σr → SameHeap σr σw →
    P σw.locals →
    (∀ rest rv, EvL q σw rest (.inl rv, σw) → EvL q σw (leadE ++ rest) (.inl (lv ++ rv), σw)) →
    lv.length = lead.length → run g lead lv σr = r → r.1 ≠ .oof →
    ∃ σw', Ev q σw (advCall o j role g leadE args) (r.1, σw') ∧ SameHeap r.2 σw' ∧
      σw'.locals = σw.locals ∧ ∀ v, r.1 ≠ .ret v

theorem lead_nil {p : Prog} {σ : St} :
    ∀ rest rv, EvL p σ rest (.inl rv, σ) → EvL p σ ([] ++ rest) (.inl ([] ++ rv), σ) :=
  fun _ _ h => by simpa using h

theorem lead_var {p : Prog} {σ : St} {x : Name} {v : Val} (hx : σ.read x = some v) :
    ∀ rest rv, EvL p σ rest (.inl rv, σ) → EvL p σ ([.var x] ++ rest) (.inl ([v] ++ rv), σ) :=
  fun _ _ h => evl_cons (ev_var hx) h

theorem read_push_self (σ : St) (x : Name) (v : Val) : (σ.push x v).read x = some v := by
  simp [St.read, St.push, lookupLocal]

theorem pop_push (σ : St) (x : Name) (v : Val) : (σ.push x v).pop = σ := by
  cases σ; rfl

theorem evl_units {p : Prog} (σ : St) : ∀ n : Nat,
    EvL p σ (List.replicate n (Expr.lit .unit)) (.inl (List.replicate n Val.unit), σ)
  | 0 => evl_nil σ
  | n + 1 => evl_cons (ev_lit σ .unit) (evl_units σ n)

theorem advF_of_FA {E : REnv} {W : WEnv} {q : Prog} {k : Nat} (ha : FA E W q k) {s : List Occ}
    {o : Occ} {j : Nat} {role : Role} {g : Gen} {lead : List Name} {args : List Expr}
    {vs : List Val} {P : List (Name × Val) → Prop}
    (hd : findFun q (.aux o.pos j role) = some (advDef o j role g lead))
    (hok : (g.code o).adviceOK false = true) (hlead : ∀ x ∈ lead, isGenName x = false)
    (hvs : g.withArgs = true → vs.length = o.argc)
    (hargs : ∀ σ : St, P σ.locals → g.withArgs = true → EvL q σ args (.inl vs, σ)) :
    AdvF q (fun g' lead' lv σ => runAdvice E k s σ g' o lead' lv vs none) o j role g lead
      args P (CfOK W s) := by
  intro σr σw leadE lv r hcf hh hP hle hlv hr hro
  obtain ⟨σw', ev, hh'⟩ := ha s σr σw g o lead lv vs none none (advDef o j role g lead) r hcf hh hd
    (by simp [advDef]) rfl trivial hok hlv (by simpa using hvs) hlead (by simp) hr hro
  simp only [Option.isSome_none, Bool.or_false] at ev
  have hev : EvL q σw (leadE ++ if g.withArgs then args else [])
      (.inl (lv ++ if g.withArgs then vs else []), σw) := by
    apply hle
    cases hw : g.withArgs
    · exact evl_nil σw
    · exact hargs σw hP hw
  exact ⟨σw', ev_call hev ev, hh', ev.locals, ev.noret⟩

theorem fwd_arW {run : RunF} {o : Occ} {j : Nat} {ar : Option Gen} {args : List Expr}
    {P : List (Name × Val) → Prop} (hP : ∀ x v l, isGenName x = true → P l → P ((x, v) :: l))
    {Q : St → Prop} (hA : ∀ g, ar = some g → AdvF q run o j .afterReturning g [.result] args P Q)
    {σw σw2 σr2 : St} {inner : Expr} {o2 : Outcome} (hin : Ev q σw inner (o2, σw2))
    (hq : Q σr2) (hh : SameHeap σr2 σw2) (hp : P σw2.locals) {r : Outcome × St}
    (hr : fin1 run ar σr2 o2 = r) (hro : r.1 ≠ .oof) :
    ∃ σw', Ev q σw (arW o j ar args inner) (r.1, σw') ∧ SameHeap r.2 σw' ∧
      σw'.locals = σw2.locals ∧ ((∀ v, o2 ≠ .ret v) → ∀ v, r.1 ≠ .ret v) := by
  cases o2 with
  | oof => rw [fin1_nv run ar σr2 (by simp)] at hr; subst hr; exact absurd rfl hro
  | exn w =>
    rw [fin1_nv run ar σr2 (by simp)] at hr; subst hr
    refine ⟨σw2, ?_, hh, rfl, fun h => h⟩
    cases ar with
    | none => exact hin
    | some g => exact ev_letIn_nv hin ⟨by simp, by simp⟩
  | ret w =>
    rw [fin1_nv run ar σr2 (by simp)] at hr; subst hr
    refine ⟨σw2, ?_, hh, rfl, fun h => h⟩
    cases ar with
    | none => exact hin
    | some g => exact ev_letIn_nv hin ⟨by simp, by simp⟩
  | val v =>
    cases ar with
    | none => rw [fin1_none] at hr; subst hr; exact ⟨σw2, hin, hh, rfl, fun h => h⟩
    | some g =>
      simp only [fin1] at hr
      rcases h0 : run g [.result] [v] σr2 with ⟨o0, s0⟩
      rw [h0] at hr
      have ho0 : o0 ≠ .oof := by intro h; subst h; subst hr; exact hro rfl
      obtain ⟨σw3, ev3, hh3, hl3, hnr3⟩ := hA g rfl σr2 (σw2.push (Name.gen o.pos 0 j) v)
        [.var (Name.gen o.pos 0 j)] [v] (o0, s0) hq ⟨hh.1, hh.2.1, hh.2.2⟩ (hP _ _ _ rfl hp)
        (lead_var (read_push_self _ _ _)) rfl h0 ho0
      have hrd : σw3.read (Name.gen o.pos 0 j) = some v := by
        simp only [St.read, hl3, St.push, lookupLocal, ↓reduceIte]
      have hpop : σw3.pop.locals = σw2.locals := by simp [St.pop, hl3, St.push]
      cases o0 with
      | val u =>
        simp only [] at hr; subst hr
        exact ⟨σw3.pop, ev_letIn hin (ev_seq ev3 (ev_var hrd)), ⟨hh3.1, hh3.2.1, hh3.2.2⟩,
          hpop, fun _ => by simp⟩
      | exn u =>
        simp only [] at hr; subst hr
        exact ⟨σw3.pop, ev_letIn hin (ev_seq_nv ev3 ⟨by simp, by simp⟩),
          ⟨hh3.1, hh3.2.1, hh3.2.2⟩, hpop, fun _ => by simp⟩
      | ret u => exact absurd rfl (hnr3 u)
      | oof => exact absurd rfl ho0

theorem fwd_atW {run : RunF} {o : Occ} {j : Nat} {gd : Option Name} {x : Name}
    {at' : Option Gen} {args : List Expr} {P : List (Name × Val) → Prop}
    (hP : ∀ y v l, isGenName y = true → P l → P ((y, v) :: l)) (hxg : isGenName x = true)
    (hxf : ∀ f, gd = some f → x ≠ f)
    {Q : St → Prop} (hA : ∀ g, at' = some g → AdvF q run o j .afterThrowing g [.exn] args P Q)
    {σw σw1 σr1 : St} {b : Expr} {o1 : Outcome} (hb : Ev q σw b (o1, σw1))
    (hq : Q σr1) (hh : SameHeap σr1 σw1) (hp : P σw1.locals) (hg : GOK gd σw1.locals)
    {r : Outcome × St} (hr : fin2 run at' (o1, σr1) = r) (hro : r.1 ≠ .oof) :
    ∃ σw', Ev q σw (atW o j gd x at' args b) (r.1, σw') ∧ SameHeap r.2 σw' ∧
      σw'.locals = σw1.locals ∧ ((∀ v, o1 ≠ .ret v) → ∀ v, r.1 ≠ .ret v) := by
  cases at' with
  | none => rw [fin2_none] at hr; subst hr; exact ⟨σw1, hb, hh, rfl, fun h => h⟩
  | some g =>
    cases o1 with
    | exn v =>
      simp only [fin2] at hr
      rcases h0 : run g [.exn] [v] σr1 with ⟨o0, s0⟩
      rw [h0] at hr
      have ho0 : o0 ≠ .oof := by intro h; subst h; subst hr; exact hro rfl
      obtain ⟨σw3, ev3, hh3, hl3, hnr3⟩ := hA g rfl σr1 (σw1.push x v) [.var x] [v] (o0, s0)
        hq ⟨hh.1, hh.2.1, hh.2.2⟩ (hP _ _ _ hxg hp) (lead_var (read_push_self _ _ _)) rfl h0 ho0
      have hg3 : GOK gd (σw1.push x v).locals := gok_push v hxf hg
      have hev := ev_guardW hg3 ev3
      have hrd : σw3.read x = some v := by
        simp only [St.read, hl3, St.push, lookupLocal, ↓reduceIte]
      have hpop : σw3.pop.locals = σw1.locals := by simp [St.pop, hl3, St.push]
      cases o0 with
      | val u =>
        simp only [] at hr; subst hr
        exact ⟨σw3.pop, ev_tryCatch hb (ev_seq hev (ev_throw (ev_var hrd))),
          ⟨hh3.1, hh3.2.1, hh3.2.2⟩, hpop, fun _ => by simp⟩
      | exn u =>
        simp only [] at hr; subst hr
        exact ⟨σw3.pop, ev_tryCatch hb (ev_seq_nv hev ⟨by simp, by simp⟩),
          ⟨hh3.1, hh3.2.1, hh3.2.2⟩, hpop, fun _ => by simp⟩
      | ret u => exact absurd rfl (hnr3 u)
      | oof => exact absurd rfl ho0
    | oof => rw [fin2_ne _ _ _ (by simp)] at hr; subst hr; exact absurd rfl hro
    | val w =>
      rw [fin2_ne _ _ _ (by simp)] at hr; subst hr
      exact ⟨σw1, ev_tryCatch_ne hb (by simp), hh, rfl, fun h => h⟩
    | ret w =>
      rw [fin2_ne _ _ _ (by simp)] at hr; subst hr
      exact ⟨σw1, ev_tryCatch_ne hb (by simp), hh, rfl, fun h => h⟩

theorem fwd_afW {run : RunF} {o : Occ} {j : Nat} {gd : Option Name} {af : Option Gen}
    {args : List Expr} {P : List (Name × Val) → Prop}
    {Q : St → Prop} (hA : ∀ g, af = some g → AdvF q run o j .after g [] args P Q)
    {σw σw1 σr1 : St} {b : Expr} {o1 : Outcome} (hb : Ev q σw b (o1, σw1))
    (hq : Q σr1) (hh : SameHeap σr1 σw1) (hp : P σw1.locals) (hg : GOK gd σw1.locals)
    {r : Outcome × St} (hr : fin3 run af (o1, σr1) = r) (hro : r.1 ≠ .oof) :
    ∃ σw', Ev q σw (afW o j gd af args b) (r.1, σw') ∧ SameHeap r.2 σw' ∧
      σw'.locals = σw1.locals ∧ ((∀ v, o1 ≠ .ret v) → ∀ v, r.1 ≠ .ret v) := by
  cases af with
  | none => rw [fin3_none] at hr; subst hr; exact ⟨σw1, hb, hh, rfl, fun h => h⟩
  | some g =>
    have ho1 : o1 ≠ .oof := by intro h; subst h; rw [fin3_oof] at hr; subst hr; exact hro rfl
    rw [fin3_some _ _ _ ho1] at hr
    rcases h0 : run g [] [] σr1 with ⟨o0, s0⟩
    rw [h0] at hr
    have ho0 : o0 ≠ .oof := by intro h; subst h; subst hr; exact hro rfl
    obtain ⟨σw3, ev3, hh3, hl3, hnr3⟩ := hA g rfl σr1 σw1 [] [] (o0, s0) hq hh hp lead_nil rfl h0 ho0
    have hev := ev_guardW hg ev3
    cases o0 with
    | val u =>
      simp only [] at hr; subst hr
      exact ⟨σw3, ev_tryFinally hb hev, hh3, hl3, fun h => h⟩
    | exn u =>
      simp only [] at hr; subst hr
      exact ⟨σw3, ev_tryFinally_nv hb hev ⟨by simp, by simp⟩, hh3, hl3, fun _ => by simp⟩
    | ret u => exact absurd rfl (hnr3 u)
    | oof => exact absurd rfl ho0

/-! ### The exit Advice helpers of one layer -/

theorem exitF_of_FA {E : REnv} {W : WEnv} {q : Prog} {k : Nat} (ha : FA E W q k) {s : List Occ}
    {o : Occ}
    {j : Nat} {adv : Advice} (hLD : InQ q (layerDefs o j adv)) (hwf : adv.WF)
    {args : List Expr} {vs : List Val} {P : List (Name × Val) → Prop}
    (hargs : ∀ g, (adv.afterReturning = some g ∨ adv.afterThrowing = some g ∨
        adv.after = some g) → g.withArgs = true →
      vs.length = o.argc ∧ ∀ σ : St, P σ.locals → EvL q σ args (.inl vs, σ)) :
    (∀ g, adv.afterReturning = some g → AdvF q
      (fun g' lead' lv σ => runAdvice E k s σ g' o lead' lv vs none) o j .afterReturning g
      [.result] args P (CfOK W s)) ∧
    (∀ g, adv.afterThrowing = some g → AdvF q
      (fun g' lead' lv σ => runAdvice E k s σ g' o lead' lv vs none) o j .afterThrowing g
      [.exn] args P (CfOK W s)) ∧
    (∀ g, adv.after = some g → AdvF q
      (fun g' lead' lv σ => runAdvice E k s σ g' o lead' lv vs none) o j .after g
      [] args P (CfOK W s)) := by
  refine ⟨fun g hg => ?_, fun g hg => ?_, fun g hg => ?_⟩
  · exact advF_of_FA ha (hLD (advDef o j .afterReturning g [.result]) (by simp [layerDefs, hg]))
      (by have := hwf.2.2.1; rw [hg] at this; exact this o) (by simp [isGenName])
      (fun hw => (hargs g (.inl hg) hw).1) (fun σ hp hw => (hargs g (.inl hg) hw).2 σ hp)
  · exact advF_of_FA ha (hLD (advDef o j .afterThrowing g [.exn]) (by simp [layerDefs, hg]))
      (by have := hwf.2.2.2.1; rw [hg] at this; exact this o) (by simp [isGenName])
      (fun hw => (hargs g (.inr (.inl hg)) hw).1)
      (fun σ hp hw => (hargs g (.inr (.inl hg)) hw).2 σ hp)
  · exact advF_of_FA ha (hLD (advDef o j .after g []) (by simp [layerDefs, hg]))
      (by have := hwf.2.2.2.2; rw [hg] at this; exact this o) (by simp)
      (fun hw => (hargs g (.inr (.inr hg)) hw).1)
      (fun σ hp hw => (hargs g (.inr (.inr hg)) hw).2 σ hp)

/-! ### Exit Advice for operand failures of framed calls (`umWrap`) -/

theorem unresolvedR_cons (E : REnv) (N : Nat) (s : List Occ) (σ : St) (l : Layer)
    (ls : List Layer) (o : Occ) (out : Outcome) :
    unresolvedR E (N + 1) s σ (l :: ls) o out =
      unresolvedR E N s (finish (fun g lead vals σ' =>
          runAdvice E N s σ' g o lead vals (List.replicate o.argc .unit) none) l.adv σ out).2 ls o
        (finish (fun g lead vals σ' =>
          runAdvice E N s σ' g o lead vals (List.replicate o.argc .unit) none) l.adv σ out).1 := by
  simp only [unresolvedR]

/-- The helpers of the layers of `ums` are in `q`, with well-formed Advice code. -/
def UMOK (q : Prog) (o : Occ) (ums : List (Nat × Layer)) : Prop :=
  ∀ jl ∈ ums, InQ q (layerDefs o jl.1 jl.2.adv) ∧ jl.2.adv.WF

theorem units_args {q : Prog} (o : Occ) (adv : Advice) :
    ∀ g, (adv.afterReturning = some g ∨ adv.afterThrowing = some g ∨ adv.after = some g) →
      g.withArgs = true → (List.replicate o.argc Val.unit).length = o.argc ∧
        ∀ σ : St, (fun _ : List (Name × Val) => True) σ.locals →
          EvL q σ (List.replicate o.argc (Expr.lit .unit)) (.inl (List.replicate o.argc .unit), σ) :=
  fun _ _ _ => ⟨by simp, fun σ _ => evl_units σ _⟩

theorem fwd_umWrap_true {q : Prog} {o : Occ} {flag : Name} (hflag : ∀ j, Name.gen o.pos 4 j ≠ flag) :
    ∀ (ums : List (Nat × Layer)) (b : Expr) (σw σb : St) (ob : Outcome), Ev q σw b (ob, σb) →
      lookupLocal flag σb.locals = some (.bool true) → Ev q σw (umWrap o flag ums b) (ob, σb)
  | [], _, _, _, _, hb, _ => hb
  | (j, l) :: rest, b, σw, σb, ob, hb, ht => by
    rw [umWrap_cons]
    refine fwd_umWrap_true hflag rest _ σw σb ob ?_ ht
    have h1 : Ev q σw (atW o j (some flag) (Name.gen o.pos 4 j) l.adv.afterThrowing
        (List.replicate o.argc (.lit .unit)) b) (ob, σb) := by
      cases hat : l.adv.afterThrowing with
      | none => exact hb
      | some g =>
        cases ob with
        | exn v =>
          have hfl := flag_push v (hflag j) ht
          have := ev_tryCatch hb (ev_seq (ev_guardW_true (p := q)
            (c := advCall o j .afterThrowing g [.var (Name.gen o.pos 4 j)]
              (List.replicate o.argc (.lit .unit))) hfl)
            (ev_throw (ev_var (read_push_self σb (Name.gen o.pos 4 j) v))))
          simp only [pop_push] at this
          exact this
        | _ => exact ev_tryCatch_ne hb (by simp)
    cases haf : l.adv.after with
    | none => exact h1
    | some g => exact ev_tryFinally h1 (ev_guardW_true ht)

/-- The exit steps of `finish` keep a property of the state that the runner keeps. -/
theorem fin1_pres {run : RunF} {Q : St → Prop} {ar : Option Gen}
    (h : ∀ g, ar = some g → ∀ lead lv σ, Q σ → Q (run g lead lv σ).2) {σ : St} (o : Outcome)
    (hq : Q σ) : Q (fin1 run ar σ o).2 := by
  unfold fin1
  cases o <;> cases har : ar <;> try exact hq
  rename_i v g
  have := h g har [.result] [v] σ hq
  simp only []
  rcases hx : run g [.result] [v] σ with ⟨o', s'⟩
  rw [hx] at this
  cases o' <;> exact this

theorem fin2_pres {run : RunF} {Q : St → Prop} {at' : Option Gen}
    (h : ∀ g, at' = some g → ∀ lead lv σ, Q σ → Q (run g lead lv σ).2) {r : Outcome × St}
    (hq : Q r.2) : Q (fin2 run at' r).2 := by
  obtain ⟨o, σ⟩ := r
  unfold fin2
  cases o <;> cases hat : at' <;> try exact hq
  rename_i v g
  have := h g hat [.exn] [v] σ hq
  simp only []
  rcases hx : run g [.exn] [v] σ with ⟨o', s'⟩
  rw [hx] at this
  cases o' <;> exact this

theorem fin3_pres {run : RunF} {Q : St → Prop} {af : Option Gen}
    (h : ∀ g, af = some g → ∀ lead lv σ, Q σ → Q (run g lead lv σ).2) {r : Outcome × St}
    (hq : Q r.2) : Q (fin3 run af r).2 := by
  obtain ⟨o, σ⟩ := r
  unfold fin3
  cases o <;> cases haf : af <;> try exact hq
  all_goals
    rename_i g
    have := h g haf [] [] σ hq
    simp only []
    rcases hx : run g [] [] σ with ⟨o', s'⟩
    rw [hx] at this
    cases o' <;> exact this

/-- Exit Advice keeps the counters. -/
theorem exit_pres {E : REnv} {W : WEnv} {q : Prog} (S : Setting E W q) {adv : Advice}
    (hwf : adv.WF) (N : Nat) (st s : List Occ) (o : Occ) (vs : List Val) :
    ∀ g, ExitGen adv g → ∀ lead lv σ, CfOK W s σ →
      CfOK W s (runAdvice E N st σ g o lead lv vs none).2 :=
  fun _ hg _ _ _ hcf => cfok_a (pr := none) S (exitGen_noEE hwf hg o) trivial hcf rfl

theorem fwd_umWrap_false {E : REnv} {W : WEnv} {q : Prog} (S : Setting E W q) {K : Nat}
    (hA : ∀ k < K, FA E W q k)
    {o : Occ} {flag : Name} (hflag : ∀ j, Name.gen o.pos 4 j ≠ flag) {s : List Occ} :
    ∀ (ums : List (Nat × Layer)) (N : Nat) (b : Expr) (σw σb σr : St) (ob : Outcome)
      (r : Outcome × St), UMOK q o ums → N ≤ K → Ev q σw b (ob, σb) → NV ob →
      lookupLocal flag σb.locals = some (.bool false) → CfOK W s σr → SameHeap σr σb →
      unresolvedR E N s σr (ums.map (·.2)) o ob = r → r.1 ≠ .oof →
      ∃ σw', Ev q σw (umWrap o flag ums b) (r.1, σw') ∧ SameHeap r.2 σw' ∧
        σw'.locals = σb.locals
  | [], N, b, σw, σb, σr, ob, r, _, _, hb, _, _, _, hh, hr, hro => by
    match N, hr with
    | 0, hr => simp only [unresolvedR] at hr; subst hr; exact absurd rfl hro
    | N + 1, hr =>
      simp only [List.map_nil, unresolvedR] at hr; subst hr; exact ⟨σb, hb, hh, rfl⟩
  | (j, l) :: rest, N, b, σw, σb, σr, ob, r, hU, hN, hb, hnv, hfl, hcf, hh, hr, hro => by
    match N, hr with
    | 0, hr => simp only [unresolvedR] at hr; subst hr; exact absurd rfl hro
    | N + 1, hr =>
      rw [List.map_cons, unresolvedR_cons] at hr
      obtain ⟨hLD, hwf⟩ : InQ q (layerDefs o j l.adv) ∧ l.adv.WF := hU (j, l) (List.mem_cons_self ..)
      have hU' : UMOK q o rest := fun jl h => hU jl (List.mem_cons_of_mem _ h)
      obtain ⟨_, hAT, hAF⟩ := exitF_of_FA (P := fun _ => True) (s := s) (hA N (by omega)) hLD hwf
        (units_args (q := q) o l.adv)
      have hpr := exit_pres S hwf N s s o (List.replicate o.argc .unit)
      rw [finish_eq, fin1_nv _ _ _ hnv.2] at hr
      have hcf2 := fin2_pres (r := (ob, σr)) (at' := l.adv.afterThrowing)
        (fun g hg => hpr g (.inr (.inl hg))) hcf
      rcases h2 : fin2 (fun g lead vals σ' =>
          runAdvice E N s σ' g o lead vals (List.replicate o.argc .unit) none)
          l.adv.afterThrowing (ob, σr) with ⟨o2, s2⟩
      rw [h2] at hr hcf2
      have hcf1 := fin3_pres (r := (o2, s2)) (af := l.adv.after)
        (fun g hg => hpr g (.inr (.inr hg))) hcf2
      rcases h3 : fin3 (fun g lead vals σ' =>
          runAdvice E N s σ' g o lead vals (List.replicate o.argc .unit) none)
          l.adv.after (o2, s2) with ⟨o1, s1⟩
      rw [h3] at hr hcf1
      have ho1 : o1 ≠ .oof := by
        intro h; subst h
        have := unresolvedR_oof E N s s1 (rest.map (·.2)) o
        rw [hr] at this; exact hro this
      have ho2 : o2 ≠ .oof := by
        intro h; subst h; rw [fin3_oof] at h3
        simp only [Prod.mk.injEq] at h3; exact ho1 h3.1.symm
      obtain ⟨σw2, ev2, hh2, hl2, _⟩ := fwd_atW (P := fun _ => True) (gd := some flag)
        (x := Name.gen o.pos 4 j) (fun _ _ _ _ _ => trivial) rfl (fun f hf => by cases hf; exact hflag j) hAT hb hcf hh trivial hfl h2 ho2
      have hfl2 : lookupLocal flag σw2.locals = some (.bool false) := by rw [hl2]; exact hfl
      obtain ⟨σw1, ev1, hh1, hl1, _⟩ := fwd_afW (gd := some flag) hAF ev2 hcf2 hh2 trivial hfl2 h3 ho1
      have hnv1 : NV o1 := by
        have := fin23_nv (fun g lead vals σ' =>
          runAdvice E N s σ' g o lead vals (List.replicate o.argc .unit) none)
          l.adv.afterThrowing l.adv.after σr hnv (by rw [h2, h3]; exact ho1)
        rw [h2, h3] at this; exact this
      obtain ⟨σw', ev', hh', hl'⟩ := fwd_umWrap_false S hA hflag rest N _ σw σw1 s1 o1 r hU'
        (by omega) ev1 hnv1 (by rw [hl1, hl2]; exact hfl) hcf1 hh1 hr hro
      rw [umWrap_cons]
      exact ⟨σw', ev', hh', by rw [hl', hl1, hl2]⟩

/-! ### Layers with exit Advice in the reference semantics -/

theorem argsInv_push_gen {vs : List Val} :
    ∀ (x : Name) (v : Val) (l : List (Name × Val)), isGenName x = true → ArgsInv l vs →
      ArgsInv ((x, v) :: l) vs := by
  intro x v l hx h i hi
  have hne : Name.arg i ≠ x := by intro e; subst e; simp [isGenName] at hx
  simp only [lookupLocal, hne, ↓reduceIte]; exact h i hi

theorem noArgs_exit {adv : Advice} (h : adv.readsArgs = false) {g : Gen}
    (hg : adv.afterReturning = some g ∨ adv.afterThrowing = some g ∨ adv.after = some g) :
    g.withArgs = false := by
  rcases hg with hg | hg | hg <;>
  · simp only [Advice.readsArgs, hg, genReads, Bool.or_eq_false_iff] at h
    simp_all

theorem noArgs_before {adv : Advice} (h : adv.readsArgs = false) :
    genReads adv.before = false := by
  simp only [Advice.readsArgs, Bool.or_eq_false_iff] at h
  exact h.1.1.1

theorem runLayers_cons_fin (E : REnv) (k : Nat) (fr : Frame) (σ : St) {l : Layer}
    (ls : List Layer) (t : Target) (vs : List Val) (hgt : l.guard = .tt) :
    runLayers E (k + 2) fr σ (l :: ls) t vs =
      finish (fun g lead vals σ' => runAdvice E k fr.stack σ' g fr.occ lead vals vs none) l.adv
        (layerStep E k fr σ l ls t vs).2 (layerStep E k fr σ l ls t vs).1 := by
  simp only [runLayers, hgt, evalGuard, runLayer]
  unfold layerStep
  cases l.adv.before with
  | none => cases l.adv.around <;> rfl
  | some g =>
    simp only []
    rcases runAdvice E k fr.stack σ g fr.occ [] [] vs none with ⟨o, s⟩
    cases o <;> cases l.adv.around <;> rfl

theorem runU_cons_fin (E : REnv) (k : Nat) (c : Ctx) (σ : St) (l : Layer) (ls : List Layer)
    (f : NamedCall) (es : List Expr) (o : Occ) :
    runU E (k + 1) c σ (l :: ls) f es o =
      finish (fun g lead vals σ' => runAdvice E k c.stack σ' g o lead vals [] none) l.adv
        (uStep E k c σ l ls f es o).2 (uStep E k c σ l ls f es o).1 := by
  simp only [runU]
  unfold uStep
  cases l.adv.before with
  | none => rfl
  | some g =>
    simp only []
    rcases runAdvice E k c.stack σ g o [] [] [] none with ⟨o', s⟩
    cases o' <;> rfl

theorem fin1_locals {run : RunF}
    (hrun : ∀ g lead vals σ, (run g lead vals σ).2.locals = σ.locals) (ar : Option Gen) (σ : St)
    (o : Outcome) : (fin1 run ar σ o).2.locals = σ.locals := by
  unfold fin1
  cases o <;> cases ar <;> try rfl
  rename_i v g
  have := hrun g [.result] [v] σ
  (try simp only [])
  rcases hx : run g [.result] [v] σ with ⟨o', s⟩
  rw [hx] at this
  cases o' <;> exact this

theorem fin2_locals {run : RunF}
    (hrun : ∀ g lead vals σ, (run g lead vals σ).2.locals = σ.locals) (at' : Option Gen)
    (r : Outcome × St) : (fin2 run at' r).2.locals = r.2.locals := by
  obtain ⟨o, s⟩ := r
  unfold fin2
  cases o <;> cases at' <;> try rfl
  rename_i v g
  have := hrun g [.exn] [v] s
  (try simp only [])
  rcases hx : run g [.exn] [v] s with ⟨o', s'⟩
  rw [hx] at this
  cases o' <;> exact this

theorem fin3_locals {run : RunF}
    (hrun : ∀ g lead vals σ, (run g lead vals σ).2.locals = σ.locals) (af : Option Gen)
    (r : Outcome × St) : (fin3 run af r).2.locals = r.2.locals := by
  obtain ⟨o, s⟩ := r
  unfold fin3
  cases o <;> cases af <;> try rfl
  all_goals
    rename_i g
    have := hrun g [] [] s
    (try simp only [])
    rcases hx : run g [] [] s with ⟨o', s'⟩
    rw [hx] at this
    cases o' <;> exact this

theorem evalListR_inr (E : REnv) : ∀ n c σ es i o σ',
    evalListR E n c σ es i = (.inr o, σ') → ∀ v, o ≠ .val v
  | 0, _, _, _, _, _, _, h => by simp only [evalListR, Prod.mk.injEq, Sum.inr.injEq] at h; rw [← h.1]; simp
  | _ + 1, _, _, [], _, _, _, h => by simp [evalListR] at h
  | n + 1, c, σ, e :: es, i, o, σ', h => by
    simp only [evalListR] at h
    rcases h1 : evalR E n (c.child i) σ e with ⟨o1, s1⟩
    rw [h1] at h
    cases o1 with
    | val v =>
      simp only [] at h
      rcases h2 : evalListR E n c s1 es (i + 1) with ⟨vs | o2, s2⟩
      · rw [h2] at h; simp at h
      · rw [h2] at h
        simp only [Prod.mk.injEq, Sum.inr.injEq] at h
        rw [← h.1]; exact evalListR_inr E n c s1 es (i + 1) o2 s2 h2
    | _ =>
      simp only [Prod.mk.injEq, Sum.inr.injEq] at h
      rw [← h.1]; simp

theorem indexed_filter_snd (p : Layer → Bool) : ∀ (L : List Layer) (i : Nat),
    ((indexed L i).filter (fun jl => p jl.2)).map (·.2) = L.filter p
  | [], _ => rfl
  | l :: L, i => by
    simp only [indexed, List.filter_cons]
    cases p l <;> simp [indexed_filter_snd p L (i + 1)]

theorem ums_map (L : List Layer) :
    (((indexed L 0).filter (fun jl => jl.2.guard.isTT)).reverse.map (·.2)) =
      (L.filter (·.guard.isTT)).reverse := by
  rw [List.map_reverse, indexed_filter_snd (fun l => l.guard.isTT) L 0]

theorem kDefs_layerDefs {q : Prog} {o : Occ} {ids : List Nat} {tgt : Expr} :
    ∀ (L : List Layer) (j : Nat),
    InQ q (kDefs o ids tgt j L) → ∀ jl ∈ indexed L j, InQ q (layerDefs o jl.1 jl.2.adv)
  | [], _, _, _, h => by simp [indexed] at h
  | l :: L, j, hK, jl, h => by
    obtain ⟨_, hLD, hKD⟩ := kDefs_cons_find hK
    simp only [indexed, List.mem_cons] at h
    rcases h with rfl | h
    · exact hLD
    · exact kDefs_layerDefs L (j + 1) hKD jl h

theorem evt_finish {run : Nat → RunF} {adv : Advice} {step : Nat → Outcome × St} {o2 : Outcome}
    {σr2 : St} {r1 r2 r : Outcome × St} (hs : Evt step (o2, σr2))
    (h1 : Evt (fun N => fin1 (run N) adv.afterReturning σr2 o2) r1)
    (h2 : Evt (fun N => fin2 (run N) adv.afterThrowing r1) r2)
    (h3 : Evt (fun N => fin3 (run N) adv.after r2) r) :
    Evt (fun N => finish (run N) adv (step N).2 (step N).1) r := by
  obtain ⟨n0, e0⟩ := hs
  obtain ⟨n1, e1⟩ := h1
  obtain ⟨n2, e2⟩ := h2
  obtain ⟨n3, e3⟩ := h3
  simp only at e1 e2 e3
  refine ⟨max (max n0 n1) (max n2 n3), fun N hN => ?_⟩
  simp only []
  rw [finish_eq, e0 N (by omega)]
  simp only []
  rw [e1 N (by omega), e2 N (by omega), e3 N (by omega)]

theorem evt_layerStep_nob {E : REnv} {fr : Frame} {σr : St} {l : Layer} {ls : List Layer}
    {t : Target} {vs : List Val} {r : Outcome × St}
    (hb : l.adv.before = none)
    (h : (∃ ga, l.adv.around = some ga ∧
            RvA E fr.stack σr ga fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs)) r) ∨
          (l.adv.around = none ∧ RvLs E fr σr ls t vs r)) :
    Evt (fun N => layerStep E N fr σr l ls t vs) r := by
  rcases h with ⟨ga, ha, h⟩ | ⟨ha, h⟩
  · obtain ⟨n0, e0⟩ := h.get
    refine ⟨n0, fun N hN => ?_⟩
    simp only [layerStep, hb, ha]
    exact e0 N hN
  · obtain ⟨n0, e0⟩ := h.get
    refine ⟨n0, fun N hN => ?_⟩
    simp only [layerStep, hb, ha]
    exact e0 N hN

theorem evt_layerStep_b {E : REnv} {fr : Frame} {σr σ1 : St} {l : Layer} {ls : List Layer}
    {t : Target} {vs : List Val} {g : Gen} {v : Val} {r : Outcome × St}
    (hb : l.adv.before = some g) (h1 : RvA E fr.stack σr g fr.occ [] [] vs none (.val v, σ1))
    (h : (∃ ga, l.adv.around = some ga ∧
            RvA E fr.stack σ1 ga fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs)) r) ∨
          (l.adv.around = none ∧ RvLs E fr σ1 ls t vs r)) :
    Evt (fun N => layerStep E N fr σr l ls t vs) r := by
  obtain ⟨n1, e1⟩ := h1.get
  rcases h with ⟨ga, ha, h⟩ | ⟨ha, h⟩
  · obtain ⟨n0, e0⟩ := h.get
    refine ⟨max n0 n1, fun N hN => ?_⟩
    simp only [layerStep, hb]
    rw [e1 N (by omega)]
    simp only [ha]
    exact e0 N (by omega)
  · obtain ⟨n0, e0⟩ := h.get
    refine ⟨max n0 n1, fun N hN => ?_⟩
    simp only [layerStep, hb]
    rw [e1 N (by omega)]
    simp only [ha]
    exact e0 N (by omega)

theorem evt_layerStep_bnv {E : REnv} {fr : Frame} {σr σ1 : St} {l : Layer} {ls : List Layer}
    {t : Target} {vs : List Val} {g : Gen} {o1 : Outcome}
    (hb : l.adv.before = some g) (h1 : RvA E fr.stack σr g fr.occ [] [] vs none (o1, σ1))
    (hv : NV o1) : Evt (fun N => layerStep E N fr σr l ls t vs) (o1, σ1) := by
  obtain ⟨n1, e1⟩ := h1.get
  refine ⟨n1, fun N hN => ?_⟩
  simp only [layerStep, hb]
  rw [e1 N hN]
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem evt_uStep_nob {E : REnv} {c : Ctx} {σr : St} {l : Layer} {ls : List Layer} {f : NamedCall}
    {es : List Expr} {o : Occ} {r : Outcome × St} (hb : l.adv.before = none)
    (h : RvU E c σr ls f es o r) : Evt (fun N => uStep E N c σr l ls f es o) r := by
  obtain ⟨n0, e0⟩ := h.get
  refine ⟨n0, fun N hN => ?_⟩
  simp only [uStep, hb]
  exact e0 N hN

theorem evt_uStep_b {E : REnv} {c : Ctx} {σr σ1 : St} {l : Layer} {ls : List Layer} {f : NamedCall}
    {es : List Expr} {o : Occ} {g : Gen} {v : Val} {r : Outcome × St}
    (hb : l.adv.before = some g) (h1 : RvA E c.stack σr g o [] [] [] none (.val v, σ1))
    (h : RvU E c σ1 ls f es o r) : Evt (fun N => uStep E N c σr l ls f es o) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n0, e0⟩ := h.get
  refine ⟨max n0 n1, fun N hN => ?_⟩
  simp only [uStep, hb]
  rw [e1 N (by omega)]
  exact e0 N (by omega)

theorem evt_uStep_bnv {E : REnv} {c : Ctx} {σr σ1 : St} {l : Layer} {ls : List Layer}
    {f : NamedCall} {es : List Expr} {o : Occ} {g : Gen} {o1 : Outcome}
    (hb : l.adv.before = some g) (h1 : RvA E c.stack σr g o [] [] [] none (o1, σ1)) (hv : NV o1) :
    Evt (fun N => uStep E N c σr l ls f es o) (o1, σ1) := by
  obtain ⟨n1, e1⟩ := h1.get
  refine ⟨n1, fun N hN => ?_⟩
  simp only [uStep, hb]
  rw [e1 N hN]
  rcases nv_cases hv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl

theorem rvu_of_evt {E : REnv} {c : Ctx} {σr : St} {l : Layer} {ls : List Layer} {f : NamedCall}
    {es : List Expr} {o : Occ} {r : Outcome × St}
    (h : Evt (fun N => finish (fun g lead vals σ' => runAdvice E N c.stack σ' g o lead vals [] none)
      l.adv (uStep E N c σr l ls f es o).2 (uStep E N c σr l ls f es o).1) r)
    (hro : r.1 ≠ .oof) : RvU E c σr (l :: ls) f es o r := by
  obtain ⟨n0, hn0⟩ := h
  refine ⟨hro, n0 + 1, ?_⟩
  rw [runU_cons_fin E n0 c σr l ls f es o]
  exact hn0 n0 (Nat.le_refl _)

theorem rv_call_framed_evt {E : REnv} {c : Ctx} {σ σ1 : St} {π : Pos} {s : NamedCall}
    {es : List Expr} {out : Outcome} {r : Outcome × St} (hp : c.pos = some π)
    (hfr : framed (E.layers ⟨.call, π, s, es.length⟩) (E.entries ⟨.call, π, s, es.length⟩) = true)
    (h1 : RvL E c σ ((E.prog.resolve (.user s.name) s.site).frameArgs es) 0 (.inr out, σ1))
    (h : Evt (fun N => unresolvedR E N c.stack σ1
      (((E.layers ⟨.call, π, s, es.length⟩).filter (·.guard.isTT)).reverse)
      ⟨.call, π, s, es.length⟩ out) r) (hro : r.1 ≠ .oof) :
    Rv E c σ (.call (.user s.name) es s.site) r := by
  obtain ⟨n1, e1⟩ := h1.get
  obtain ⟨n0, e0⟩ := h
  refine ⟨hro, max n1 n0 + 1, ?_⟩
  simp only [evalR, hp, hfr, ↓reduceIte]
  rw [e1 _ (by omega)]
  exact e0 _ (by omega)

end ExitA

section Forward3

variable {E : REnv} {W : WEnv} {q : Prog}

theorem runLayer_fin (E : REnv) (k : Nat) (fr : Frame) (σ : St) (l : Layer) (ls : List Layer)
    (t : Target) (vs : List Val) :
    runLayer E (k + 1) fr σ l ls t vs =
      finish (fun g lead vals σ' => runAdvice E k fr.stack σ' g fr.occ lead vals vs none) l.adv
        (layerStep E k fr σ l ls t vs).2 (layerStep E k fr σ l ls t vs).1 := by
  simp only [runLayer]
  unfold layerStep
  cases l.adv.before with
  | none => cases l.adv.around <;> rfl
  | some g =>
    simp only []
    rcases runAdvice E k fr.stack σ g fr.occ [] [] vs none with ⟨o, s⟩
    cases o <;> cases l.adv.around <;> rfl

theorem cfok_layerStep (S : Setting E W q) {l : Layer} (hwf : l.adv.WF) {ls : List Layer}
    (hls : LsOK ls) {t : Target} (ht : TgtWF t) {k : Nat} {fr : Frame} {s : List Occ} {σ : St}
    {vs : List Val} (hcf : CfOK W s σ) : CfOK W s (layerStep E k fr σ l ls t vs).2 := by
  obtain ⟨hb, ha, _, _, _⟩ := hwf
  unfold layerStep
  cases hbe : l.adv.before with
  | none =>
    cases hae : l.adv.around with
    | none => exact cfok_ls S hls ht hcf rfl
    | some ga =>
      rw [hae] at ha
      exact cfok_a (pr := some (⟨ls, t, fr⟩, vs)) S (noEE_of_adviceOK true _ (ha fr.occ))
        ⟨hls, ht⟩ hcf rfl
  | some gb =>
    rw [hbe] at hb
    simp only []
    have h1 := cfok_a (pr := none) (st := fr.stack) (lead := []) (lv := []) (vs := vs) (n := k)
      S (noEE_of_adviceOK false _ (hb fr.occ)) trivial hcf rfl
    rcases hx : runAdvice E k fr.stack σ gb fr.occ [] [] vs none with ⟨o, s1⟩
    rw [hx] at h1
    cases o with
    | val v =>
      cases hae : l.adv.around with
      | none => exact cfok_ls S hls ht h1 rfl
      | some ga =>
        rw [hae] at ha
        exact cfok_a (pr := some (⟨ls, t, fr⟩, vs)) S (noEE_of_adviceOK true _ (ha fr.occ))
          ⟨hls, ht⟩ h1 rfl
    | _ => exact h1

/-- The value of a guard as an outcome of its woven code. -/
def gOut : Bool ⊕ Outcome → Outcome
  | .inl b => .val (.bool b)
  | .inr o => o

theorem guard_inr_nv (E : REnv) : ∀ (g : Guard) (m : Nat) (fr : Frame) (σ σ' : St) (vs : List Val)
    (o : Outcome), evalGuard E m fr σ g vs = (.inr o, σ') → ∀ v, o ≠ .val v
  | _, 0, _, _, _, _, _, h => by simp only [evalGuard, Prod.mk.injEq, Sum.inr.injEq] at h; rw [← h.1]; simp
  | .tt, _ + 1, _, _, _, _, _, h => by simp [evalGuard] at h
  | .ff, _ + 1, _, _, _, _, _, h => by simp [evalGuard] at h
  | .and g h, m + 1, fr, σ, σ', vs, o, hg => by
    simp only [evalGuard] at hg
    rcases h1 : evalGuard E m fr σ g vs with ⟨b | o', s1⟩
    · rw [h1] at hg
      cases b
      · simp at hg
      · exact guard_inr_nv E h m fr s1 σ' vs o hg
    · rw [h1] at hg
      simp only [Prod.mk.injEq, Sum.inr.injEq] at hg
      rw [← hg.1]; exact guard_inr_nv E g m fr σ s1 vs o' h1
  | .or g h, m + 1, fr, σ, σ', vs, o, hg => by
    simp only [evalGuard] at hg
    rcases h1 : evalGuard E m fr σ g vs with ⟨b | o', s1⟩
    · rw [h1] at hg
      cases b
      · exact guard_inr_nv E h m fr s1 σ' vs o hg
      · simp at hg
    · rw [h1] at hg
      simp only [Prod.mk.injEq, Sum.inr.injEq] at hg
      rw [← hg.1]; exact guard_inr_nv E g m fr σ s1 vs o' h1
  | .atom (.cflow _ _), _ + 1, _, _, _, _, _, h => by simp [evalGuard] at h
  | .atom (.cflowBelow _ _), _ + 1, _, _, _, _, _, h => by simp [evalGuard] at h
  | .atom (.args _ _), _ + 1, _, _, _, _, _, h => by simp [evalGuard] at h
  | .atom (.test pred), m + 1, fr, σ, σ', vs, o, h => by
    simp only [evalGuard] at h
    rcases h1 : callR E m fr.stack σ pred vs with ⟨o1, s1⟩
    rw [h1] at h
    cases o1 with
    | val v =>
      cases v <;> simp only [Prod.mk.injEq, Sum.inr.injEq, reduceCtorEq, false_and] at h <;>
        (rw [← h.1]; simp [typeError])
    | _ => simp only [Prod.mk.injEq, Sum.inr.injEq] at h; rw [← h.1]; simp

theorem cnt_le_iff (c : Nat) (n : Nat) :
    decide (((c : Nat) : Int) ≤ ((n : Nat) : Int)) = decide (c ≤ n) := by
  simp

theorem fwd_guard (S : Setting E W q) {N : Nat} (hC : ∀ m < N, FC E W q m) (fr : Frame)
    (hfr : FrOK W fr) (vs : List Val) (hvs : vs.length = fr.occ.argc) :
    ∀ (g : Guard) (m : Nat) (σr σw : St) (r : (Bool ⊕ Outcome) × St), m ≤ N →
      CfOK W fr.stack σr → SameHeap σr σw → ArgsInv σw.locals vs →
      evalGuard E m fr σr g vs = r → r.1 ≠ .inr .oof →
      ∃ σw', Ev q σw (guardCode (W.entries fr.occ) g (argVars fr.occ.argc)) (gOut r.1, σw') ∧
        SameHeap r.2 σw' ∧ σw'.locals = σw.locals ∧ ∀ v, gOut r.1 ≠ .ret v := by
  have hentE : E.entries = W.entries := funext S.entries
  intro g
  induction g with
  | tt =>
    intro m σr σw r hm hcf hh hargs hr hro
    match m, hr with
    | 0, hr => subst hr; exact absurd rfl hro
    | m + 1, hr => subst hr; exact ⟨σw, ev_lit σw _, hh, rfl, by simp [gOut, evalGuard]⟩
  | ff =>
    intro m σr σw r hm hcf hh hargs hr hro
    match m, hr with
    | 0, hr => subst hr; exact absurd rfl hro
    | m + 1, hr => subst hr; exact ⟨σw, ev_lit σw _, hh, rfl, by simp [gOut, evalGuard]⟩
  | and g h ihg ihh =>
    intro m σr σw r hm hcf hh hargs hr hro
    match m, hr with
    | 0, hr => subst hr; exact absurd rfl hro
    | m + 1, hr =>
      simp only [evalGuard] at hr
      rcases h1 : evalGuard E m fr σr g vs with ⟨b | o, s1⟩
      · rw [h1] at hr
        obtain ⟨σw1, ev1, hh1, hl1, _⟩ := ihg m σr σw _ (by omega) hcf hh hargs h1 (by simp)
        cases b
        · simp only at hr; subst hr
          exact ⟨σw1, ev_ite_false ev1 (ev_lit _ _), hh1, hl1, by simp [gOut]⟩
        · simp only at hr
          obtain ⟨σw2, ev2, hh2, hl2, hn2⟩ := ihh m s1 σw1 r (by omega) (cfok_g S hcf h1) hh1
            (by rw [hl1]; exact hargs) hr hro
          exact ⟨σw2, ev_ite_true ev1 ev2, hh2, by rw [hl2, hl1], hn2⟩
      · rw [h1] at hr
        simp only at hr; subst hr
        obtain ⟨σw1, ev1, hh1, hl1, hn1⟩ := ihg m σr σw _ (by omega) hcf hh hargs h1 hro
        have hnv : NV o := ⟨fun h => hro (by rw [h]), guard_inr_nv E g m fr σr s1 vs o h1⟩
        exact ⟨σw1, ev_ite_nv ev1 hnv, hh1, hl1, hn1⟩
  | or g h ihg ihh =>
    intro m σr σw r hm hcf hh hargs hr hro
    match m, hr with
    | 0, hr => subst hr; exact absurd rfl hro
    | m + 1, hr =>
      simp only [evalGuard] at hr
      rcases h1 : evalGuard E m fr σr g vs with ⟨b | o, s1⟩
      · rw [h1] at hr
        obtain ⟨σw1, ev1, hh1, hl1, _⟩ := ihg m σr σw _ (by omega) hcf hh hargs h1 (by simp)
        cases b
        · simp only at hr
          obtain ⟨σw2, ev2, hh2, hl2, hn2⟩ := ihh m s1 σw1 r (by omega) (cfok_g S hcf h1) hh1
            (by rw [hl1]; exact hargs) hr hro
          exact ⟨σw2, ev_ite_false ev1 ev2, hh2, by rw [hl2, hl1], hn2⟩
        · simp only at hr; subst hr
          exact ⟨σw1, ev_ite_true ev1 (ev_lit _ _), hh1, hl1, by simp [gOut]⟩
      · rw [h1] at hr
        simp only at hr; subst hr
        obtain ⟨σw1, ev1, hh1, hl1, hn1⟩ := ihg m σr σw _ (by omega) hcf hh hargs h1 hro
        have hnv : NV o := ⟨fun h => hro (by rw [h]), guard_inr_nv E g m fr σr s1 vs o h1⟩
        exact ⟨σw1, ev_ite_nv ev1 hnv, hh1, hl1, hn1⟩
  | atom c =>
    intro m σr σw r hm hcf hh hargs hr hro
    match m, hr with
    | 0, hr => subst hr; exact absurd rfl hro
    | m + 1, hr =>
      have hdepth : ∀ id : Nat, Ev q σw (.cfDepth id) (.val (.int (σw.cflow id)), σw) :=
        fun _ => ⟨by simp, 1, rfl⟩
      have hcw : σw.cflow = cnt W fr.stack := hh.2.2.symm.trans hcf
      cases c with
      | cflow id e =>
        simp only [evalGuard] at hr; subst hr
        refine ⟨σw, ?_, hh, rfl, by simp [gOut]⟩
        have hB : decide ((1 : Int) ≤ ((σw.cflow id : Nat) : Int)) =
            fr.stack.any (fun x => (E.entries x).contains id) := by
          rw [hentE, any_cnt, hcw]; exact decide_eq_decide.mpr (by omega)
        simp only [guardCode, gOut]
        rw [← hB]
        exact ⟨by simp, 4, rfl⟩
      | cflowBelow id e =>
        simp only [evalGuard] at hr; subst hr
        refine ⟨σw, ?_, hh, rfl, by simp [gOut]⟩
        have hB : decide ((if (W.entries fr.occ).contains id then (2 : Int) else 1) ≤
              ((σw.cflow id : Nat) : Int)) =
            (if fr.pushed then fr.stack.drop 1 else fr.stack).any
              (fun x => (E.entries x).contains id) := by
          rw [hentE, hcw]
          obtain ⟨hp1, hp2⟩ := hfr
          cases hpu : fr.pushed
          · have hnil : W.entries fr.occ = [] := by
              rw [hpu] at hp1
              cases h : (W.entries fr.occ).isEmpty
              · rw [h] at hp1; simp at hp1
              · exact List.isEmpty_iff.1 h
            have hc : (W.entries fr.occ).contains id = false := by rw [hnil]; rfl
            simp only [Bool.false_eq_true, ↓reduceIte, any_cnt, hc]
            exact decide_eq_decide.mpr (by omega)
          · obtain ⟨rest, hrest⟩ := hp2 hpu
            simp only [↓reduceIte, hrest, List.drop_succ_cons, List.drop_zero, any_cnt, cnt_cons]
            cases (W.entries fr.occ).contains id <;> simp only [↓reduceIte, Bool.false_eq_true] <;>
              exact decide_eq_decide.mpr (by omega)
        simp only [guardCode, gOut]
        rw [← hB]
        exact ⟨by simp, 4, rfl⟩
      | args pats rest =>
        simp only [evalGuard] at hr; subst hr
        refine ⟨σw, ?_, hh, rfl, by simp [gOut]⟩
        have := ev_prim (op := .matchArgs pats rest) (evl_argVars (p := q) hvs hargs)
        simpa [Prim.apply, guardCode, gOut] using this
      | test pred =>
        simp only [evalGuard] at hr
        rcases h1 : callR E m fr.stack σr pred vs with ⟨o1, s1⟩
        rw [h1] at hr
        have ho1 : o1 ≠ .oof := by
          intro h; subst h; subst hr; exact hro rfl
        obtain ⟨σw1, evc, hh1⟩ := hC m (by omega) fr.stack σr σw pred vs (o1, s1) hcf hh h1 ho1
        have evcall := ev_call_pure (site := .ordinary) (evl_argVars (p := q) hvs hargs) evc
        have hl1 : σw1.locals = σw.locals := evc.locals
        simp only [guardCode]
        cases o1 with
        | val v =>
          cases v with
          | bool b =>
            simp only at hr; subst hr
            cases b
            · exact ⟨σw1, ev_ite_false evcall (ev_lit _ _), hh1, hl1, by simp [gOut]⟩
            · exact ⟨σw1, ev_ite_true evcall (ev_lit _ _), hh1, hl1, by simp [gOut]⟩
          | _ =>
            simp only at hr; subst hr
            exact ⟨σw1, ev_ite_nb evcall (by simp), hh1, hl1, by simp [gOut]⟩
        | oof => exact absurd rfl ho1
        | exn w =>
          simp only at hr; subst hr
          exact ⟨σw1, ev_ite_nv evcall (show NV _ from ⟨by simp [gOut], by simp [gOut]⟩), hh1, hl1,
            by simp [gOut]⟩
        | ret w => exact (evc.noret w rfl).elim

theorem fwd_ls (S : Setting E W q) {n : Nat} (ih : ∀ k < n, FP E W q k) : FLs E W q n := by
  intro fr σr σw ls t vs j r ⟨hcf, hfr⟩ hk hvs hh hr hro
  have hargs : ArgsInv ((argNames fr.occ.argc).zip vs) vs := by rw [← hvs]; exact argsInv_zip vs
  have hlenK : (argNames fr.occ.argc).length = vs.length := by simp [argNames, hvs]
  have hhK : SameHeap σr { σw with locals := (argNames fr.occ.argc).zip vs } :=
    ⟨hh.1, hh.2.1, hh.2.2⟩
  match n, ih, hr with
  | 0, _, hr => subst hr; exact absurd rfl hro
  | k + 1, ih, hr =>
    cases ls with
    | nil =>
      simp only [runLayers] at hr
      obtain ⟨σw1, ev1, hh1⟩ := (ih k (by omega)).t fr σr _ t vs r hcf hk.2.2 hvs hhK hr hro
      have hK := kDefs_nil_find hk.1
      have ev2 : Ev q { σw with locals := (argNames fr.occ.argc).zip vs } (tgtCode fr.occ t)
          (r.1, σw1) := ev_call_pure (evl_argVars hvs hargs) ev1
      have ev := evc_body hK hlenK ev2
      rw [conv_of_noret ev1.noret] at ev
      exact ⟨_, ev, ⟨hh1.1, hh1.2.1, hh1.2.2⟩⟩
    | cons l ls =>
      have hwf := hk.2.1 l (List.mem_cons_self ..)
      obtain ⟨hK, hLD, hKD⟩ := kDefs_cons_find hk.1
      have hk' : KOK W q fr.occ (j + 1) ls t :=
        ⟨hKD, fun l' hl' => hk.2.1 l' (List.mem_cons_of_mem _ hl'), hk.2.2⟩
      have hlsOK : LsOK ls := hk'.2.1
      have htw : TgtWF t := tgtWF_of hk.2.2
      simp only [runLayers] at hr
      rcases hg : evalGuard E k fr σr l.guard vs with ⟨gres, σg⟩
      rw [hg] at hr
      have hgo : gres ≠ .inr .oof := by
        intro h; subst h; simp only at hr; subst hr; exact hro rfl
      obtain ⟨σwg, evg, hhg, hlg, hnrg⟩ := fwd_guard S (N := k) (fun m hm => (ih m (by omega)).c)
        fr hfr vs hvs l.guard k σr _ _ (Nat.le_refl _) hcf hhK hargs hg hgo
      have hcfg : CfOK W fr.stack σg := cfok_g S hcf hg
      have hσwg : σwg = { σwg with locals := (argNames fr.occ.argc).zip vs } := by
        cases σwg; simp only at hlg ⊢; rw [hlg]
      have hargsg : ArgsInv σwg.locals vs := by rw [hlg]; exact hargs
      cases gres with
      | inr o =>
        simp only at hr; subst hr
        have hnv : NV o := ⟨fun h => hro (by rw [h]), guard_inr_nv E _ k fr σr σg vs o hg⟩
        have ev := evc_body hK hlenK (ev_ite_nv evg hnv)
        rw [conv_of_noret hnrg] at ev
        exact ⟨_, ev, ⟨hhg.1, hhg.2.1, hhg.2.2⟩⟩
      | inl b =>
        cases b with
        | false =>
          simp only at hr
          obtain ⟨σK, evK, hhK2⟩ := (ih k (by omega)).ls fr σg σwg ls t vs (j + 1) r ⟨hcfg, hfr⟩
            hk' hvs hhg hr hro
          have ev := evc_body hK hlenK
            (ev_ite_false evg (ev_call (evl_argVars hvs hargsg) evK))
          rw [conv_of_noret evK.noret] at ev
          exact ⟨_, ev, ⟨hhK2.1, hhK2.2.1, hhK2.2.2⟩⟩
        | true =>
          simp only at hr
          have hhK' : SameHeap σg { σwg with locals := (argNames fr.occ.argc).zip vs } :=
            ⟨hhg.1, hhg.2.1, hhg.2.2⟩
          have evg' : Ev q { σw with locals := (argNames fr.occ.argc).zip vs }
              (guardCode (W.entries fr.occ) l.guard (argVars fr.occ.argc))
              (.val (.bool true), { σwg with locals := (argNames fr.occ.argc).zip vs }) := by
            rw [← hσwg]; exact evg
          match k, ih, hr with
          | 0, _, hr => simp [runLayer] at hr; subst hr; exact absurd rfl hro
          | k + 1, ih, hr =>
            have IH := ih k (by omega)
            rw [runLayer_fin E k fr σg l ls t vs] at hr
            rw [layerCode_eq] at hK
            obtain ⟨hAR, hAT, hAF⟩ := exitF_of_FA (P := fun l => ArgsInv l vs) (s := fr.stack) IH.a
              hLD hwf (args := argVars fr.occ.argc) (vs := vs)
              (fun _ _ _ => ⟨hvs, fun σ hp => evl_argVars hvs hp⟩)
            have hpr := exit_pres S hwf k fr.stack fr.stack fr.occ vs
            have hcf2 := cfok_layerStep S hwf hlsOK htw (k := k) (fr := fr) (vs := vs) hcfg
            rcases h2 : layerStep E k fr σg l ls t vs with ⟨o2, σr2⟩
            rw [h2] at hcf2
            rw [h2, finish_eq] at hr
            have hcf1 := fin1_pres (ar := l.adv.afterReturning)
              (fun g hg => hpr g (.inl hg)) o2 hcf2
            rcases h1 : fin1 (fun g lead vals σ' => runAdvice E k fr.stack σ' g fr.occ lead vals vs none)
              l.adv.afterReturning σr2 o2 with ⟨o1, s1⟩
            rw [h1] at hr hcf1
            have hcf3 := fin2_pres (r := (o1, s1)) (at' := l.adv.afterThrowing)
              (fun g hg => hpr g (.inr (.inl hg))) hcf1
            rcases h3 : fin2 (fun g lead vals σ' => runAdvice E k fr.stack σ' g fr.occ lead vals vs none)
              l.adv.afterThrowing (o1, s1) with ⟨o3, s3⟩
            rw [h3] at hr hcf3
            have ho3 : o3 ≠ .oof := by
              intro h; subst h; rw [fin3_oof] at hr; subst hr; exact hro rfl
            have ho1 : o1 ≠ .oof := by
              intro h; subst h; rw [fin2_ne _ _ _ (by simp)] at h3
              simp only [Prod.mk.injEq] at h3; exact ho3 h3.1.symm
            have ho2 : o2 ≠ .oof := by
              intro h; subst h; rw [fin1_nv _ _ _ (by simp)] at h1
              simp only [Prod.mk.injEq] at h1; exact ho1 h1.1.symm
            unfold layerStep at h2
            obtain ⟨σwB, evB, hhB, hlB, hnrB⟩ : ∃ σwB, Ev q
                { σwg with locals := (argNames fr.occ.argc).zip vs }
                (befW fr.occ j l.adv.before (argVars fr.occ.argc)
                  (arW fr.occ j l.adv.afterReturning (argVars fr.occ.argc)
                    (match l.adv.around with
                      | some _ => .call (.aux fr.occ.pos j .around) (argVars fr.occ.argc)
                      | none => .call (kName fr.occ (j + 1)) (argVars fr.occ.argc)))) (o1, σwB) ∧
                SameHeap s1 σwB ∧ σwB.locals = (argNames fr.occ.argc).zip vs ∧
                ∀ v, o1 ≠ .ret v := by
              cases hb : l.adv.before with
              | none =>
                simp only [hb] at h2
                obtain ⟨σw2, ev2, hh2, hl2, hnr2⟩ : ∃ σw2, Ev q
                    { σwg with locals := (argNames fr.occ.argc).zip vs }
                    (match l.adv.around with
                      | some _ => .call (.aux fr.occ.pos j .around) (argVars fr.occ.argc)
                      | none => .call (kName fr.occ (j + 1)) (argVars fr.occ.argc)) (o2, σw2) ∧
                    SameHeap σr2 σw2 ∧ σw2.locals = (argNames fr.occ.argc).zip vs ∧
                    ∀ v, o2 ≠ .ret v := by
                  cases ha : l.adv.around with
                  | none =>
                    simp only [ha] at h2
                    obtain ⟨σw2, ev2, hh2⟩ := IH.ls fr σg _ ls t vs (j + 1) _ ⟨hcfg, hfr⟩ hk' hvs
                      hhK' h2 ho2
                    exact ⟨σw2, ev_call (evl_argVars hvs hargs) ev2, hh2, ev2.locals, ev2.noret⟩
                  | some ga =>
                    simp only [ha] at h2
                    exact fwd_around_call IH.a hLD ha hwf hfr hk' hcfg hhK' hvs hargs h2 ho2
                obtain ⟨σwB, evB, hhB, hlB, hnrB⟩ := fwd_arW argsInv_push_gen hAR ev2 hcf2 hh2
                  (by rw [hl2]; exact hargs) h1 ho1
                exact ⟨σwB, evB, hhB, by rw [hlB, hl2], hnrB hnr2⟩
              | some g =>
                simp only [hb] at h2
                have hgb : noEE (g.code fr.occ) = true := by
                  have := hwf.1; rw [hb] at this; exact noEE_of_adviceOK false _ (this fr.occ)
                rcases hb1 : runAdvice E k fr.stack σg g fr.occ [] [] vs none with ⟨oB, sB⟩
                rw [hb1] at h2
                have hcfB : CfOK W fr.stack sB := by
                  exact cfok_a (pr := none) S hgb trivial hcfg hb1
                have hoB : oB ≠ .oof := by
                  intro h; subst h; simp only [Prod.mk.injEq] at h2; exact ho2 h2.1.symm
                obtain ⟨σK1, evb1, hh1, hl1, hnr1⟩ := fwd_before_call IH.a hLD hb hwf
                  (xs := argVars fr.occ.argc) hcfg hhK' (fun _ => hvs)
                  (evl_advArgs (fun _ => hvs) (fun _ => hargs)) hb1 hoB
                have hargs1 : ArgsInv σK1.locals vs := by rw [hl1]; exact hargs
                cases oB with
                | val v =>
                  simp only [] at h2
                  obtain ⟨σw2, ev2, hh2, hl2, hnr2⟩ : ∃ σw2, Ev q σK1
                      (match l.adv.around with
                        | some _ => .call (.aux fr.occ.pos j .around) (argVars fr.occ.argc)
                        | none => .call (kName fr.occ (j + 1)) (argVars fr.occ.argc)) (o2, σw2) ∧
                      SameHeap σr2 σw2 ∧ σw2.locals = σK1.locals ∧ ∀ v, o2 ≠ .ret v := by
                    cases ha : l.adv.around with
                    | none =>
                      simp only [ha] at h2
                      obtain ⟨σw2, ev2, hh2⟩ := IH.ls fr sB σK1 ls t vs (j + 1) _ ⟨hcfB, hfr⟩ hk'
                        hvs hh1 h2 ho2
                      exact ⟨σw2, ev_call (evl_argVars hvs hargs1) ev2, hh2, ev2.locals, ev2.noret⟩
                    | some ga =>
                      simp only [ha] at h2
                      exact fwd_around_call IH.a hLD ha hwf hfr hk' hcfB hh1 hvs hargs1 h2 ho2
                  obtain ⟨σwB, evB, hhB, hlB, hnrB⟩ := fwd_arW argsInv_push_gen hAR ev2 hcf2 hh2
                    (by rw [hl2]; exact hargs1) h1 ho1
                  exact ⟨σwB, ev_seq evb1 evB, hhB, by rw [hlB, hl2, hl1], hnrB hnr2⟩
                | exn w =>
                  simp only [Prod.mk.injEq] at h2
                  obtain ⟨rfl, rfl⟩ := h2
                  rw [fin1_nv _ _ _ (by simp)] at h1
                  simp only [Prod.mk.injEq] at h1
                  obtain ⟨rfl, rfl⟩ := h1
                  exact ⟨σK1, ev_seq_nv evb1 ⟨by simp, by simp⟩, hh1, hl1, by simp⟩
                | ret w => exact absurd rfl (hnr1 w)
                | oof => exact absurd rfl hoB
            obtain ⟨σw3, ev3, hh3, hl3, hnr3⟩ := fwd_atW (gd := none)
              (x := Name.gen fr.occ.pos 1 j) argsInv_push_gen rfl (fun f hf => by cases hf) hAT evB
              hcf1 hhB (by rw [hlB]; exact hargs) trivial h3 ho3
            obtain ⟨σw4, ev4, hh4, hl4, hnr4⟩ := fwd_afW (gd := none) hAF ev3 hcf3 hh3
              (by rw [hl3, hlB]; exact hargs) trivial hr hro
            have ev := evc_body hK hlenK (ev_ite_true evg' ev4)
            rw [conv_of_noret (hnr4 (hnr3 hnrB))] at ev
            exact ⟨_, ev, ⟨hh4.1, hh4.2.1, hh4.2.2⟩⟩

theorem cfok_u (S : Setting E W q) {c : Ctx} {L : List Layer} {f : NamedCall} {es : List Expr}
    {o : Occ} (hc : PrOK c.proceed) (he : noEEL es = true) (hL : LsOK L) {s : List Occ} {σ : St}
    {n : Nat} {r : Outcome × St} (hcf : CfOK W s σ) (h : runU E n c σ L f es o = r) :
    CfOK W s r.2 := by
  subst h
  exact (cflow_of_mapCf ((ref_setCf E S.refOK n).2.2.2.2.2.2.1 c σ L f es o σ.cflow hc he
    hL)).trans hcf

theorem cfok_uStep (S : Setting E W q) {c : Ctx} {l : Layer} (hwf : l.adv.WF) {ls : List Layer}
    {f : NamedCall} {es : List Expr} {o : Occ} (hc : PrOK c.proceed) (he : noEEL es = true)
    (hL : LsOK ls) {s : List Occ} {σ : St} {k : Nat} (hcf : CfOK W s σ) :
    CfOK W s (uStep E k c σ l ls f es o).2 := by
  obtain ⟨hb, _, _, _, _⟩ := hwf
  unfold uStep
  cases hbe : l.adv.before with
  | none => exact cfok_u S hc he hL hcf rfl
  | some gb =>
    rw [hbe] at hb
    simp only []
    have h1 := cfok_a (pr := none) (st := c.stack) (lead := []) (lv := []) (vs := []) (n := k)
      (o := o) S (noEE_of_adviceOK false _ (hb o)) trivial hcf rfl
    rcases hx : runAdvice E k c.stack σ gb o [] [] [] none with ⟨o', s1⟩
    rw [hx] at h1
    cases o' with
    | val v => exact cfok_u S hc he hL h1 rfl
    | _ => exact h1

theorem fwd_u (S : Setting E W q) {n : Nat} (ih : ∀ k < n, FP E W q k) : FU E W q n := by
  intro π c σw L s es j r hp hst hpr hu hmok hr hro
  have hargs : ArgsP c (strip σw) := fun _ _ h => by rw [hpr] at h; cases h
  match n, ih, hr with
  | 0, _, hr => subst hr; exact absurd rfl hro
  | k + 1, ih, hr =>
    have IH := ih k (by omega)
    cases L with
    | nil =>
      simp only [runU] at hr
      simp only [unframedCode]
      by_cases hm : E.prog.resolve (.user s.name) s.site = .missingEarly
      · simp only [hm, ↓reduceIte] at hr
        rw [← hr]
        exact ⟨σw, ev_call_missing _ (by rw [S.resolveQ, hm]), rfl, LocRel.refl _⟩
      have hready : q.resolve (.user s.name) s.site ≠ .missingEarly := by rw [S.resolveQ]; exact hm
      simp only [hm, ↓reduceIte] at hr
      rcases h1 : evalListR E k c (strip σw) es 0 with ⟨vs | out, s1⟩
      · rw [h1] at hr
        simp only [] at hr
        obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.l (.user π) c σw es 0 (.inl vs, s1) hmok hargs hst h1
          (by simp)
        simp only at hs1
        obtain ⟨σw2, ev2, hh2⟩ := IH.c c.stack s1 σw1 s vs r (cfok_l S hmok hst h1)
          (by rw [← hs1]; exact sameHeap_strip σw1) hr hro
        refine ⟨σw2, ev_call ev1 ev2, ?_, ?_⟩
        · have hl2 := ev2.locals
          have hlr := (ref_restore E k).1 c.stack s1 s vs
          rw [hr] at hlr
          apply st_eq
          · exact ⟨hh2.1.symm, hh2.2.1.symm, hh2.2.2.symm⟩
          · simp only [strip] at hs1 ⊢
            rw [hlr, ← hs1, hl2]
        · rw [ev2.locals]; exact lr1
      · rw [h1] at hr
        simp only [] at hr
        subst hr
        obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.l (.user π) c σw es 0 (.inr out, s1) hmok hargs hst h1
          (fun h => hro (by simp only [Sum.inr.injEq] at h; simp [h]))
        exact ⟨σw1, ev_call_nv ev1, hs1, lr1⟩
    | cons l ls =>
      obtain ⟨hLD, hU'⟩ := unframedDefs_cons hu.1
      obtain ⟨⟨hgt, hwf⟩, hano, hra⟩ := hu.2 l (List.mem_cons_self ..)
      have hu' : UOK q ⟨.call, π, s, es.length⟩ (j + 1) ls :=
        ⟨hU', fun l' hl' => hu.2 l' (List.mem_cons_of_mem _ hl')⟩
      have hrun : ∀ g lead vals σ, (runAdvice E k c.stack σ g ⟨.call, π, s, es.length⟩ lead vals []
          none).2.locals = σ.locals :=
        fun g lead vals σ => (ref_restore E k).2.2.2.2.1 c.stack σ g _ lead vals [] none
      have hpc : PrOK c.proceed := by rw [hpr]; trivial
      have hes : noEEL es = true := (mokl_cf hmok).2
      have hlsOK : LsOK ls := fun l' hl' => (hu.2 l' (List.mem_cons_of_mem _ hl')).1.2
      have hpr' := exit_pres S hwf k c.stack c.stack ⟨.call, π, s, es.length⟩ []
      rw [runU_cons_fin E k c _ l ls s es _] at hr
      simp only [unframedCode]
      rw [layerCode_eq]
      obtain ⟨hAR, hAT, hAF⟩ := exitF_of_FA (P := fun _ => True) (s := c.stack) IH.a hLD hwf
        (args := []) (vs := []) (fun g hg hw => by rw [noArgs_exit hra hg] at hw; cases hw)
      have hcf2 := cfok_uStep S hwf (k := k) (l := l) (f := s) (o := ⟨.call, π, s, es.length⟩)
        hpc hes hlsOK hst
      rcases h2 : uStep E k c (strip σw) l ls s es ⟨.call, π, s, es.length⟩ with ⟨o2, σr2⟩
      rw [h2] at hcf2
      rw [h2, finish_eq] at hr
      have hcf1 := fin1_pres (ar := l.adv.afterReturning) (fun g hg => hpr' g (.inl hg)) o2 hcf2
      rcases h1 : fin1 (fun g lead vals σ' =>
          runAdvice E k c.stack σ' g ⟨.call, π, s, es.length⟩ lead vals [] none)
          l.adv.afterReturning σr2 o2 with ⟨o1, s1⟩
      rw [h1] at hr hcf1
      have hcf3 := fin2_pres (r := (o1, s1)) (at' := l.adv.afterThrowing)
        (fun g hg => hpr' g (.inr (.inl hg))) hcf1
      rcases h3 : fin2 (fun g lead vals σ' =>
          runAdvice E k c.stack σ' g ⟨.call, π, s, es.length⟩ lead vals [] none)
          l.adv.afterThrowing (o1, s1) with ⟨o3, s3⟩
      rw [h3] at hr hcf3
      have ho3 : o3 ≠ .oof := by
        intro h; subst h; rw [fin3_oof] at hr; subst hr; exact hro rfl
      have ho1 : o1 ≠ .oof := by
        intro h; subst h; rw [fin2_ne _ _ _ (by simp)] at h3
        simp only [Prod.mk.injEq] at h3; exact ho3 h3.1.symm
      have ho2 : o2 ≠ .oof := by
        intro h; subst h; rw [fin1_nv _ _ _ (by simp)] at h1
        simp only [Prod.mk.injEq] at h1; exact ho1 h1.1.symm
      have hloc : r.2.locals = σr2.locals := by
        rw [← hr, fin3_locals hrun, ← h3, fin2_locals hrun, ← h1, fin1_locals hrun]
      unfold uStep at h2
      obtain ⟨σwB, σwI, evB, hhB, hlB, hsI, lrI⟩ : ∃ σwB σwI, Ev q σw
          (befW ⟨.call, π, s, es.length⟩ j l.adv.before []
            (arW ⟨.call, π, s, es.length⟩ j l.adv.afterReturning []
              (unframedCode ⟨.call, π, s, es.length⟩ s (trL W (.user π) 0 es) (j + 1) ls)))
            (o1, σwB) ∧
          SameHeap s1 σwB ∧ σwB.locals = σwI.locals ∧ strip σwI = σr2 ∧
          LocRel σw.locals σwI.locals := by
        cases hb : l.adv.before with
        | none =>
          simp only [hb] at h2
          obtain ⟨σw2, ev2, hs2, lr2⟩ := IH.u π c σw ls s es (j + 1) _ hp hst hpr hu' hmok h2 ho2
          simp only at hs2
          obtain ⟨σwB, evB, hhB, hlB, _⟩ := fwd_arW (P := fun _ => True)
            (fun _ _ _ _ _ => trivial) hAR ev2 hcf2 (by rw [← hs2]; exact sameHeap_strip σw2)
            trivial h1 ho1
          exact ⟨σwB, σw2, evB, hhB, hlB, hs2, lr2⟩
        | some g =>
          simp only [hb] at h2
          have hw : g.withArgs = false := by simpa [genReads, hb] using noArgs_before hra
          have hcfB := cfok_a (pr := none) (st := c.stack) (lead := []) (lv := []) (vs := []) (n := k)
            (o := ⟨.call, π, s, es.length⟩) S (noEE_of_adviceOK false _ (by
              have := hwf.1; rw [hb] at this; exact this _)) trivial hst rfl
          rcases hb1 : runAdvice E k c.stack (strip σw) g ⟨.call, π, s, es.length⟩ [] [] [] none with
            ⟨oB, sB⟩
          rw [hb1] at hcfB
          rw [hb1] at h2
          have hoB : oB ≠ .oof := by
            intro h; subst h; simp only [Prod.mk.injEq] at h2; exact ho2 h2.1.symm
          obtain ⟨σw1, evb1, hh1, hl1, hnr1⟩ := fwd_before_call IH.a hLD hb hwf (xs := [])
            hst (sameHeap_strip σw) (by simp [hw]) (by simp only [hw]; exact evl_nil σw) hb1 hoB
          have hlr := (ref_restore E k).2.2.2.2.1 c.stack (strip σw) g ⟨.call, π, s, es.length⟩ []
            [] [] none
          rw [hb1] at hlr
          have hs1 : strip σw1 = sB := by
            apply st_eq
            · exact ⟨hh1.1.symm, hh1.2.1.symm, hh1.2.2.symm⟩
            · simp only [strip] at hlr ⊢; rw [hl1, hlr]
          cases oB with
          | val v =>
            simp only [] at h2
            rw [← hs1] at h2
            obtain ⟨σw2, ev2, hs2, lr2⟩ := IH.u π c σw1 ls s es (j + 1) _ hp
              (by rw [hs1]; exact hcfB) hpr hu' hmok h2 ho2
            simp only at hs2
            obtain ⟨σwB, evB, hhB, hlB, _⟩ := fwd_arW (P := fun _ => True)
              (fun _ _ _ _ _ => trivial) hAR ev2 hcf2 (by rw [← hs2]; exact sameHeap_strip σw2)
              trivial h1 ho1
            exact ⟨σwB, σw2, ev_seq evb1 evB, hhB, hlB, hs2, by rw [← hl1]; exact lr2⟩
          | exn w =>
            simp only [Prod.mk.injEq] at h2
            obtain ⟨rfl, rfl⟩ := h2
            rw [fin1_nv _ _ _ (by simp)] at h1
            simp only [Prod.mk.injEq] at h1
            obtain ⟨rfl, rfl⟩ := h1
            exact ⟨σw1, σw1, ev_seq_nv evb1 ⟨by simp, by simp⟩, hh1, rfl, hs1,
              by rw [hl1]; exact LocRel.refl _⟩
          | ret w => exact absurd rfl (hnr1 w)
          | oof => exact absurd rfl hoB
      obtain ⟨σw3, ev3, hh3, hl3, _⟩ := fwd_atW (P := fun _ => True) (gd := none)
        (x := Name.gen (⟨.call, π, s, es.length⟩ : Occ).pos 1 j) (fun _ _ _ _ _ => trivial) rfl
        (fun f hf => by cases hf) hAT evB hcf1 hhB trivial trivial h3 ho3
      obtain ⟨σw4, ev4, hh4, hl4, _⟩ := fwd_afW (P := fun _ => True) (gd := none) hAF ev3 hcf3 hh3
        trivial trivial hr hro
      refine ⟨σw4, ev4, ?_, by rw [hl4, hl3, hlB]; exact lrI⟩
      apply st_eq
      · exact ⟨hh4.1.symm, hh4.2.1.symm, hh4.2.2.symm⟩
      · simp only [strip]; rw [hl4, hl3, hlB, hloc, ← hsI]; rfl

end Forward3

section ModeOK2

variable {W : WEnv} {q : Prog}

theorem isUser_of_gen {x : Name} (h : isGenName x = true) : x.isUser = false := by
  cases x <;> simp_all [Name.isUser, isGenName]

theorem mok_var {md : Mode} {c : Ctx} {x : Name} (h : MOK W q md c (.var x)) :
    isGenName x = false := by
  rcases md with π | pk
  · have := h.2.2.2.1
    simp only [Expr.userOK] at this
    exact isGenName_of_isUser this
  · have := h.2.2.2
    simp only [Expr.adviceOK] at this
    cases x <;> simp_all [Name.adviceReadable, isGenName]

theorem mok_assign {md : Mode} {c : Ctx} {x : Name} {a : Expr} (h : MOK W q md c (.assign x a)) :
    x.isUser = true ∧ MOK W q (md.child 0) (c.child 0) a := by
  rcases md with π | pk
  · obtain ⟨h1, h2, h3, h4, h5⟩ := h
    simp only [Expr.userOK, Bool.and_eq_true] at h4
    exact ⟨h4.1, child_pos_user h1 0, h2, h3, h4.2, by simpa [wE] using h5⟩
  · obtain ⟨h1, h2, h3, h4⟩ := h
    simp only [Expr.adviceOK, Bool.and_eq_true] at h4
    exact ⟨h4.1, child_pos_none h1 0, h2, h3, h4.2⟩

theorem mok_un' {md : Mode} {c : Ctx} {e a : Expr}
    (hshape : ∀ π, (wE W π e).2 = (wE W (π ++ [0]) a).2)
    (hu : e.userOK = a.userOK) (ha : ∀ b, e.adviceOK b = a.adviceOK b)
    (h : MOK W q md c e) : MOK W q (md.child 0) (c.child 0) a :=
  mok_un hshape (fun h => hu ▸ h) (fun b h => (ha b) ▸ h) h

theorem mok_letIn {md : Mode} {c : Ctx} {x : Name} {a b : Expr}
    (h : MOK W q md c (.letIn x a b)) :
    x.isUser = true ∧ MOK W q (md.child 0) (c.child 0) a ∧ MOK W q (md.child 1) (c.child 1) b := by
  have hx : x.isUser = true := by
    rcases md with π | pk
    · have := h.2.2.2.1; simp only [Expr.userOK, Bool.and_eq_true] at this; exact this.1.1
    · have := h.2.2.2; simp only [Expr.adviceOK, Bool.and_eq_true] at this; exact this.1.1
  exact ⟨hx, mok_bin 0 1 (fun π => by simp [wE])
    (fun h => by simp only [Expr.userOK, Bool.and_eq_true] at h; exact ⟨h.1.2, h.2⟩)
    (fun bb h => by simp only [Expr.adviceOK, Bool.and_eq_true] at h; exact ⟨h.1.2, h.2⟩) h⟩

theorem mok_tryCatch {md : Mode} {c : Ctx} {x : Name} {a b : Expr}
    (h : MOK W q md c (.tryCatch a x b)) :
    x.isUser = true ∧ MOK W q (md.child 0) (c.child 0) a ∧ MOK W q (md.child 1) (c.child 1) b := by
  have hx : x.isUser = true := by
    rcases md with π | pk
    · have := h.2.2.2.1; simp only [Expr.userOK, Bool.and_eq_true] at this; exact this.1.1
    · have := h.2.2.2; simp only [Expr.adviceOK, Bool.and_eq_true] at this; exact this.1.1
  exact ⟨hx, mok_bin 0 1 (fun π => by simp [wE])
    (fun h => by simp only [Expr.userOK, Bool.and_eq_true] at h; exact ⟨h.1.2, h.2⟩)
    (fun bb h => by simp only [Expr.adviceOK, Bool.and_eq_true] at h; exact ⟨h.1.2, h.2⟩) h⟩

theorem mok_seq {md : Mode} {c : Ctx} {a b : Expr} (h : MOK W q md c (.seq a b)) :
    MOK W q (md.child 0) (c.child 0) a ∧ MOK W q (md.child 1) (c.child 1) b :=
  mok_bin 0 1 (fun π => by simp [wE])
    (fun h => by simpa [Expr.userOK] using h) (fun bb h => by simpa [Expr.adviceOK] using h) h

theorem mok_tryFinally {md : Mode} {c : Ctx} {a b : Expr} (h : MOK W q md c (.tryFinally a b)) :
    MOK W q (md.child 0) (c.child 0) a ∧ MOK W q (md.child 1) (c.child 1) b :=
  mok_bin 0 1 (fun π => by simp [wE])
    (fun h => by simpa [Expr.userOK] using h) (fun bb h => by simpa [Expr.adviceOK] using h) h

theorem mok_ite {md : Mode} {c : Ctx} {i a b : Expr} (h : MOK W q md c (.ite i a b)) :
    MOK W q (md.child 0) (c.child 0) i ∧ MOK W q (md.child 1) (c.child 1) a ∧
      MOK W q (md.child 2) (c.child 2) b := by
  rcases md with π | pk
  · obtain ⟨h1, h2, h3, h4, h5⟩ := h
    simp only [Expr.userOK, Bool.and_eq_true] at h4
    simp only [wE] at h5
    obtain ⟨h5a, h5c⟩ := InQ.append h5
    obtain ⟨h5a, h5b⟩ := InQ.append h5a
    exact ⟨⟨child_pos_user h1 0, h2, h3, h4.1.1, h5a⟩, ⟨child_pos_user h1 1, h2, h3, h4.1.2, h5b⟩,
      ⟨child_pos_user h1 2, h2, h3, h4.2, h5c⟩⟩
  · obtain ⟨h1, h2, h3, h4⟩ := h
    simp only [Expr.adviceOK, Bool.and_eq_true] at h4
    exact ⟨⟨child_pos_none h1 0, h2, h3, h4.1.1⟩, ⟨child_pos_none h1 1, h2, h3, h4.1.2⟩,
      ⟨child_pos_none h1 2, h2, h3, h4.2⟩⟩

theorem mok_prim {md : Mode} {c : Ctx} {op : Prim} {es : List Expr}
    (h : MOK W q md c (.intrinsic op es)) : MOKL W q md c es 0 := by
  rcases md with π | pk
  · obtain ⟨h1, h2, h3, h4, h5⟩ := h
    simp only [Expr.userOK] at h4
    exact ⟨h1, h2, h3, h4, by simpa [wE] using h5⟩
  · obtain ⟨h1, h2, h3, h4⟩ := h
    simp only [Expr.adviceOK] at h4
    exact ⟨h1, h2, h3, h4⟩

end ModeOK2

theorem framed_false' {L : List Layer} {ids : List Nat} (h : framed L ids = false) :
    ids = [] ∧ ∀ l ∈ L, l.guard = .tt ∧ l.adv.around = none ∧ l.adv.readsArgs = false := by
  unfold framed at h
  simp only [Bool.or_eq_false_iff] at h
  obtain ⟨h1, h2⟩ := h
  refine ⟨List.isEmpty_iff.1 (by simpa using h1), fun l hl => ?_⟩
  have := List.any_eq_false.1 h2 l hl
  cases hg : l.guard <;> cases ha : l.adv.around <;> cases hr : l.adv.readsArgs <;>
    simp_all [Guard.isTT]

theorem evalListR_lateFailure_ne (E : REnv) : ∀ n c σ es i vs σ',
    evalListR E n c σ (es ++ [.throw (.lit undefError)]) i ≠ (.inl vs, σ')
  | 0, _, _, _, _, _, _ => by simp [evalListR]
  | n+1, c, σ, [], i, vs, σ' => by
    cases n with
    | zero => simp [evalListR, evalR]
    | succ n => cases n <;> simp [evalListR, evalR]
  | n+1, c, σ, e :: es, i, vs, σ' => by
    simp only [List.cons_append, evalListR]
    rcases h : evalR E n (c.child i) σ e with ⟨v | v | v | _, s⟩ <;> try exact fun h => by cases h
    rcases hl : evalListR E n c s (es ++ [.throw (.lit undefError)]) (i+1) with ⟨xs | out, s'⟩
    · exact False.elim (evalListR_lateFailure_ne E n c s es _ xs s' hl)
    · simp [hl]

theorem frameArgs_success {E : REnv} {n c σ es i vs σ'} {r : NameResolution}
    (h : evalListR E n c σ (r.frameArgs es) i = (.inl vs, σ')) : r.frameArgs es = es := by
  cases r with
  | bound => rfl
  | missingEarly => exact False.elim (evalListR_lateFailure_ne E n c σ [] i vs σ' h)
  | missingLate => exact False.elim (evalListR_lateFailure_ne E n c σ es i vs σ' h)

theorem wL_lateFailure (W : WEnv) (π : Pos) (es : List Expr) (i : Nat) :
    wL W π i (es ++ [.throw (.lit undefError)]) =
      ((wL W π i es).1 ++ [.throw (.lit undefError)], (wL W π i es).2) := by
  induction es generalizing i with
  | nil => rfl
  | cons e es ih => simp only [List.cons_append, wL, ih]

theorem wL_frameArgs (W : WEnv) (π : Pos) (i : Nat) (r : NameResolution) (es : List Expr) :
    (wL W π i (r.frameArgs es)).1 = r.frameArgs (wL W π i es).1 := by
  cases r with
  | bound | missingEarly => rfl
  | missingLate => exact congrArg Prod.fst (wL_lateFailure W π es i)

theorem mokl_frameArgs {π c es i} (r : NameResolution) (h : MOKL W q (.user π) c es i) :
    MOKL W q (.user π) c (r.frameArgs es) i := by
  obtain ⟨hp, ht, hpr, hes, hin⟩ := h
  refine ⟨hp, ht, hpr, ?_, ?_⟩
  · cases r with
    | bound => exact hes
    | missingEarly => rfl
    | missingLate =>
      clear hin
      induction es with
      | nil => rfl
      | cons e es ih =>
        simp only [Expr.userOKL, Bool.and_eq_true] at hes
        exact Bool.and_eq_true_iff.mpr ⟨hes.1, ih hes.2⟩
  · cases r with
    | bound => exact hin
    | missingEarly => exact fun _ h => by cases h
    | missingLate => simpa only [NameResolution.frameArgs, wL_lateFailure] using hin

theorem callCode_framed (W : WEnv) (o : Occ) (f : NamedCall) (es : List Expr)
    (hfr : framed (W.layers o) (W.entries o) = true) :
    callCode W o f es =
      (.letIn (Name.gen o.pos 3 0) (.lit (.bool false))
        (umWrap o (Name.gen o.pos 3 0) (((indexed (W.layers o) 0).filter (fun jl => jl.2.guard.isTT)).reverse)
          (letsAll ((List.range ((W.resolve (.user f.name) f.site).frameArgs es).length).map (Name.gen o.pos 2))
            ((W.resolve (.user f.name) f.site).frameArgs es)
            (.seq (.assign (Name.gen o.pos 3 0) (.lit (.bool true)))
              (cfWrap (W.entries o)
                (.call (kName o 0) (((List.range ((W.resolve (.user f.name) f.site).frameArgs es).length).map (Name.gen o.pos 2)).map .var)))))),
       kDefs o (W.entries o) (.call (.user f) (argVars o.argc)) 0 (W.layers o)) := by
  have hne : ((W.layers o).isEmpty && (W.entries o).isEmpty) = false := by
    cases h : W.layers o with
    | nil =>
      cases h' : W.entries o with
      | nil => rw [h, h'] at hfr; simp [framed] at hfr
      | cons _ _ => rfl
    | cons _ _ => rfl
  simp only [callCode, hne, hfr, Bool.false_eq_true, ↓reduceIte]

theorem callCode_unframed (W : WEnv) (o : Occ) (f : NamedCall) (es : List Expr)
    (hfr : framed (W.layers o) (W.entries o) = false) :
    callCode W o f es = (unframedCode o f es 0 (W.layers o), unframedDefs o 0 (W.layers o)) := by
  have hent := (framed_false' hfr).1
  cases h : W.layers o with
  | nil => simp [callCode, hent, h, unframedCode, unframedDefs]
  | cons l ls =>
    rw [h, hent] at hfr
    simp [callCode, hent, h, hfr]

section Forward4

variable {E : REnv} {W : WEnv} {q : Prog}

theorem fwd_l (S : Setting E W q) {n : Nat} (ih : ∀ k < n, FP E W q k) : FL E W q n := by
  intro md c σw es i r hm hargs hcf hr hro
  match n, ih, hr with
  | 0, _, hr => subst hr; exact absurd rfl hro
  | k + 1, ih, hr =>
    have IH := ih k (by omega)
    cases es with
    | nil =>
      simp only [evalListR] at hr
      subst hr
      rw [trL_nil]
      exact ⟨σw, evl_nil σw, rfl, LocRel.refl _⟩
    | cons e es =>
      obtain ⟨he, hes⟩ := mokl_nil_cons hm
      rw [trL_cons]
      simp only [evalListR] at hr
      rcases h1 : evalR E k (c.child i) (strip σw) e with ⟨o1, s1⟩
      rw [h1] at hr
      cases o1 with
      | oof => simp only [] at hr; subst hr; exact absurd rfl hro
      | val v =>
        obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e (md.child i) (c.child i) σw e (.val v, s1) he hargs hcf
          h1 (by simp)
        have hcf1 : CfOK W c.stack (strip σw1) := by rw [hs1]; exact cfok_e S he hcf h1
        simp only [] at hr hs1
        rcases h2 : evalListR E k c s1 es (i + 1) with ⟨vs | out, s2⟩
        · rw [h2] at hr
          simp only [] at hr
          subst hr
          obtain ⟨σw2, ev2, hs2, lr2⟩ := IH.l md c σw1 es (i + 1) (.inl vs, s2) hes
            (argsP_loc hargs lr1) hcf1 (by rw [hs1]; exact h2) (by simp)
          exact ⟨σw2, evl_cons ev1 ev2, hs2, lr1.trans lr2⟩
        · rw [h2] at hr
          simp only [] at hr
          subst hr
          obtain ⟨σw2, ev2, hs2, lr2⟩ := IH.l md c σw1 es (i + 1) (.inr out, s2) hes
            (argsP_loc hargs lr1) hcf1 (by rw [hs1]; exact h2) hro
          exact ⟨σw2, evl_cons_nv2 ev1 ev2, hs2, lr1.trans lr2⟩
      | exn w =>
        simp only [] at hr
        subst hr
        obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e (md.child i) (c.child i) σw e (.exn w, s1) he hargs hcf
          h1 (by simp)
        exact ⟨σw1, evl_cons_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
      | ret w =>
        simp only [] at hr
        subst hr
        obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e (md.child i) (c.child i) σw e (.ret w, s1) he hargs hcf
          h1 (by simp)
        exact ⟨σw1, evl_cons_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩

/-- The operands of a framed call, bound to the weave's temporaries one by one. -/
theorem lets_fwd (S : Setting E W q) {N : Nat} (hE : ∀ k < N, FE E W q k) {π : Pos} {c : Ctx}
    (hpr : c.proceed = none) : ∀ (es : List Expr) (i n : Nat) (ts : List Name) (σw : St)
    (r : (List Val ⊕ Outcome) × St), n ≤ N → MOKL W q (.user π) c es i →
    CfOK W c.stack (strip σw) →
    ts.length = es.length → (∀ t ∈ ts, isGenName t = true) →
    evalListR E n c (strip σw) es i = r → r.1 ≠ .inr .oof →
    (∀ out, r.1 = .inr out → ∀ B, ∃ σw', Ev q σw (letsAll ts (trL W (.user π) i es) B) (out, σw') ∧
        strip σw' = r.2 ∧ LocRel σw.locals σw'.locals) ∧
    (∀ vs, r.1 = .inl vs → vs.length = es.length ∧ ∃ σw1, strip σw1 = r.2 ∧
        LocRel σw.locals σw1.locals ∧ ∀ B res,
          Ev q { σw1 with locals := (ts.zip vs).reverse ++ σw1.locals } B res →
          Ev q σw (letsAll ts (trL W (.user π) i es) B)
            (res.1, { res.2 with locals := res.2.locals.drop ts.length }))
  | [], i, n, ts, σw, r, hn, hm, _, hl, hg, hr, hro => by
    have hts : ts = [] := List.eq_nil_of_length_eq_zero (by simpa using hl)
    subst hts
    match n, hn, hr with
    | 0, _, hr => subst hr; exact absurd rfl hro
    | k + 1, _, hr =>
      simp only [evalListR] at hr
      subst hr
      refine ⟨fun out h => by simp at h, fun vs h => ?_⟩
      simp only [Sum.inl.injEq] at h
      subst h
      refine ⟨rfl, σw, rfl, LocRel.refl _, fun B res hB => ?_⟩
      rw [trL_nil]
      simp only [List.zip_nil_left, List.reverse_nil, List.nil_append, List.length_nil,
        List.drop_zero] at hB ⊢
      exact hB
  | e :: es, i, n, ts, σw, r, hn, hm, hcf, hl, hg, hr, hro => by
    obtain ⟨t, ts', rfl⟩ : ∃ t ts', ts = t :: ts' := by
      cases ts with
      | nil => simp at hl
      | cons t ts' => exact ⟨t, ts', rfl⟩
    have htg : isGenName t = true := hg t (List.mem_cons_self ..)
    have hg' : ∀ t ∈ ts', isGenName t = true := fun t' h => hg t' (List.mem_cons_of_mem _ h)
    have hl' : ts'.length = es.length := by simpa using hl
    obtain ⟨he, hes⟩ := mokl_nil_cons hm
    have hargs : ArgsP (c.child i) (strip σw) := fun _ _ h => by
      simp only [Ctx.child] at h; rw [hpr] at h; cases h
    rw [trL_cons]
    match n, hn, hr with
    | 0, _, hr => subst hr; exact absurd rfl hro
    | k + 1, hn, hr =>
      simp only [evalListR] at hr
      rcases h1 : evalR E k (c.child i) (strip σw) e with ⟨o1, s1⟩
      rw [h1] at hr
      cases o1 with
      | oof => simp only [] at hr; subst hr; exact absurd rfl hro
      | val v =>
        obtain ⟨σwa, ev1, hs1, lr1⟩ := hE k (by omega) (Mode.child (.user π) i) (c.child i) σw e
          (.val v, s1) he hargs hcf h1 (by simp)
        simp only [] at hr hs1
        have hsb : strip (σwa.push t v) = s1 := by rw [strip_push_gen v htg, hs1]
        have hcf1 : CfOK W c.stack (strip (σwa.push t v)) := by rw [hsb]; exact cfok_e S he hcf h1
        rcases h2 : evalListR E k c s1 es (i + 1) with ⟨vs' | out, s2⟩
        · rw [h2] at hr
          simp only [] at hr
          subst hr
          obtain ⟨_, hinl⟩ := lets_fwd S hE hpr es (i + 1) k ts' (σwa.push t v) (.inl vs', s2)
            (by omega) hes hcf1 hl' hg' (by rw [hsb]; exact h2) (by simp)
          obtain ⟨hlen, σw1', hs1', lr1', hB⟩ := hinl vs' rfl
          refine ⟨fun out h => by simp at h, fun vs h => ?_⟩
          simp only [Sum.inl.injEq] at h
          subst h
          obtain ⟨rest, hrest, lrr⟩ := LocRel.head (by exact lr1') (isUser_of_gen htg)
          refine ⟨by simp [hlen], { σw1' with locals := rest }, ?_, lr1.trans lrr, ?_⟩
          · rw [← hs1']
            simp only [strip, hrest, stripL_cons_gen v rest htg]
          · intro B res hBev
            have hstate : ({ ({ σw1' with locals := rest } : St) with
                locals := ((t :: ts').zip (v :: vs')).reverse ++ rest } : St) =
                { σw1' with locals := (ts'.zip vs').reverse ++ σw1'.locals } := by
              rw [hrest]; simp
            rw [hstate] at hBev
            have := ev_letIn ev1 (hB B res hBev)
            simp only [St.pop, List.drop_drop, List.length_cons] at this ⊢
            exact this
        · rw [h2] at hr
          simp only [] at hr
          subst hr
          obtain ⟨hinr, _⟩ := lets_fwd S hE hpr es (i + 1) k ts' (σwa.push t v) (.inr out, s2)
            (by omega) hes hcf1 hl' hg' (by rw [hsb]; exact h2) hro
          refine ⟨fun out' h B => ?_, fun vs h => by simp at h⟩
          simp only [Sum.inr.injEq] at h
          subst h
          obtain ⟨σw', ev2, hs2, lr2⟩ := hinr out rfl B
          obtain ⟨w, rest, hrest, lrr⟩ := LocRel.head' (by exact lr2)
          refine ⟨σw'.pop, ev_letIn ev1 ev2, ?_, ?_⟩
          · rw [strip_pop_gen hrest htg]; exact hs2
          · simp only [St.pop, hrest]; exact lr1.trans lrr
      | exn w =>
        simp only [] at hr
        subst hr
        obtain ⟨σwa, ev1, hs1, lr1⟩ := hE k (by omega) (Mode.child (.user π) i) (c.child i) σw e
          (.exn w, s1) he hargs hcf h1 (by simp)
        refine ⟨fun out h B => ?_, fun vs h => by simp at h⟩
        simp only [Sum.inr.injEq] at h
        subst h
        exact ⟨σwa, ev_letIn_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
      | ret w =>
        simp only [] at hr
        subst hr
        obtain ⟨σwa, ev1, hs1, lr1⟩ := hE k (by omega) (Mode.child (.user π) i) (c.child i) σw e
          (.ret w, s1) he hargs hcf h1 (by simp)
        refine ⟨fun out h B => ?_, fun vs h => by simp at h⟩
        simp only [Sum.inr.injEq] at h
        subst h
        exact ⟨σwa, ev_letIn_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩

end Forward4

theorem kDefs_head_find {q : Prog} {o : Occ} {ids : List Nat} {tgt : Expr} {j : Nat}
    {ls : List Layer} (h : InQ q (kDefs o ids tgt j ls)) :
    ∃ body, findFun q (kName o j) = some ⟨kName o j, argNames o.argc, body⟩ := by
  cases ls with
  | nil => exact ⟨_, kDefs_nil_find h⟩
  | cons l ls => exact ⟨_, (kDefs_cons_find h).1⟩

theorem argsInv_of_strip {σw : St} {vs : List Val} (h : ArgsInv (strip σw).locals vs) :
    ArgsInv σw.locals vs := by
  intro i hi
  have := h i hi
  simp only [strip] at this
  rwa [lookupLocal_stripL rfl] at this

theorem gen_ts_nodup (π : Pos) (n : Nat) : ((List.range n).map (Name.gen π 2)).Nodup :=
  List.Pairwise.map _ (fun a b h h' => h (by cases h'; rfl)) List.nodup_range

section Forward5

variable {E : REnv} {W : WEnv} {q : Prog}

theorem fwd_e (S : Setting E W q) {n : Nat} (ih : ∀ k < n, FP E W q k) : FE E W q n := by
  intro md c σw e r hm hargs hcf hr hro
  match n, ih, hr with
  | 0, _, hr => subst hr; exact absurd rfl hro
  | k + 1, ih, hr =>
  have IH := ih k (by omega)
  have hE : ∀ k' < k + 1, FE E W q k' := fun k' hk' => (ih k' hk').e
  cases e with
  | lit v =>
    simp only [evalR] at hr; subst hr
    rw [tr_lit]; exact ⟨σw, ev_lit σw v, rfl, LocRel.refl _⟩
  | var x =>
    have hx := mok_var hm
    simp only [evalR, read_strip hx] at hr
    rw [tr_var]
    cases hrd : σw.read x with
    | none => rw [hrd] at hr; subst hr; exact ⟨σw, ev_var_undef hrd, rfl, LocRel.refl _⟩
    | some v => rw [hrd] at hr; subst hr; exact ⟨σw, ev_var hrd, rfl, LocRel.refl _⟩
  | cfEnter _ =>
    rcases md with π | pk
    · have := hm.2.2.2.1; simp [Expr.userOK] at this
    · have := hm.2.2.2; simp [Expr.adviceOK] at this
  | cfExit _ =>
    rcases md with π | pk
    · have := hm.2.2.2.1; simp [Expr.userOK] at this
    · have := hm.2.2.2; simp [Expr.adviceOK] at this
  | cfDepth _ =>
    rcases md with π | pk
    · have := hm.2.2.2.1; simp [Expr.userOK] at this
    · have := hm.2.2.2; simp [Expr.adviceOK] at this
  | assign x a =>
    obtain ⟨hxu, ha⟩ := mok_assign hm
    rw [tr_assign]
    simp only [evalR] at hr
    rcases h1 : evalR E k (c.child 0) (strip σw) a with ⟨o1, s1⟩
    rw [h1] at hr
    cases o1 with
    | oof => simp only [] at hr; subst hr; exact absurd rfl hro
    | val v =>
      simp only [] at hr; subst hr
      obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 (by simp)
      refine ⟨σw1.write x v, ev_assign ev1, ?_, lr1.trans (LocRel.write v hxu)⟩
      rw [strip_write v (isGenName_of_isUser hxu), hs1]
    | exn w =>
      simp only [] at hr; subst hr
      obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 (by simp)
      exact ⟨σw1, ev_assign_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
    | ret w =>
      simp only [] at hr; subst hr
      obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 (by simp)
      exact ⟨σw1, ev_assign_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
  | ret a =>
    have ha := mok_un' (e := .ret a) (a := a) (fun π => by simp [wE]) (by simp [Expr.userOK])
      (by simp [Expr.adviceOK]) hm
    rw [tr_ret]
    simp only [evalR] at hr
    rcases h1 : evalR E k (c.child 0) (strip σw) a with ⟨o1, s1⟩
    rw [h1] at hr
    obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e _ _ σw a (o1, s1) ha hargs hcf h1
      (by rintro rfl; simp only [] at hr; subst hr; exact hro rfl)
    cases o1 with
    | oof => simp only [] at hr; subst hr; exact absurd rfl hro
    | val v => simp only [] at hr; subst hr; exact ⟨σw1, ev_ret ev1, hs1, lr1⟩
    | exn w => simp only [] at hr; subst hr; exact ⟨σw1, ev_ret_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨σw1, ev_ret_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
  | throw a =>
    have ha := mok_un' (e := .throw a) (a := a) (fun π => by simp [wE]) (by simp [Expr.userOK])
      (by simp [Expr.adviceOK]) hm
    rw [tr_throw]
    simp only [evalR] at hr
    rcases h1 : evalR E k (c.child 0) (strip σw) a with ⟨o1, s1⟩
    rw [h1] at hr
    obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e _ _ σw a (o1, s1) ha hargs hcf h1
      (by rintro rfl; simp only [] at hr; subst hr; exact hro rfl)
    cases o1 with
    | oof => simp only [] at hr; subst hr; exact absurd rfl hro
    | val v => simp only [] at hr; subst hr; exact ⟨σw1, ev_throw ev1, hs1, lr1⟩
    | exn w => simp only [] at hr; subst hr; exact ⟨σw1, ev_throw_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨σw1, ev_throw_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
  | emit a =>
    have ha := mok_un' (e := .emit a) (a := a) (fun π => by simp [wE]) (by simp [Expr.userOK])
      (by simp [Expr.adviceOK]) hm
    rw [tr_emit]
    simp only [evalR] at hr
    rcases h1 : evalR E k (c.child 0) (strip σw) a with ⟨o1, s1⟩
    rw [h1] at hr
    obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e _ _ σw a (o1, s1) ha hargs hcf h1
      (by rintro rfl; simp only [] at hr; subst hr; exact hro rfl)
    cases o1 with
    | oof => simp only [] at hr; subst hr; exact absurd rfl hro
    | val v =>
      simp only [] at hr; subst hr
      refine ⟨σw1.emit v, ev_emit ev1, ?_, lr1⟩
      rw [strip_emit, hs1]
    | exn w => simp only [] at hr; subst hr; exact ⟨σw1, ev_emit_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨σw1, ev_emit_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
  | seq a b =>
    obtain ⟨ha, hb⟩ := mok_seq hm
    rw [tr_seq]
    simp only [evalR] at hr
    rcases h1 : evalR E k (c.child 0) (strip σw) a with ⟨o1, s1⟩
    rw [h1] at hr
    obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e _ _ σw a (o1, s1) ha hargs hcf h1
      (by rintro rfl; simp only [] at hr; subst hr; exact hro rfl)
    simp only [] at hs1
    cases o1 with
    | oof => simp only [] at hr; subst hr; exact absurd rfl hro
    | val v =>
      simp only [] at hr
      rw [← hs1] at hr
      obtain ⟨σw2, ev2, hs2, lr2⟩ := IH.e _ _ σw1 b r hb (argsP_loc hargs lr1)
            (by rw [hs1]; first | exact cfok_e S hi hcf h1 | exact cfok_e S ha hcf h1) hr hro
      exact ⟨σw2, ev_seq ev1 ev2, hs2, lr1.trans lr2⟩
    | exn w => simp only [] at hr; subst hr; exact ⟨σw1, ev_seq_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨σw1, ev_seq_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
  | ite i a b =>
    obtain ⟨hi, ha, hb⟩ := mok_ite hm
    rw [tr_ite]
    simp only [evalR] at hr
    rcases h1 : evalR E k (c.child 0) (strip σw) i with ⟨o1, s1⟩
    rw [h1] at hr
    obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e _ _ σw i (o1, s1) hi hargs hcf h1
      (by rintro rfl; simp only [] at hr; subst hr; exact hro rfl)
    simp only [] at hs1
    cases o1 with
    | oof => simp only [] at hr; subst hr; exact absurd rfl hro
    | val v =>
      cases v with
      | bool bb =>
        cases bb with
        | true =>
          simp only [] at hr
          rw [← hs1] at hr
          obtain ⟨σw2, ev2, hs2, lr2⟩ := IH.e _ _ σw1 a r ha (argsP_loc hargs lr1)
            (by rw [hs1]; first | exact cfok_e S hi hcf h1 | exact cfok_e S ha hcf h1) hr hro
          exact ⟨σw2, ev_ite_true ev1 ev2, hs2, lr1.trans lr2⟩
        | false =>
          simp only [] at hr
          rw [← hs1] at hr
          obtain ⟨σw2, ev2, hs2, lr2⟩ := IH.e _ _ σw1 b r hb (argsP_loc hargs lr1)
            (by rw [hs1]; first | exact cfok_e S hi hcf h1 | exact cfok_e S ha hcf h1) hr hro
          exact ⟨σw2, ev_ite_false ev1 ev2, hs2, lr1.trans lr2⟩
      | _ => simp only [] at hr; subst hr; exact ⟨σw1, ev_ite_nb ev1 (by simp), hs1, lr1⟩
    | exn w => simp only [] at hr; subst hr; exact ⟨σw1, ev_ite_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨σw1, ev_ite_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
  | letIn x a b =>
    obtain ⟨hxu, ha, hb⟩ := mok_letIn hm
    have hxg := isGenName_of_isUser hxu
    rw [tr_letIn]
    simp only [evalR] at hr
    rcases h1 : evalR E k (c.child 0) (strip σw) a with ⟨o1, s1⟩
    rw [h1] at hr
    obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e _ _ σw a (o1, s1) ha hargs hcf h1
      (by rintro rfl; simp only [] at hr; subst hr; exact hro rfl)
    simp only [] at hs1
    cases o1 with
    | oof => simp only [] at hr; subst hr; exact absurd rfl hro
    | val v =>
      simp only [] at hr
      rcases h2 : evalR E k (c.child 1) (s1.push x v) b with ⟨o2, s2⟩
      rw [h2] at hr
      simp only [] at hr
      subst hr
      have hsp : strip (σw1.push x v) = s1.push x v := by rw [strip_push_ngen v hxg, hs1]
      have hargs2 : ArgsP (c.child 1) (strip (σw1.push x v)) := by
        rw [hsp, ← hs1]
        exact argsP_push (argsP_loc hargs lr1) (fun i h => by subst h; simp [Name.isUser] at hxu) v
      obtain ⟨σw2, ev2, hs2, lr2⟩ := IH.e _ _ (σw1.push x v) b (o2, s2) hb hargs2
        (by rw [hsp]; exact cfok_e S ha hcf h1) (by rw [hsp]; exact h2) (by simpa using hro)
      obtain ⟨w, rest, hrest, lrr⟩ := LocRel.head' (show LocRel ((x, v) :: σw1.locals) σw2.locals from lr2)
      refine ⟨σw2.pop, ev_letIn ev1 ev2, ?_, ?_⟩
      · rw [strip_pop_ngen hrest hxg, hs2]
      · simp only [St.pop, hrest, List.drop_succ_cons, List.drop_zero]; exact lr1.trans lrr
    | exn w => simp only [] at hr; subst hr; exact ⟨σw1, ev_letIn_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨σw1, ev_letIn_nv ev1 ⟨by simp, by simp⟩, hs1, lr1⟩
  | tryCatch a x b =>
    obtain ⟨hxu, ha, hb⟩ := mok_tryCatch hm
    have hxg := isGenName_of_isUser hxu
    rw [tr_tryCatch]
    simp only [evalR] at hr
    rcases h1 : evalR E k (c.child 0) (strip σw) a with ⟨o1, s1⟩
    rw [h1] at hr
    obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e _ _ σw a (o1, s1) ha hargs hcf h1
      (by rintro rfl; simp only [] at hr; subst hr; exact hro rfl)
    simp only [] at hs1
    cases o1 with
    | oof => simp only [] at hr; subst hr; exact absurd rfl hro
    | exn v =>
      simp only [] at hr
      rcases h2 : evalR E k (c.child 1) (s1.push x v) b with ⟨o2, s2⟩
      rw [h2] at hr
      simp only [] at hr
      subst hr
      have hsp : strip (σw1.push x v) = s1.push x v := by rw [strip_push_ngen v hxg, hs1]
      have hargs2 : ArgsP (c.child 1) (strip (σw1.push x v)) := by
        rw [hsp, ← hs1]
        exact argsP_push (argsP_loc hargs lr1) (fun i h => by subst h; simp [Name.isUser] at hxu) v
      obtain ⟨σw2, ev2, hs2, lr2⟩ := IH.e _ _ (σw1.push x v) b (o2, s2) hb hargs2
        (by rw [hsp]; exact cfok_e S ha hcf h1) (by rw [hsp]; exact h2) (by simpa using hro)
      obtain ⟨w, rest, hrest, lrr⟩ := LocRel.head' (show LocRel ((x, v) :: σw1.locals) σw2.locals from lr2)
      refine ⟨σw2.pop, ev_tryCatch ev1 ev2, ?_, ?_⟩
      · rw [strip_pop_ngen hrest hxg, hs2]
      · simp only [St.pop, hrest, List.drop_succ_cons, List.drop_zero]; exact lr1.trans lrr
    | val w => simp only [] at hr; subst hr; exact ⟨σw1, ev_tryCatch_ne ev1 (by simp), hs1, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨σw1, ev_tryCatch_ne ev1 (by simp), hs1, lr1⟩
  | tryFinally a b =>
    obtain ⟨ha, hb⟩ := mok_tryFinally hm
    rw [tr_tryFinally]
    simp only [evalR] at hr
    rcases h1 : evalR E k (c.child 0) (strip σw) a with ⟨o1, s1⟩
    rw [h1] at hr
    have ho1 : o1 ≠ .oof := by rintro rfl; simp only [] at hr; subst hr; exact hro rfl
    obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.e _ _ σw a (o1, s1) ha hargs hcf h1 ho1
    simp only [] at hs1
    have hr' : (match evalR E k (c.child 1) s1 b with
        | (.val _, σ2) => (o1, σ2)
        | r => r) = r := by
      cases o1 <;> first | exact absurd rfl ho1 | exact hr
    clear hr
    rcases h2 : evalR E k (c.child 1) s1 b with ⟨o2, s2⟩
    rw [h2] at hr'
    rw [← hs1] at h2
    obtain ⟨σw2, ev2, hs2, lr2⟩ := IH.e _ _ σw1 b (o2, s2) hb (argsP_loc hargs lr1)
      (by rw [hs1]; exact cfok_e S ha hcf h1) h2
      (by rintro rfl; simp only [] at hr'; subst hr'; exact hro rfl)
    cases o2 with
    | oof => simp only [] at hr'; subst hr'; exact absurd rfl hro
    | val v => simp only [] at hr'; subst hr'; exact ⟨σw2, ev_tryFinally ev1 ev2, hs2, lr1.trans lr2⟩
    | exn w =>
      simp only [] at hr'; subst hr'
      exact ⟨σw2, ev_tryFinally_nv ev1 ev2 ⟨by simp, by simp⟩, hs2, lr1.trans lr2⟩
    | ret w =>
      simp only [] at hr'; subst hr'
      exact ⟨σw2, ev_tryFinally_nv ev1 ev2 ⟨by simp, by simp⟩, hs2, lr1.trans lr2⟩
  | intrinsic op es =>
    have hl := mok_prim hm
    rw [tr_prim]
    simp only [evalR] at hr
    rcases h1 : evalListR E k c (strip σw) es 0 with ⟨vs | out, s1⟩
    · rw [h1] at hr
      simp only [] at hr
      obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.l md c σw es 0 _ hl hargs hcf h1 (by simp)
      have hp := ev_prim (op := op) ev1
      cases hap : op.apply vs with
      | ok v => rw [hap] at hr hp; subst hr; exact ⟨σw1, hp, hs1, lr1⟩
      | error x => rw [hap] at hr hp; subst hr; exact ⟨σw1, hp, hs1, lr1⟩
    · rw [h1] at hr
      simp only [] at hr
      subst hr
      obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.l md c σw es 0 _ hl hargs hcf h1
        (fun h => hro (by simp only [Sum.inr.injEq] at h; simp [h]))
      exact ⟨σw1, ev_prim_nv ev1, hs1, lr1⟩
  | proceed oes =>
    rcases md with π | pk
    · have := hm.2.2.2.1; simp [Expr.userOK] at this
    · obtain ⟨hp, hst, hpr, hok⟩ := hm
      rcases hcp : c.proceed with _ | ⟨kc, vs⟩
      · rw [hcp] at hpr
        rcases pk with _ | ⟨K, a⟩
        · cases oes <;> simp [Expr.adviceOK] at hok
        · simp [PrRel] at hpr
      · rw [hcp] at hpr
        rcases pk with _ | ⟨K, a⟩
        · simp [PrRel] at hpr
        obtain ⟨j, hK, ha, hfst, hkok, hvl⟩ := hpr
        have hai : ArgsInv σw.locals vs := argsInv_of_strip (hargs kc vs hcp)
        subst hK ha
        cases oes with
        | none =>
          simp only [evalR, hcp] at hr
          obtain ⟨σw', ev, hh⟩ := IH.ls kc.frame (strip σw) σw kc.rest kc.target vs j r
            ⟨by rw [hfst.1]; exact hcf, hfst.2⟩ hkok hvl (sameHeap_strip σw) hr hro
          refine ⟨σw', ev_call (evl_argVars hvl hai) ev, ?_, by rw [ev.locals]; exact LocRel.refl _⟩
          have hlr := (ref_restore E k).2.2.1 kc.frame (strip σw) kc.rest kc.target vs
          rw [hr] at hlr
          refine st_eq (σ := strip _) ⟨hh.1.symm, hh.2.1.symm, hh.2.2.symm⟩ ?_
          simp only [strip] at hlr ⊢; rw [hlr, ev.locals]
        | some es =>
          simp only [Expr.adviceOK, Bool.and_eq_true] at hok
          have hmL : MOKL W q (.adv (some (kName kc.frame.occ j, kc.frame.occ.argc))) c es 0 :=
            ⟨hp, hst, by rw [hcp]; exact ⟨j, rfl, rfl, hfst, hkok, hvl⟩, hok.2⟩
          have htr : tr W (.adv (some (kName kc.frame.occ j, kc.frame.occ.argc))) (.proceed (some es)) =
              .call (kName kc.frame.occ j)
                (trL W (.adv (some (kName kc.frame.occ j, kc.frame.occ.argc))) 0 es) := rfl
          rw [htr]
          simp only [evalR, hcp] at hr
          rcases h1 : evalListR E k c (strip σw) es 0 with ⟨vs' | out, s1⟩
          · rw [h1] at hr
            simp only [] at hr
            obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.l _ c σw es 0 _ hmL hargs hcf h1 (by simp)
            simp only [] at hs1
            by_cases hlen : vs'.length = kc.frame.occ.argc
            · simp only [hlen, ↓reduceIte] at hr
              rw [← hs1] at hr
              obtain ⟨σw2, ev2, hh2⟩ := IH.ls kc.frame (strip σw1) σw1 kc.rest kc.target vs' j r
                ⟨by rw [hfst.1, hs1]; exact cfok_l S hmL hcf h1, hfst.2⟩ hkok hlen
                (sameHeap_strip σw1) hr hro
              refine ⟨σw2, ev_call ev1 ev2, ?_, by rw [ev2.locals]; exact lr1⟩
              have hlr := (ref_restore E k).2.2.1 kc.frame (strip σw1) kc.rest kc.target vs'
              rw [hr] at hlr
              refine st_eq (σ := strip _) ⟨hh2.1.symm, hh2.2.1.symm, hh2.2.2.symm⟩ ?_
              simp only [strip] at hlr ⊢; rw [hlr, ev2.locals]
            · simp only [hlen, ↓reduceIte] at hr
              subst hr
              obtain ⟨body, hKf⟩ := kDefs_head_find hkok.1
              refine ⟨σw1, ev_call ev1 (evc_arity hKf (by simp [argNames]; omega)), hs1, lr1⟩
          · rw [h1] at hr
            simp only [] at hr
            subst hr
            obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.l _ c σw es 0 _ hmL hargs hcf h1
              (fun h => hro (by simp only [Sum.inr.injEq] at h; simp [h]))
            exact ⟨σw1, ev_call_nv ev1, hs1, lr1⟩
  | call f es site =>
    rcases md with π | pk
    · obtain ⟨hp, hst, hpr, hok, hin⟩ := hm
      simp only [Expr.userOK, Bool.and_eq_true] at hok
      obtain ⟨hf, hesok⟩ := hok
      cases f with
      | aux _ _ _ => simp [FName.isUser] at hf
      | user s =>
        simp only [wE] at hin
        obtain ⟨hinL, hinC⟩ := InQ.append hin
        have hmL : MOKL W q (.user π) c es 0 := ⟨hp, hst, hpr, hesok, hinL⟩
        have hent := S.entries ⟨.call, π, s, es.length⟩
        have hlay := S.layers ⟨.call, π, s, es.length⟩
        show ∃ σw', Ev q σw (wE W π (.call (.user s) es site)).1 (r.1, σw') ∧ strip σw' = r.2 ∧
          LocRel σw.locals σw'.locals
        simp only [wE]
        simp only [evalR, hp, hent, hlay] at hr
        by_cases hfr : framed (W.layers ⟨.call, π, s, es.length⟩) (W.entries ⟨.call, π, s, es.length⟩) = true
        · rw [callCode_framed W _ ⟨s, site⟩ _ hfr] at hinC ⊢
          simp only [hfr, ↓reduceIte] at hr
          let xs := (E.prog.resolve (.user s) site).frameArgs es
          have hmX : MOKL W q (.user π) c xs 0 := mokl_frameArgs _ hmL
          have hw : (W.resolve (.user s) site).frameArgs (wL W π 0 es).1 = (wL W π 0 xs).1 := by
            rw [S.resolveW, ← wL_frameArgs]
          have hwlen : (wL W π 0 xs).1.length = xs.length := trL_length (W := W) (.user π) 0 xs
          rw [hw, hwlen]
          have hUM : UMOK q ⟨.call, π, s, es.length⟩
              (((indexed (W.layers ⟨.call, π, s, es.length⟩) 0).filter
                (fun jl => jl.2.guard.isTT)).reverse) := by
            intro jl hjl
            simp only [List.mem_reverse, List.mem_filter] at hjl
            exact ⟨kDefs_layerDefs _ 0 hinC jl hjl.1,
              S.layerOK _ _ (indexed_mem_snd _ _ _ hjl.1)⟩
          have hfl4 : ∀ j, Name.gen (⟨.call, π, s, es.length⟩ : Occ).pos 4 j ≠ Name.gen π 3 0 := by
            intro j h; simp at h
          have htsg : ∀ t ∈ (List.range xs.length).map (Name.gen π 2), isGenName t = true := by
            intro t ht
            simp only [List.mem_map] at ht
            obtain ⟨_, _, rfl⟩ := ht; rfl
          have htsl : ((List.range xs.length).map (Name.gen π 2)).length = xs.length := by simp
          have htsn := gen_ts_nodup π xs.length
          have hflag : isGenName (Name.gen π 3 0) = true := rfl
          have hσ0 : strip (σw.push (Name.gen π 3 0) (.bool false)) = strip σw :=
            strip_push_gen _ hflag
          rcases h1 : evalListR E k c (strip σw) xs 0 with ⟨vs | out, s1⟩
          · rw [h1] at hr
            simp only [] at hr
            have hl1 : evalListR E k c (strip (σw.push (Name.gen π 3 0) (.bool false))) xs 0 =
                (.inl vs, s1) := by rw [hσ0]; exact h1
            obtain ⟨_, hinl⟩ := lets_fwd S hE hpr xs 0 k _ (σw.push (Name.gen π 3 0) (.bool false)) _
              (by omega) hmX (by rw [hσ0]; exact hcf) htsl htsg hl1 (by simp)
            have hsize : xs.length = es.length := congrArg List.length (frameArgs_success h1)
            obtain ⟨hvl, σw1, hs1, lr1, hB⟩ := hinl vs rfl
            simp only [] at hs1
            obtain ⟨rest, hrest, lrr⟩ := LocRel.head
              (show LocRel ((Name.gen π 3 0, .bool false) :: σw.locals) σw1.locals from lr1)
              (isUser_of_gen hflag)
            have hpre : ∀ b ∈ (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse,
                b.1 ≠ Name.gen π 3 0 := by
              intro b hb
              simp only [List.mem_reverse] at hb
              have := (List.of_mem_zip hb).1
              simp only [List.mem_map] at this
              obtain ⟨_, _, he⟩ := this
              rw [← he]; simp
            have hwr : ({ σw1 with locals :=
                (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++ σw1.locals } : St).write
                  (Name.gen π 3 0) (.bool true) =
                { σw1 with locals := (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++
                    (Name.gen π 3 0, .bool true) :: rest } := by
              simp only [St.write, hrest, updateLocal_mid _ _ _ _ hpre]
            have hkok : KOK W q ⟨.call, π, s, es.length⟩ 0 (W.layers ⟨.call, π, s, es.length⟩)
                (.call s) := ⟨hinC, S.layerOK _, trivial⟩
            have hfrO : FrOK W ⟨⟨.call, π, s, es.length⟩,
                !(W.entries ⟨.call, π, s, es.length⟩).isEmpty,
                pushIf (!(W.entries ⟨.call, π, s, es.length⟩).isEmpty)
                  ⟨.call, π, s, es.length⟩ c.stack⟩ :=
              ⟨rfl, fun h => ⟨c.stack, by simp only at h; simp [pushIf, h]⟩⟩
            have hcfs1 : CfOK W c.stack s1 := cfok_l S hmX hcf h1
            have hcnt := cfok_enter (S.entriesNodup ⟨.call, π, s, es.length⟩) hcfs1
            have hpres : r.2.cflow = s1.cflow := by
              rw [← hr]
              exact cflow_of_mapCf ((ref_setCf E S.refOK k).2.2.2.2.1 _ s1 _ (.call s) vs s1.cflow
                (S.layerOK _) trivial)
            have hrr := congrArg (mapCf (entF (W.entries ⟨.call, π, s, es.length⟩) s1.cflow)) hr
            rw [← (ref_setCf E S.refOK k).2.2.2.2.1 _ _ _ (.call s) _ _ (S.layerOK _) trivial] at hrr
            have hc1 : σw1.cflow = s1.cflow := by rw [← hs1]; rfl
            obtain ⟨σK, evK, hhK⟩ := IH.ls ⟨⟨.call, π, s, es.length⟩,
                !(W.entries ⟨.call, π, s, es.length⟩).isEmpty,
                pushIf (!(W.entries ⟨.call, π, s, es.length⟩).isEmpty) ⟨.call, π, s, es.length⟩ c.stack⟩
              (setCf (entF (W.entries ⟨.call, π, s, es.length⟩) s1.cflow) s1)
              ({ ({ σw1 with locals := (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++
                  (Name.gen π 3 0, .bool true) :: rest } : St) with
                cflow := entF (W.entries ⟨.call, π, s, es.length⟩) σw1.cflow } : St)
              (W.layers ⟨.call, π, s, es.length⟩) (.call s) vs 0 _ ⟨hcnt, hfrO⟩ hkok (hvl.trans hsize)
              ⟨by rw [← hs1]; rfl, by rw [← hs1]; rfl, by simp only [setCf]; rw [hc1]⟩ hrr hro
            have evvars := evl_vars (p := q) (σ := ({ ({ σw1 with locals :=
                (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++
                  (Name.gen π 3 0, .bool true) :: rest } : St) with
                cflow := entF (W.entries ⟨.call, π, s, es.length⟩) σw1.cflow } : St))
              ((List.range xs.length).map (Name.gen π 2)) vs (htsl.trans hvl.symm)
              (fun i h h' => by
                simp only [St.read]
                rw [lookupLocal_append_in _ _ (lookupLocal_rev_zip _ vs htsn (htsl.trans hvl.symm) i h h')])
            have evW := ev_cfWrap (σ := { σw1 with locals :=
                (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++
                  (Name.gen π 3 0, .bool true) :: rest })
              (ids := W.entries ⟨.call, π, s, es.length⟩) (ev_call (site := .ordinary) evvars evK)
            have evBody := ev_seq (ev_assign (x := Name.gen π 3 0) (ev_lit (p := q) { σw1 with locals :=
                (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++ σw1.locals } (.bool true)))
              (by rw [hwr]; exact evW)
            have hKl : σK.locals = (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++
                (Name.gen π 3 0, .bool true) :: rest := evK.locals
            have hzl : ((((List.range xs.length).map (Name.gen π 2)).zip vs).reverse).length =
                ((List.range xs.length).map (Name.gen π 2)).length := by simp [hvl]
            have hdrop : σK.locals.drop ((List.range xs.length).map (Name.gen π 2)).length =
                (Name.gen π 3 0, .bool true) :: rest := by
              rw [hKl, ← hzl, List.drop_left]
            have evL := hB _ (r.1, _) evBody
            have hEnd : lookupLocal (Name.gen π 3 0)
                (σK.locals.drop ((List.range xs.length).map (Name.gen π 2)).length) =
                some (.bool true) := by
              simp only [hdrop, lookupLocal, ↓reduceIte]
            have evAll := ev_letIn (ev_lit σw (.bool false))
              (fwd_umWrap_true hfl4 (((indexed (W.layers ⟨.call, π, s, es.length⟩) 0).filter
                (fun jl => jl.2.guard.isTT)).reverse) _ _ _ _ evL hEnd)
            refine ⟨_, evAll, ?_, ?_⟩
            · have hlr := (ref_restore E k).2.2.1 ⟨⟨.call, π, s, es.length⟩,
                  !(W.entries ⟨.call, π, s, es.length⟩).isEmpty,
                  pushIf (!(W.entries ⟨.call, π, s, es.length⟩).isEmpty) ⟨.call, π, s, es.length⟩
                    c.stack⟩ s1
                (W.layers ⟨.call, π, s, es.length⟩) (.call s) vs
              rw [hr] at hlr
              refine st_eq (σ := strip _) ⟨hhK.1.symm, hhK.2.1.symm, ?_⟩ ?_
              · show extF (W.entries ⟨.call, π, s, es.length⟩).reverse σK.cflow = r.2.cflow
                rw [← hhK.2.2]
                simp only [mapCf, setCf]
                rw [extF_entF, hpres]
              · simp only [strip, St.pop, hdrop, List.drop_succ_cons, List.drop_zero, hlr, ← hs1,
                  hrest, stripL_cons_gen _ _ hflag]
            · simp only [St.pop, hdrop, List.drop_succ_cons, List.drop_zero]
              exact lrr
          · rw [h1] at hr
            simp only [] at hr
            have hout : out ≠ .oof := by
              intro h; subst h
              have := unresolvedR_oof E k c.stack s1
                ((W.layers ⟨.call, π, s, es.length⟩).filter (·.guard.isTT)).reverse
                ⟨.call, π, s, es.length⟩
              rw [hr] at this; exact hro this
            have hnv : NV out := ⟨hout, evalListR_inr E k c _ xs 0 out s1 h1⟩
            have hl1 : evalListR E k c (strip (σw.push (Name.gen π 3 0) (.bool false))) xs 0 =
                (.inr out, s1) := by rw [hσ0]; exact h1
            obtain ⟨hinr, _⟩ := lets_fwd S hE hpr xs 0 k _ (σw.push (Name.gen π 3 0) (.bool false)) _
              (by omega) hmX (by rw [hσ0]; exact hcf) htsl htsg hl1 (fun h => hout (by simpa using h))
            obtain ⟨σw', ev', hs', lr'⟩ := hinr out rfl (.seq (.assign (Name.gen π 3 0) (.lit (.bool true)))
              (cfWrap (W.entries ⟨.call, π, s, es.length⟩) (.call (kName ⟨.call, π, s, es.length⟩ 0)
                (((List.range xs.length).map (Name.gen π 2)).map .var))))
            obtain ⟨rest, hrest, lrr⟩ := LocRel.head
              (show LocRel ((Name.gen π 3 0, .bool false) :: σw.locals) σw'.locals from lr')
              (isUser_of_gen hflag)
            simp only [] at hs'
            subst hs'
            have hlr : r.2.locals = (strip σw').locals := by
              rw [← hr]; exact (ref_restore E k).2.2.2.2.2.1 _ _ _ _ _
            rw [← ums_map] at hr
            obtain ⟨σwU, evU, hhU, hlU⟩ := fwd_umWrap_false (K := k + 1) S
              (fun k' hk' => (ih k' hk').a) hfl4 _ k _ _ σw' (strip σw') out r hUM (by omega) ev'
              hnv (by rw [hrest]; simp [lookupLocal]) (cfok_l S hmX hcf h1) (sameHeap_strip σw') hr hro
            refine ⟨σwU.pop, ev_letIn (ev_lit σw (.bool false)) evU, ?_, ?_⟩
            · refine st_eq ⟨hhU.1.symm, hhU.2.1.symm, hhU.2.2.symm⟩ ?_
              simp only [strip, St.pop, hlU, hrest, List.drop_succ_cons, List.drop_zero, hlr,
                stripL_cons_gen _ _ hflag]
            · simp only [St.pop, hlU, hrest, List.drop_succ_cons, List.drop_zero]; exact lrr
        · have hfr' : framed (W.layers ⟨.call, π, s, es.length⟩)
              (W.entries ⟨.call, π, s, es.length⟩) = false := by simpa using hfr
          obtain ⟨hentN, hfl⟩ := framed_false' hfr'
          rw [callCode_unframed W _ ⟨s, site⟩ _ hfr'] at hinC ⊢
          simp only [hfr', Bool.false_eq_true, ↓reduceIte] at hr
          have hlen : (wL W π 0 es).1.length = es.length := trL_length (W := W) (.user π) 0 es
          have hu : UOK q ⟨.call, π, s, es.length⟩ 0 (W.layers ⟨.call, π, s, es.length⟩) := by
            refine ⟨hinC, fun l hl => ⟨⟨(hfl l hl).1, S.layerOK _ l hl⟩, (hfl l hl).2⟩⟩
          exact IH.u π c σw _ ⟨s, site⟩ es 0 r hp hcf hpr hu hmL hr hro
    · obtain ⟨hp, hst, hpr, hok⟩ := hm
      simp only [Expr.adviceOK, Bool.and_eq_true] at hok
      cases f with
      | aux _ _ _ => simp [FName.isUser] at hok
      | user s =>
        have hmL : MOKL W q (.adv pk) c es 0 := ⟨hp, hst, hpr, hok.2⟩
        have htr : tr W (.adv pk) (.call (.user s) es site) = .call (.user s) (trL W (.adv pk) 0 es) site := by
          rcases pk with _ | ⟨K, a⟩ <;> simp [tr, trL, substProceed]
        rw [htr]
        simp only [evalR, hp] at hr
        by_cases hm : E.prog.resolve (.user s) site = .missingEarly
        · simp only [hm, ↓reduceIte] at hr
          rw [← hr]
          exact ⟨σw, ev_call_missing _ (by rw [S.resolveQ, hm]), rfl, LocRel.refl _⟩
        have hready : q.resolve (.user s) site ≠ .missingEarly := by rw [S.resolveQ]; exact hm
        simp only [hm, ↓reduceIte] at hr
        rcases h1 : evalListR E k c (strip σw) es 0 with ⟨vs | out, s1⟩
        · rw [h1] at hr
          simp only [] at hr
          obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.l _ c σw es 0 _ hmL hargs hcf h1 (by simp)
          simp only [] at hs1
          obtain ⟨σw2, ev2, hh2⟩ := IH.c c.stack s1 σw1 s vs r (cfok_l S hmL hcf h1)
            (by rw [← hs1]; exact sameHeap_strip σw1) hr hro
          refine ⟨σw2, ev_call ev1 ev2, ?_, by rw [ev2.locals]; exact lr1⟩
          have hlr := (ref_restore E k).1 c.stack s1 s vs
          rw [hr] at hlr
          refine st_eq (σ := strip _) ⟨hh2.1.symm, hh2.2.1.symm, hh2.2.2.symm⟩ ?_
          simp only [strip] at hs1 ⊢; rw [hlr, ← hs1, ev2.locals]
        · rw [h1] at hr
          simp only [] at hr
          subst hr
          obtain ⟨σw1, ev1, hs1, lr1⟩ := IH.l _ c σw es 0 _ hmL hargs hcf h1
            (fun h => hro (by simp only [Sum.inr.injEq] at h; simp [h]))
          exact ⟨σw1, ev_call_nv ev1, hs1, lr1⟩

end Forward5

theorem fwd_all {E : REnv} {W : WEnv} {q : Prog} (S : Setting E W q) :
    ∀ n, FP E W q n := by
  have key : ∀ n, ∀ k < n, FP E W q k := by
    intro n
    induction n with
    | zero => intro k hk; omega
    | succ n ih =>
      intro k hk
      have ih' : ∀ k' < k, FP E W q k' := fun k' hk' => ih k' (by omega)
      exact ⟨fwd_e S ih', fwd_l S ih', fwd_c S ih', fwd_t ih', fwd_ls S ih', fwd_u S ih', fwd_a ih'⟩
  exact fun n => key (n + 1) n (by omega)

/-! ## Backward simulation: a terminating woven run is matched by the reference -/

theorem Ev.det {p : Prog} {σ : St} {e : Expr} {r : Outcome × St} (h : Ev p σ e r) {m : Nat}
    (hm : (eval p m σ e).1 ≠ .oof) : eval p m σ e = r := by
  obtain ⟨n, hn⟩ := h.get
  have := (base_mono_all p m).1 (max m n) σ e (Nat.le_max_left _ _) hm
  rw [hn _ (Nat.le_max_right _ _)] at this
  exact this.symm

theorem EvL.det {p : Prog} {σ : St} {es : List Expr} {r : (List Val ⊕ Outcome) × St}
    (h : EvL p σ es r) {m : Nat} (hm : (evalList p m σ es).1 ≠ .inr .oof) : evalList p m σ es = r := by
  obtain ⟨n, hn⟩ := h.get
  have := (base_mono_all p m).2.1 (max m n) σ es (Nat.le_max_left _ _) hm
  rw [hn _ (Nat.le_max_right _ _)] at this
  exact this.symm

section Backward

variable {E : REnv} {W : WEnv} {q : Prog}

def BE (E : REnv) (W : WEnv) (q : Prog) (m : Nat) : Prop :=
  ∀ md c σw e r, MOK W q md c e → ArgsP c (strip σw) → CfOK W c.stack (strip σw) →
    eval q m σw (tr W md e) = r → r.1 ≠ .oof →
    Rv E c (strip σw) e (r.1, strip r.2) ∧ LocRel σw.locals r.2.locals

def BL (E : REnv) (W : WEnv) (q : Prog) (m : Nat) : Prop :=
  ∀ md c σw es i r, MOKL W q md c es i → ArgsP c (strip σw) → CfOK W c.stack (strip σw) →
    evalList q m σw (trL W md i es) = r → r.1 ≠ .inr .oof →
    RvL E c (strip σw) es i (r.1, strip r.2) ∧ LocRel σw.locals r.2.locals

def BC (E : REnv) (W : WEnv) (q : Prog) (m : Nat) : Prop :=
  ∀ s σr σw f vs r, CfOK W s σr → SameHeap σr σw → callFun q m σw (.user f) vs = r → r.1 ≠ .oof →
    ∃ σr', RvC E s σr f vs (r.1, σr') ∧ SameHeap σr' r.2

def BT (E : REnv) (W : WEnv) (q : Prog) (m : Nat) : Prop :=
  ∀ fr σr σw t vs r, CfOK W fr.stack σr → TgtOK W q fr.occ t → vs.length = fr.occ.argc →
    SameHeap σr σw → callFun q m σw (tgtName fr.occ t) vs = r → r.1 ≠ .oof →
    ∃ σr', RvT E fr σr t vs (r.1, σr') ∧ SameHeap σr' r.2

def BLs (E : REnv) (W : WEnv) (q : Prog) (m : Nat) : Prop :=
  ∀ fr σr σw ls t vs j r, CfOK W fr.stack σr ∧ FrOK W fr → KOK W q fr.occ j ls t →
    vs.length = fr.occ.argc →
    SameHeap σr σw → callFun q m σw (kName fr.occ j) vs = r → r.1 ≠ .oof →
    ∃ σr', RvLs E fr σr ls t vs (r.1, σr') ∧ SameHeap σr' r.2

def BU (E : REnv) (W : WEnv) (q : Prog) (m : Nat) : Prop :=
  ∀ π c σw L (s : NamedCall) es j r, c.pos = some π → CfOK W c.stack (strip σw) → c.proceed = none →
    UOK q ⟨.call, π, s, es.length⟩ j L → MOKL W q (.user π) c es 0 →
    eval q m σw (unframedCode ⟨.call, π, s, es.length⟩ s (trL W (.user π) 0 es) j L) = r →
    r.1 ≠ .oof →
    RvU E c (strip σw) L s es ⟨.call, π, s, es.length⟩ (r.1, strip r.2) ∧ LocRel σw.locals r.2.locals

def BA (E : REnv) (W : WEnv) (q : Prog) (m : Nat) : Prop :=
  ∀ s σr σw g o lead lv vs pr pk d r, CfOK W s σr → SameHeap σr σw → findFun q d.name = some d →
    d.params = lead ++ (if g.withArgs || pr.isSome then argNames o.argc else []) →
    d.body = tr W (.adv pk) (g.code o) → PrRel W q s pr pk → (g.code o).adviceOK pk.isSome = true →
    lv.length = lead.length → ((g.withArgs || pr.isSome) = true → vs.length = o.argc) →
    (∀ x ∈ lead, isGenName x = false) → (∀ k vs', pr = some (k, vs') → vs' = vs ∧ lead = []) →
    callFun q m σw d.name (lv ++ (if g.withArgs || pr.isSome then vs else [])) = r → r.1 ≠ .oof →
    ∃ σr', RvA E s σr g o lead lv vs pr (r.1, σr') ∧ SameHeap σr' r.2

structure BP (E : REnv) (W : WEnv) (q : Prog) (m : Nat) : Prop where
  e : BE E W q m
  l : BL E W q m
  c : BC E W q m
  t : BT E W q m
  ls : BLs E W q m
  u : BU E W q m
  a : BA E W q m

theorem bwd_a {m : Nat} (ih : ∀ k < m, BP E W q k) : BA E W q m := by
  intro st σr σw g o lead lv vs pr pk d r hcf hh hf hp hb hpr hok hlv hvs hlead hpr' hr hro
  match m, ih, hr with
  | 0, _, hr => subst hr; exact absurd rfl hro
  | k + 1, ih, hr =>
    have hlen : d.params.length = (lv ++ (if g.withArgs || pr.isSome then vs else [])).length := by
      rw [hp]
      by_cases hw : (g.withArgs || pr.isSome) = true
      · simp only [hw, ↓reduceIte, List.length_append, argNames, List.length_map,
          List.length_range, hlv, hvs hw]
      · simp only [Bool.not_eq_true] at hw
        simp [hw, hlv]
    rw [callFun_found q k σw d.name _ hf hlen] at hr
    have hloc : d.params.zip (lv ++ (if g.withArgs || pr.isSome then vs else [])) =
        advLocals g o lead lv vs pr := by rw [hp]; rfl
    rw [hloc, hb] at hr
    rcases h0 : eval q k { σw with locals := advLocals g o lead lv vs pr } (tr W (.adv pk) (g.code o))
      with ⟨o0, s0⟩
    rw [h0] at hr
    subst hr
    have ho0 : o0 ≠ .oof := by intro h; subst h; exact hro rfl
    have hs0 := strip_with_nogen hh (advLocals_nogen g o lv vs pr hlead)
    have hargs : ArgsP ⟨none, st, pr⟩ (strip { σw with locals := advLocals g o lead lv vs pr }) := by
      intro k' vs' hk
      simp only at hk
      obtain ⟨rfl, rfl⟩ := hpr' k' vs' hk
      rw [hs0]
      have hlv0 : lv = [] := List.eq_nil_of_length_eq_zero (by simpa using hlv)
      subst hlv0 hk
      have hl := hvs (by simp)
      simp only [Option.isSome_some, Bool.or_true, ↓reduceIte, advLocals, List.nil_append]
      rw [← hl]
      exact argsInv_zip _
    obtain ⟨hrv, _⟩ := (ih k (by omega)).e (.adv pk) ⟨none, st, pr⟩
      { σw with locals := advLocals g o lead lv vs pr } (g.code o) (o0, s0)
      ⟨rfl, trivial, hpr, hok⟩ hargs (by rw [hs0]; exact hcf) h0 ho0
    rw [hs0] at hrv
    exact ⟨_, rva hrv, ⟨rfl, rfl, rfl⟩⟩

end Backward

/-! ### Inversion of base evaluation -/

theorem inv_call_missing {p : Prog} {m : Nat} {σ : St} {f : FName} {site : LookupSite} {es : List Expr}
    {r : Outcome × St} (h : eval p m σ (.call f es site) = r) (hr : r.1 ≠ .oof)
    (hm : p.resolve f site = .missingEarly) : r = (.exn undefError, σ) := by
  cases m with
  | zero => subst r; exact absurd rfl hr
  | succ m =>
    simp only [eval, hm, ↓reduceIte] at h
    cases m with
    | zero => subst r; exact absurd rfl hr
    | succ m => simpa only [callFun, Prog.missingEarly_find hm, Prog.missingEarly_outcome hm] using h.symm

theorem inv_call {p : Prog} {m : Nat} {σ : St} {f : FName} {site : LookupSite} {es : List Expr} {r : Outcome × St}
    (h : eval p m σ (.call f es site) = r) (hr : r.1 ≠ .oof)
    (hready : p.resolve f site ≠ .missingEarly := by first | assumption | exact fun h => NameResolution.noConfusion h) :
    ∃ m', m' < m ∧ ((∃ vs σ1, evalList p m' σ es = (.inl vs, σ1) ∧ callFun p m' σ1 f vs = r) ∨
      (∃ o σ1, evalList p m' σ es = (.inr o, σ1) ∧ r = (o, σ1))) := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | m' + 1, h =>
    simp only [eval, hready, ↓reduceIte] at h
    refine ⟨m', by omega, ?_⟩
    rcases h1 : evalList p m' σ es with ⟨vs | o, σ1⟩ <;> rw [h1] at h <;> simp only [] at h
    · exact .inl ⟨vs, σ1, rfl, h⟩
    · exact .inr ⟨o, σ1, rfl, h.symm⟩

theorem inv_call_args {p : Prog} {m : Nat} {σ : St} {f : FName} {site : LookupSite} {es : List Expr} {vs : List Val}
    {r : Outcome × St} (hargs : EvL p σ es (.inl vs, σ)) (h : eval p m σ (.call f es site) = r)
    (hr : r.1 ≠ .oof) : ∃ m', m' < m ∧ callFun p m' σ f vs = r := by
  by_cases hready : p.resolve f site = .missingEarly
  · cases m with
    | zero => subst r; exact absurd rfl hr
    | succ m =>
      simp only [eval, hready, ↓reduceIte] at h
      refine ⟨m, by omega, ?_⟩
      cases m with
      | zero => exact h
      | succ n => simpa only [callFun, Prog.missingEarly_find hready, Prog.missingEarly_outcome hready] using h
  obtain ⟨m', hm', h'⟩ := inv_call h hr hready
  rcases h' with ⟨vs', σ1, h1, h2⟩ | ⟨o, σ1, h1, h2⟩
  · have := hargs.det (m := m') (by rw [h1]; simp)
    rw [h1] at this
    simp only [Prod.mk.injEq, Sum.inl.injEq] at this
    obtain ⟨rfl, rfl⟩ := this
    exact ⟨m', hm', h2⟩
  · subst h2
    have := hargs.det (m := m') (by rw [h1]; simp only [ne_eq, Sum.inr.injEq]; exact hr)
    rw [h1] at this
    simp at this

theorem inv_seq {p : Prog} {m : Nat} {σ : St} {a b : Expr} {r : Outcome × St}
    (h : eval p m σ (.seq a b) = r) (hr : r.1 ≠ .oof) :
    ∃ m', m' < m ∧ ((∃ v σ1, eval p m' σ a = (.val v, σ1) ∧ eval p m' σ1 b = r) ∨
      (eval p m' σ a = r ∧ NV r.1)) := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | m' + 1, h =>
    simp only [eval] at h
    refine ⟨m', by omega, ?_⟩
    rcases h1 : eval p m' σ a with ⟨o, σ1⟩
    rw [h1] at h
    cases o with
    | val v => exact .inl ⟨v, σ1, rfl, h⟩
    | oof => simp only [] at h; subst h; exact absurd rfl hr
    | exn w => simp only [] at h; subst h; exact .inr ⟨rfl, by simp, by simp⟩
    | ret w => simp only [] at h; subst h; exact .inr ⟨rfl, by simp, by simp⟩

theorem inv_ite_true {p : Prog} {m : Nat} {σ : St} {a b : Expr} {r : Outcome × St}
    (h : eval p m σ (.ite (.lit (.bool true)) a b) = r) (hr : r.1 ≠ .oof) :
    ∃ m', m' < m ∧ eval p m' σ a = r := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | 1, h => simp [eval] at h; subst h; exact absurd rfl hr
  | m' + 2, h =>
    simp only [eval] at h
    exact ⟨m' + 1, by omega, h⟩

theorem inv_letIn_lit {p : Prog} {m : Nat} {σ : St} {x : Name} {v : Val} {b : Expr}
    {r : Outcome × St} (h : eval p m σ (.letIn x (.lit v) b) = r) (hr : r.1 ≠ .oof) :
    ∃ m', m' < m ∧ ((eval p m' (σ.push x v) b).1, (eval p m' (σ.push x v) b).2.pop) = r := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | 1, h => simp [eval] at h; subst h; exact absurd rfl hr
  | m' + 2, h =>
    simp only [eval] at h
    exact ⟨m' + 1, by omega, h⟩

theorem inv_assign_lit {p : Prog} {m : Nat} {σ : St} {x : Name} {v : Val} {r : Outcome × St}
    (h : eval p m σ (.assign x (.lit v)) = r) (hr : r.1 ≠ .oof) : r = (.val v, σ.write x v) := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | 1, h => simp [eval] at h; subst h; exact absurd rfl hr
  | m' + 2, h => simp only [eval] at h; exact h.symm

theorem inv_callFun {p : Prog} {m : Nat} {σ : St} {f : FName} {vs : List Val} {d : FunDef}
    {r : Outcome × St} (hf : findFun p f = some d) (hl : d.params.length = vs.length)
    (h : callFun p m σ f vs = r) (hr : r.1 ≠ .oof) :
    ∃ m' o0 s0, m' < m ∧ eval p m' { σ with locals := d.params.zip vs } d.body = (o0, s0) ∧
      o0 ≠ .oof ∧ r = (conv o0, { s0 with locals := σ.locals }) := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | m' + 1, h =>
    rw [callFun_found p m' σ f vs hf hl] at h
    rcases h0 : eval p m' { σ with locals := d.params.zip vs } d.body with ⟨o0, s0⟩
    rw [h0] at h
    subst h
    exact ⟨m', o0, s0, by omega, h0, by intro h; subst h; exact hr rfl, rfl⟩

section Backward2

variable {E : REnv} {W : WEnv} {q : Prog}

theorem rvls_setCf (S : Setting E W q) {fr : Frame} {σ σ' : St} {ls : List Layer} {t : Target}
    {vs : List Val} {o : Outcome} {cf : Nat → Nat} (hls : LsOK ls) (ht : TgtWF t)
    (h : RvLs E fr (setCf cf σ) ls t vs (o, σ')) :
    RvLs E fr σ ls t vs (o, setCf σ.cflow σ') ∧ σ'.cflow = cf := by
  obtain ⟨ho, n, hn⟩ := h
  have e1 := (ref_setCf E S.refOK n).2.2.2.2.1 fr (setCf cf σ) ls t vs σ.cflow hls ht
  have hσ : setCf σ.cflow (setCf cf σ) = σ := by cases σ; rfl
  rw [hσ, hn] at e1
  refine ⟨⟨ho, n, e1⟩, ?_⟩
  have e2 := (ref_setCf E S.refOK n).2.2.2.2.1 fr σ ls t vs cf hls ht
  rw [hn, e1] at e2
  simp only [mapCf, Prod.mk.injEq] at e2
  rw [e2.2]; rfl

theorem bwd_c (S : Setting E W q) {m : Nat} (ih : ∀ k < m, BP E W q k) : BC E W q m := by
  intro st σr σw f vs r hcf hh hr hro
  rcases hfu : findUser E.prog f with _ | ⟨i, d⟩
  · have hf := S.funNone f hfu
    match m, hr with
    | 0, hr => subst hr; exact absurd rfl hro
    | k + 1, hr =>
      simp only [callFun, hf] at hr
      subst hr
      exact ⟨σr, rvc_none hfu, hh⟩
  · obtain ⟨hname, hpu, hnd, hbody, hfd, hin⟩ := S.funSome f i d hfu
    have hlay := S.layers ⟨.exec, [0, i], f, d.params.length⟩
    have hentR := S.entries ⟨.exec, [0, i], f, d.params.length⟩
    rw [wFun_user W i hname] at hfd hin
    have hframe : d.params.length = vs.length → ∀ r', RvLs E ⟨⟨.exec, [0, i], f, d.params.length⟩,
        !(W.entries ⟨.exec, [0, i], f, d.params.length⟩).isEmpty,
        pushIf (!(W.entries ⟨.exec, [0, i], f, d.params.length⟩).isEmpty)
          ⟨.exec, [0, i], f, d.params.length⟩ st⟩ σr
        (W.layers ⟨.exec, [0, i], f, d.params.length⟩) (.exec i d) vs r' → RvC E st σr f vs r' := by
      intro hl r' h'
      refine rvc_ok hfu hl ?_
      simp only [hentR, hlay]
      exact h'
    by_cases hl : d.params.length = vs.length
    · by_cases hB : ((W.layers ⟨.exec, [0, i], f, d.params.length⟩).isEmpty &&
          (W.entries ⟨.exec, [0, i], f, d.params.length⟩).isEmpty) = true
      · simp only [hB, ↓reduceIte] at hfd hin
        simp only [Bool.and_eq_true] at hB
        obtain ⟨m', o0, s0, hm', h0, ho0, rfl⟩ := inv_callFun hfd hl hr hro
        have hs0 := strip_with_nogen hh (l := d.params.zip vs)
          (zip_nogen (fun x hx => isGenName_of_isUser (hpu x hx)) vs)
        obtain ⟨hrv, _⟩ := (ih m' hm').e (.user [0, i, 0]) ⟨some [0, i, 0], st, none⟩
          { σw with locals := d.params.zip vs } d.body (o0, s0) ⟨rfl, trivial, rfl, hbody, by simpa using hin⟩
          (fun _ _ h => by cases h) (by rw [hs0]; exact hcf) h0 ho0
        rw [hs0] at hrv
        have hT := rvt_exec (E := E) (fr := ⟨⟨.exec, [0, i], f, d.params.length⟩, false, st⟩) hrv
        have hLs := rvls_nil hT
        rw [← List.isEmpty_iff.1 hB.1] at hLs
        have hframe' := hframe hl _ (by
          rw [List.isEmpty_iff.1 hB.2]
          simp only [List.isEmpty_nil, Bool.not_true, pushIf, Bool.false_eq_true, ↓reduceIte]
          exact hLs)
        exact ⟨_, hframe', ⟨rfl, rfl, rfl⟩⟩
      · simp only [hB, Bool.false_eq_true, ↓reduceIte] at hfd hin
        obtain ⟨hin1, hin2⟩ := InQ.append hin
        obtain ⟨hin1, hin3⟩ := InQ.append hin1
        have hkok : KOK W q ⟨.exec, [0, i], f, d.params.length⟩ 0
            (W.layers ⟨.exec, [0, i], f, d.params.length⟩) (.exec i d) :=
          ⟨hin3, S.layerOK _, rfl, rfl, hpu, hbody, hin2 _ (List.mem_singleton_self _), hin1⟩
        have hfr : FrOK W ⟨⟨.exec, [0, i], f, d.params.length⟩,
            !(W.entries ⟨.exec, [0, i], f, d.params.length⟩).isEmpty,
            pushIf (!(W.entries ⟨.exec, [0, i], f, d.params.length⟩).isEmpty)
              ⟨.exec, [0, i], f, d.params.length⟩ st⟩ :=
          ⟨rfl, fun h => ⟨st, by simp only at h; simp [pushIf, h]⟩⟩
        have hcnt := cfok_enter (S.entriesNodup ⟨.exec, [0, i], f, d.params.length⟩) hcf
        obtain ⟨m', o0, s0, hm', h0, ho0, rfl⟩ := inv_callFun hfd hl hr hro
        obtain ⟨m1, σ1, hm1, h1, hs0⟩ := inv_cfWrap h0 ho0
        have hev := evl_vars (p := q) (σ := ({ ({ σw with locals := d.params.zip vs } : St) with
            cflow := entF (W.entries ⟨.exec, [0, i], f, d.params.length⟩) σw.cflow } : St))
          d.params vs hl (read_zip hnd hl ({ σw with
            cflow := entF (W.entries ⟨.exec, [0, i], f, d.params.length⟩) σw.cflow } : St))
        obtain ⟨m'', hm'', hcall⟩ := inv_call_args hev h1 ho0
        obtain ⟨σr', hLs, hh'⟩ := (ih m'' (by omega)).ls _
          (setCf (entF (W.entries ⟨.exec, [0, i], f, d.params.length⟩) σr.cflow) σr)
          ({ ({ σw with locals := d.params.zip vs } : St) with
            cflow := entF (W.entries ⟨.exec, [0, i], f, d.params.length⟩) σw.cflow } : St) _ (.exec i d)
          vs 0 (o0, σ1) ⟨hcnt, hfr⟩ hkok hl.symm
          ⟨hh.1, hh.2.1, by simp only [setCf]; rw [hh.2.2]⟩ hcall ho0
        obtain ⟨hLs', hcfr⟩ := rvls_setCf (t := .exec i d) S (S.layerOK _) hbody hLs
        have hnr : conv o0 = o0 :=
          conv_of_noret (fun v h => callFun_noret q m'' _ _ _ v (by rw [hcall]; exact h))
        rw [hnr]
        simp only at hs0
        subst hs0
        refine ⟨_, hframe hl _ hLs', hh'.1, hh'.2.1, ?_⟩
        show σr.cflow = extF (W.entries ⟨.exec, [0, i], f, d.params.length⟩).reverse σ1.cflow
        rw [← hh'.2.2, hcfr, extF_entF]
    · obtain ⟨dd, hdd, hpp⟩ : ∃ dd, findFun q (.user f) = some dd ∧ dd.params = d.params :=
        ⟨_, hfd, by split <;> rfl⟩
      match m, hr with
      | 0, hr => subst hr; exact absurd rfl hro
      | k + 1, hr =>
        simp only [callFun, hdd, hpp, hl, ↓reduceIte] at hr
        subst hr
        exact ⟨σr, rvc_arity hfu hl, hh⟩

theorem bwd_t {m : Nat} (ih : ∀ k < m, BP E W q k) (hc : BC E W q m) : BT E W q m := by
  intro fr σr σw t vs r hcf htg hvs hh hr hro
  cases t with
  | call f =>
    obtain ⟨σr', hrv, hh'⟩ := hc fr.stack σr σw f vs r hcf hh hr hro
    exact ⟨σr', rvt_call hrv, hh'⟩
  | exec i d =>
    obtain ⟨hpos, hlen, hpu, hbody, hfd, hin⟩ := htg
    obtain ⟨m', o0, s0, hm', h0, ho0, rfl⟩ := inv_callFun hfd (by simp [hlen, hvs]) hr hro
    have hs0 := strip_with_nogen hh (l := d.params.zip vs)
      (zip_nogen (fun x hx => isGenName_of_isUser (hpu x hx)) vs)
    obtain ⟨hrv, _⟩ := (ih m' hm').e (.user [0, i, 0]) ⟨some [0, i, 0], fr.stack, none⟩
      { σw with locals := d.params.zip vs } d.body (o0, s0) ⟨rfl, trivial, rfl, hbody, hin⟩
      (fun _ _ h => by cases h) (by rw [hs0]; exact hcf) h0 ho0
    rw [hs0] at hrv
    exact ⟨_, rvt_exec hrv, ⟨rfl, rfl, rfl⟩⟩

end Backward2

theorem RvC.locals {E : REnv} {s : List Occ} {σ : St} {f : String} {vs : List Val}
    {r : Outcome × St} (h : RvC E s σ f vs r) : r.2.locals = σ.locals := by
  obtain ⟨_, n, hn⟩ := h
  rw [← hn]; exact (ref_restore E n).1 s σ f vs

theorem RvLs.locals {E : REnv} {fr : Frame} {σ : St} {ls : List Layer} {t : Target}
    {vs : List Val} {r : Outcome × St} (h : RvLs E fr σ ls t vs r) : r.2.locals = σ.locals := by
  obtain ⟨_, n, hn⟩ := h
  rw [← hn]; exact (ref_restore E n).2.2.1 fr σ ls t vs

theorem RvA.locals {E : REnv} {s : List Occ} {σ : St} {g : Gen} {o : Occ} {lead : List Name}
    {lv vs : List Val} {pr : Option (Cont × List Val)} {r : Outcome × St}
    (h : RvA E s σ g o lead lv vs pr r) : r.2.locals = σ.locals := by
  obtain ⟨_, n, hn⟩ := h
  rw [← hn]; exact (ref_restore E n).2.2.2.2.1 s σ g o lead lv vs pr

theorem callFun_eq_noret {p : Prog} {m : Nat} {σ : St} {f : FName} {vs : List Val}
    {o : Outcome} {s : St} (h : callFun p m σ f vs = (o, s)) : conv o = o :=
  conv_of_noret (fun v hv => callFun_noret p m σ f vs v (by rw [h]; exact hv))

theorem callFun_eq_locals {p : Prog} {m : Nat} {σ : St} {f : FName} {vs : List Val}
    {r : Outcome × St} (h : callFun p m σ f vs = r) : r.2.locals = σ.locals := by
  rw [← h]; exact callFun_locals p m σ f vs

/-! ## Exit Advice in the woven code, backwards -/

section ExitB

variable {q : Prog}

/-! ### Inversion of base evaluation -/

theorem inv_letIn {p : Prog} {m : Nat} {σ : St} {x : Name} {a b : Expr} {r : Outcome × St}
    (h : eval p m σ (.letIn x a b) = r) (hr : r.1 ≠ .oof) :
    ∃ m', m' < m ∧ ((∃ v σ1, eval p m' σ a = (.val v, σ1) ∧
        ((eval p m' (σ1.push x v) b).1, (eval p m' (σ1.push x v) b).2.pop) = r) ∨
      (eval p m' σ a = r ∧ NV r.1)) := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | m' + 1, h =>
    simp only [eval] at h
    refine ⟨m', by omega, ?_⟩
    rcases h1 : eval p m' σ a with ⟨o, σ1⟩
    rw [h1] at h
    cases o with
    | val v => exact .inl ⟨v, σ1, rfl, h⟩
    | oof => simp only [] at h; subst h; exact absurd rfl hr
    | exn w => simp only [] at h; subst h; exact .inr ⟨rfl, by simp, by simp⟩
    | ret w => simp only [] at h; subst h; exact .inr ⟨rfl, by simp, by simp⟩

theorem inv_tryCatch {p : Prog} {m : Nat} {σ : St} {x : Name} {a b : Expr} {r : Outcome × St}
    (h : eval p m σ (.tryCatch a x b) = r) (hr : r.1 ≠ .oof) :
    ∃ m', m' < m ∧ ((∃ v σ1, eval p m' σ a = (.exn v, σ1) ∧
        ((eval p m' (σ1.push x v) b).1, (eval p m' (σ1.push x v) b).2.pop) = r) ∨
      (eval p m' σ a = r ∧ ∀ v, r.1 ≠ .exn v)) := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | m' + 1, h =>
    simp only [eval] at h
    refine ⟨m', by omega, ?_⟩
    rcases h1 : eval p m' σ a with ⟨o, σ1⟩
    rw [h1] at h
    cases o with
    | exn v => exact .inl ⟨v, σ1, rfl, h⟩
    | oof => simp only [] at h; subst h; exact absurd rfl hr
    | val w => simp only [] at h; subst h; exact .inr ⟨rfl, by simp⟩
    | ret w => simp only [] at h; subst h; exact .inr ⟨rfl, by simp⟩

theorem inv_tryFinally {p : Prog} {m : Nat} {σ : St} {a b : Expr} {r : Outcome × St}
    (h : eval p m σ (.tryFinally a b) = r) (hr : r.1 ≠ .oof) :
    ∃ m', m' < m ∧ ∃ o σ1, eval p m' σ a = (o, σ1) ∧ o ≠ .oof ∧
      ((∃ v σ2, eval p m' σ1 b = (.val v, σ2) ∧ r = (o, σ2)) ∨ (eval p m' σ1 b = r ∧ NV r.1)) := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | m' + 1, h =>
    simp only [eval] at h
    refine ⟨m', by omega, ?_⟩
    rcases h1 : eval p m' σ a with ⟨o, σ1⟩
    rw [h1] at h
    have ho : o ≠ .oof := by
      intro ho; subst ho; simp only [] at h; subst h; exact hr rfl
    refine ⟨o, σ1, rfl, ho, ?_⟩
    have h' : (match eval p m' σ1 b with
        | (.val _, σ2) => (o, σ2)
        | r => r) = r := by
      cases o with
      | oof => exact absurd rfl ho
      | _ => exact h
    rcases h2 : eval p m' σ1 b with ⟨o2, σ2⟩
    rw [h2] at h'
    cases o2 with
    | val v => exact .inl ⟨v, σ2, rfl, h'.symm⟩
    | oof => simp only [] at h'; subst h'; exact absurd rfl hr
    | exn w => simp only [] at h'; subst h'; exact .inr ⟨rfl, by simp, by simp⟩
    | ret w => simp only [] at h'; subst h'; exact .inr ⟨rfl, by simp, by simp⟩

theorem inv_var {p : Prog} {m : Nat} {σ : St} {x : Name} {v : Val} {r : Outcome × St}
    (hx : σ.read x = some v) (h : eval p m σ (.var x) = r) (hr : r.1 ≠ .oof) :
    r = (.val v, σ) := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | m' + 1, h => simp only [eval, hx] at h; exact h.symm

theorem inv_throw_var {p : Prog} {m : Nat} {σ : St} {x : Name} {v : Val} {r : Outcome × St}
    (hx : σ.read x = some v) (h : eval p m σ (.throw (.var x)) = r) (hr : r.1 ≠ .oof) :
    r = (.exn v, σ) := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | 1, h => simp [eval] at h; subst h; exact absurd rfl hr
  | m' + 2, h => simp only [eval, hx] at h; exact h.symm

theorem inv_guardW_false {p : Prog} {m : Nat} {σ : St} {gd : Option Name} {c : Expr}
    {r : Outcome × St} (hg : GOK gd σ.locals) (h : eval p m σ (guardW gd c) = r)
    (hr : r.1 ≠ .oof) : ∃ m', m' ≤ m ∧ eval p m' σ c = r := by
  cases gd with
  | none => exact ⟨m, Nat.le_refl _, h⟩
  | some f =>
    simp only [GOK] at hg
    have hx : σ.read f = some (.bool false) := by simp only [St.read, hg]
    match m, h with
    | 0, h => subst h; exact absurd rfl hr
    | 1, h => simp [guardW, eval] at h; subst h; exact absurd rfl hr
    | m' + 2, h =>
      simp only [guardW, eval, hx] at h
      exact ⟨m' + 1, by omega, h⟩

theorem inv_guardW_true {p : Prog} {m : Nat} {σ : St} {f : Name} {c : Expr}
    {r : Outcome × St} (hg : lookupLocal f σ.locals = some (.bool true))
    (h : eval p m σ (guardW (some f) c) = r) (hr : r.1 ≠ .oof) : r = (.val .unit, σ) := by
  have hx : σ.read f = some (.bool true) := by simp only [St.read, hg]
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | 1, h => simp [guardW, eval] at h; subst h; exact absurd rfl hr
  | m' + 2, h =>
    simp only [guardW, eval, hx] at h
    exact h.symm

/-- Backward: a terminating woven helper call is matched by the reference runner. -/
def AdvB (q : Prog) (runN : Nat → RunF) (M : Nat) (o : Occ) (j : Nat) (role : Role) (g : Gen)
    (lead : List Name) (args : List Expr) (P : List (Name × Val) → Prop) (Q : St → Prop) : Prop :=
  ∀ m σr σw (leadE : List Expr) (lv : List Val) (r : Outcome × St), m < M → Q σr → SameHeap σr σw →
    P σw.locals →
    (∀ rest rv, EvL q σw rest (.inl rv, σw) → EvL q σw (leadE ++ rest) (.inl (lv ++ rv), σw)) →
    lv.length = lead.length → eval q m σw (advCall o j role g leadE args) = r → r.1 ≠ .oof →
    ∃ σr', Evt (fun N => runN N g lead lv σr) (r.1, σr') ∧ SameHeap σr' r.2 ∧
      r.2.locals = σw.locals ∧ ∀ v, r.1 ≠ .ret v

theorem advB_of_BA {E : REnv} {W : WEnv} {q : Prog} {M : Nat} (hb : ∀ k < M, BA E W q k)
    {s : List Occ} {o : Occ} {j : Nat} {role : Role} {g : Gen} {lead : List Name} {args : List Expr}
    {vs : List Val} {P : List (Name × Val) → Prop}
    (hd : findFun q (.aux o.pos j role) = some (advDef o j role g lead))
    (hok : (g.code o).adviceOK false = true) (hlead : ∀ x ∈ lead, isGenName x = false)
    (hvs : g.withArgs = true → vs.length = o.argc)
    (hargs : ∀ σ : St, P σ.locals → g.withArgs = true → EvL q σ args (.inl vs, σ)) :
    AdvB q (fun N g' lead' lv σ => runAdvice E N s σ g' o lead' lv vs none) M o j role g lead
      args P (CfOK W s) := by
  intro m σr σw leadE lv r hm hcf hh hP hle hlv hr hro
  have hev : EvL q σw (leadE ++ if g.withArgs then args else [])
      (.inl (lv ++ if g.withArgs then vs else []), σw) := by
    apply hle
    cases hw : g.withArgs
    · exact evl_nil σw
    · exact hargs σw hP hw
  obtain ⟨m', hm', hc⟩ := inv_call_args hev hr hro
  obtain ⟨σr', hA, hh'⟩ := hb m' (by omega) s σr σw g o lead lv vs none none
    (advDef o j role g lead) r hcf hh hd (by simp [advDef]) rfl trivial hok hlv (by simpa using hvs)
    hlead (by simp) (by simpa [advDef] using hc) hro
  obtain ⟨n0, hn0⟩ := hA.get
  exact ⟨σr', ⟨n0, hn0⟩, hh', callFun_eq_locals hc,
    fun v h => callFun_noret q m' σw _ _ v (by rw [hc]; exact h)⟩

theorem bwd_arW {runN : Nat → RunF} {M : Nat} {o : Occ} {j : Nat} {ar : Option Gen}
    {args : List Expr} {P : List (Name × Val) → Prop}
    (hP : ∀ x v l, isGenName x = true → P l → P ((x, v) :: l))
    {Q : St → Prop} (hA : ∀ g, ar = some g → AdvB q runN M o j .afterReturning g [.result] args P Q)
    {m : Nat} (hm : m ≤ M) {σw : St} {inner : Expr} {r : Outcome × St}
    (hr : eval q m σw (arW o j ar args inner) = r) (hro : r.1 ≠ .oof) :
    ∃ m', m' ≤ m ∧ ∃ o2 σw2, eval q m' σw inner = (o2, σw2) ∧ o2 ≠ .oof ∧
      (∀ σr2, Q σr2 → SameHeap σr2 σw2 → P σw2.locals →
        ∃ σr', Evt (fun N => fin1 (runN N) ar σr2 o2) (r.1, σr') ∧ SameHeap σr' r.2 ∧
          r.2.locals = σw2.locals ∧ ((∀ v, o2 ≠ .ret v) → ∀ v, r.1 ≠ .ret v)) := by
  cases ar with
  | none =>
    refine ⟨m, Nat.le_refl _, r.1, r.2, hr, hro, fun σr2 _ hh _ =>
      ⟨σr2, ⟨0, fun N _ => ?_⟩, hh, rfl, fun h => h⟩⟩
    exact fin1_none _ _ _
  | some g =>
    obtain ⟨m1, hm1, hs⟩ := inv_letIn hr hro
    rcases hs with ⟨v, σw2, h1, h2⟩ | ⟨h1, hnv⟩
    · refine ⟨m1, by omega, .val v, σw2, h1, by simp, fun σr2 hq hh hp => ?_⟩
      rcases h3 : eval q m1 (σw2.push (Name.gen o.pos 0 j) v)
        (.seq (advCall o j .afterReturning g [.var (Name.gen o.pos 0 j)] args)
          (.var (Name.gen o.pos 0 j))) with ⟨o3, s3⟩
      rw [h3] at h2
      subst h2
      have ho3 : o3 ≠ .oof := hro
      obtain ⟨m2, hm2, hs2⟩ := inv_seq h3 ho3
      rcases hs2 with ⟨u, s4, hc, hv⟩ | ⟨hc, hnv⟩
      · obtain ⟨σr', ⟨n0, hn0⟩, hh', hl', _⟩ := hA g rfl m2 σr2
          (σw2.push (Name.gen o.pos 0 j) v) [.var (Name.gen o.pos 0 j)] [v] (.val u, s4)
          (by omega) hq ⟨hh.1, hh.2.1, hh.2.2⟩ (hP _ _ _ rfl hp) (lead_var (read_push_self _ _ _))
          rfl hc (by simp)
        simp only at hn0 hh' hl'
        have hrd : s4.read (Name.gen o.pos 0 j) = some v := by
          simp only [St.read, hl', St.push, lookupLocal, ↓reduceIte]
        have := inv_var hrd hv ho3
        simp only [Prod.mk.injEq] at this
        obtain ⟨rfl, rfl⟩ := this
        refine ⟨σr', ⟨n0, fun N hN => ?_⟩, ⟨hh'.1, hh'.2.1, hh'.2.2⟩,
          by simp [St.pop, hl', St.push], fun _ _ => by simp⟩
        simp only [fin1]; rw [hn0 N hN]
      · obtain ⟨σr', ⟨n0, hn0⟩, hh', hl', hnr⟩ := hA g rfl m2 σr2
          (σw2.push (Name.gen o.pos 0 j) v) [.var (Name.gen o.pos 0 j)] [v] (o3, s3)
          (by omega) hq ⟨hh.1, hh.2.1, hh.2.2⟩ (hP _ _ _ rfl hp) (lead_var (read_push_self _ _ _))
          rfl hc ho3
        simp only at hn0 hh' hl'
        refine ⟨σr', ⟨n0, fun N hN => ?_⟩, ⟨hh'.1, hh'.2.1, hh'.2.2⟩,
          by simp [St.pop, hl', St.push], fun _ => hnr⟩
        simp only [fin1]; rw [hn0 N hN]
        rcases nv_cases hnv with ⟨w, hw⟩ | ⟨w, hw⟩ <;> simp only at hw <;> subst hw <;> rfl
    · refine ⟨m1, by omega, r.1, r.2, h1, hro, fun σr2 _ hh _ =>
        ⟨σr2, ⟨0, fun N _ => fin1_nv _ _ _ hnv.2⟩, hh, rfl, fun h => h⟩⟩

theorem bwd_atW {runN : Nat → RunF} {M : Nat} {o : Occ} {j : Nat} {gd : Option Name}
    {x : Name} {at' : Option Gen} {args : List Expr} {P : List (Name × Val) → Prop}
    (hP : ∀ y v l, isGenName y = true → P l → P ((y, v) :: l)) (hxg : isGenName x = true)
    (hxf : ∀ f, gd = some f → x ≠ f)
    {Q : St → Prop} (hA : ∀ g, at' = some g → AdvB q runN M o j .afterThrowing g [.exn] args P Q)
    {m : Nat} (hm : m ≤ M) {σw : St} {b : Expr} {r : Outcome × St}
    (hr : eval q m σw (atW o j gd x at' args b) = r) (hro : r.1 ≠ .oof) :
    ∃ m', m' ≤ m ∧ ∃ o1 σw1, eval q m' σw b = (o1, σw1) ∧ o1 ≠ .oof ∧
      (∀ f, gd = some f → lookupLocal f σw1.locals = some (.bool true) → r = (o1, σw1)) ∧
      (GOK gd σw1.locals → ∀ σr1, Q σr1 → SameHeap σr1 σw1 → P σw1.locals →
        ∃ σr', Evt (fun N => fin2 (runN N) at' (o1, σr1)) (r.1, σr') ∧ SameHeap σr' r.2 ∧
          r.2.locals = σw1.locals ∧ ((∀ v, o1 ≠ .ret v) → ∀ v, r.1 ≠ .ret v)) := by
  cases at' with
  | none =>
    refine ⟨m, Nat.le_refl _, r.1, r.2, hr, hro, fun _ _ _ => rfl,
      fun _ σr1 _ hh _ => ⟨σr1, ⟨0, fun N _ => ?_⟩, hh, rfl, fun h => h⟩⟩
    exact fin2_none _ _
  | some g =>
    obtain ⟨m1, hm1, hs⟩ := inv_tryCatch hr hro
    rcases hs with ⟨v, σw1, h1, h2⟩ | ⟨h1, hne⟩
    · refine ⟨m1, by omega, .exn v, σw1, h1, by simp, ?_, ?_⟩
      · intro f hf hflag
        subst hf
        rcases h3 : eval q m1 (σw1.push x v)
          (.seq (guardW (some f) (advCall o j .afterThrowing g [.var x] args))
            (.throw (.var x))) with ⟨o3, s3⟩
        rw [h3] at h2; subst h2
        have ho3 : o3 ≠ .oof := hro
        have hfl : lookupLocal f (σw1.push x v).locals = some (.bool true) :=
          flag_push v (hxf f rfl) hflag
        obtain ⟨m2, hm2, hs2⟩ := inv_seq h3 ho3
        rcases hs2 with ⟨u, s4, hc, ht⟩ | ⟨hc, hnv⟩
        · have := inv_guardW_true hfl hc (by simp)
          simp only [Prod.mk.injEq] at this; obtain ⟨_, rfl⟩ := this
          have := inv_throw_var (read_push_self σw1 x v) ht ho3
          simp only [Prod.mk.injEq] at this; obtain ⟨rfl, rfl⟩ := this
          simp [pop_push]
        · have := inv_guardW_true hfl hc ho3
          rw [this] at hnv; exact absurd rfl (hnv.2 _)
      · intro hg σr1 hq hh hp
        rcases h3 : eval q m1 (σw1.push x v)
          (.seq (guardW gd (advCall o j .afterThrowing g [.var x] args))
            (.throw (.var x))) with ⟨o3, s3⟩
        rw [h3] at h2; subst h2
        have ho3 : o3 ≠ .oof := hro
        have hg3 : GOK gd (σw1.push x v).locals := gok_push v hxf hg
        obtain ⟨m2, hm2, hs2⟩ := inv_seq h3 ho3
        rcases hs2 with ⟨u, s4, hc, ht⟩ | ⟨hc, hnv⟩
        · obtain ⟨m3, hm3, hc'⟩ := inv_guardW_false hg3 hc (by simp)
          obtain ⟨σr', ⟨n0, hn0⟩, hh', hl', _⟩ := hA g rfl m3 σr1 (σw1.push x v) [.var x] [v]
            (.val u, s4) (by omega) hq ⟨hh.1, hh.2.1, hh.2.2⟩ (hP _ _ _ hxg hp)
            (lead_var (read_push_self _ _ _)) rfl hc' (by simp)
          simp only at hn0 hh' hl'
          have hrd : s4.read x = some v := by
            simp only [St.read, hl', St.push, lookupLocal, ↓reduceIte]
          have := inv_throw_var hrd ht ho3
          simp only [Prod.mk.injEq] at this; obtain ⟨rfl, rfl⟩ := this
          refine ⟨σr', ⟨n0, fun N hN => ?_⟩, ⟨hh'.1, hh'.2.1, hh'.2.2⟩,
            by simp [St.pop, hl', St.push], fun _ _ => by simp⟩
          simp only [fin2]; rw [hn0 N hN]
        · obtain ⟨m3, hm3, hc'⟩ := inv_guardW_false hg3 hc ho3
          obtain ⟨σr', ⟨n0, hn0⟩, hh', hl', hnr⟩ := hA g rfl m3 σr1 (σw1.push x v) [.var x] [v]
            (o3, s3) (by omega) hq ⟨hh.1, hh.2.1, hh.2.2⟩ (hP _ _ _ hxg hp)
            (lead_var (read_push_self _ _ _)) rfl hc' ho3
          simp only at hn0 hh' hl'
          refine ⟨σr', ⟨n0, fun N hN => ?_⟩, ⟨hh'.1, hh'.2.1, hh'.2.2⟩,
            by simp [St.pop, hl', St.push], fun _ => hnr⟩
          simp only [fin2]; rw [hn0 N hN]
          rcases nv_cases hnv with ⟨w, hw⟩ | ⟨w, hw⟩ <;> simp only at hw <;> subst hw <;> rfl
    · refine ⟨m1, by omega, r.1, r.2, h1, hro, fun _ _ _ => rfl,
        fun _ σr1 _ hh _ => ⟨σr1, ⟨0, fun N _ => fin2_ne _ _ _ hne⟩, hh, rfl, fun h => h⟩⟩

theorem bwd_afW {runN : Nat → RunF} {M : Nat} {o : Occ} {j : Nat} {gd : Option Name}
    {af : Option Gen} {args : List Expr} {P : List (Name × Val) → Prop}
    {Q : St → Prop} (hA : ∀ g, af = some g → AdvB q runN M o j .after g [] args P Q)
    {m : Nat} (hm : m ≤ M) {σw : St} {b : Expr} {r : Outcome × St}
    (hr : eval q m σw (afW o j gd af args b) = r) (hro : r.1 ≠ .oof) :
    ∃ m', m' ≤ m ∧ ∃ o1 σw1, eval q m' σw b = (o1, σw1) ∧ o1 ≠ .oof ∧
      (∀ f, gd = some f → lookupLocal f σw1.locals = some (.bool true) → r = (o1, σw1)) ∧
      (GOK gd σw1.locals → ∀ σr1, Q σr1 → SameHeap σr1 σw1 → P σw1.locals →
        ∃ σr', Evt (fun N => fin3 (runN N) af (o1, σr1)) (r.1, σr') ∧ SameHeap σr' r.2 ∧
          r.2.locals = σw1.locals ∧ ((∀ v, o1 ≠ .ret v) → ∀ v, r.1 ≠ .ret v)) := by
  cases af with
  | none =>
    refine ⟨m, Nat.le_refl _, r.1, r.2, hr, hro, fun _ _ _ => rfl,
      fun _ σr1 _ hh _ => ⟨σr1, ⟨0, fun N _ => ?_⟩, hh, rfl, fun h => h⟩⟩
    exact fin3_none _ _
  | some g =>
    obtain ⟨m1, hm1, o1, σw1, h1, ho1, hs⟩ := inv_tryFinally hr hro
    refine ⟨m1, by omega, o1, σw1, h1, ho1, ?_, ?_⟩
    · intro f hf hflag
      subst hf
      rcases hs with ⟨v, σ2, h2, rfl⟩ | ⟨h2, hnv⟩
      · have := inv_guardW_true hflag h2 (by simp)
        simp only [Prod.mk.injEq] at this; obtain ⟨_, rfl⟩ := this; rfl
      · have := inv_guardW_true hflag h2 hro
        rw [this] at hnv; exact absurd rfl (hnv.2 _)
    · intro hg σr1 hq hh hp
      rcases hs with ⟨v, σ2, h2, rfl⟩ | ⟨h2, hnv⟩
      · obtain ⟨m2, hm2, hc⟩ := inv_guardW_false hg h2 (by simp)
        obtain ⟨σr', ⟨n0, hn0⟩, hh', hl', _⟩ := hA g rfl m2 σr1 σw1 [] [] (.val v, σ2)
          (by omega) hq hh hp lead_nil rfl hc (by simp)
        simp only at hn0 hh' hl'
        refine ⟨σr', ⟨n0, fun N hN => ?_⟩, hh', hl', fun h => h⟩
        dsimp only; rw [fin3_some _ _ _ ho1, hn0 N hN]
      · obtain ⟨m2, hm2, hc⟩ := inv_guardW_false hg h2 hro
        obtain ⟨σr', ⟨n0, hn0⟩, hh', hl', hnr⟩ := hA g rfl m2 σr1 σw1 [] [] r (by omega) hq hh hp
          lead_nil rfl hc hro
        simp only at hn0 hh' hl'
        refine ⟨σr', ⟨n0, fun N hN => ?_⟩, hh', hl', fun _ => hnr⟩
        dsimp only; rw [fin3_some _ _ _ ho1, hn0 N hN]
        obtain ⟨ro, rs⟩ := r
        rcases nv_cases hnv with ⟨w, hw⟩ | ⟨w, hw⟩ <;> simp only at hw <;> subst hw <;> rfl

theorem exitB_of_BA {E : REnv} {W : WEnv} {q : Prog} {M : Nat} (hb : ∀ k < M, BA E W q k)
    {s : List Occ} {o : Occ} {j : Nat} {adv : Advice} (hLD : InQ q (layerDefs o j adv)) (hwf : adv.WF)
    {args : List Expr} {vs : List Val} {P : List (Name × Val) → Prop}
    (hargs : ∀ g, (adv.afterReturning = some g ∨ adv.afterThrowing = some g ∨
        adv.after = some g) → g.withArgs = true →
      vs.length = o.argc ∧ ∀ σ : St, P σ.locals → EvL q σ args (.inl vs, σ)) :
    (∀ g, adv.afterReturning = some g → AdvB q
      (fun N g' lead' lv σ => runAdvice E N s σ g' o lead' lv vs none) M o j .afterReturning g
      [.result] args P (CfOK W s)) ∧
    (∀ g, adv.afterThrowing = some g → AdvB q
      (fun N g' lead' lv σ => runAdvice E N s σ g' o lead' lv vs none) M o j .afterThrowing g
      [.exn] args P (CfOK W s)) ∧
    (∀ g, adv.after = some g → AdvB q
      (fun N g' lead' lv σ => runAdvice E N s σ g' o lead' lv vs none) M o j .after g
      [] args P (CfOK W s)) := by
  refine ⟨fun g hg => ?_, fun g hg => ?_, fun g hg => ?_⟩
  · exact advB_of_BA hb (hLD (advDef o j .afterReturning g [.result]) (by simp [layerDefs, hg]))
      (by have := hwf.2.2.1; rw [hg] at this; exact this o) (by simp [isGenName])
      (fun hw => (hargs g (.inl hg) hw).1) (fun σ hp hw => (hargs g (.inl hg) hw).2 σ hp)
  · exact advB_of_BA hb (hLD (advDef o j .afterThrowing g [.exn]) (by simp [layerDefs, hg]))
      (by have := hwf.2.2.2.1; rw [hg] at this; exact this o) (by simp [isGenName])
      (fun hw => (hargs g (.inr (.inl hg)) hw).1)
      (fun σ hp hw => (hargs g (.inr (.inl hg)) hw).2 σ hp)
  · exact advB_of_BA hb (hLD (advDef o j .after g []) (by simp [layerDefs, hg]))
      (by have := hwf.2.2.2.2; rw [hg] at this; exact this o) (by simp)
      (fun hw => (hargs g (.inr (.inr hg)) hw).1)
      (fun σ hp hw => (hargs g (.inr (.inr hg)) hw).2 σ hp)

theorem evt_pres {α : Type} {f : Nat → α × St} {r : α × St} {Q : St → Prop} (h : Evt f r)
    (hq : ∀ N, Q (f N).2) : Q r.2 := by
  obtain ⟨n0, hn0⟩ := h
  have := hq n0
  rw [hn0 n0 (Nat.le_refl _)] at this
  exact this

theorem bwd_umWrap {E : REnv} {W : WEnv} {q : Prog} (S : Setting E W q) {M : Nat}
    (hB : ∀ k < M, BA E W q k)
    {o : Occ} {flag : Name} (hflag : ∀ j, Name.gen o.pos 4 j ≠ flag) {s : List Occ} :
    ∀ (ums : List (Nat × Layer)) (b : Expr) (m : Nat) (σw : St) (r : Outcome × St),
      UMOK q o ums → m ≤ M → eval q m σw (umWrap o flag ums b) = r → r.1 ≠ .oof →
      ∃ m', m' ≤ m ∧ ∃ ob σb, eval q m' σw b = (ob, σb) ∧ ob ≠ .oof ∧
        (lookupLocal flag σb.locals = some (.bool true) → r = (ob, σb)) ∧
        (lookupLocal flag σb.locals = some (.bool false) → NV ob → ∀ σr, CfOK W s σr →
          SameHeap σr σb →
          ∃ σr', Evt (fun N => unresolvedR E N s σr (ums.map (·.2)) o ob) (r.1, σr') ∧
            SameHeap σr' r.2 ∧ r.2.locals = σb.locals)
  | [], b, m, σw, r, _, _, hr, hro => by
    refine ⟨m, Nat.le_refl _, r.1, r.2, hr, hro, fun _ => rfl,
      fun _ _ σr _ hh => ⟨σr, ⟨1, fun N hN => ?_⟩, hh, rfl⟩⟩
    match N, hN with
    | N + 1, _ => simp only [List.map_nil, unresolvedR]
  | (j, l) :: rest, b, m, σw, r, hU, hm, hr, hro => by
    obtain ⟨hLD, hwf⟩ : InQ q (layerDefs o j l.adv) ∧ l.adv.WF := hU (j, l) (List.mem_cons_self ..)
    have hU' : UMOK q o rest := fun jl h => hU jl (List.mem_cons_of_mem _ h)
    obtain ⟨_, hAT, hAF⟩ := exitB_of_BA (P := fun _ => True) (s := s) hB hLD hwf
      (units_args (q := q) o l.adv)
    have hpr := exit_pres S hwf
    rw [umWrap_cons] at hr
    obtain ⟨m1, hm1, o1, σ1, h1, ho1, hT1, hF1⟩ := bwd_umWrap S hB hflag rest _ m σw r hU' hm hr hro
    obtain ⟨m2, hm2, o2, σ2, h2, ho2, hT2, hF2⟩ := bwd_afW hAF (by omega) h1 ho1
    obtain ⟨m3, hm3, ob, σb, h3, hob, hT3, hF3⟩ := bwd_atW (P := fun _ => True)
      (gd := some flag) (x := Name.gen o.pos 4 j) (fun _ _ _ _ _ => trivial) rfl (fun f hf => by cases hf; exact hflag j) hAT (by omega) h2 ho2
    refine ⟨m3, by omega, ob, σb, h3, hob, ?_, ?_⟩
    · intro ht
      have e3 := hT3 flag rfl ht
      simp only [Prod.mk.injEq] at e3; obtain ⟨rfl, rfl⟩ := e3
      have e2 := hT2 flag rfl ht
      simp only [Prod.mk.injEq] at e2; obtain ⟨rfl, rfl⟩ := e2
      exact hT1 ht
    · intro hf hnv σr hcf hh
      obtain ⟨σr2, hev2, hh2, hl2, _⟩ := hF3 hf σr hcf hh trivial
      have hcf2 : CfOK W s σr2 := evt_pres (Q := CfOK W s) hev2
        (fun N => fin2_pres (fun g hg => hpr N s s o _ g (.inr (.inl hg))) hcf)
      obtain ⟨n2, hn2⟩ := hev2
      have hf2 : lookupLocal flag σ2.locals = some (.bool false) := by rw [hl2]; exact hf
      obtain ⟨σr1, hev1, hh1, hl1, _⟩ := hF2 hf2 σr2 hcf2 hh2 trivial
      have hcf1 : CfOK W s σr1 := evt_pres (Q := CfOK W s) hev1
        (fun N => fin3_pres (fun g hg => hpr N s s o _ g (.inr (.inr hg))) hcf2)
      obtain ⟨n1, hn1⟩ := hev1
      have hf1 : lookupLocal flag σ1.locals = some (.bool false) := by rw [hl1]; exact hf2
      simp only at hn1 hn2
      have hnv1 : NV o1 := by
        have h23 := fin23_nv (fun g lead vals σ' =>
          runAdvice E (max n1 n2) s σ' g o lead vals (List.replicate o.argc .unit) none)
          l.adv.afterThrowing l.adv.after σr hnv
        rw [hn2 _ (Nat.le_max_right _ _), hn1 _ (Nat.le_max_left _ _)] at h23
        exact h23 ho1
      obtain ⟨σr', ⟨n0, hn0⟩, hh', hl'⟩ := hF1 hf1 hnv1 σr1 hcf1 hh1
      refine ⟨σr', ⟨max (max n1 n2) n0 + 1, fun N hN => ?_⟩, hh', by rw [hl', hl1, hl2]⟩
      match N, hN with
      | N + 1, hN =>
        simp only []
        rw [List.map_cons, unresolvedR_cons, finish_eq, fin1_nv _ _ _ hnv.2,
          hn2 N (by omega), hn1 N (by omega)]
        exact hn0 N (by omega)

end ExitB

section Backward3

variable {E : REnv} {W : WEnv} {q : Prog}

theorem inv_lit {p : Prog} {m : Nat} {σ : St} {v : Val} {r : Outcome × St}
    (h : eval p m σ (.lit v) = r) (hr : r.1 ≠ .oof) : r = (.val v, σ) := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | m' + 1, h => simp only [eval] at h; exact h.symm

theorem inv_ite {p : Prog} {m : Nat} {σ : St} {c a b : Expr} {r : Outcome × St}
    (h : eval p m σ (.ite c a b) = r) (hr : r.1 ≠ .oof) :
    ∃ m', m' < m ∧ ∃ oc σ1, eval p m' σ c = (oc, σ1) ∧ oc ≠ .oof ∧
      ((oc = .val (.bool true) ∧ eval p m' σ1 a = r) ∨
       (oc = .val (.bool false) ∧ eval p m' σ1 b = r) ∨
       ((∃ v, oc = .val v ∧ ∀ bb, v ≠ .bool bb) ∧ r = (.exn typeError, σ1)) ∨
       (NV oc ∧ r = (oc, σ1))) := by
  match m, h with
  | 0, h => subst h; exact absurd rfl hr
  | m' + 1, h =>
    simp only [eval] at h
    rcases h1 : eval p m' σ c with ⟨oc, σ1⟩
    rw [h1] at h
    refine ⟨m', by omega, oc, σ1, h1, ?_, ?_⟩
    · intro hoc; subst hoc; subst h; exact hr rfl
    · cases oc with
      | val v =>
        cases v with
        | bool bb =>
          cases bb
          · exact .inr (.inl ⟨rfl, h⟩)
          · exact .inl ⟨rfl, h⟩
        | _ => exact .inr (.inr (.inl ⟨⟨_, rfl, by simp⟩, h.symm⟩))
      | oof => subst h; exact absurd rfl hr
      | exn w => exact .inr (.inr (.inr ⟨⟨by simp, by simp⟩, h.symm⟩))
      | ret w => exact .inr (.inr (.inr ⟨⟨by simp, by simp⟩, h.symm⟩))

theorem eg_mono {n : Nat} {fr : Frame} {σ σ' : St} {g : Guard} {vs : List Val}
    {gr : Bool ⊕ Outcome} (h : evalGuard E n fr σ g vs = (gr, σ')) (hg : gr ≠ .inr .oof) {m : Nat}
    (hm : n ≤ m) : evalGuard E m fr σ g vs = (gr, σ') := by
  rw [(ref_mono_all E n).2.2.2.2.2.2.2.2.1 m fr σ g vs hm (by rw [h]; exact hg), h]

theorem gr_cases {n : Nat} {fr : Frame} {σ σ' : St} {g : Guard} {vs : List Val}
    {gr : Bool ⊕ Outcome} (h : evalGuard E n fr σ g vs = (gr, σ')) :
    (∃ b, gr = .inl b) ∨ (gr = .inr (gOut gr) ∧ ∀ v, gOut gr ≠ .val v) := by
  cases gr with
  | inl b => exact .inl ⟨b, rfl⟩
  | inr o => exact .inr ⟨rfl, guard_inr_nv E g n fr σ σ' vs o h⟩

theorem rvls_guard_true {fr : Frame} {σr σg : St} {l : Layer} {ls : List Layer} {t : Target}
    {vs : List Val} {r : Outcome × St} {ng : Nat}
    (hg : evalGuard E ng fr σr l.guard vs = (.inl true, σg))
    (h : Evt (fun N => finish (fun g lead vals σ' => runAdvice E N fr.stack σ' g fr.occ lead vals vs
      none) l.adv (layerStep E N fr σg l ls t vs).2 (layerStep E N fr σg l ls t vs).1) r)
    (hro : r.1 ≠ .oof) : RvLs E fr σr (l :: ls) t vs r := by
  obtain ⟨n0, hn0⟩ := h
  refine ⟨hro, max n0 ng + 2, ?_⟩
  simp only [runLayers]
  rw [eg_mono hg (by simp) (show ng ≤ max n0 ng + 1 by omega)]
  simp only []
  rw [runLayer_fin E (max n0 ng) fr σg l ls t vs]
  exact hn0 _ (Nat.le_max_left _ _)

theorem rvls_guard_false {fr : Frame} {σr σg : St} {l : Layer} {ls : List Layer} {t : Target}
    {vs : List Val} {r : Outcome × St} {ng : Nat}
    (hg : evalGuard E ng fr σr l.guard vs = (.inl false, σg)) (h : RvLs E fr σg ls t vs r) :
    RvLs E fr σr (l :: ls) t vs r := by
  obtain ⟨n0, hn0⟩ := h.get
  refine ⟨h.1, max n0 ng + 1, ?_⟩
  simp only [runLayers]
  rw [eg_mono hg (by simp) (Nat.le_max_right _ _)]
  exact hn0 _ (Nat.le_max_left _ _)

theorem rvls_guard_inr {fr : Frame} {σr σg : St} {l : Layer} {ls : List Layer} {t : Target}
    {vs : List Val} {o : Outcome} {ng : Nat}
    (hg : evalGuard E ng fr σr l.guard vs = (.inr o, σg)) (ho : o ≠ .oof) :
    RvLs E fr σr (l :: ls) t vs (o, σg) :=
  ⟨ho, ng + 1, by simp only [runLayers]; rw [hg]⟩

theorem rv_cfok (S : Setting E W q) {md : Mode} {c : Ctx} {e : Expr} (hm : MOK W q md c e)
    {s : List Occ} {σ : St} {r : Outcome × St} (hcf : CfOK W s σ) (h : Rv E c σ e r) :
    CfOK W s r.2 := by
  obtain ⟨_, n, hn⟩ := h; exact cfok_e S hm hcf hn

theorem rvl_cfok (S : Setting E W q) {md : Mode} {c : Ctx} {es : List Expr} {i : Nat}
    (hm : MOKL W q md c es i) {s : List Occ} {σ : St} {r : (List Val ⊕ Outcome) × St}
    (hcf : CfOK W s σ) (h : RvL E c σ es i r) : CfOK W s r.2 := by
  obtain ⟨_, n, hn⟩ := h; exact cfok_l S hm hcf hn

/-- A woven guard, backwards: its code is matched by the reference guard. -/
theorem bwd_guard (S : Setting E W q) {N : Nat} (hC : ∀ m < N, BC E W q m) (fr : Frame)
    (hfr : FrOK W fr) (vs : List Val) (hvs : vs.length = fr.occ.argc) :
    ∀ (g : Guard) (m : Nat) (σr σw : St) (r : Outcome × St), m ≤ N →
      CfOK W fr.stack σr → SameHeap σr σw → ArgsInv σw.locals vs →
      eval q m σw (guardCode (W.entries fr.occ) g (argVars fr.occ.argc)) = r → r.1 ≠ .oof →
      ∃ gr σr' n, evalGuard E n fr σr g vs = (gr, σr') ∧ gr ≠ .inr .oof ∧ gOut gr = r.1 ∧
        SameHeap σr' r.2 ∧ r.2.locals = σw.locals ∧ ∀ v, r.1 ≠ .ret v := by
  intro g
  induction g with
  | tt =>
    intro m σr σw r hm hcf hh hargs hr hro
    have := inv_lit hr hro; subst this
    exact ⟨.inl true, σr, 1, rfl, by simp, rfl, hh, rfl, by simp⟩
  | ff =>
    intro m σr σw r hm hcf hh hargs hr hro
    have := inv_lit hr hro; subst this
    exact ⟨.inl false, σr, 1, rfl, by simp, rfl, hh, rfl, by simp⟩
  | and g1 g2 ihg ihh =>
    intro m σr σw r hm hcf hh hargs hr hro
    obtain ⟨m1, hm1, oc, σ1, h1, hoc, hcase⟩ := inv_ite hr hro
    obtain ⟨gr1, σr1, n1, e1, hg1, ho1, hh1, hl1, hn1⟩ :=
      ihg m1 σr σw _ (by omega) hcf hh hargs h1 hoc
    simp only at ho1 hh1 hl1 hn1
    rcases gr_cases e1 with ⟨b, rfl⟩ | ⟨hgr, hnv⟩
    · simp only [gOut] at ho1
      subst ho1
      cases b with
      | true =>
        rcases hcase with ⟨_, h2⟩ | ⟨h, _⟩ | ⟨⟨v, h, hv⟩, _⟩ | ⟨hnv, _⟩
        · obtain ⟨gr2, σr2, n2, e2, hg2, ho2, hh2, hl2, hn2⟩ := ihh m1 σr1 σ1 r (by omega)
            (cfok_g S hcf e1) hh1 (by rw [hl1]; exact hargs) h2 hro
          refine ⟨gr2, σr2, max n1 n2 + 1, ?_, hg2, ho2, hh2, by rw [hl2, hl1], hn2⟩
          simp only [evalGuard]
          rw [eg_mono e1 hg1 (Nat.le_max_left _ _)]
          exact eg_mono e2 hg2 (Nat.le_max_right _ _)
        · simp at h
        · cases h; exact absurd rfl (hv true)
        · exact absurd rfl (hnv.2 _)
      | false =>
        rcases hcase with ⟨h, _⟩ | ⟨_, h2⟩ | ⟨⟨v, h, hv⟩, _⟩ | ⟨hnv, _⟩
        · simp at h
        · have := inv_lit h2 hro; subst this
          exact ⟨.inl false, σr1, n1 + 1, by simp only [evalGuard]; rw [e1], by simp, rfl, hh1,
            hl1, by simp⟩
        · cases h; exact absurd rfl (hv false)
        · exact absurd rfl (hnv.2 _)
    · rw [ho1] at hgr hnv
      rcases hcase with ⟨h, _⟩ | ⟨h, _⟩ | ⟨⟨v, h, _⟩, _⟩ | ⟨_, hr2⟩
      · exact absurd h (hnv _)
      · exact absurd h (hnv _)
      · exact absurd h (hnv _)
      · subst hr2 hgr
        exact ⟨.inr oc, σr1, n1 + 1, by simp only [evalGuard]; rw [e1], hg1, rfl, hh1, hl1, hn1⟩
  | or g1 g2 ihg ihh =>
    intro m σr σw r hm hcf hh hargs hr hro
    obtain ⟨m1, hm1, oc, σ1, h1, hoc, hcase⟩ := inv_ite hr hro
    obtain ⟨gr1, σr1, n1, e1, hg1, ho1, hh1, hl1, hn1⟩ :=
      ihg m1 σr σw _ (by omega) hcf hh hargs h1 hoc
    simp only at ho1 hh1 hl1 hn1
    rcases gr_cases e1 with ⟨b, rfl⟩ | ⟨hgr, hnv⟩
    · simp only [gOut] at ho1
      subst ho1
      cases b with
      | false =>
        rcases hcase with ⟨h, _⟩ | ⟨_, h2⟩ | ⟨⟨v, h, hv⟩, _⟩ | ⟨hnv, _⟩
        · simp at h
        · obtain ⟨gr2, σr2, n2, e2, hg2, ho2, hh2, hl2, hn2⟩ := ihh m1 σr1 σ1 r (by omega)
            (cfok_g S hcf e1) hh1 (by rw [hl1]; exact hargs) h2 hro
          refine ⟨gr2, σr2, max n1 n2 + 1, ?_, hg2, ho2, hh2, by rw [hl2, hl1], hn2⟩
          simp only [evalGuard]
          rw [eg_mono e1 hg1 (Nat.le_max_left _ _)]
          exact eg_mono e2 hg2 (Nat.le_max_right _ _)
        · cases h; exact absurd rfl (hv false)
        · exact absurd rfl (hnv.2 _)
      | true =>
        rcases hcase with ⟨_, h2⟩ | ⟨h, _⟩ | ⟨⟨v, h, hv⟩, _⟩ | ⟨hnv, _⟩
        · have := inv_lit h2 hro; subst this
          exact ⟨.inl true, σr1, n1 + 1, by simp only [evalGuard]; rw [e1], by simp, rfl, hh1,
            hl1, by simp⟩
        · simp at h
        · cases h; exact absurd rfl (hv true)
        · exact absurd rfl (hnv.2 _)
    · rw [ho1] at hgr hnv
      rcases hcase with ⟨h, _⟩ | ⟨h, _⟩ | ⟨⟨v, h, _⟩, _⟩ | ⟨_, hr2⟩
      · exact absurd h (hnv _)
      · exact absurd h (hnv _)
      · exact absurd h (hnv _)
      · subst hr2 hgr
        exact ⟨.inr oc, σr1, n1 + 1, by simp only [evalGuard]; rw [e1], hg1, rfl, hh1, hl1, hn1⟩
  | atom c =>
    intro m σr σw r hm hcf hh hargs hr hro
    by_cases ht : ∃ pred, c = .test pred
    · obtain ⟨pred, rfl⟩ := ht
      simp only [guardCode] at hr
      obtain ⟨m1, hm1, oc, σ1, h1, hoc, hcase⟩ := inv_ite hr hro
      obtain ⟨m2, hm2, hc⟩ := inv_call_args (evl_argVars (p := q) hvs hargs) h1 hoc
      obtain ⟨σr1, ⟨_, n1, e1⟩, hh1⟩ := hC m2 (by omega) fr.stack σr σw pred vs (oc, σ1) hcf hh hc
        hoc
      have hl1 : σ1.locals = σw.locals := callFun_eq_locals hc
      have hn1 : ∀ v, oc ≠ .ret v := fun v h => callFun_noret q m2 _ _ _ v (by rw [hc]; exact h)
      rcases hcase with ⟨rfl, h2⟩ | ⟨rfl, h2⟩ | ⟨⟨v, rfl, hv⟩, rfl⟩ | ⟨hnv, rfl⟩
      · have := inv_lit h2 hro; subst this
        exact ⟨.inl true, σr1, n1 + 1, by simp only [evalGuard]; rw [e1], by simp, rfl, hh1, hl1,
          by simp⟩
      · have := inv_lit h2 hro; subst this
        exact ⟨.inl false, σr1, n1 + 1, by simp only [evalGuard]; rw [e1], by simp, rfl, hh1, hl1,
          by simp⟩
      · refine ⟨.inr (.exn typeError), σr1, n1 + 1, ?_, by simp, rfl, hh1, hl1, by simp⟩
        simp only [evalGuard]; rw [e1]
        cases v with
        | bool b => exact absurd rfl (hv b)
        | _ => rfl
      · refine ⟨.inr oc, σr1, n1 + 1, ?_, by simpa using hoc, rfl, hh1, hl1, hn1⟩
        simp only [evalGuard]; rw [e1]
        rcases nv_cases hnv with ⟨w, rfl⟩ | ⟨w, rfl⟩ <;> rfl
    · have hgo : (evalGuard E 1 fr σr (.atom c) vs).1 ≠ .inr .oof := by
        cases c with
        | test pred => exact absurd ⟨pred, rfl⟩ ht
        | _ => simp [evalGuard]
      rcases hg : evalGuard E 1 fr σr (.atom c) vs with ⟨gr, σr'⟩
      rw [hg] at hgo
      obtain ⟨σw', ev, hh', hl', hn'⟩ := fwd_guard S (N := 1) (fun m hm => by
          intro s σr σw f vs r _ _ hr hro
          obtain rfl : m = 0 := by omega
          subst hr; exact absurd rfl hro)
        fr hfr vs hvs (.atom c) 1 σr σw _ (Nat.le_refl _) hcf hh hargs hg hgo
      have := ev.det (m := m) (by rw [hr]; exact hro)
      rw [hr] at this; subst this
      exact ⟨gr, σr', 1, hg, hgo, rfl, hh', hl', hn'⟩

/-- A Before helper call in the woven code, backwards. -/
theorem bwd_before_call {m : Nat} (ha : BA E W q m) {o : Occ} {j : Nat} {adv : Advice} {g : Gen}
    (hLD : InQ q (layerDefs o j adv)) (hb : adv.before = some g) (hwf : adv.WF)
    {s : List Occ} {σr σw : St} {vs : List Val} (hcf : CfOK W s σr) (hh : SameHeap σr σw)
    (hvs : g.withArgs = true → vs.length = o.argc) {r : Outcome × St}
    (hr : callFun q m σw (.aux o.pos j .before) ([] ++ if g.withArgs then vs else []) = r)
    (hro : r.1 ≠ .oof) :
    ∃ σr', RvA E s σr g o [] [] vs none (r.1, σr') ∧ SameHeap σr' r.2 := by
  have hd := layerDefs_before hLD hb
  have hok : (g.code o).adviceOK false = true := by
    have := hwf.1; rw [hb] at this; exact this o
  exact ha s σr σw g o [] [] vs none none (advDef o j .before g []) r hcf hh hd
    (by simp [advDef]) rfl trivial hok rfl (by simpa using hvs) (by simp) (by simp)
    (by simpa [advDef] using hr) hro

/-- An Around helper call in the woven code, backwards. -/
theorem bwd_around_call {m : Nat} (ha : BA E W q m) {fr : Frame} {j : Nat} {adv : Advice}
    {g : Gen} {ls : List Layer} {t : Target}
    (hLD : InQ q (layerDefs fr.occ j adv)) (hga : adv.around = some g) (hwf : adv.WF)
    (hfr : FrOK W fr) (hk' : KOK W q fr.occ (j + 1) ls t)
    {σr σw : St} {vs : List Val} (hcf : CfOK W fr.stack σr) (hh : SameHeap σr σw)
    (hvs : vs.length = fr.occ.argc)
    {r : Outcome × St} (hr : callFun q m σw (.aux fr.occ.pos j .around) vs = r)
    (hro : r.1 ≠ .oof) :
    ∃ σr', RvA E fr.stack σr g fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs)) (r.1, σr') ∧
      SameHeap σr' r.2 := by
  have hd := layerDefs_around hLD hga
  have hok : (g.code fr.occ).adviceOK true = true := by
    have := hwf.2.1; rw [hga] at this; exact this fr.occ
  exact ha fr.stack σr σw g fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs))
    (some (kName fr.occ (j + 1), fr.occ.argc))
    ⟨.aux fr.occ.pos j .around, argNames fr.occ.argc,
      substProceed (kName fr.occ (j + 1)) fr.occ.argc (g.code fr.occ)⟩ r hcf hh hd (by simp) rfl
    ⟨j + 1, rfl, rfl, ⟨rfl, hfr⟩, hk', hvs⟩ hok rfl (fun _ => hvs) (by simp)
    (by intro k' vs' h; simp only [Option.some.injEq, Prod.mk.injEq] at h; exact ⟨h.2.symm, rfl⟩)
    (by simpa using hr) hro

theorem bwd_ls (S : Setting E W q) {m : Nat} (ih : ∀ k < m, BP E W q k) : BLs E W q m := by
  intro fr σr σw ls t vs j r ⟨hcf, hfr⟩ hk hvs hh hr hro
  have hargs : ArgsInv ((argNames fr.occ.argc).zip vs) vs := by rw [← hvs]; exact argsInv_zip vs
  have hlenK : (argNames fr.occ.argc).length = vs.length := by simp [argNames, hvs]
  have hhK : SameHeap σr { σw with locals := (argNames fr.occ.argc).zip vs } :=
    ⟨hh.1, hh.2.1, hh.2.2⟩
  have hev := evl_argVars (p := q) (σ := { σw with locals := (argNames fr.occ.argc).zip vs })
    hvs hargs
  cases ls with
  | nil =>
    have hK := kDefs_nil_find hk.1
    obtain ⟨m', o0, s0, hm', h0, ho0, rfl⟩ := inv_callFun hK hlenK hr hro
    obtain ⟨m'', hm'', hcall⟩ := inv_call_args hev h0 ho0
    obtain ⟨σr', hT, hh'⟩ := (ih m'' (by omega)).t fr σr _ t vs (o0, s0) hcf hk.2.2 hvs hhK hcall
      ho0
    rw [callFun_eq_noret hcall]
    exact ⟨σr', rvls_nil hT, ⟨hh'.1, hh'.2.1, hh'.2.2⟩⟩
  | cons l ls =>
    have hwf := hk.2.1 l (List.mem_cons_self ..)
    obtain ⟨hK, hLD, hKD⟩ := kDefs_cons_find hk.1
    have hk' : KOK W q fr.occ (j + 1) ls t :=
      ⟨hKD, fun l' hl' => hk.2.1 l' (List.mem_cons_of_mem _ hl'), hk.2.2⟩
    have hlsOK : LsOK ls := hk'.2.1
    have htw : TgtWF t := tgtWF_of hk.2.2
    obtain ⟨m', o0, s0, hm', h0, ho0, rfl⟩ := inv_callFun hK hlenK hr hro
    obtain ⟨m1, hm1, oc, σG, hg1, hoc, hcase⟩ := inv_ite h0 ho0
    obtain ⟨gr, σg, ng, eg, hgr, hgo, hhg, hlg, hng⟩ := bwd_guard S (N := m')
      (fun k hk => (ih k (by omega)).c) fr hfr vs hvs l.guard m1 σr _ _ (by omega) hcf hhK hargs
      hg1 hoc
    simp only at hgo hhg hlg hng
    have hcfg : CfOK W fr.stack σg := cfok_g S hcf eg
    have hargsg : ArgsInv σG.locals vs := by rw [hlg]; exact hargs
    have hevg := evl_argVars (p := q) (σ := σG) hvs hargsg
    rcases gr_cases eg with ⟨b, rfl⟩ | ⟨hgr', hnv⟩
    · simp only [gOut] at hgo
      subst hgo
      cases b with
      | false =>
        rcases hcase with ⟨h, _⟩ | ⟨_, h2⟩ | ⟨⟨v, h, hv⟩, _⟩ | ⟨hnv, _⟩
        · simp at h
        · obtain ⟨m2, hm2, hcall⟩ := inv_call_args hevg h2 ho0
          obtain ⟨σr', hLs, hh'⟩ := (ih m2 (by omega)).ls fr σg σG ls t vs (j + 1) (o0, s0)
            ⟨hcfg, hfr⟩ hk' hvs hhg hcall ho0
          rw [conv_of_noret (fun v h => callFun_noret q m2 _ _ _ v (by rw [hcall]; exact h))]
          exact ⟨σr', rvls_guard_false eg hLs, ⟨hh'.1, hh'.2.1, hh'.2.2⟩⟩
        · cases h; exact absurd rfl (hv false)
        · exact absurd rfl (hnv.2 _)
      | true =>
        rcases hcase with ⟨_, h1⟩ | ⟨h, _⟩ | ⟨⟨v, h, hv⟩, _⟩ | ⟨hnv, _⟩
        rotate_left
        · simp at h
        · cases h; exact absurd rfl (hv true)
        · exact absurd rfl (hnv.2 _)
        rw [layerCode_eq] at h1
        obtain ⟨hAR, hAT, hAF⟩ := exitB_of_BA (M := m) (P := fun l => ArgsInv l vs)
          (s := fr.stack) (fun k hk => (ih k hk).a) hLD hwf (args := argVars fr.occ.argc) (vs := vs)
          (fun _ _ _ => ⟨hvs, fun σ hp => evl_argVars hvs hp⟩)
        have hpr := exit_pres S hwf
        have hcfS : ∀ N, CfOK W fr.stack (layerStep E N fr σg l ls t vs).2 :=
          fun N => cfok_layerStep S hwf hlsOK htw (k := N) (fr := fr) (vs := vs) hcfg
        obtain ⟨m2, hm2, o3, σ3, h2, ho3, _, hF2⟩ := bwd_afW (gd := none) hAF (by omega) h1 ho0
        obtain ⟨m3, hm3, o1, σ1, h3, ho1, _, hF3⟩ := bwd_atW (gd := none)
          (x := Name.gen fr.occ.pos 1 j) argsInv_push_gen rfl (fun f hf => by cases hf) hAT
          (by omega) h2 ho3
        obtain ⟨σr1, hev1, hh1, hl1, hnr1⟩ : ∃ σr1, Evt (fun N => fin1
            (fun g lead vals σ' => runAdvice E N fr.stack σ' g fr.occ lead vals vs none)
            l.adv.afterReturning (layerStep E N fr σg l ls t vs).2
            (layerStep E N fr σg l ls t vs).1)
            (o1, σr1) ∧ SameHeap σr1 σ1 ∧ σ1.locals = σG.locals ∧
            ∀ v, o1 ≠ .ret v := by
          cases hb : l.adv.before with
          | none =>
            simp only [hb, befW] at h3
            obtain ⟨m4, hm4, o2, σ2, h4, ho2, hF4⟩ := bwd_arW argsInv_push_gen hAR (by omega) h3 ho1
            obtain ⟨σr2, hstep, hh2, hl2, hnr2⟩ : ∃ σr2, Evt (fun N => layerStep E N fr σg l ls t vs)
                (o2, σr2) ∧ SameHeap σr2 σ2 ∧ σ2.locals = σG.locals ∧
                ∀ v, o2 ≠ .ret v := by
              cases ha : l.adv.around with
              | none =>
                simp only [ha] at h4
                obtain ⟨m5, hm5, hcall⟩ := inv_call_args hevg h4 ho2
                obtain ⟨σr', hLs, hh'⟩ := (ih m5 (by omega)).ls fr σg _ ls t vs (j + 1) (o2, σ2)
                  ⟨hcfg, hfr⟩ hk' hvs hhg hcall ho2
                exact ⟨σr', evt_layerStep_nob hb (.inr ⟨ha, hLs⟩), hh', callFun_eq_locals hcall,
                  fun v h => callFun_noret q m5 _ _ _ v (by rw [hcall]; exact h)⟩
              | some ga =>
                simp only [ha] at h4
                obtain ⟨m5, hm5, hcall⟩ := inv_call_args hevg h4 ho2
                obtain ⟨σr', hA, hh'⟩ := bwd_around_call (ih m5 (by omega)).a hLD ha hwf hfr hk'
                  hcfg hhg hvs hcall ho2
                exact ⟨σr', evt_layerStep_nob hb (.inl ⟨ga, ha, hA⟩), hh',
                  callFun_eq_locals hcall,
                  fun v h => callFun_noret q m5 _ _ _ v (by rw [hcall]; exact h)⟩
            have hcf2 : CfOK W fr.stack σr2 := evt_pres (Q := CfOK W fr.stack) hstep hcfS
            obtain ⟨σr1, ⟨n1, e1⟩, hh1, hl1, hnr1⟩ := hF4 σr2 hcf2 hh2 (by rw [hl2]; exact hargsg)
            obtain ⟨n2, e2⟩ := hstep
            simp only at e1 e2
            refine ⟨σr1, ⟨max n1 n2, fun N hN => ?_⟩, hh1, by rw [hl1, hl2], hnr1 hnr2⟩
            simp only []
            rw [e2 N (by omega)]
            exact e1 N (by omega)
          | some g =>
            simp only [hb, befW] at h3
            obtain ⟨m4, hm4, hs⟩ := inv_seq h3 ho1
            have hev' := evl_advArgs (p := q) (σ := σG) (g := g) (fun _ => hvs) (fun _ => hargsg)
            have hgb : noEE (g.code fr.occ) = true := by
              have := hwf.1; rw [hb] at this; exact noEE_of_adviceOK false _ (this fr.occ)
            rcases hs with ⟨v, sB, ha1, hb1⟩ | ⟨ha1, hnv⟩
            · obtain ⟨m5, hm5, hc1⟩ := inv_call_args hev' ha1 (by simp)
              obtain ⟨σrB, hA1, hhB⟩ := bwd_before_call (ih m5 (by omega)).a hLD hb hwf hcfg hhg
                (fun _ => hvs) hc1 (by simp)
              have hcfB : CfOK W fr.stack σrB := by
                obtain ⟨_, nB, eB⟩ := hA1
                exact cfok_a (pr := none) S hgb trivial hcfg eB
              have hlB : sB.locals = σG.locals := callFun_eq_locals hc1
              have hargsB : ArgsInv sB.locals vs := by rw [hlB]; exact hargsg
              have hevB := evl_argVars (p := q) (σ := sB) hvs hargsB
              obtain ⟨m6, hm6, o2, σ2, h4, ho2, hF4⟩ := bwd_arW argsInv_push_gen hAR (by omega) hb1
                ho1
              obtain ⟨σr2, hstep, hh2, hl2, hnr2⟩ : ∃ σr2, Evt
                  (fun N => layerStep E N fr σg l ls t vs)
                  (o2, σr2) ∧ SameHeap σr2 σ2 ∧ σ2.locals = sB.locals ∧ ∀ v, o2 ≠ .ret v := by
                cases ha : l.adv.around with
                | none =>
                  simp only [ha] at h4
                  obtain ⟨m7, hm7, hcall⟩ := inv_call_args hevB h4 ho2
                  obtain ⟨σr', hLs, hh'⟩ := (ih m7 (by omega)).ls fr σrB sB ls t vs (j + 1) (o2, σ2)
                    ⟨hcfB, hfr⟩ hk' hvs hhB hcall ho2
                  exact ⟨σr', evt_layerStep_b hb hA1 (.inr ⟨ha, hLs⟩), hh',
                    callFun_eq_locals hcall,
                    fun v h => callFun_noret q m7 _ _ _ v (by rw [hcall]; exact h)⟩
                | some ga =>
                  simp only [ha] at h4
                  obtain ⟨m7, hm7, hcall⟩ := inv_call_args hevB h4 ho2
                  obtain ⟨σr', hA, hh'⟩ := bwd_around_call (ih m7 (by omega)).a hLD ha hwf hfr hk'
                    hcfB hhB hvs hcall ho2
                  exact ⟨σr', evt_layerStep_b hb hA1 (.inl ⟨ga, ha, hA⟩), hh',
                    callFun_eq_locals hcall,
                    fun v h => callFun_noret q m7 _ _ _ v (by rw [hcall]; exact h)⟩
              have hcf2 : CfOK W fr.stack σr2 := evt_pres (Q := CfOK W fr.stack) hstep hcfS
              obtain ⟨σr1, ⟨n1, e1⟩, hh1, hl1, hnr1⟩ := hF4 σr2 hcf2 hh2
                (by rw [hl2]; exact hargsB)
              obtain ⟨n2, e2⟩ := hstep
              simp only at e1 e2
              refine ⟨σr1, ⟨max n1 n2, fun N hN => ?_⟩, hh1, by rw [hl1, hl2, hlB], hnr1 hnr2⟩
              simp only []
              rw [e2 N (by omega)]
              exact e1 N (by omega)
            · obtain ⟨m5, hm5, hc1⟩ := inv_call_args hev' ha1 ho1
              obtain ⟨σrB, hA1, hhB⟩ := bwd_before_call (ih m5 (by omega)).a hLD hb hwf hcfg hhg
                (fun _ => hvs) hc1 ho1
              obtain ⟨n2, e2⟩ := evt_layerStep_bnv (ls := ls) (t := t) hb hA1 hnv
              simp only at e2
              refine ⟨σrB, ⟨n2, fun N hN => ?_⟩, hhB, callFun_eq_locals hc1,
                fun v h => callFun_noret q m5 _ _ _ v (by rw [hc1]; exact h)⟩
              simp only []
              rw [e2 N hN]
              exact fin1_nv _ _ _ hnv.2
        have hcf1 : CfOK W fr.stack σr1 := evt_pres (Q := CfOK W fr.stack) hev1
          (fun N => fin1_pres (fun g hg => hpr N fr.stack fr.stack fr.occ vs g (.inl hg)) _ (hcfS N))
        obtain ⟨σr3, hev3, hh3, hl3, hnr3⟩ := hF3 trivial σr1 hcf1 hh1 (by rw [hl1]; exact hargsg)
        have hcf3 : CfOK W fr.stack σr3 := evt_pres (Q := CfOK W fr.stack) hev3
          (fun N => fin2_pres (fun g hg => hpr N fr.stack fr.stack fr.occ vs g (.inr (.inl hg))) hcf1)
        obtain ⟨n3, e3⟩ := hev3
        obtain ⟨σr', ⟨n4, e4⟩, hh4, hl4, hnr4⟩ := hF2 trivial σr3 hcf3 hh3
          (by simp only at hl3; rw [hl3, hl1]; exact hargsg)
        obtain ⟨n1, e1⟩ := hev1
        simp only at e1 e3 e4
        have hnr : ∀ v, o0 ≠ .ret v := hnr4 (hnr3 hnr1)
        rw [conv_of_noret hnr]
        refine ⟨σr', rvls_guard_true eg ⟨max n1 (max n3 n4), fun N hN => ?_⟩ ho0,
          ⟨hh4.1, hh4.2.1, hh4.2.2⟩⟩
        simp only []
        rw [finish_eq, e1 N (by omega), e3 N (by omega), e4 N (by omega)]
    · rw [hgo] at hgr' hnv
      rcases hcase with ⟨h, _⟩ | ⟨h, _⟩ | ⟨⟨v, h, _⟩, _⟩ | ⟨_, h2⟩
      · exact absurd h (hnv _)
      · exact absurd h (hnv _)
      · exact absurd h (hnv _)
      · simp only [Prod.mk.injEq] at h2
        obtain ⟨rfl, rfl⟩ := h2
        subst hgr'
        rw [conv_of_noret hng]
        exact ⟨σg, rvls_guard_inr eg hoc, ⟨hhg.1, hhg.2.1, hhg.2.2⟩⟩

theorem bwd_l (S : Setting E W q) {m : Nat} (ih : ∀ k < m, BP E W q k) : BL E W q m := by
  intro md c σw es i r hm hargs hcf hr hro
  match m, ih, hr with
  | 0, _, hr => subst hr; exact absurd rfl hro
  | k + 1, ih, hr =>
    have IH := ih k (by omega)
    cases es with
    | nil =>
      rw [trL_nil] at hr
      simp only [evalList] at hr
      subst hr
      exact ⟨rvl_nil c _ i, LocRel.refl _⟩
    | cons e es =>
      obtain ⟨he, hes⟩ := mokl_nil_cons hm
      rw [trL_cons] at hr
      simp only [evalList] at hr
      rcases h1 : eval q k σw (tr W (md.child i) e) with ⟨o1, s1⟩
      rw [h1] at hr
      cases o1 with
      | oof => simp only [] at hr; subst hr; exact absurd rfl hro
      | val v =>
        simp only [] at hr
        obtain ⟨hrv1, lr1⟩ := IH.e (md.child i) (c.child i) σw e _ he hargs hcf h1 (by simp)
        have hcf1 : CfOK W c.stack (strip s1) := rv_cfok S he hcf hrv1
        rcases h2 : evalList q k s1 (trL W md (i + 1) es) with ⟨vs | out, s2⟩
        · rw [h2] at hr
          simp only [] at hr
          subst hr
          obtain ⟨hrv2, lr2⟩ := IH.l md c s1 es (i + 1) _ hes (argsP_loc hargs lr1) hcf1 h2
            (by simp)
          exact ⟨rvl_cons hrv1 hrv2, lr1.trans lr2⟩
        · rw [h2] at hr
          simp only [] at hr
          subst hr
          obtain ⟨hrv2, lr2⟩ := IH.l md c s1 es (i + 1) _ hes (argsP_loc hargs lr1) hcf1 h2 hro
          exact ⟨rvl_cons_nv2 hrv1 hrv2, lr1.trans lr2⟩
      | exn w =>
        simp only [] at hr
        subst hr
        obtain ⟨hrv1, lr1⟩ := IH.e (md.child i) (c.child i) σw e _ he hargs hcf h1 (by simp)
        exact ⟨rvl_cons_nv hrv1 ⟨by simp, by simp⟩, lr1⟩
      | ret w =>
        simp only [] at hr
        subst hr
        obtain ⟨hrv1, lr1⟩ := IH.e (md.child i) (c.child i) σw e _ he hargs hcf h1 (by simp)
        exact ⟨rvl_cons_nv hrv1 ⟨by simp, by simp⟩, lr1⟩

theorem bwd_u_aux (S : Setting E W q) {π : Pos} {c : Ctx} {s : NamedCall} {es : List Expr}
    (hp : c.pos = some π) (hpr : c.proceed = none) (hmok : MOKL W q (.user π) c es 0) :
    ∀ (L : List Layer) (m j : Nat) (σw : St) (r : Outcome × St), (∀ k < m, BP E W q k) →
      CfOK W c.stack (strip σw) → UOK q ⟨.call, π, s, es.length⟩ j L →
      eval q m σw (unframedCode ⟨.call, π, s, es.length⟩ s (trL W (.user π) 0 es) j L) = r →
      r.1 ≠ .oof →
      RvU E c (strip σw) L s es ⟨.call, π, s, es.length⟩ (r.1, strip r.2) ∧
        LocRel σw.locals r.2.locals
  | [], m, j, σw, r, ih, hcf, _, hr, hro => by
    have hargs : ArgsP c (strip σw) := fun _ _ h => by rw [hpr] at h; cases h
    simp only [unframedCode] at hr
    by_cases hm : E.prog.resolve (.user s.name) s.site = .missingEarly
    · have hq : q.resolve (.user s.name) s.site = .missingEarly := by rw [S.resolveQ, hm]
      have he := inv_call_missing hr hro hq
      rw [he]
      exact ⟨⟨by simp, 1, by simp [runU, hm]⟩, LocRel.refl _⟩
    have hready : q.resolve (.user s.name) s.site ≠ .missingEarly := by rw [S.resolveQ]; exact hm
    obtain ⟨m', hm', h'⟩ := inv_call hr hro hready
    rcases h' with ⟨vs, σ1, h1, h2⟩ | ⟨o, σ1, h1, h2⟩
    · obtain ⟨hrl, lr1⟩ := (ih m' hm').l (.user π) c σw es 0 _ hmok hargs hcf h1 (by simp)
      obtain ⟨σr', hC, hh'⟩ := (ih m' hm').c c.stack (strip σ1) σ1 s vs r
        (rvl_cfok S hmok hcf hrl) (sameHeap_strip σ1) h2 hro
      have hσ : σr' = strip r.2 := by
        refine st_eq (σ' := strip _) ⟨hh'.1, hh'.2.1, hh'.2.2⟩ ?_
        simp only [strip]
        rw [hC.locals, callFun_eq_locals h2]
        rfl
      rw [hσ] at hC
      exact ⟨rvu_nil hrl hC hm, by rw [callFun_eq_locals h2]; exact lr1⟩
    · subst h2
      obtain ⟨hrl, lr1⟩ := (ih m' hm').l (.user π) c σw es 0 _ hmok hargs hcf h1
        (fun h => hro (by simp only [Sum.inr.injEq] at h; simp [h]))
      exact ⟨rvu_nil_nv hrl hm, lr1⟩
  | l :: ls, m, j, σw, r, ih, hcf, hu, hr, hro => by
    obtain ⟨hLD, hU'⟩ := unframedDefs_cons hu.1
    obtain ⟨⟨hgt, hwf⟩, hano, hra⟩ := hu.2 l (List.mem_cons_self ..)
    have hu' : UOK q ⟨.call, π, s, es.length⟩ (j + 1) ls :=
      ⟨hU', fun l' hl' => hu.2 l' (List.mem_cons_of_mem _ hl')⟩
    have hrunN : ∀ N g lead vals σ, (runAdvice E N c.stack σ g ⟨.call, π, s, es.length⟩ lead vals []
        none).2.locals = σ.locals :=
      fun N g lead vals σ => (ref_restore E N).2.2.2.2.1 c.stack σ g _ lead vals [] none
    have hpc : PrOK c.proceed := by rw [hpr]; trivial
    have hes : noEEL es = true := (mokl_cf hmok).2
    have hlsOK : LsOK ls := fun l' hl' => (hu.2 l' (List.mem_cons_of_mem _ hl')).1.2
    have hpr' := exit_pres S hwf
    simp only [unframedCode] at hr
    rw [layerCode_eq] at hr
    obtain ⟨hAR, hAT, hAF⟩ := exitB_of_BA (M := m) (P := fun _ => True) (s := c.stack)
      (fun k hk => (ih k hk).a) hLD
      hwf (args := []) (vs := []) (fun g hg hw => by rw [noArgs_exit hra hg] at hw; cases hw)
    obtain ⟨m2, hm2, o3, σ3, h2, ho3, _, hF2⟩ := bwd_afW (gd := none) hAF (Nat.le_refl m) hr hro
    obtain ⟨m3, hm3, o1, σ1, h3, ho1, _, hF3⟩ := bwd_atW (P := fun _ => True) (gd := none)
      (x := Name.gen (⟨.call, π, s, es.length⟩ : Occ).pos 1 j) (fun _ _ _ _ _ => trivial) rfl
      (fun f hf => by cases hf) hAT (by omega) h2 ho3
    obtain ⟨σr1, σwI, hev1, hh1, hl1, hsI, lrI⟩ : ∃ σr1 σwI, Evt (fun N => fin1
        (fun g lead vals σ' => runAdvice E N c.stack σ' g ⟨.call, π, s, es.length⟩ lead vals [] none)
        l.adv.afterReturning (uStep E N c (strip σw) l ls s es ⟨.call, π, s, es.length⟩).2
        (uStep E N c (strip σw) l ls s es ⟨.call, π, s, es.length⟩).1) (o1, σr1) ∧
        SameHeap σr1 σ1 ∧ σ1.locals = σwI.locals ∧ σr1.locals = (strip σwI).locals ∧
        LocRel σw.locals σwI.locals := by
      cases hb : l.adv.before with
      | none =>
        simp only [hb, befW] at h3
        obtain ⟨m4, hm4, o2, σ2, h4, ho2, hF4⟩ := bwd_arW (P := fun _ => True)
          (fun _ _ _ _ _ => trivial) hAR (by omega) h3 ho1
        obtain ⟨hU, lr⟩ := bwd_u_aux S hp hpr hmok ls m4 (j + 1) σw (o2, σ2)
          (fun k hk => ih k (by omega)) hcf hu' h4 ho2
        have hcf2 : CfOK W c.stack (strip σ2) := by
          obtain ⟨_, n, hn⟩ := hU; exact cfok_u S hpc hes hlsOK hcf hn
        obtain ⟨σr1, ⟨n1, e1⟩, hh1, hl1, _⟩ := hF4 (strip σ2) hcf2 (sameHeap_strip σ2) trivial
        obtain ⟨n2, e2⟩ := evt_uStep_nob hb hU
        simp only at e1 e2
        refine ⟨σr1, σ2, ⟨max n1 n2, fun N hN => ?_⟩, hh1, hl1, ?_, lr⟩
        · simp only []; rw [e2 N (by omega)]; exact e1 N (by omega)
        · have := fin1_locals (hrunN n1) l.adv.afterReturning (strip σ2) o2
          rw [e1 n1 (Nat.le_refl _)] at this
          exact this
      | some g =>
        simp only [hb, befW] at h3
        have hw : g.withArgs = false := by simpa [genReads, hb] using noArgs_before hra
        have hgb : noEE (g.code ⟨.call, π, s, es.length⟩) = true := by
          have := hwf.1; rw [hb] at this; exact noEE_of_adviceOK false _ (this _)
        obtain ⟨m4, hm4, hs⟩ := inv_seq h3 ho1
        have hev' : EvL q σw ([] ++ if g.withArgs then [] else [])
            (.inl ([] ++ if g.withArgs then [] else []), σw) := by
          simp only [hw]; exact evl_nil σw
        rcases hs with ⟨v, sB, ha1, hb1⟩ | ⟨ha1, hnv⟩
        · obtain ⟨m5, hm5, hc1⟩ := inv_call_args hev' ha1 (by simp)
          obtain ⟨σrB, hA1, hhB⟩ := bwd_before_call (ih m5 (by omega)).a hLD hb hwf hcf
            (sameHeap_strip σw) (by simp [hw]) hc1 (by simp)
          have hlB : sB.locals = σw.locals := callFun_eq_locals hc1
          have hσB : σrB = strip sB := by
            refine st_eq (σ' := strip _) ⟨hhB.1, hhB.2.1, hhB.2.2⟩ ?_
            simp only [strip]
            rw [hA1.locals, hlB]
            rfl
          rw [hσB] at hA1
          have hcfB : CfOK W c.stack (strip sB) := by
            obtain ⟨_, nB, eB⟩ := hA1
            exact cfok_a (pr := none) S hgb trivial hcf eB
          obtain ⟨m6, hm6, o2, σ2, h4, ho2, hF4⟩ := bwd_arW (P := fun _ => True)
            (fun _ _ _ _ _ => trivial) hAR (by omega) hb1 ho1
          obtain ⟨hU, lr⟩ := bwd_u_aux S hp hpr hmok ls m6 (j + 1) sB (o2, σ2)
            (fun k hk => ih k (by omega)) hcfB hu' h4 ho2
          have hcf2 : CfOK W c.stack (strip σ2) := by
            obtain ⟨_, n, hn⟩ := hU; exact cfok_u S hpc hes hlsOK hcfB hn
          obtain ⟨σr1, ⟨n1, e1⟩, hh1, hl1, _⟩ := hF4 (strip σ2) hcf2 (sameHeap_strip σ2) trivial
          obtain ⟨n2, e2⟩ := evt_uStep_b hb hA1 hU
          simp only at e1 e2
          refine ⟨σr1, σ2, ⟨max n1 n2, fun N hN => ?_⟩, hh1, hl1, ?_, by rw [← hlB]; exact lr⟩
          · simp only []; rw [e2 N (by omega)]; exact e1 N (by omega)
          · have := fin1_locals (hrunN n1) l.adv.afterReturning (strip σ2) o2
            rw [e1 n1 (Nat.le_refl _)] at this
            exact this
        · obtain ⟨m5, hm5, hc1⟩ := inv_call_args hev' ha1 ho1
          obtain ⟨σrB, hA1, hhB⟩ := bwd_before_call (ih m5 (by omega)).a hLD hb hwf hcf
            (sameHeap_strip σw) (by simp [hw]) hc1 ho1
          have hlB : σ1.locals = σw.locals := callFun_eq_locals hc1
          have hσB : σrB = strip σ1 := by
            refine st_eq (σ' := strip _) ⟨hhB.1, hhB.2.1, hhB.2.2⟩ ?_
            simp only [strip]
            rw [hA1.locals, hlB]
            rfl
          rw [hσB] at hA1
          obtain ⟨n2, e2⟩ := evt_uStep_bnv (ls := ls) (f := s) (es := es) hb hA1 hnv
          simp only at e2
          refine ⟨strip σ1, σ1, ⟨n2, fun N hN => ?_⟩, sameHeap_strip σ1, rfl, rfl,
            by rw [hlB]; exact LocRel.refl _⟩
          simp only []
          rw [e2 N hN]
          exact fin1_nv _ _ _ hnv.2
    have hcf1 : CfOK W c.stack σr1 := evt_pres (Q := CfOK W c.stack) hev1
      (fun N => fin1_pres (fun g hg => hpr' N c.stack c.stack _ [] g (.inl hg)) _
        (cfok_uStep S hwf hpc hes hlsOK hcf))
    obtain ⟨σr3, hev3, hh3, hl3, _⟩ := hF3 trivial σr1 hcf1 hh1 trivial
    have hcf3 : CfOK W c.stack σr3 := evt_pres (Q := CfOK W c.stack) hev3
      (fun N => fin2_pres (fun g hg => hpr' N c.stack c.stack _ [] g (.inr (.inl hg))) hcf1)
    obtain ⟨n3, e3⟩ := hev3
    obtain ⟨σr', ⟨n4, e4⟩, hh4, hl4, _⟩ := hF2 trivial σr3 hcf3 hh3 trivial
    obtain ⟨n1, e1⟩ := hev1
    simp only at e1 e3 e4 hl3
    have hl3' : σr3.locals = σr1.locals := by
      have := fin2_locals (hrunN n3) l.adv.afterThrowing (o1, σr1)
      rw [e3 n3 (Nat.le_refl _)] at this
      exact this
    have hl4' : σr'.locals = σr3.locals := by
      have := fin3_locals (hrunN n4) l.adv.after (o3, σr3)
      rw [e4 n4 (Nat.le_refl _)] at this
      exact this
    have hσ : σr' = strip r.2 := by
      refine st_eq ⟨hh4.1, hh4.2.1, hh4.2.2⟩ ?_
      simp only [strip]
      rw [hl4', hl3', hsI, hl4, hl3, hl1]
      rfl
    refine ⟨?_, by rw [hl4, hl3, hl1]; exact lrI⟩
    rw [← hσ]
    refine rvu_of_evt ⟨max n1 (max n3 n4), fun N hN => ?_⟩ hro
    simp only []
    rw [finish_eq, e1 N (by omega), e3 N (by omega), e4 N (by omega)]

theorem bwd_u (S : Setting E W q) {m : Nat} (ih : ∀ k < m, BP E W q k) : BU E W q m := by
  intro π c σw L s es j r hp hcf hpr hu hmok hr hro
  exact bwd_u_aux S hp hpr hmok L m j σw r ih hcf hu hr hro

end Backward3

section Backward4

variable {E : REnv} {W : WEnv} {q : Prog}

/-- The operands of a framed call bound to the weave's temporaries, backwards. -/
theorem lets_bwd (S : Setting E W q) {M : Nat} (hE : ∀ k < M, BE E W q k) {π : Pos} {c : Ctx}
    (hpr : c.proceed = none) : ∀ (es : List Expr) (i m : Nat) (ts : List Name) (σw : St) (B : Expr)
    (r : Outcome × St), m ≤ M → MOKL W q (.user π) c es i → CfOK W c.stack (strip σw) →
    ts.length = es.length → (∀ t ∈ ts, isGenName t = true) →
    eval q m σw (letsAll ts (trL W (.user π) i es) B) = r → r.1 ≠ .oof →
    (∃ out, RvL E c (strip σw) es i (.inr out, strip r.2) ∧ r.1 = out ∧ LocRel σw.locals r.2.locals) ∨
    (∃ vs σw1 m' res, m' ≤ m ∧ RvL E c (strip σw) es i (.inl vs, strip σw1) ∧ vs.length = es.length ∧
      LocRel σw.locals σw1.locals ∧
      eval q m' { σw1 with locals := (ts.zip vs).reverse ++ σw1.locals } B = res ∧
      r = (res.1, { res.2 with locals := res.2.locals.drop ts.length }))
  | [], i, m, ts, σw, B, r, hm, hmk, hcf, hl, hg, hr, hro => by
    have hts : ts = [] := List.eq_nil_of_length_eq_zero (by simpa using hl)
    subst hts
    rw [trL_nil] at hr
    refine .inr ⟨[], σw, m, r, Nat.le_refl _, rvl_nil c _ i, rfl, LocRel.refl _, ?_, ?_⟩
    · exact hr
    · simp
  | e :: es, i, m, ts, σw, B, r, hm, hmk, hcf, hl, hg, hr, hro => by
    obtain ⟨t, ts', rfl⟩ : ∃ t ts', ts = t :: ts' := by
      cases ts with
      | nil => simp at hl
      | cons t ts' => exact ⟨t, ts', rfl⟩
    have htg : isGenName t = true := hg t (List.mem_cons_self ..)
    have hg' : ∀ t ∈ ts', isGenName t = true := fun t' h => hg t' (List.mem_cons_of_mem _ h)
    have hl' : ts'.length = es.length := by simpa using hl
    obtain ⟨he, hes⟩ := mokl_nil_cons hmk
    have hargs : ArgsP (c.child i) (strip σw) := fun _ _ h => by
      simp only [Ctx.child] at h; rw [hpr] at h; cases h
    rw [trL_cons] at hr
    match m, hm, hr with
    | 0, _, hr => subst hr; exact absurd rfl hro
    | m1 + 1, hm, hr =>
      simp only [letsAll, eval] at hr
      rcases h1 : eval q m1 σw (tr W ((Mode.user π).child i) e) with ⟨o1, s1⟩
      rw [h1] at hr
      cases o1 with
      | oof => simp only [] at hr; subst hr; exact absurd rfl hro
      | val v =>
        simp only [] at hr
        obtain ⟨hrv1, lr1⟩ := hE m1 (by omega) _ (c.child i) σw e _ he hargs hcf h1 (by simp)
        have hsb : strip (s1.push t v) = strip s1 := strip_push_gen v htg
        rcases h2 : eval q m1 (s1.push t v) (letsAll ts' (trL W (.user π) (i + 1) es) B) with ⟨o2, s2⟩
        rw [h2] at hr
        subst hr
        have ho2 : o2 ≠ .oof := hro
        rcases lets_bwd S hE hpr es (i + 1) m1 ts' (s1.push t v) B (o2, s2) (by omega) hes
            (by rw [hsb]; exact rv_cfok S he hcf hrv1) hl' hg' h2 ho2
          with ⟨out, hrl, hout, lr2⟩ | ⟨vs', σw1', m'', res, hm'', hrl, hlen, lr2, hB, hres⟩
        · rw [hsb] at hrl
          obtain ⟨w, rest, hrest, lrr⟩ := LocRel.head'
            (show LocRel ((t, v) :: s1.locals) s2.locals from lr2)
          refine .inl ⟨out, ?_, hout, ?_⟩
          · rw [strip_pop_gen hrest htg]; exact rvl_cons_nv2 hrv1 hrl
          · simp only [St.pop, hrest, List.drop_succ_cons, List.drop_zero]; exact lr1.trans lrr
        · rw [hsb] at hrl
          obtain ⟨rest, hrest, lrr⟩ := LocRel.head
            (show LocRel ((t, v) :: s1.locals) σw1'.locals from lr2) (isUser_of_gen htg)
          have hs1' : strip σw1' = strip { σw1' with locals := rest } := by
            simp only [strip, hrest, stripL_cons_gen v rest htg]
          rw [hs1'] at hrl
          refine .inr ⟨v :: vs', { σw1' with locals := rest }, m'', res, by omega,
            rvl_cons hrv1 hrl, by simp [hlen], lr1.trans lrr, ?_, ?_⟩
          · have hstate : ({ ({ σw1' with locals := rest } : St) with
                locals := ((t :: ts').zip (v :: vs')).reverse ++ rest } : St) =
                { σw1' with locals := (ts'.zip vs').reverse ++ σw1'.locals } := by
              rw [hrest]; simp
            rw [hstate]; exact hB
          · rw [hres]
            simp only [St.pop, List.drop_drop, List.length_cons]
      | exn w =>
        simp only [] at hr
        subst hr
        obtain ⟨hrv1, lr1⟩ := hE m1 (by omega) _ (c.child i) σw e _ he hargs hcf h1 (by simp)
        exact .inl ⟨.exn w, rvl_cons_nv hrv1 ⟨by simp, by simp⟩, rfl, lr1⟩
      | ret w =>
        simp only [] at hr
        subst hr
        obtain ⟨hrv1, lr1⟩ := hE m1 (by omega) _ (c.child i) σw e _ he hargs hcf h1 (by simp)
        exact .inl ⟨.ret w, rvl_cons_nv hrv1 ⟨by simp, by simp⟩, rfl, lr1⟩

end Backward4

section Backward5

variable {E : REnv} {W : WEnv} {q : Prog}

theorem bwd_e (S : Setting E W q) {m : Nat} (ih : ∀ k < m, BP E W q k) : BE E W q m := by
  intro md c σw e r hm hargs hcf hr hro
  have hU : BU E W q m := bwd_u S ih
  match m, ih, hr, hU with
  | 0, _, hr, _ => subst hr; exact absurd rfl hro
  | k + 1, ih, hr, hU =>
  have IH := ih k (by omega)
  have hE : ∀ k' < k + 1, BE E W q k' := fun k' hk' => (ih k' hk').e
  cases e with
  | lit v =>
    rw [tr_lit] at hr; simp only [eval] at hr; subst hr
    exact ⟨rv_lit c _ v, LocRel.refl _⟩
  | var x =>
    have hx := mok_var hm
    rw [tr_var] at hr; simp only [eval] at hr
    cases hrd : σw.read x with
    | none =>
      rw [hrd] at hr; subst hr
      exact ⟨rv_var_undef (by rw [read_strip hx, hrd]), LocRel.refl _⟩
    | some v =>
      rw [hrd] at hr; subst hr
      exact ⟨rv_var (by rw [read_strip hx, hrd]), LocRel.refl _⟩
  | cfEnter _ =>
    rcases md with π | pk
    · have := hm.2.2.2.1; simp [Expr.userOK] at this
    · have := hm.2.2.2; simp [Expr.adviceOK] at this
  | cfExit _ =>
    rcases md with π | pk
    · have := hm.2.2.2.1; simp [Expr.userOK] at this
    · have := hm.2.2.2; simp [Expr.adviceOK] at this
  | cfDepth _ =>
    rcases md with π | pk
    · have := hm.2.2.2.1; simp [Expr.userOK] at this
    · have := hm.2.2.2; simp [Expr.adviceOK] at this
  | assign x a =>
    obtain ⟨hxu, ha⟩ := mok_assign hm
    rw [tr_assign] at hr
    simp only [eval] at hr
    rcases h1 : eval q k σw (tr W (md.child 0) a) with ⟨o1, s1⟩
    rw [h1] at hr
    cases o1 with
    | oof => simp only [] at hr; subst hr; exact absurd rfl hro
    | val v =>
      simp only [] at hr; subst hr
      obtain ⟨hrv, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 (by simp)
      refine ⟨?_, lr1.trans (LocRel.write v hxu)⟩
      show Rv E c (strip σw) (.assign x a) (.val v, strip (s1.write x v))
      rw [strip_write v (isGenName_of_isUser hxu)]
      exact rv_assign hrv
    | exn w =>
      simp only [] at hr; subst hr
      obtain ⟨hrv, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 (by simp)
      exact ⟨rv_assign_nv hrv ⟨by simp, by simp⟩, lr1⟩
    | ret w =>
      simp only [] at hr; subst hr
      obtain ⟨hrv, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 (by simp)
      exact ⟨rv_assign_nv hrv ⟨by simp, by simp⟩, lr1⟩
  | ret a =>
    have ha := mok_un' (e := .ret a) (a := a) (fun π => by simp [wE]) (by simp [Expr.userOK])
      (by simp [Expr.adviceOK]) hm
    rw [tr_ret] at hr
    simp only [eval] at hr
    rcases h1 : eval q k σw (tr W (md.child 0) a) with ⟨o1, s1⟩
    rw [h1] at hr
    have ho1 : o1 ≠ .oof := by rintro rfl; simp only [] at hr; subst hr; exact hro rfl
    obtain ⟨hrv, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 ho1
    cases o1 with
    | oof => exact absurd rfl ho1
    | val v => simp only [] at hr; subst hr; exact ⟨rv_ret hrv, lr1⟩
    | exn w => simp only [] at hr; subst hr; exact ⟨rv_ret_nv hrv ⟨by simp, by simp⟩, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨rv_ret_nv hrv ⟨by simp, by simp⟩, lr1⟩
  | throw a =>
    have ha := mok_un' (e := .throw a) (a := a) (fun π => by simp [wE]) (by simp [Expr.userOK])
      (by simp [Expr.adviceOK]) hm
    rw [tr_throw] at hr
    simp only [eval] at hr
    rcases h1 : eval q k σw (tr W (md.child 0) a) with ⟨o1, s1⟩
    rw [h1] at hr
    have ho1 : o1 ≠ .oof := by rintro rfl; simp only [] at hr; subst hr; exact hro rfl
    obtain ⟨hrv, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 ho1
    cases o1 with
    | oof => exact absurd rfl ho1
    | val v => simp only [] at hr; subst hr; exact ⟨rv_throw hrv, lr1⟩
    | exn w => simp only [] at hr; subst hr; exact ⟨rv_throw_nv hrv ⟨by simp, by simp⟩, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨rv_throw_nv hrv ⟨by simp, by simp⟩, lr1⟩
  | emit a =>
    have ha := mok_un' (e := .emit a) (a := a) (fun π => by simp [wE]) (by simp [Expr.userOK])
      (by simp [Expr.adviceOK]) hm
    rw [tr_emit] at hr
    simp only [eval] at hr
    rcases h1 : eval q k σw (tr W (md.child 0) a) with ⟨o1, s1⟩
    rw [h1] at hr
    have ho1 : o1 ≠ .oof := by rintro rfl; simp only [] at hr; subst hr; exact hro rfl
    obtain ⟨hrv, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 ho1
    cases o1 with
    | oof => exact absurd rfl ho1
    | val v =>
      simp only [] at hr; subst hr
      refine ⟨?_, lr1⟩
      show Rv E c (strip σw) (.emit a) (.val .unit, strip (s1.emit v))
      rw [strip_emit]
      exact rv_emit hrv
    | exn w => simp only [] at hr; subst hr; exact ⟨rv_emit_nv hrv ⟨by simp, by simp⟩, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨rv_emit_nv hrv ⟨by simp, by simp⟩, lr1⟩
  | seq a b =>
    obtain ⟨ha, hb⟩ := mok_seq hm
    rw [tr_seq] at hr
    simp only [eval] at hr
    rcases h1 : eval q k σw (tr W (md.child 0) a) with ⟨o1, s1⟩
    rw [h1] at hr
    have ho1 : o1 ≠ .oof := by rintro rfl; simp only [] at hr; subst hr; exact hro rfl
    obtain ⟨hrv1, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 ho1
    cases o1 with
    | oof => exact absurd rfl ho1
    | val v =>
      simp only [] at hr
      obtain ⟨hrv2, lr2⟩ := IH.e _ _ s1 b r hb (argsP_loc hargs lr1)
            (by first | exact rv_cfok S ha hcf hrv1 | exact rv_cfok S hi hcf hrv1) hr hro
      exact ⟨rv_seq hrv1 hrv2, lr1.trans lr2⟩
    | exn w => simp only [] at hr; subst hr; exact ⟨rv_seq_nv hrv1 ⟨by simp, by simp⟩, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨rv_seq_nv hrv1 ⟨by simp, by simp⟩, lr1⟩
  | ite i a b =>
    obtain ⟨hi, ha, hb⟩ := mok_ite hm
    rw [tr_ite] at hr
    simp only [eval] at hr
    rcases h1 : eval q k σw (tr W (md.child 0) i) with ⟨o1, s1⟩
    rw [h1] at hr
    have ho1 : o1 ≠ .oof := by rintro rfl; simp only [] at hr; subst hr; exact hro rfl
    obtain ⟨hrv1, lr1⟩ := IH.e _ _ σw i _ hi hargs hcf h1 ho1
    cases o1 with
    | oof => exact absurd rfl ho1
    | val v =>
      cases v with
      | bool bb =>
        cases bb with
        | true =>
          simp only [] at hr
          obtain ⟨hrv2, lr2⟩ := IH.e _ _ s1 a r ha (argsP_loc hargs lr1)
            (by first | exact rv_cfok S ha hcf hrv1 | exact rv_cfok S hi hcf hrv1) hr hro
          exact ⟨rv_ite_true hrv1 hrv2, lr1.trans lr2⟩
        | false =>
          simp only [] at hr
          obtain ⟨hrv2, lr2⟩ := IH.e _ _ s1 b r hb (argsP_loc hargs lr1)
            (by first | exact rv_cfok S ha hcf hrv1 | exact rv_cfok S hi hcf hrv1) hr hro
          exact ⟨rv_ite_false hrv1 hrv2, lr1.trans lr2⟩
      | _ => simp only [] at hr; subst hr; exact ⟨rv_ite_nb hrv1 (by simp), lr1⟩
    | exn w => simp only [] at hr; subst hr; exact ⟨rv_ite_nv hrv1 ⟨by simp, by simp⟩, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨rv_ite_nv hrv1 ⟨by simp, by simp⟩, lr1⟩
  | letIn x a b =>
    obtain ⟨hxu, ha, hb⟩ := mok_letIn hm
    have hxg := isGenName_of_isUser hxu
    rw [tr_letIn] at hr
    simp only [eval] at hr
    rcases h1 : eval q k σw (tr W (md.child 0) a) with ⟨o1, s1⟩
    rw [h1] at hr
    have ho1 : o1 ≠ .oof := by rintro rfl; simp only [] at hr; subst hr; exact hro rfl
    obtain ⟨hrv1, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 ho1
    cases o1 with
    | oof => exact absurd rfl ho1
    | val v =>
      simp only [] at hr
      rcases h2 : eval q k (s1.push x v) (tr W (md.child 1) b) with ⟨o2, s2⟩
      rw [h2] at hr
      subst hr
      have hargs2 : ArgsP (c.child 1) (strip (s1.push x v)) := by
        rw [strip_push_ngen v hxg]
        exact argsP_push (argsP_loc hargs lr1) (fun i h => by subst h; simp [Name.isUser] at hxu) v
      obtain ⟨hrv2, lr2⟩ := IH.e _ _ (s1.push x v) b (o2, s2) hb hargs2 (rv_cfok S ha hcf hrv1) h2 (by simpa using hro)
      rw [strip_push_ngen v hxg] at hrv2
      obtain ⟨w, rest, hrest, lrr⟩ := LocRel.head' (show LocRel ((x, v) :: s1.locals) s2.locals from lr2)
      refine ⟨?_, ?_⟩
      · show Rv E c (strip σw) (.letIn x a b) (o2, strip s2.pop)
        rw [strip_pop_ngen hrest hxg]
        exact rv_letIn hrv1 hrv2
      · simp only [St.pop, hrest, List.drop_succ_cons, List.drop_zero]; exact lr1.trans lrr
    | exn w => simp only [] at hr; subst hr; exact ⟨rv_letIn_nv hrv1 ⟨by simp, by simp⟩, lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨rv_letIn_nv hrv1 ⟨by simp, by simp⟩, lr1⟩
  | tryCatch a x b =>
    obtain ⟨hxu, ha, hb⟩ := mok_tryCatch hm
    have hxg := isGenName_of_isUser hxu
    rw [tr_tryCatch] at hr
    simp only [eval] at hr
    rcases h1 : eval q k σw (tr W (md.child 0) a) with ⟨o1, s1⟩
    rw [h1] at hr
    have ho1 : o1 ≠ .oof := by rintro rfl; simp only [] at hr; subst hr; exact hro rfl
    obtain ⟨hrv1, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 ho1
    cases o1 with
    | oof => exact absurd rfl ho1
    | exn v =>
      simp only [] at hr
      rcases h2 : eval q k (s1.push x v) (tr W (md.child 1) b) with ⟨o2, s2⟩
      rw [h2] at hr
      subst hr
      have hargs2 : ArgsP (c.child 1) (strip (s1.push x v)) := by
        rw [strip_push_ngen v hxg]
        exact argsP_push (argsP_loc hargs lr1) (fun i h => by subst h; simp [Name.isUser] at hxu) v
      obtain ⟨hrv2, lr2⟩ := IH.e _ _ (s1.push x v) b (o2, s2) hb hargs2 (rv_cfok S ha hcf hrv1) h2 (by simpa using hro)
      rw [strip_push_ngen v hxg] at hrv2
      obtain ⟨w, rest, hrest, lrr⟩ := LocRel.head' (show LocRel ((x, v) :: s1.locals) s2.locals from lr2)
      refine ⟨?_, ?_⟩
      · show Rv E c (strip σw) (.tryCatch a x b) (o2, strip s2.pop)
        rw [strip_pop_ngen hrest hxg]
        exact rv_tryCatch hrv1 hrv2
      · simp only [St.pop, hrest, List.drop_succ_cons, List.drop_zero]; exact lr1.trans lrr
    | val w => simp only [] at hr; subst hr; exact ⟨rv_tryCatch_ne hrv1 (by simp), lr1⟩
    | ret w => simp only [] at hr; subst hr; exact ⟨rv_tryCatch_ne hrv1 (by simp), lr1⟩
  | tryFinally a b =>
    obtain ⟨ha, hb⟩ := mok_tryFinally hm
    rw [tr_tryFinally] at hr
    simp only [eval] at hr
    rcases h1 : eval q k σw (tr W (md.child 0) a) with ⟨o1, s1⟩
    rw [h1] at hr
    have ho1 : o1 ≠ .oof := by rintro rfl; simp only [] at hr; subst hr; exact hro rfl
    obtain ⟨hrv1, lr1⟩ := IH.e _ _ σw a _ ha hargs hcf h1 ho1
    have hr' : (match eval q k s1 (tr W (md.child 1) b) with
        | (.val _, σ2) => (o1, σ2)
        | r => r) = r := by
      cases o1 <;> first | exact absurd rfl ho1 | exact hr
    clear hr
    rcases h2 : eval q k s1 (tr W (md.child 1) b) with ⟨o2, s2⟩
    rw [h2] at hr'
    have ho2 : o2 ≠ .oof := by rintro rfl; simp only [] at hr'; subst hr'; exact hro rfl
    obtain ⟨hrv2, lr2⟩ := IH.e _ _ s1 b _ hb (argsP_loc hargs lr1) (rv_cfok S ha hcf hrv1) h2 ho2
    cases o2 with
    | oof => exact absurd rfl ho2
    | val v => simp only [] at hr'; subst hr'; exact ⟨rv_tryFinally hrv1 hrv2, lr1.trans lr2⟩
    | exn w =>
      simp only [] at hr'; subst hr'
      exact ⟨rv_tryFinally_nv hrv1 hrv2 ⟨by simp, by simp⟩, lr1.trans lr2⟩
    | ret w =>
      simp only [] at hr'; subst hr'
      exact ⟨rv_tryFinally_nv hrv1 hrv2 ⟨by simp, by simp⟩, lr1.trans lr2⟩
  | intrinsic op es =>
    have hl := mok_prim hm
    rw [tr_prim] at hr
    simp only [eval] at hr
    rcases h1 : evalList q k σw (trL W md 0 es) with ⟨vs | out, s1⟩
    · rw [h1] at hr
      simp only [] at hr
      obtain ⟨hrl, lr1⟩ := IH.l md c σw es 0 _ hl hargs hcf h1 (by simp)
      have hp := rv_prim (op := op) hrl
      cases hap : op.apply vs with
      | ok v => rw [hap] at hr hp; subst hr; exact ⟨hp, lr1⟩
      | error x => rw [hap] at hr hp; subst hr; exact ⟨hp, lr1⟩
    · rw [h1] at hr
      simp only [] at hr
      subst hr
      obtain ⟨hrl, lr1⟩ := IH.l md c σw es 0 _ hl hargs hcf h1
        (fun h => hro (by simp only [Sum.inr.injEq] at h; simp [h]))
      exact ⟨rv_prim_nv hrl, lr1⟩
  | proceed oes =>
    rcases md with π | pk
    · have := hm.2.2.2.1; simp [Expr.userOK] at this
    · obtain ⟨hp, hst, hpr, hok⟩ := hm
      rcases hcp : c.proceed with _ | ⟨kc, vs⟩
      · rw [hcp] at hpr
        rcases pk with _ | ⟨K, a⟩
        · cases oes <;> simp [Expr.adviceOK] at hok
        · simp [PrRel] at hpr
      · rw [hcp] at hpr
        rcases pk with _ | ⟨K, a⟩
        · simp [PrRel] at hpr
        obtain ⟨j, hK, ha, hfst, hkok, hvl⟩ := hpr
        have hai : ArgsInv σw.locals vs := argsInv_of_strip (hargs kc vs hcp)
        subst hK ha
        cases oes with
        | none =>
          have htr : tr W (.adv (some (kName kc.frame.occ j, kc.frame.occ.argc))) (.proceed none) =
              .call (kName kc.frame.occ j) (argVars kc.frame.occ.argc) := rfl
          rw [htr] at hr
          obtain ⟨m', hm', hcall⟩ := inv_call_args (evl_argVars hvl hai) hr hro
          obtain ⟨σr', hLs, hh'⟩ := (ih m' hm').ls kc.frame (strip σw) σw kc.rest kc.target vs j r
            ⟨by rw [hfst.1]; exact hcf, hfst.2⟩ hkok hvl (sameHeap_strip σw) hcall hro
          have hσ : σr' = strip r.2 := by
            refine st_eq (σ' := strip _) ⟨hh'.1, hh'.2.1, hh'.2.2⟩ ?_
            simp only [strip]
            rw [hLs.locals, callFun_eq_locals hcall]
            rfl
          rw [hσ] at hLs
          exact ⟨rv_proceed_none hcp hLs, by rw [callFun_eq_locals hcall]; exact LocRel.refl _⟩
        | some es =>
          simp only [Expr.adviceOK, Bool.and_eq_true] at hok
          have hmL : MOKL W q (.adv (some (kName kc.frame.occ j, kc.frame.occ.argc))) c es 0 :=
            ⟨hp, hst, by rw [hcp]; exact ⟨j, rfl, rfl, hfst, hkok, hvl⟩, hok.2⟩
          have htr : tr W (.adv (some (kName kc.frame.occ j, kc.frame.occ.argc))) (.proceed (some es)) =
              .call (kName kc.frame.occ j)
                (trL W (.adv (some (kName kc.frame.occ j, kc.frame.occ.argc))) 0 es) := rfl
          rw [htr] at hr
          obtain ⟨m', hm', h'⟩ := inv_call hr hro
          rcases h' with ⟨vs', σ1, h1, h2⟩ | ⟨o, σ1, h1, h2⟩
          · obtain ⟨hrl, lr1⟩ := (ih m' hm').l _ c σw es 0 _ hmL hargs hcf h1 (by simp)
            by_cases hlen : vs'.length = kc.frame.occ.argc
            · obtain ⟨σr', hLs, hh'⟩ := (ih m' hm').ls kc.frame (strip σ1) σ1 kc.rest kc.target vs'
                j r ⟨by rw [hfst.1]; exact rvl_cfok S hmL hcf hrl, hfst.2⟩ hkok hlen
                (sameHeap_strip σ1) h2 hro
              have hσ : σr' = strip r.2 := by
                refine st_eq (σ' := strip _) ⟨hh'.1, hh'.2.1, hh'.2.2⟩ ?_
                simp only [strip]
                rw [hLs.locals, callFun_eq_locals h2]
                rfl
              rw [hσ] at hLs
              exact ⟨rv_proceed_some hcp hrl hlen hLs, by rw [callFun_eq_locals h2]; exact lr1⟩
            · obtain ⟨body, hKf⟩ := kDefs_head_find hkok.1
              match m', h2 with
              | 0, h2 => subst h2; exact absurd rfl hro
              | m'' + 1, h2 =>
                have hne : (argNames kc.frame.occ.argc).length ≠ vs'.length := by
                  simp [argNames]; omega
                simp only [callFun, hKf, hne, ↓reduceIte] at h2
                subst h2
                exact ⟨rv_proceed_some_bad hcp hrl hlen, lr1⟩
          · subst h2
            obtain ⟨hrl, lr1⟩ := (ih m' hm').l _ c σw es 0 _ hmL hargs hcf h1
              (fun h => hro (by simp only [Sum.inr.injEq] at h; simp [h]))
            exact ⟨rv_proceed_some_nv hcp hrl, lr1⟩
  | call f es site =>
    rcases md with π | pk
    · obtain ⟨hp, hst, hpr, hok, hin⟩ := hm
      simp only [Expr.userOK, Bool.and_eq_true] at hok
      obtain ⟨hf, hesok⟩ := hok
      cases f with
      | aux _ _ _ => simp [FName.isUser] at hf
      | user s =>
        simp only [wE] at hin
        obtain ⟨hinL, hinC⟩ := InQ.append hin
        have hmL : MOKL W q (.user π) c es 0 := ⟨hp, hst, hpr, hesok, hinL⟩
        have hentR := S.entries ⟨.call, π, s, es.length⟩
        have hlay := S.layers ⟨.call, π, s, es.length⟩
        change eval q (k + 1) σw (wE W π (.call (.user s) es site)).1 = r at hr
        simp only [wE] at hr
        by_cases hfr : framed (W.layers ⟨.call, π, s, es.length⟩)
            (W.entries ⟨.call, π, s, es.length⟩) = true
        · rw [callCode_framed W _ ⟨s, site⟩ _ hfr] at hinC hr
          let xs := (E.prog.resolve (.user s) site).frameArgs es
          have hmX : MOKL W q (.user π) c xs 0 := mokl_frameArgs _ hmL
          have hw : (W.resolve (.user s) site).frameArgs (wL W π 0 es).1 = (wL W π 0 xs).1 := by
            rw [S.resolveW, ← wL_frameArgs]
          have hwlen : (wL W π 0 xs).1.length = xs.length := trL_length (W := W) (.user π) 0 xs
          rw [hw, hwlen] at hr
          have hUM : UMOK q ⟨.call, π, s, es.length⟩
              (((indexed (W.layers ⟨.call, π, s, es.length⟩) 0).filter
                (fun jl => jl.2.guard.isTT)).reverse) := by
            intro jl hjl
            simp only [List.mem_reverse, List.mem_filter] at hjl
            exact ⟨kDefs_layerDefs _ 0 hinC jl hjl.1,
              S.layerOK _ _ (indexed_mem_snd _ _ _ hjl.1)⟩
          have hfl4 : ∀ j, Name.gen (⟨.call, π, s, es.length⟩ : Occ).pos 4 j ≠ Name.gen π 3 0 := by
            intro j h; simp at h
          have htsg : ∀ t ∈ (List.range xs.length).map (Name.gen π 2), isGenName t = true := by
            intro t ht
            simp only [List.mem_map] at ht
            obtain ⟨_, _, rfl⟩ := ht; rfl
          have htsl : ((List.range xs.length).map (Name.gen π 2)).length = xs.length := by simp
          have htsn := gen_ts_nodup π xs.length
          have hflag : isGenName (Name.gen π 3 0) = true := rfl
          have hσ0 : strip (σw.push (Name.gen π 3 0) (.bool false)) = strip σw :=
            strip_push_gen _ hflag
          obtain ⟨m', hm', hr'⟩ := inv_letIn_lit hr hro
          simp only [] at hr'
          rcases h0 : eval q m' (σw.push (Name.gen π 3 0) (.bool false))
            (umWrap ⟨.call, π, s, es.length⟩ (Name.gen π 3 0)
              (((indexed (W.layers ⟨.call, π, s, es.length⟩) 0).filter
                (fun jl => jl.2.guard.isTT)).reverse)
              (letsAll ((List.range xs.length).map (Name.gen π 2)) (wL W π 0 xs).1
                (.seq (.assign (Name.gen π 3 0) (.lit (.bool true)))
                  (cfWrap (W.entries ⟨.call, π, s, es.length⟩)
                    (.call (kName ⟨.call, π, s, es.length⟩ 0)
                      (((List.range xs.length).map (Name.gen π 2)).map .var)))))) with ⟨o0, s0⟩
          rw [h0] at hr'
          subst hr'
          have ho0 : o0 ≠ .oof := hro
          obtain ⟨mb, hmb, ob, σb, hbE, hob, hTb, hFb⟩ := bwd_umWrap S (M := k + 1)
            (fun k' hk' => (ih k' hk').a) hfl4 (s := c.stack) _ _ m' _ (o0, s0) hUM (by omega) h0 ho0
          rcases lets_bwd S (M := k + 1) hE hpr xs 0 mb _ (σw.push (Name.gen π 3 0) (.bool false)) _
              (ob, σb) (by omega) hmX (by rw [hσ0]; exact hcf) htsl htsg hbE hob with
            ⟨out, hrl, hout, lr⟩ | ⟨vs, σw1, m'', res, hm'', hrl, hvl, lr1, hB, hres⟩
          · rw [hσ0] at hrl
            obtain ⟨rest, hrest, lrr⟩ := LocRel.head
              (show LocRel ((Name.gen π 3 0, .bool false) :: σw.locals) σb.locals from lr)
              (isUser_of_gen hflag)
            simp only [] at hout
            subst hout
            have hnv : NV ob := by
              refine ⟨hob, ?_⟩
              obtain ⟨_, n, hn⟩ := hrl
              exact evalListR_inr E n c _ xs 0 ob _ hn
            obtain ⟨σr', hev, hh', hl'⟩ := hFb (by rw [hrest]; simp [lookupLocal]) hnv (strip σb)
              (rvl_cfok S hmX hcf hrl) (sameHeap_strip σb)
            rw [ums_map] at hev
            have hσ : σr' = strip s0.pop := by
              obtain ⟨n0, e0⟩ := hev
              simp only at e0 hl' hh'
              have hlr := (ref_restore E n0).2.2.2.2.2.1 c.stack (strip σb)
                ((W.layers ⟨.call, π, s, es.length⟩).filter (·.guard.isTT)).reverse
                ⟨.call, π, s, es.length⟩ ob
              rw [e0 n0 (Nat.le_refl _)] at hlr
              refine st_eq ⟨hh'.1, hh'.2.1, hh'.2.2⟩ ?_
              simp only at hlr
              rw [hlr]
              simp only [strip, St.pop, hl', hrest, List.drop_succ_cons, List.drop_zero,
                stripL_cons_gen _ _ hflag]
            refine ⟨?_, ?_⟩
            · show Rv E c (strip σw) (.call (.user s) es site) (o0, strip s0.pop)
              rw [← hσ]
              refine rv_call_framed_evt (s := ⟨s, site⟩) hp (by rw [hentR, hlay]; exact hfr) hrl ?_ hro
              rw [hlay]; exact hev
            · simp only at hl'
              simp only [St.pop, hl', hrest, List.drop_succ_cons, List.drop_zero]; exact lrr
          · rw [hσ0] at hrl
            have hsize : xs.length = es.length := by
              obtain ⟨_, n, hn⟩ := hrl
              exact congrArg List.length (frameArgs_success hn)
            obtain ⟨rest, hrest, lrr⟩ := LocRel.head
              (show LocRel ((Name.gen π 3 0, .bool false) :: σw.locals) σw1.locals from lr1)
              (isUser_of_gen hflag)
            have hpre : ∀ b ∈ (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse,
                b.1 ≠ Name.gen π 3 0 := by
              intro b hb
              simp only [List.mem_reverse] at hb
              have := (List.of_mem_zip hb).1
              simp only [List.mem_map] at this
              obtain ⟨_, _, he⟩ := this
              rw [← he]; simp
            have hwr : ({ σw1 with locals :=
                (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++ σw1.locals } : St).write
                  (Name.gen π 3 0) (.bool true) =
                { σw1 with locals := (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++
                    (Name.gen π 3 0, .bool true) :: rest } := by
              simp only [St.write, hrest, updateLocal_mid _ _ _ _ hpre]
            have hkok : KOK W q ⟨.call, π, s, es.length⟩ 0 (W.layers ⟨.call, π, s, es.length⟩)
                (.call s) := ⟨hinC, S.layerOK _, trivial⟩
            have hfrO : FrOK W ⟨⟨.call, π, s, es.length⟩,
                !(W.entries ⟨.call, π, s, es.length⟩).isEmpty,
                pushIf (!(W.entries ⟨.call, π, s, es.length⟩).isEmpty)
                  ⟨.call, π, s, es.length⟩ c.stack⟩ :=
              ⟨rfl, fun h => ⟨c.stack, by simp only at h; simp [pushIf, h]⟩⟩
            have hcfs1 : CfOK W c.stack (strip σw1) := rvl_cfok S hmX hcf hrl
            have hcnt := cfok_enter (S.entriesNodup ⟨.call, π, s, es.length⟩) hcfs1
            have evvars := evl_vars (p := q) (σ := ({ ({ σw1 with locals :=
                (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++
                  (Name.gen π 3 0, .bool true) :: rest } : St) with
                cflow := entF (W.entries ⟨.call, π, s, es.length⟩) σw1.cflow } : St))
              ((List.range xs.length).map (Name.gen π 2)) vs (htsl.trans hvl.symm)
              (fun i h h' => by
                simp only [St.read]
                rw [lookupLocal_append_in _ _ (lookupLocal_rev_zip _ vs htsn (htsl.trans hvl.symm) i h h')])
            simp only [Prod.mk.injEq] at hres
            obtain ⟨hres1, hres2⟩ := hres
            have hro1 : res.1 ≠ .oof := by rw [← hres1]; exact hob
            obtain ⟨m3, hm3, hs⟩ := inv_seq hB hro1
            rcases hs with ⟨v, s1, ha1, hb1⟩ | ⟨ha1, hnv⟩
            · have hasg := inv_assign_lit ha1 (by simp)
              simp only [Prod.mk.injEq, Outcome.val.injEq] at hasg
              obtain ⟨rfl, rfl⟩ := hasg
              rw [hwr] at hb1
              obtain ⟨m4, σ4, hm4, h4, hres4⟩ := inv_cfWrap hb1 hro1
              obtain ⟨m5, hm5, hcall⟩ := inv_call_args evvars h4 hro1
              obtain ⟨σr', hLs, hh'⟩ := (ih m5 (by omega)).ls ⟨⟨.call, π, s, es.length⟩,
                  !(W.entries ⟨.call, π, s, es.length⟩).isEmpty,
                  pushIf (!(W.entries ⟨.call, π, s, es.length⟩).isEmpty) ⟨.call, π, s, es.length⟩
                    c.stack⟩
                (setCf (entF (W.entries ⟨.call, π, s, es.length⟩) (strip σw1).cflow) (strip σw1))
                ({ ({ σw1 with locals :=
                  (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++
                    (Name.gen π 3 0, .bool true) :: rest } : St) with
                  cflow := entF (W.entries ⟨.call, π, s, es.length⟩) σw1.cflow } : St)
                (W.layers ⟨.call, π, s, es.length⟩) (.call s) vs 0 (res.1, σ4) ⟨hcnt, hfrO⟩ hkok (hvl.trans hsize)
                ⟨rfl, rfl, rfl⟩ hcall hro1
              obtain ⟨hLs', hcfr⟩ := rvls_setCf (t := .call s) S (S.layerOK _) trivial hLs
              have hKl : σ4.locals = (((List.range xs.length).map (Name.gen π 2)).zip vs).reverse ++
                  (Name.gen π 3 0, .bool true) :: rest := callFun_eq_locals hcall
              have hzl : ((((List.range xs.length).map (Name.gen π 2)).zip vs).reverse).length =
                  ((List.range xs.length).map (Name.gen π 2)).length := by simp [hvl]
              have hdrop : σ4.locals.drop ((List.range xs.length).map (Name.gen π 2)).length =
                  (Name.gen π 3 0, .bool true) :: rest := by
                rw [hKl, ← hzl, List.drop_left]
              have hs0l : σb.locals = (Name.gen π 3 0, .bool true) :: rest := by
                rw [hres2, hres4]; exact hdrop
              have e := hTb (by rw [hs0l]; simp [lookupLocal])
              simp only [Prod.mk.injEq] at e
              obtain ⟨e1, e2⟩ := e
              rw [e1, e2]
              have hσ : setCf (strip σw1).cflow σr' = strip σb.pop := by
                refine st_eq (σ' := strip _) ⟨?_, ?_, ?_⟩ ?_
                · rw [hres2, hres4]; exact hh'.1
                · rw [hres2, hres4]; exact hh'.2.1
                · rw [hres2, hres4]
                  show σw1.cflow = extF (W.entries ⟨.call, π, s, es.length⟩).reverse σ4.cflow
                  rw [← hh'.2.2, hcfr, extF_entF]
                  rfl
                · have hl4 : σr'.locals = (strip σw1).locals := hLs'.locals
                  show σr'.locals = (strip σb.pop).locals
                  rw [hl4]
                  simp only [strip, St.pop, hs0l, hrest, List.drop_succ_cons, List.drop_zero,
                    stripL_cons_gen _ _ hflag]
              rw [hσ, ← hres1] at hLs'
              refine ⟨rv_call_framed (s := ⟨s, site⟩) hp (by rw [hentR, hlay]; exact hfr) hrl ?_, ?_⟩
              · simp only [hentR, hlay]
                exact hLs'
              · simp only [St.pop, hs0l, List.drop_succ_cons, List.drop_zero]; exact lrr
            · have hasg := inv_assign_lit ha1 hro1
              rw [hasg] at hnv
              exact absurd rfl (hnv.2 _)
        · have hfr' : framed (W.layers ⟨.call, π, s, es.length⟩)
              (W.entries ⟨.call, π, s, es.length⟩) = false := by simpa using hfr
          obtain ⟨_, hfl⟩ := framed_false' hfr'
          rw [callCode_unframed W _ ⟨s, site⟩ _ hfr'] at hinC hr
          have hu : UOK q ⟨.call, π, s, es.length⟩ 0 (W.layers ⟨.call, π, s, es.length⟩) :=
            ⟨hinC, fun l hl => ⟨⟨(hfl l hl).1, S.layerOK _ l hl⟩, (hfl l hl).2⟩⟩
          obtain ⟨hrU, lr⟩ := hU π c σw _ ⟨s, site⟩ es 0 r hp hcf hpr hu hmL hr hro
          rw [← hlay] at hrU
          refine ⟨rv_call_unframed (s := ⟨s, site⟩) hp (by rw [hentR, hlay]; exact hfr') hrU, lr⟩
    · obtain ⟨hp, hst, hpr, hok⟩ := hm
      simp only [Expr.adviceOK, Bool.and_eq_true] at hok
      cases f with
      | aux _ _ _ => simp [FName.isUser] at hok
      | user s =>
        have hmL : MOKL W q (.adv pk) c es 0 := ⟨hp, hst, hpr, hok.2⟩
        have htr : tr W (.adv pk) (.call (.user s) es site) = .call (.user s) (trL W (.adv pk) 0 es) site := by
          rcases pk with _ | ⟨K, a⟩ <;> simp [tr, trL, substProceed]
        rw [htr] at hr
        by_cases hm : E.prog.resolve (.user s) site = .missingEarly
        · have hq : q.resolve (.user s) site = .missingEarly := by rw [S.resolveQ, hm]
          have he := inv_call_missing hr hro hq
          rw [he]
          exact ⟨⟨by simp, 1, by simp [evalR, hp, hm]⟩, LocRel.refl _⟩
        have hready : q.resolve (.user s) site ≠ .missingEarly := by rw [S.resolveQ]; exact hm
        obtain ⟨m', hm', h'⟩ := inv_call hr hro hready
        rcases h' with ⟨vs, σ1, h1, h2⟩ | ⟨o, σ1, h1, h2⟩
        · obtain ⟨hrl, lr1⟩ := (ih m' hm').l _ c σw es 0 _ hmL hargs hcf h1 (by simp)
          obtain ⟨σr', hC, hh'⟩ := (ih m' hm').c c.stack (strip σ1) σ1 s vs r
            (rvl_cfok S hmL hcf hrl) (sameHeap_strip σ1) h2 hro
          have hσ : σr' = strip r.2 := by
            refine st_eq (σ' := strip _) ⟨hh'.1, hh'.2.1, hh'.2.2⟩ ?_
            simp only [strip]
            rw [hC.locals, callFun_eq_locals h2]
            rfl
          rw [hσ] at hC
          exact ⟨rv_call_adv (s := ⟨s, site⟩) hp hrl hC hm, by rw [callFun_eq_locals h2]; exact lr1⟩
        · subst h2
          obtain ⟨hrl, lr1⟩ := (ih m' hm').l _ c σw es 0 _ hmL hargs hcf h1
            (fun h => hro (by simp only [Sum.inr.injEq] at h; simp [h]))
          exact ⟨rv_call_adv_nv (s := ⟨s, site⟩) hp hrl hm, lr1⟩

end Backward5

theorem bwd_all {E : REnv} {W : WEnv} {q : Prog} (S : Setting E W q) :
    ∀ m, BP E W q m := by
  have key : ∀ m, ∀ k < m, BP E W q k := by
    intro m
    induction m with
    | zero => intro k hk; omega
    | succ m ih =>
      intro k hk
      have ih' : ∀ k' < k, BP E W q k' := fun k' hk' => ih k' (by omega)
      have hc := bwd_c S ih'
      exact ⟨bwd_e S ih', bwd_l S ih', hc, bwd_t ih' hc, bwd_ls S ih', bwd_u S ih', bwd_a ih'⟩
  exact fun m => key (m + 1) m (by omega)

/-- **The simulation.** Program code `e` at position `π`, run from a state without
temporaries of the weave: the reference semantics terminates with a result iff the woven
code does, with the same outcome, globals, trace and counters. -/
theorem simulation {E : REnv} {W : WEnv} {q : Prog} (S : Setting E W q) {π : Pos} {e : Expr}
    (he : e.userOK = true) (hin : InQ q (wE W π e).2) {σ : St} (hσ : strip σ = σ)
    (hcf : σ.cflow = fun _ => 0) :
    (∀ n r, evalR E n ⟨some π, [], none⟩ σ e = r → r.1 ≠ .oof →
      ∃ m σ', eval q m σ (wE W π e).1 = (r.1, σ') ∧ SameHeap r.2 σ') ∧
    (∀ m r, eval q m σ (wE W π e).1 = r → r.1 ≠ .oof →
      ∃ n σ', evalR E n ⟨some π, [], none⟩ σ e = (r.1, σ') ∧ SameHeap σ' r.2) := by
  have hm : MOK W q (.user π) ⟨some π, [], none⟩ e := ⟨rfl, trivial, rfl, he, hin⟩
  have hargs : ArgsP ⟨some π, [], none⟩ (strip σ) := fun _ _ h => by cases h
  have hcf0 : CfOK W [] (strip σ) := by
    show (strip σ).cflow = cnt W []
    rw [hσ, hcf, cnt_nil]
  refine ⟨fun n r hr hro => ?_, fun m r hr hro => ?_⟩
  · rw [← hσ] at hr
    obtain ⟨σ', ⟨_, m, hm'⟩, hs, _⟩ := (fwd_all S n).e (.user π) _ σ e r hm hargs hcf0 hr hro
    refine ⟨m, σ', hm', ?_⟩
    rw [← hs]; exact sameHeap_strip σ'
  · obtain ⟨⟨_, n, hn⟩, _⟩ := (bwd_all S m).e (.user π) _ σ e r hm hargs hcf0 hr hro
    rw [hσ] at hn
    exact ⟨n, _, hn, sameHeap_strip r.2⟩

/-! ## The woven program: distinct helper names -/

/-- Helper definitions whose names are `aux π ..` with `P π`, with distinct names. -/
def AuxAt (P : Pos → Prop) (ds : List FunDef) : Prop :=
  (∀ d ∈ ds, ∃ π j role, d.name = .aux π j role ∧ P π) ∧ (ds.map (·.name)).Nodup

theorem names_nodup_append {a b : List FunDef} (ha : (a.map (·.name)).Nodup)
    (hb : (b.map (·.name)).Nodup) (hd : ∀ x ∈ a, ∀ y ∈ b, x.name ≠ y.name) :
    ((a ++ b).map (·.name)).Nodup := by
  rw [List.map_append, List.nodup_append]
  refine ⟨ha, hb, ?_⟩
  intro n1 h1 n2 h2
  rw [List.mem_map] at h1 h2
  obtain ⟨x, hx, rfl⟩ := h1
  obtain ⟨y, hy, rfl⟩ := h2
  exact hd x hx y hy

theorem AuxAt.nil (P : Pos → Prop) : AuxAt P [] := ⟨by simp, by simp⟩

theorem AuxAt.mono {P Q : Pos → Prop} {ds : List FunDef} (h : AuxAt P ds) (hPQ : ∀ π, P π → Q π) :
    AuxAt Q ds :=
  ⟨fun d hd => by
    obtain ⟨π, j, role, hn, hp⟩ := h.1 d hd
    exact ⟨π, j, role, hn, hPQ π hp⟩, h.2⟩

theorem AuxAt.append {P Q R : Pos → Prop} {a b : List FunDef} (ha : AuxAt P a) (hb : AuxAt Q b)
    (hPQ : ∀ π, P π → Q π → False) (hR : ∀ π, P π ∨ Q π → R π) : AuxAt R (a ++ b) := by
  refine ⟨?_, names_nodup_append ha.2 hb.2 ?_⟩
  · intro d hd
    rcases List.mem_append.1 hd with h | h
    · obtain ⟨π, j, role, hn, hp⟩ := ha.1 d h; exact ⟨π, j, role, hn, hR π (.inl hp)⟩
    · obtain ⟨π, j, role, hn, hp⟩ := hb.1 d h; exact ⟨π, j, role, hn, hR π (.inr hp)⟩
  · intro x hx y hy he
    obtain ⟨π1, j1, r1, h1, p1⟩ := ha.1 x hx
    obtain ⟨π2, j2, r2, h2, p2⟩ := hb.1 y hy
    rw [h1, h2] at he
    cases he
    exact hPQ π1 p1 p2

theorem pos_child_ne {π : Pos} {a b : Nat} {r1 r2 : Pos} (h : π ++ a :: r1 = π ++ b :: r2) :
    a = b := by
  have := List.append_cancel_left h
  cases this; rfl

theorem layerDefs_aux (o : Occ) (j : Nat) (adv : Advice) :
    (∀ d ∈ layerDefs o j adv, ∃ role, d.name = .aux o.pos j role ∧ role ≠ .cont ∧ role ≠ .body) ∧
    ((layerDefs o j adv).map (·.name)).Nodup := by
  rcases adv with ⟨b, a, ar, at', af⟩
  cases b <;> cases a <;> cases ar <;> cases at' <;> cases af <;> simp [layerDefs, advDef]

theorem kDefs_aux (o : Occ) (ids : List Nat) (tgt : Expr) : ∀ (L : List Layer) (j : Nat),
    (∀ d ∈ kDefs o ids tgt j L, ∃ j' role, d.name = .aux o.pos j' role ∧ j ≤ j' ∧ role ≠ .body) ∧
    ((kDefs o ids tgt j L).map (·.name)).Nodup
  | [], j => by
    refine ⟨?_, by simp [kDefs]⟩
    intro d hd
    simp only [kDefs, List.mem_singleton] at hd
    subst hd
    exact ⟨j, .cont, rfl, Nat.le_refl _, by decide⟩
  | l :: ls, j => by
    obtain ⟨h1, h2⟩ := kDefs_aux o ids tgt ls (j + 1)
    obtain ⟨g1, g2⟩ := layerDefs_aux o j l.adv
    have hK : ∀ d ∈ (⟨kName o j, argNames o.argc,
        .ite (guardCode ids l.guard (argVars o.argc))
          (layerCode o j l.adv (argVars o.argc)
            (match l.adv.around with
              | some _ => .call (.aux o.pos j .around) (argVars o.argc)
              | none => .call (kName o (j + 1)) (argVars o.argc)))
          (.call (kName o (j + 1)) (argVars o.argc))⟩ : FunDef) :: layerDefs o j l.adv,
        ∃ role, d.name = .aux o.pos j role ∧ role ≠ .body := by
      intro d hd
      rcases List.mem_cons.1 hd with rfl | hd
      · exact ⟨.cont, rfl, by decide⟩
      · obtain ⟨role, hn, _, hb⟩ := g1 d hd; exact ⟨role, hn, hb⟩
    refine ⟨?_, ?_⟩
    · intro d hd
      simp only [kDefs] at hd
      rcases List.mem_append.1 hd with hd | hd
      · obtain ⟨role, hn, hb⟩ := hK d hd; exact ⟨j, role, hn, Nat.le_refl _, hb⟩
      · obtain ⟨j', role, hn, hj, hb⟩ := h1 d hd; exact ⟨j', role, hn, by omega, hb⟩
    · simp only [kDefs]
      refine names_nodup_append ?_ h2 ?_
      · simp only [List.map_cons, List.nodup_cons]
        refine ⟨?_, g2⟩
        intro hmem
        rw [List.mem_map] at hmem
        obtain ⟨d, hd, hdn⟩ := hmem
        obtain ⟨role, hn, hc, _⟩ := g1 d hd
        rw [hn] at hdn; simp only [kName, FName.aux.injEq] at hdn; exact hc hdn.2.2
      · intro x hx y hy he
        obtain ⟨role, hn, _⟩ := hK x hx
        obtain ⟨j', role', hn', hj, _⟩ := h1 y hy
        rw [hn, hn'] at he; simp only [FName.aux.injEq] at he; omega

theorem unframedDefs_aux (o : Occ) : ∀ (L : List Layer) (j : Nat),
    (∀ d ∈ unframedDefs o j L, ∃ j' role, d.name = .aux o.pos j' role ∧ j ≤ j') ∧
    ((unframedDefs o j L).map (·.name)).Nodup
  | [], j => by simp [unframedDefs]
  | l :: ls, j => by
    obtain ⟨h1, h2⟩ := unframedDefs_aux o ls (j + 1)
    obtain ⟨g1, g2⟩ := layerDefs_aux o j l.adv
    refine ⟨?_, ?_⟩
    · intro d hd
      simp only [unframedDefs, List.mem_append] at hd
      rcases hd with hd | hd
      · obtain ⟨role, hn, _, _⟩ := g1 d hd; exact ⟨j, role, hn, Nat.le_refl _⟩
      · obtain ⟨j', role, hn, hj⟩ := h1 d hd; exact ⟨j', role, hn, by omega⟩
    · simp only [unframedDefs]
      refine names_nodup_append g2 h2 ?_
      intro x hx y hy he
      obtain ⟨role, hn, _, _⟩ := g1 x hx
      obtain ⟨j', role', hn', hj⟩ := h1 y hy
      rw [hn, hn'] at he; simp only [FName.aux.injEq] at he; omega

theorem callCode_aux (W : WEnv) (o : Occ) (f : NamedCall) (es : List Expr) :
    AuxAt (· = o.pos) (callCode W o f es).2 := by
  unfold callCode
  dsimp only
  split
  · exact AuxAt.nil _
  · split
    · obtain ⟨h1, h2⟩ := kDefs_aux o (W.entries o) (.call (.user f) (argVars o.argc)) (W.layers o) 0
      exact ⟨fun d hd => by obtain ⟨j, role, hn, _, _⟩ := h1 d hd; exact ⟨o.pos, j, role, hn, rfl⟩, h2⟩
    · obtain ⟨h1, h2⟩ := unframedDefs_aux o (W.layers o) 0
      exact ⟨fun d hd => by obtain ⟨j, role, hn, _⟩ := h1 d hd; exact ⟨o.pos, j, role, hn, rfl⟩, h2⟩

theorem auxAt_child {π : Pos} {k : Nat} {ds : List FunDef} (h : AuxAt (fun π' => ∃ r, π' = (π ++ [k]) ++ r) ds) :
    AuxAt (fun π' => ∃ r, π' = π ++ r) ds :=
  h.mono (fun π' ⟨r, hr⟩ => ⟨k :: r, by simp [hr]⟩)

theorem auxAt_sib {π : Pos} {a b : Nat} {x y : List FunDef} (hab : a ≠ b)
    (hx : AuxAt (fun π' => ∃ r, π' = (π ++ [a]) ++ r) x) (hy : AuxAt (fun π' => ∃ r, π' = (π ++ [b]) ++ r) y) :
    AuxAt (fun π' => ∃ r, π' = (π ++ [a]) ++ r ∨ π' = (π ++ [b]) ++ r) (x ++ y) :=
  AuxAt.append hx hy
    (fun π' ⟨r1, h1⟩ ⟨r2, h2⟩ => by rw [h1] at h2; simp at h2; exact hab h2.1)
    (fun π' h => by rcases h with ⟨r, hr⟩ | ⟨r, hr⟩ <;> exact ⟨r, by simp [hr]⟩)

mutual
theorem wE_aux (W : WEnv) (π : Pos) (e : Expr) :
    AuxAt (fun π' => ∃ r, π' = π ++ r) (wE W π e).2 := by
  cases e with
  | lit _ => exact AuxAt.nil _
  | var _ => exact AuxAt.nil _
  | cfEnter _ => exact AuxAt.nil _
  | cfExit _ => exact AuxAt.nil _
  | cfDepth _ => exact AuxAt.nil _
  | assign x a => exact auxAt_child (wE_aux W (π ++ [0]) a)
  | ret a => exact auxAt_child (wE_aux W (π ++ [0]) a)
  | throw a => exact auxAt_child (wE_aux W (π ++ [0]) a)
  | emit a => exact auxAt_child (wE_aux W (π ++ [0]) a)
  | seq a b =>
    exact (auxAt_sib (by omega) (wE_aux W (π ++ [0]) a) (wE_aux W (π ++ [1]) b)).mono
      (fun π' ⟨r, h⟩ => by
        rcases h with h | h
        · exact ⟨0 :: r, by simp [h]⟩
        · exact ⟨1 :: r, by simp [h]⟩)
  | letIn x a b =>
    exact (auxAt_sib (by omega) (wE_aux W (π ++ [0]) a) (wE_aux W (π ++ [1]) b)).mono
      (fun π' ⟨r, h⟩ => by
        rcases h with h | h
        · exact ⟨0 :: r, by simp [h]⟩
        · exact ⟨1 :: r, by simp [h]⟩)
  | tryCatch a x b =>
    exact (auxAt_sib (by omega) (wE_aux W (π ++ [0]) a) (wE_aux W (π ++ [1]) b)).mono
      (fun π' ⟨r, h⟩ => by
        rcases h with h | h
        · exact ⟨0 :: r, by simp [h]⟩
        · exact ⟨1 :: r, by simp [h]⟩)
  | tryFinally a b =>
    exact (auxAt_sib (by omega) (wE_aux W (π ++ [0]) a) (wE_aux W (π ++ [1]) b)).mono
      (fun π' ⟨r, h⟩ => by
        rcases h with h | h
        · exact ⟨0 :: r, by simp [h]⟩
        · exact ⟨1 :: r, by simp [h]⟩)
  | ite c a b =>
    have h12 := auxAt_sib (by omega) (wE_aux W (π ++ [0]) c) (wE_aux W (π ++ [1]) a)
    have h3 := wE_aux W (π ++ [2]) b
    refine (AuxAt.append h12 h3 ?_ (fun π' h => h)).mono ?_
    · intro π' ⟨r1, h1⟩ ⟨r2, h2⟩
      rcases h1 with h1 | h1 <;> rw [h1] at h2 <;> simp at h2
    · intro π' h
      rcases h with ⟨r, h | h⟩ | ⟨r, h⟩
      · exact ⟨0 :: r, by simp [h]⟩
      · exact ⟨1 :: r, by simp [h]⟩
      · exact ⟨2 :: r, by simp [h]⟩
  | intrinsic op es =>
    exact (wL_aux W π 0 es).mono (fun π' ⟨k, r, _, h⟩ => ⟨k :: r, h⟩)
  | proceed es =>
    cases es with
    | none => exact AuxAt.nil _
    | some es => exact (wL_aux W π 0 es).mono (fun π' ⟨k, r, _, h⟩ => ⟨k :: r, h⟩)
  | call f es site =>
    cases f with
    | aux _ _ _ => exact (wL_aux W π 0 es).mono (fun π' ⟨k, r, _, h⟩ => ⟨k :: r, h⟩)
    | user s =>
      refine AuxAt.append (wL_aux W π 0 es) (callCode_aux W _ ⟨s, site⟩ _) ?_ ?_
      · intro π' ⟨k, r, _, h1⟩ h2
        simp only at h2
        rw [h2] at h1
        have := congrArg List.length h1
        simp at this
      · intro π' h
        rcases h with ⟨k, r, _, h⟩ | h
        · exact ⟨k :: r, h⟩
        · exact ⟨[], by simp [h]⟩

theorem wL_aux (W : WEnv) (π : Pos) (i : Nat) (es : List Expr) :
    AuxAt (fun π' => ∃ k r, i ≤ k ∧ π' = π ++ k :: r) (wL W π i es).2 := by
  cases es with
  | nil => exact AuxAt.nil _
  | cons e es =>
    refine AuxAt.append (wE_aux W (π ++ [i]) e) (wL_aux W π (i + 1) es) ?_ ?_
    · intro π' ⟨r1, h1⟩ ⟨k, r2, hk, h2⟩
      rw [h1] at h2
      simp at h2
      omega
    · intro π' h
      rcases h with ⟨r, h⟩ | ⟨k, r, hk, h⟩
      · exact ⟨i, r, Nat.le_refl _, by simp [h]⟩
      · exact ⟨k, r, by omega, h⟩
end

theorem wFun_name (W : WEnv) (i : Nat) (d : FunDef) : (wFun W i d).1.name = d.name := by
  unfold wFun
  split
  · dsimp only; split <;> rfl
  · rfl

theorem wFun_aux (W : WEnv) (i : Nat) (d : FunDef) :
    AuxAt (fun π' => ∃ r, π' = [0, i] ++ r) (wFun W i d).2 := by
  unfold wFun
  split
  · rename_i s _
    dsimp only
    split
    · exact (wE_aux W [0, i, 0] d.body).mono (fun π' ⟨r, h⟩ => ⟨0 :: r, by simp [h]⟩)
    · rw [List.append_assoc]
      have hk := kDefs_aux ⟨.exec, [0, i], s, d.params.length⟩
        (W.entries ⟨.exec, [0, i], s, d.params.length⟩)
        (.call (.aux [0, i] 0 .body) (argVars d.params.length))
        (W.layers ⟨.exec, [0, i], s, d.params.length⟩) 0
      have hkb : AuxAt (· = [0, i]) (kDefs ⟨.exec, [0, i], s, d.params.length⟩
          (W.entries ⟨.exec, [0, i], s, d.params.length⟩)
          (.call (.aux [0, i] 0 .body) (argVars d.params.length)) 0
          (W.layers ⟨.exec, [0, i], s, d.params.length⟩) ++
          [⟨.aux [0, i] 0 .body, d.params, (wE W [0, i, 0] d.body).1⟩]) := by
        refine ⟨?_, names_nodup_append hk.2 (by simp) ?_⟩
        · intro x hx
          rcases List.mem_append.1 hx with hx | hx
          · obtain ⟨j, role, hn, _, _⟩ := hk.1 x hx; exact ⟨[0, i], j, role, hn, rfl⟩
          · simp only [List.mem_singleton] at hx; subst hx; exact ⟨[0, i], 0, .body, rfl, rfl⟩
        · intro x hx y hy he
          obtain ⟨j, role, hn, _, hb⟩ := hk.1 x hx
          simp only [List.mem_singleton] at hy
          subst hy
          rw [hn] at he
          simp only [FName.aux.injEq] at he
          exact hb he.2.2
      refine AuxAt.append (wE_aux W [0, i, 0] d.body) hkb ?_ ?_
      · intro π' ⟨r, h1⟩ h2
        try simp only at h2
        rw [h2] at h1
        have := congrArg List.length h1
        simp at this
      · intro π' h
        rcases h with ⟨r, h⟩ | h
        · exact ⟨0 :: r, by simp [h]⟩
        · exact ⟨[], by simp [h]⟩
  · exact AuxAt.nil _

theorem wFuns_aux (W : WEnv) : ∀ (fs : List FunDef) (i : Nat),
    AuxAt (fun π' => ∃ k r, i ≤ k ∧ π' = [0, k] ++ r) (wFuns W i fs).2
  | [], _ => AuxAt.nil _
  | d :: ds, i => by
    simp only [wFuns]
    refine AuxAt.append (wFun_aux W i d) (wFuns_aux W ds (i + 1)) ?_ ?_
    · intro π' ⟨r1, h1⟩ ⟨k, r2, hk, h2⟩
      rw [h1] at h2
      simp at h2
      omega
    · intro π' h
      rcases h with ⟨r, h⟩ | ⟨k, r, hk, h⟩
      · exact ⟨i, r, Nat.le_refl _, h⟩
      · exact ⟨k, r, by omega, h⟩

theorem wFuns_names (W : WEnv) : ∀ (fs : List FunDef) (i : Nat),
    (wFuns W i fs).1.map (·.name) = fs.map (·.name)
  | [], _ => rfl
  | d :: ds, i => by
    simp only [wFuns, List.map_cons, wFun_name, wFuns_names W ds (i + 1)]

theorem wFuns_sub (W : WEnv) : ∀ (fs : List FunDef) (k i : Nat) (d : FunDef),
    (i, d) ∈ indexed fs k → ∀ x ∈ (wFun W i d).2, x ∈ (wFuns W k fs).2
  | [], _, _, _, h, _, _ => by simp [indexed] at h
  | d' :: ds, k, i, d, h, x, hx => by
    simp only [indexed, List.mem_cons, Prod.mk.injEq] at h
    simp only [wFuns]
    rcases h with ⟨rfl, rfl⟩ | h
    · exact List.mem_append_left _ hx
    · exact List.mem_append_right _ (wFuns_sub W ds (k + 1) i d h x hx)

theorem find_wFuns (W : WEnv) (f : String) : ∀ (fs : List FunDef) (i : Nat),
    (wFuns W i fs).1.find? (fun d => d.name == .user f) =
      (findUserAux f (indexed fs i)).map (fun x => (wFun W x.1 x.2).1)
  | [], _ => rfl
  | d :: ds, i => by
    simp only [wFuns, indexed, findUserAux, List.find?_cons, wFun_name]
    by_cases h : d.name = .user f
    · simp [h]
    · have hb : (d.name == .user f) = false := by simpa using h
      simp only [hb, h, ↓reduceIte]
      exact find_wFuns W f ds (i + 1)

theorem findUserAux_mem (f : String) : ∀ (l : List (Nat × FunDef)) (x : Nat × FunDef),
    findUserAux f l = some x → x ∈ l ∧ x.2.name = .user f
  | [], _, h => by simp [findUserAux] at h
  | (i, d) :: l, x, h => by
    simp only [findUserAux] at h
    split at h
    · rename_i hd
      simp only [Option.some.injEq] at h
      subst h
      exact ⟨List.mem_cons_self .., hd⟩
    · obtain ⟨h1, h2⟩ := findUserAux_mem f l x h
      exact ⟨List.mem_cons_of_mem _ h1, h2⟩

theorem find_nodup : ∀ (l : List FunDef), (l.map (·.name)).Nodup → ∀ d ∈ l,
    l.find? (fun d' => d'.name == d.name) = some d
  | [], _, d, h => by simp at h
  | x :: xs, hn, d, hd => by
    simp only [List.map_cons, List.nodup_cons] at hn
    rw [List.find?_cons]
    by_cases hx : x.name = d.name
    · simp only [hx, beq_self_eq_true]
      rcases List.mem_cons.1 hd with rfl | hd
      · rfl
      · exact absurd (List.mem_map.2 ⟨d, hd, hx.symm⟩) hn.1
    · have hb : (x.name == d.name) = false := by simpa using hx
      simp only [hb]
      rcases List.mem_cons.1 hd with rfl | hd
      · exact absurd rfl hx
      · exact find_nodup xs hn.2 d hd

theorem inQ_of_sub {q : Prog} (hn : (q.funs.map (·.name)).Nodup) {ds : List FunDef}
    (h : ∀ d ∈ ds, d ∈ q.funs) : InQ q ds :=
  fun d hd => find_nodup q.funs hn d (h d hd)

/-! ## The setting given by `weave` in this fragment -/

theorem dedup_nodup : ∀ l : List Nat, (dedup l).Nodup
  | [] => List.nodup_nil
  | a :: as => by
    simp only [dedup]
    refine List.nodup_cons.2 ⟨?_, (dedup_nodup as).filter _⟩
    simp [List.mem_filter]

/-- The program that `weave` returns for a valid precedence. -/
def wovenProg (cfg : Config) (p : Prog) (ord : List Nat) : Prog :=
  ⟨(wFuns (weaveEnv cfg p ord) 0 p.funs).1 ++ (wFuns (weaveEnv cfg p ord) 0 p.funs).2 ++
    (wE (weaveEnv cfg p ord) [1] p.main).2, (wE (weaveEnv cfg p ord) [1] p.main).1, p.timing⟩

theorem weave_eq {cfg : Config} {p : Prog} {ord : List Nat} (h : cfg.order = .ok ord) :
    weave cfg p = .ok (wovenProg cfg p ord) := by
  simp [weave, h, wovenProg]

theorem wovenProg_nodup {cfg : Config} {p : Prog} {ord : List Nat} (hp : WFProg p) :
    ((wovenProg cfg p ord).funs.map (·.name)).Nodup := by
  have hf := wFuns_aux (weaveEnv cfg p ord) p.funs 0
  have hm := wE_aux (weaveEnv cfg p ord) [1] p.main
  have hh : AuxAt (fun _ => True)
      ((wFuns (weaveEnv cfg p ord) 0 p.funs).2 ++ (wE (weaveEnv cfg p ord) [1] p.main).2) := by
    refine AuxAt.append hf hm ?_ (fun _ _ => trivial)
    intro π ⟨k, r1, _, h1⟩ ⟨r2, h2⟩
    rw [h1] at h2
    simp at h2
  unfold wovenProg
  simp only []
  rw [List.append_assoc]
  refine names_nodup_append ?_ hh.2 ?_
  · rw [wFuns_names]; exact hp.2.1
  · intro x hx y hy he
    have hxn : x.name ∈ p.funs.map (·.name) := by
      rw [← wFuns_names (weaveEnv cfg p ord) p.funs 0]; exact List.mem_map_of_mem hx
    obtain ⟨d, hd, hdn⟩ := List.mem_map.1 hxn
    have hu := (hp.1 d hd).1
    obtain ⟨π, j, role, hn, _⟩ := hh.1 y hy
    rw [← hdn, hn] at he
    rw [he] at hu
    simp [FName.isUser] at hu

theorem wovenProg_findUser {cfg : Config} {p : Prog} {ord : List Nat} (f : String) :
    findFun (wovenProg cfg p ord) (.user f) =
      (findUser p f).map (fun x => (wFun (weaveEnv cfg p ord) x.1 x.2).1) := by
  unfold findFun wovenProg findUser
  simp only []
  rw [List.append_assoc, List.find?_append, find_wFuns]
  have hrest : List.find? (fun d => d.name == FName.user f)
      ((wFuns (weaveEnv cfg p ord) 0 p.funs).2 ++ (wE (weaveEnv cfg p ord) [1] p.main).2) = none := by
    rw [List.find?_eq_none]
    intro x hx
    have hf := wFuns_aux (weaveEnv cfg p ord) p.funs 0
    have hm := wE_aux (weaveEnv cfg p ord) [1] p.main
    rcases List.mem_append.1 hx with hx | hx
    · obtain ⟨π, j, role, hn, _⟩ := hf.1 x hx; simp [hn]
    · obtain ⟨π, j, role, hn, _⟩ := hm.1 x hx; simp [hn]
  rw [hrest]
  cases findUserAux f (indexed p.funs 0) <;> rfl

/-- `weave` gives a `Setting`, runtime conditions included. -/
theorem setting_weave {cfg : Config} {p : Prog} {ord : List Nat} (hp : WFProg p)
    (hc : WFConfig cfg) :
    Setting (refEnv cfg p ord) (weaveEnv cfg p ord) (wovenProg cfg p ord) where
  layers _ := rfl
  entries _ := rfl
  resolveW _ _ := rfl
  resolveQ f site := by
    change (wovenProg cfg p ord).resolve (.user f) site = p.resolve (.user f) site
    simp only [Prog.resolve, wovenProg_findUser, Option.isSome_map]
    have hid : (findUser p f).isSome = (findFun p (.user f)).isSome := by
      unfold findUser findFun
      suffices hh : ∀ fs i, (findUserAux f (indexed fs i)).isSome =
          (fs.find? (fun d => d.name == FName.user f)).isSome from hh p.funs 0
      intro fs
      induction fs with
      | nil => intro; rfl
      | cons d ds ih =>
        intro i
        by_cases he : d.name = .user f
        · simp [indexed, findUserAux, he]
        · simp [indexed, findUserAux, he, ih]
    rw [hid]
    rfl
  entriesNodup _ := dedup_nodup _
  layerOK o := layersAt_wf hc ord (occs p) o
  funNone f h := by
    rw [wovenProg_findUser]
    have : findUser p f = none := h
    rw [this]; rfl
  funSome f i d h := by
    have h' : findUser p f = some (i, d) := h
    obtain ⟨hmem, hname⟩ := findUserAux_mem f _ _ h'
    have hd : d ∈ p.funs := indexed_mem_snd p.funs 0 (i, d) hmem
    obtain ⟨_, hpu, hnd, hbody⟩ := hp.1 d hd
    refine ⟨hname, hpu, hnd, hbody, ?_, ?_⟩
    · rw [wovenProg_findUser, h']; rfl
    · refine inQ_of_sub (wovenProg_nodup hp) (fun x hx => ?_)
      unfold wovenProg
      exact List.mem_append_left _ (List.mem_append_right _
        (wFuns_sub (weaveEnv cfg p ord) p.funs 0 i d hmem x hx))

theorem wovenProg_main {cfg : Config} {p : Prog} {ord : List Nat} (hp : WFProg p) :
    InQ (wovenProg cfg p ord) (wE (weaveEnv cfg p ord) [1] p.main).2 :=
  inQ_of_sub (wovenProg_nodup hp) (fun x hx => by
    unfold wovenProg; exact List.mem_append_right _ hx)

end AspectWeaver.Proofs
