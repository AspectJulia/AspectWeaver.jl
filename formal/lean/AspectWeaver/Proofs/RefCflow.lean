import AspectWeaver.Proofs.Fuel
import AspectWeaver.Proofs.Balance

/-!
# The reference semantics ignores the control-flow counters

Program code and Advice code have no counter operation, and the reference semantics
reads control-flow conditions from its stack of entries, never from the counters. So
running the reference from a state with other counters gives the same outcome and the
same state up to those counters (`ref_setCf`); in particular every terminating reference
run ends with the counters it started with (`ref_cflow_pres`).
-/

namespace AspectWeaver.Proofs

open AspectWeaver

def setCf (cf : Nat → Nat) (σ : St) : St := { σ with cflow := cf }

/-- A result with its counters replaced. -/
def mapCf {α : Type} (cf : Nat → Nat) (r : α × St) : α × St := (r.1, setCf cf r.2)

def LsOK (ls : List Layer) : Prop := ∀ l ∈ ls, l.adv.WF

def TgtWF : Target → Prop
  | .call _ => True
  | .exec _ d => d.body.userOK = true

def PrOK : Option (Cont × List Val) → Prop
  | none => True
  | some (k, _) => LsOK k.rest ∧ TgtWF k.target

/-- Program functions and the layers of the reference environment are well-formed. -/
structure RefOK (E : REnv) : Prop where
  funs : ∀ f i d, findUser E.prog f = some (i, d) → d.body.userOK = true
  layers : ∀ o, LsOK (E.layers o)

theorem setCf_read (cf : Nat → Nat) (σ : St) (x : Name) : (setCf cf σ).read x = σ.read x := rfl

theorem setCf_write (cf : Nat → Nat) (σ : St) (x : Name) (v : Val) :
    (setCf cf σ).write x v = setCf cf (σ.write x v) := by
  simp only [St.write, setCf]
  split <;> rfl

theorem lsOK_tail {l : Layer} {ls : List Layer} (h : LsOK (l :: ls)) : LsOK ls :=
  fun l' h' => h l' (List.mem_cons_of_mem _ h')

theorem lsOK_filter {ls : List Layer} (p : Layer → Bool) (h : LsOK ls) : LsOK (ls.filter p) :=
  fun l hl => h l (List.mem_filter.1 hl).1

theorem lsOK_reverse {ls : List Layer} (h : LsOK ls) : LsOK ls.reverse :=
  fun l hl => h l (List.mem_reverse.1 hl)

theorem noEEL_cons {e : Expr} {es : List Expr} (h : noEEL (e :: es) = true) :
    noEE e = true ∧ noEEL es = true := by
  simpa [noEEL] using h

/-- The Advice of `adv` that runs at exit. -/
def ExitGen (adv : Advice) (g : Gen) : Prop :=
  adv.afterReturning = some g ∨ adv.afterThrowing = some g ∨ adv.after = some g

theorem exitGen_noEE {adv : Advice} (h : adv.WF) {g : Gen} (hg : ExitGen adv g) (o : Occ) :
    noEE (g.code o) = true := by
  obtain ⟨_, _, har, hat, haf⟩ := h
  rcases hg with hg | hg | hg
  · rw [hg] at har; exact noEE_of_adviceOK false _ (har o)
  · rw [hg] at hat; exact noEE_of_adviceOK false _ (hat o)
  · rw [hg] at haf; exact noEE_of_adviceOK false _ (haf o)

/-- `finish` commutes with replacing the counters when its runner does. -/
theorem finish_setCf {run : RunF} (cf : Nat → Nat) (adv : Advice)
    (hrun : ∀ g, ExitGen adv g → ∀ lead vals σ,
      run g lead vals (setCf cf σ) = mapCf cf (run g lead vals σ))
    (σ : St) (o : Outcome) :
    finish run adv (setCf cf σ) o = mapCf cf (finish run adv σ o) := by
  rcases adv with ⟨b, a, ar, at', af⟩
  rw [finish_eq, finish_eq]
  simp only []
  have e1 : fin1 run ar (setCf cf σ) o = mapCf cf (fin1 run ar σ o) := by
    unfold fin1
    cases o <;> cases ar <;> try rfl
    rename_i v g
    simp only []
    rw [hrun g (.inl rfl)]
    rcases run g [.result] [v] σ with ⟨o', s⟩
    cases o' <;> rfl
  rw [e1]
  have e2 : ∀ r : Outcome × St, fin2 run at' (mapCf cf r) = mapCf cf (fin2 run at' r) := by
    intro r
    obtain ⟨o', s⟩ := r
    unfold fin2
    cases o' <;> cases at' <;> try rfl
    rename_i v g
    simp only [mapCf]
    rw [hrun g (.inr (.inl rfl))]
    rcases run g [.exn] [v] s with ⟨o'', s'⟩
    cases o'' <;> rfl
  rw [e2]
  obtain ⟨o', s⟩ := fin2 run at' (fin1 run ar σ o)
  unfold fin3
  cases o' <;> cases af <;> try rfl
  all_goals
    rename_i g
    simp only [mapCf]
    rw [hrun g (.inr (.inr rfl))]
    rcases run g [] [] s with ⟨o'', s'⟩
    cases o'' <;> rfl

set_option hygiene false in
/-- Rewrite a sub-computation with the induction hypothesis, then case on its result. -/
macro "cstep " t:term " with " ih:term : tactic => `(tactic| (
  have hih := $ih
  rw [hih]
  clear hih
  rcases hx : $t with ⟨o, s⟩
  cases o <;> simp only [mapCf] <;> try rfl))

set_option hygiene false in
/-- `cstep` for a list result. -/
macro "lcstep " t:term " with " ih:term : tactic => `(tactic| (
  have hih := $ih
  rw [hih]
  clear hih
  rcases hx : $t with ⟨vs | o, s⟩ <;> simp only [mapCf] <;> try rfl))

theorem noEEL_frameArgs (r : NameResolution) (es : List Expr) (h : noEEL es = true) :
    noEEL (r.frameArgs es) = true := by
  cases r with
  | bound => exact h
  | missingEarly => rfl
  | missingLate =>
    induction es with
    | nil => rfl
    | cons e es ih =>
      simp only [noEEL, Bool.and_eq_true] at h
      exact Bool.and_eq_true_iff.mpr ⟨h.1, ih h.2⟩

theorem ref_setCf (E : REnv) (hE : RefOK E) : ∀ n,
    (∀ c σ e cf, PrOK c.proceed → noEE e = true →
      evalR E n c (setCf cf σ) e = mapCf cf (evalR E n c σ e)) ∧
    (∀ c σ es i cf, PrOK c.proceed → noEEL es = true →
      evalListR E n c (setCf cf σ) es i = mapCf cf (evalListR E n c σ es i)) ∧
    (∀ s σ f vs cf, callR E n s (setCf cf σ) f vs = mapCf cf (callR E n s σ f vs)) ∧
    (∀ fr σ t vs cf, TgtWF t →
      runTarget E n fr (setCf cf σ) t vs = mapCf cf (runTarget E n fr σ t vs)) ∧
    (∀ fr σ ls t vs cf, LsOK ls → TgtWF t →
      runLayers E n fr (setCf cf σ) ls t vs = mapCf cf (runLayers E n fr σ ls t vs)) ∧
    (∀ fr σ l ls t vs cf, l.adv.WF → LsOK ls → TgtWF t →
      runLayer E n fr (setCf cf σ) l ls t vs = mapCf cf (runLayer E n fr σ l ls t vs)) ∧
    (∀ c σ L f es o cf, PrOK c.proceed → noEEL es = true → LsOK L →
      runU E n c (setCf cf σ) L f es o = mapCf cf (runU E n c σ L f es o)) ∧
    (∀ s σ ls o out cf, LsOK ls →
      unresolvedR E n s (setCf cf σ) ls o out = mapCf cf (unresolvedR E n s σ ls o out)) ∧
    (∀ fr σ g vs cf, evalGuard E n fr (setCf cf σ) g vs = mapCf cf (evalGuard E n fr σ g vs)) ∧
    (∀ s σ g o lead lv vs pr cf, noEE (g.code o) = true → PrOK pr →
      runAdvice E n s (setCf cf σ) g o lead lv vs pr =
        mapCf cf (runAdvice E n s σ g o lead lv vs pr))
  | 0 => by
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> intros <;>
      simp [evalR, evalListR, callR, runTarget, runLayers, runLayer, runU, unresolvedR,
        evalGuard, runAdvice, mapCf]
  | n + 1 => by
    obtain ⟨ihE, ihL, ihC, ihT, ihLs, ihL1, ihU, ihUn, ihG, ihA⟩ := ref_setCf E hE n
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro c σ e cf hc he
      have hc0 : ∀ k, PrOK (c.child k).proceed := fun _ => hc
      cases e with
      | lit v => rfl
      | var x =>
        simp only [evalR, setCf_read]
        split <;> rfl
      | cfEnter _ => simp [noEE] at he
      | cfExit _ => simp [noEE] at he
      | cfDepth _ => simp [noEE] at he
      | assign x a =>
        simp only [noEE] at he
        simp only [evalR]
        cstep evalR E n (c.child 0) σ a with ihE (c.child 0) σ a cf (hc0 0) he
        rw [setCf_write]
      | ret a =>
        simp only [noEE] at he
        simp only [evalR]
        cstep evalR E n (c.child 0) σ a with ihE (c.child 0) σ a cf (hc0 0) he
      | throw a =>
        simp only [noEE] at he
        simp only [evalR]
        cstep evalR E n (c.child 0) σ a with ihE (c.child 0) σ a cf (hc0 0) he
      | emit a =>
        simp only [noEE] at he
        simp only [evalR]
        cstep evalR E n (c.child 0) σ a with ihE (c.child 0) σ a cf (hc0 0) he
      | seq a b =>
        simp only [noEE, Bool.and_eq_true] at he
        simp only [evalR]
        cstep evalR E n (c.child 0) σ a with ihE (c.child 0) σ a cf (hc0 0) he.1
        rw [ihE _ _ _ _ (hc0 1) he.2]
        rfl
      | letIn x a b =>
        simp only [noEE, Bool.and_eq_true] at he
        simp only [evalR]
        cstep evalR E n (c.child 0) σ a with ihE (c.child 0) σ a cf (hc0 0) he.1
        rw [show (setCf cf s).push x _ = setCf cf (s.push x _) from rfl,
          ihE _ _ _ _ (hc0 1) he.2]
        rfl
      | tryCatch a x b =>
        simp only [noEE, Bool.and_eq_true] at he
        simp only [evalR]
        cstep evalR E n (c.child 0) σ a with ihE (c.child 0) σ a cf (hc0 0) he.1
        rw [show (setCf cf s).push x _ = setCf cf (s.push x _) from rfl,
          ihE _ _ _ _ (hc0 1) he.2]
        rfl
      | tryFinally a b =>
        simp only [noEE, Bool.and_eq_true] at he
        simp only [evalR]
        rw [ihE _ _ _ _ (hc0 0) he.1]
        rcases hx : evalR E n (c.child 0) σ a with ⟨o, s⟩
        cases o <;> simp only [mapCf] <;> try rfl
        all_goals
          rw [ihE _ _ _ _ (hc0 1) he.2]
          rcases hy : evalR E n (c.child 1) s b with ⟨o', s'⟩
          cases o' <;> rfl
      | ite i a b =>
        simp only [noEE, Bool.and_eq_true] at he
        simp only [evalR]
        rw [ihE _ _ _ _ (hc0 0) he.1.1]
        rcases hx : evalR E n (c.child 0) σ i with ⟨o, s⟩
        cases o with
        | val v =>
          cases v with
          | bool bb =>
            cases bb
            · exact ihE _ _ _ _ (hc0 2) he.2
            · exact ihE _ _ _ _ (hc0 1) he.1.2
          | _ => rfl
        | _ => rfl
      | intrinsic op es =>
        simp only [noEE] at he
        simp only [evalR]
        lcstep evalListR E n c σ es 0 with ihL c σ es 0 cf hc he
        split <;> rfl
      | proceed oes =>
        cases oes with
        | none =>
          simp only [evalR]
          rcases hp : c.proceed with _ | ⟨k, vs⟩
          · rfl
          · rw [hp] at hc
            exact ihLs _ _ _ _ _ _ hc.1 hc.2
        | some es =>
          simp only [noEE] at he
          simp only [evalR]
          rcases hp : c.proceed with _ | ⟨k, vs⟩
          · rfl
          · rw [hp] at hc
            simp only []
            lcstep evalListR E n c σ es 0 with ihL c σ es 0 cf (by rw [hp]; exact hc) he
            split
            · exact ihLs _ _ _ _ _ _ hc.1 hc.2
            · rfl
      | call f es site =>
        simp only [noEE] at he
        cases f with
        | aux _ _ _ =>
          simp only [evalR]
          lcstep evalListR E n c σ es 0 with ihL c σ es 0 cf hc he
        | user s =>
          rcases hpos : c.pos with _ | π
          · simp only [evalR, hpos]
            split
            · rfl
            lcstep evalListR E n c σ es 0 with ihL c σ es 0 cf hc he
            exact ihC _ _ _ _ _
          · simp only [evalR, hpos]
            split
            · lcstep evalListR E n c σ ((E.prog.resolve (.user s) site).frameArgs es) 0 with ihL c σ _ 0 cf hc (noEEL_frameArgs (E.prog.resolve (.user s) site) es he)
              · exact ihLs _ _ _ _ _ _ (hE.layers _) trivial
              · exact ihUn _ _ _ _ _ _ (lsOK_reverse (lsOK_filter _ (hE.layers _)))
            · exact ihU _ _ _ _ _ _ _ hc he (hE.layers _)
    · intro c σ es i cf hc he
      cases es with
      | nil => rfl
      | cons e es =>
        obtain ⟨he1, he2⟩ := noEEL_cons he
        simp only [evalListR]
        rw [ihE (c.child i) _ _ _ hc he1]
        rcases hx : evalR E n (c.child i) σ e with ⟨o, s⟩
        cases o <;> simp only [mapCf] <;> try rfl
        lcstep evalListR E n c s es (i + 1) with ihL c s es (i + 1) cf hc he2
    · intro st σ f vs cf
      simp only [callR]
      rcases hf : findUser E.prog f with _ | ⟨i, d⟩
      · rfl
      · simp only []
        split
        · exact ihLs _ _ _ _ _ _ (hE.layers _) (hE.funs f i d hf)
        · rfl
    · intro fr σ t vs cf ht
      cases t with
      | call f => exact ihC _ _ _ _ _
      | exec i d =>
        simp only [runTarget]
        rw [show ({ setCf cf σ with locals := d.params.zip vs } : St) =
          setCf cf { σ with locals := d.params.zip vs } from rfl,
          ihE ⟨some [0, i, 0], fr.stack, none⟩ _ _ _ trivial (noEE_of_userOK _ ht)]
        rfl
    · intro fr σ ls t vs cf hls ht
      cases ls with
      | nil => exact ihT _ _ _ _ _ ht
      | cons l ls =>
        simp only [runLayers]
        rw [ihG]
        rcases hx : evalGuard E n fr σ l.guard vs with ⟨b | o, s⟩
        · cases b
          · exact ihLs _ _ _ _ _ _ (lsOK_tail hls) ht
          · exact ihL1 _ _ _ _ _ _ _ (hls l (List.mem_cons_self ..)) (lsOK_tail hls) ht
        · rfl
    · intro fr σ l ls t vs cf hl hls ht
      have hfin := fun σ' o' => finish_setCf (run := fun g lead vals σ'' =>
          runAdvice E n fr.stack σ'' g fr.occ lead vals vs none) cf l.adv
        (fun g hg lead vals σ'' => ihA _ _ _ _ _ _ _ _ _ (exitGen_noEE hl hg fr.occ) trivial) σ' o'
      obtain ⟨hb, ha, _, _, _⟩ := hl
      simp only [runLayer]
      cases hbe : l.adv.before with
      | none =>
        cases hae : l.adv.around with
        | none =>
          simp only []
          rw [ihLs _ _ _ _ _ _ hls ht]
          exact hfin _ _
        | some ga =>
          rw [hae] at ha
          simp only []
          rw [ihA fr.stack _ ga fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs)) cf
            (noEE_of_adviceOK true _ (ha fr.occ)) ⟨hls, ht⟩]
          exact hfin _ _
      | some gb =>
        rw [hbe] at hb
        simp only []
        rw [ihA fr.stack σ gb fr.occ [] [] vs none cf (noEE_of_adviceOK false _ (hb fr.occ)) trivial]
        rcases hx : runAdvice E n fr.stack σ gb fr.occ [] [] vs none with ⟨o, s⟩
        cases o with
        | val v =>
          cases hae : l.adv.around with
          | none =>
            simp only [mapCf]
            rw [ihLs _ _ _ _ _ _ hls ht]
            exact hfin _ _
          | some ga =>
            rw [hae] at ha
            simp only [mapCf]
            rw [ihA fr.stack _ ga fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs)) cf
            (noEE_of_adviceOK true _ (ha fr.occ)) ⟨hls, ht⟩]
            exact hfin _ _
        | _ => exact hfin _ _
    · intro c σ L f es o cf hc he hL
      cases L with
      | nil =>
        simp only [runU]
        split
        · rfl
        lcstep evalListR E n c σ es 0 with ihL c σ es 0 cf hc he
        exact ihC _ _ _ _ _
      | cons l ls =>
        have hl := hL l (List.mem_cons_self ..)
        have hfin := fun σ' o' => finish_setCf (run := fun g lead vals σ'' =>
            runAdvice E n c.stack σ'' g o lead vals [] none) cf l.adv
          (fun g hg lead vals σ'' => ihA _ _ _ _ _ _ _ _ _ (exitGen_noEE hl hg o) trivial) σ' o'
        obtain ⟨hb, _, _, _, _⟩ := hl
        simp only [runU]
        cases hbe : l.adv.before with
        | none =>
          simp only []
          rw [ihU _ _ _ _ _ _ _ hc he (lsOK_tail hL)]
          exact hfin _ _
        | some gb =>
          rw [hbe] at hb
          simp only []
          rw [ihA c.stack σ gb o [] [] [] none cf (noEE_of_adviceOK false _ (hb o)) trivial]
          rcases hx : runAdvice E n c.stack σ gb o [] [] [] none with ⟨o', s⟩
          cases o' with
          | val v =>
            simp only [mapCf]
            rw [ihU _ _ _ _ _ _ _ hc he (lsOK_tail hL)]
            exact hfin _ _
          | _ => exact hfin _ _
    · intro st σ ls o out cf hls
      cases ls with
      | nil => rfl
      | cons l ls =>
        have hl := hls l (List.mem_cons_self ..)
        simp only [unresolvedR]
        rw [finish_setCf (run := fun g lead vals σ'' =>
            runAdvice E n st σ'' g o lead vals (List.replicate o.argc .unit) none) cf l.adv
          (fun g hg lead vals σ'' => ihA _ _ _ _ _ _ _ _ _ (exitGen_noEE hl hg o) trivial) σ out]
        exact ihUn _ _ _ _ _ _ (lsOK_tail hls)
    · intro fr σ g vs cf
      cases g with
      | tt => rfl
      | ff => rfl
      | and g h =>
        simp only [evalGuard]
        rw [ihG]
        rcases hx : evalGuard E n fr σ g vs with ⟨b | o, s⟩
        · cases b
          · rfl
          · exact ihG _ _ _ _ _
        · rfl
      | or g h =>
        simp only [evalGuard]
        rw [ihG]
        rcases hx : evalGuard E n fr σ g vs with ⟨b | o, s⟩
        · cases b
          · exact ihG _ _ _ _ _
          · rfl
        · rfl
      | atom c =>
        cases c with
        | cflow _ _ => rfl
        | cflowBelow _ _ => rfl
        | args _ _ => rfl
        | test pred =>
          simp only [evalGuard]
          rw [ihC]
          rcases hx : callR E n fr.stack σ pred vs with ⟨o, s⟩
          cases o with
          | val v => cases v <;> rfl
          | _ => rfl
    · intro st σ g o lead lv vs pr cf hg hpr
      simp only [runAdvice]
      rw [show ({ setCf cf σ with locals := (lead ++ if (g.withArgs || pr.isSome) = true then
          argNames o.argc else []).zip (lv ++ if (g.withArgs || pr.isSome) = true then vs else []) } : St) =
        setCf cf { σ with locals := (lead ++ if (g.withArgs || pr.isSome) = true then
          argNames o.argc else []).zip (lv ++ if (g.withArgs || pr.isSome) = true then vs else []) } from rfl,
        ihE ⟨none, st, pr⟩ _ _ _ hpr hg]
      rfl

/-- Terminating or not, a reference run keeps the counters. -/
theorem ref_cflow_pres {E : REnv} (hE : RefOK E) {n : Nat} {c : Ctx} {σ : St} {e : Expr}
    (hc : PrOK c.proceed) (he : noEE e = true) : (evalR E n c σ e).2.cflow = σ.cflow := by
  have h := (ref_setCf E hE n).1 c σ e σ.cflow hc he
  have hσ : setCf σ.cflow σ = σ := rfl
  rw [hσ] at h
  have := congrArg (fun r => r.2.cflow) h
  simpa [mapCf, setCf] using this

end AspectWeaver.Proofs
