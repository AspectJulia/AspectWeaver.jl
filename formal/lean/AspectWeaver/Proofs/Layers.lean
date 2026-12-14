import AspectWeaver.Proofs.Simulation

/-!
# Proofs: Before and Around layers

Proofs of the statements of `AspectWeaver.Statements.Layers`.
-/

namespace AspectWeaver.Proofs

open AspectWeaver

/-! ### Weaving without layers -/

section NoLayers

set_option linter.unusedSectionVars false

variable (W : WEnv) (hW : ∀ o, W.layers o = [] ∧ W.entries o = [])
include hW

theorem callCode_nil (o : Occ) (f : NamedCall) (es : List Expr) :
    callCode W o f es = (.call (.user f.name) es f.site, []) := by
  simp [callCode, (hW o).1, (hW o).2]

mutual
theorem wE_nil (π : Pos) (e : Expr) : wE W π e = (e, []) := by
  cases e with
  | lit _ => rfl
  | var _ => rfl
  | cfEnter _ => rfl
  | cfExit _ => rfl
  | cfDepth _ => rfl
  | assign x a => simp [wE, wE_nil (π ++ [0]) a]
  | ret a => simp [wE, wE_nil (π ++ [0]) a]
  | throw a => simp [wE, wE_nil (π ++ [0]) a]
  | emit a => simp [wE, wE_nil (π ++ [0]) a]
  | seq a b => simp [wE, wE_nil (π ++ [0]) a, wE_nil (π ++ [1]) b]
  | letIn x a b => simp [wE, wE_nil (π ++ [0]) a, wE_nil (π ++ [1]) b]
  | tryCatch a x b => simp [wE, wE_nil (π ++ [0]) a, wE_nil (π ++ [1]) b]
  | tryFinally a b => simp [wE, wE_nil (π ++ [0]) a, wE_nil (π ++ [1]) b]
  | ite c a b => simp [wE, wE_nil (π ++ [0]) c, wE_nil (π ++ [1]) a, wE_nil (π ++ [2]) b]
  | intrinsic op es => simp [wE, wL_nil π 0 es]
  | proceed es =>
    cases es with
    | none => rfl
    | some es => simp [wE, wL_nil π 0 es]
  | call f es site =>
    cases f with
    | user s => simp [wE, wL_nil π 0 es, callCode_nil W hW]
    | aux _ _ _ => simp [wE, wL_nil π 0 es]

theorem wL_nil (π : Pos) (i : Nat) (es : List Expr) : wL W π i es = (es, []) := by
  cases es with
  | nil => rfl
  | cons e es => simp [wL, wE_nil (π ++ [i]) e, wL_nil π (i + 1) es]
end

theorem wFuns_nil : ∀ (i : Nat) (fs : List FunDef), wFuns W i fs = (fs, [])
  | _, [] => rfl
  | i, d :: ds => by
    simp only [wFuns, wFuns_nil (i + 1) ds, List.append_nil]
    obtain ⟨name, params, body⟩ := d
    cases name with
    | user s => simp [wFun, wE_nil W hW, (hW _).1, (hW _).2]
    | aux _ _ _ => rfl

end NoLayers

theorem weave_nil : Statements.weave_nil := by
  intro p
  have hW : ∀ o, ((weaveEnv ⟨[], []⟩ p []) : WEnv).layers o = [] ∧
      ((weaveEnv ⟨[], []⟩ p []) : WEnv).entries o = [] := by
    intro o
    simp [weaveEnv, WEnv.layers, WEnv.entries, layersAt, entryIds, cflowTable, dedup]
  have ho : (⟨[], []⟩ : Config).order = .ok [] := rfl
  simp only [weave, ho, wFuns_nil _ hW, wE_nil _ hW, List.append_nil]

/-! ### Weaving positions without layers or entries -/

/-- No layer and no control-flow entry at `o`. -/
def Bare (W : WEnv) (o : Occ) : Prop := W.layers o = [] ∧ W.entries o = []

mutual
theorem wE_bare (W : WEnv) (π : Pos) (e : Expr) (hu : e.userOK = true)
    (h : ∀ o ∈ occsE π e, Bare W o) : wE W π e = (e, []) := by
  cases e with
  | lit _ => rfl
  | var _ => rfl
  | cfEnter _ => rfl
  | cfExit _ => rfl
  | cfDepth _ => rfl
  | proceed _ => simp [Expr.userOK] at hu
  | assign x a =>
    simp only [Expr.userOK, Bool.and_eq_true] at hu
    simp [wE, wE_bare W (π ++ [0]) a hu.2 (fun o ho => h o (by simp [occsE, ho]))]
  | ret a =>
    simp only [Expr.userOK] at hu
    simp [wE, wE_bare W (π ++ [0]) a hu (fun o ho => h o (by simp [occsE, ho]))]
  | throw a =>
    simp only [Expr.userOK] at hu
    simp [wE, wE_bare W (π ++ [0]) a hu (fun o ho => h o (by simp [occsE, ho]))]
  | emit a =>
    simp only [Expr.userOK] at hu
    simp [wE, wE_bare W (π ++ [0]) a hu (fun o ho => h o (by simp [occsE, ho]))]
  | seq a b =>
    simp only [Expr.userOK, Bool.and_eq_true] at hu
    simp [wE, wE_bare W (π ++ [0]) a hu.1 (fun o ho => h o (by simp [occsE, ho])),
      wE_bare W (π ++ [1]) b hu.2 (fun o ho => h o (by simp [occsE, ho]))]
  | letIn x a b =>
    simp only [Expr.userOK, Bool.and_eq_true] at hu
    simp [wE, wE_bare W (π ++ [0]) a hu.1.2 (fun o ho => h o (by simp [occsE, ho])),
      wE_bare W (π ++ [1]) b hu.2 (fun o ho => h o (by simp [occsE, ho]))]
  | tryCatch a x b =>
    simp only [Expr.userOK, Bool.and_eq_true] at hu
    simp [wE, wE_bare W (π ++ [0]) a hu.1.2 (fun o ho => h o (by simp [occsE, ho])),
      wE_bare W (π ++ [1]) b hu.2 (fun o ho => h o (by simp [occsE, ho]))]
  | tryFinally a b =>
    simp only [Expr.userOK, Bool.and_eq_true] at hu
    simp [wE, wE_bare W (π ++ [0]) a hu.1 (fun o ho => h o (by simp [occsE, ho])),
      wE_bare W (π ++ [1]) b hu.2 (fun o ho => h o (by simp [occsE, ho]))]
  | ite c a b =>
    simp only [Expr.userOK, Bool.and_eq_true] at hu
    simp [wE, wE_bare W (π ++ [0]) c hu.1.1 (fun o ho => h o (by simp [occsE, ho])),
      wE_bare W (π ++ [1]) a hu.1.2 (fun o ho => h o (by simp [occsE, ho])),
      wE_bare W (π ++ [2]) b hu.2 (fun o ho => h o (by simp [occsE, ho]))]
  | intrinsic op es =>
    simp only [Expr.userOK] at hu
    simp [wE, wL_bare W π 0 es hu (fun o ho => h o (by simp [occsE, ho]))]
  | call f es site =>
    simp only [Expr.userOK, Bool.and_eq_true] at hu
    have hl := wL_bare W π 0 es hu.2 (fun o ho => h o (by cases f <;> simp [occsE, ho]))
    cases f with
    | user s =>
      have hb := h ⟨.call, π, s, es.length⟩ (by simp [occsE])
      simp [wE, hl, callCode, hb.1, hb.2]
    | aux _ _ _ => simp [wE, hl]

theorem wL_bare (W : WEnv) (π : Pos) (i : Nat) (es : List Expr) (hu : Expr.userOKL es = true)
    (h : ∀ o ∈ occsL π i es, Bare W o) : wL W π i es = (es, []) := by
  cases es with
  | nil => rfl
  | cons e es =>
    simp only [Expr.userOKL, Bool.and_eq_true] at hu
    simp [wL, wE_bare W (π ++ [i]) e hu.1 (fun o ho => h o (by simp [occsL, ho])),
      wL_bare W π (i + 1) es hu.2 (fun o ho => h o (by simp [occsL, ho]))]
end

theorem wFuns_bare (W : WEnv) : ∀ (fs : List FunDef) (i : Nat),
    (∀ d ∈ fs, d.name.isUser = true ∧ d.body.userOK = true) →
    (∀ o ∈ (indexed fs i).flatMap occsFun, Bare W o) → wFuns W i fs = (fs, [])
  | [], _, _, _ => rfl
  | d :: ds, i, hd, h => by
    have hrest := wFuns_bare W ds (i + 1) (fun d' h' => hd d' (List.mem_cons_of_mem _ h'))
      (fun o ho => h o (by simp only [indexed, List.flatMap_cons]; exact List.mem_append_right _ ho))
    simp only [wFuns, hrest, List.append_nil]
    obtain ⟨name, params, body⟩ := d
    obtain ⟨hn, hb⟩ := hd _ (List.mem_cons_self ..)
    cases name with
    | user s =>
      have hocc : ∀ o ∈ occsFun (i, ⟨.user s, params, body⟩), Bare W o := fun o ho =>
        h o (by simp only [indexed, List.flatMap_cons]; exact List.mem_append_left _ ho)
      have hx := hocc ⟨.exec, [0, i], s, params.length⟩ (by simp [occsFun])
      have hbody := wE_bare W [0, i, 0] body hb (fun o ho => hocc o (by simp [occsFun, ho]))
      simp [wFun, hbody, hx.1, hx.2]
    | aux _ _ _ => simp [FName.isUser] at hn

theorem weave_unmatched : Statements.weave_unmatched := by
  intro cfg p ord hp ho h
  have hb : ∀ o ∈ occs p, Bare (weaveEnv cfg p ord) o := fun o ho => h o ho
  simp only [weave, ho]
  rw [wFuns_bare _ p.funs 0 (fun d hd => ⟨(hp.1 d hd).1, (hp.1 d hd).2.2.2⟩)
      (fun o ho => hb o (List.mem_append_left _ ho)),
    wE_bare _ [1] p.main hp.2.2 (fun o ho => hb o (List.mem_append_right _ ho))]
  simp

/-! ### Reference layers -/

theorem ref_before_order : Statements.ref_before_order := by
  intro E fr σ i g ls t vs
  have key : ∀ k, runLayers E (k + 2) fr σ (⟨i, .tt, { before := some g }⟩ :: ls) t vs =
      (match runAdvice E k fr.stack σ g fr.occ [] [] vs none with
       | (.val _, σ1) => runLayers E k fr σ1 ls t vs
       | r => r) := by
    intro k
    simp only [runLayers, evalGuard, runLayer]
    rw [finish_noExit _ (adv := { before := some g }) ⟨rfl, rfl, rfl⟩]
    rcases runAdvice E k fr.stack σ g fr.occ [] [] vs none with ⟨o, s⟩
    cases o <;> rfl
  intro r hr
  dsimp only
  constructor
  · rintro ⟨n, hn⟩
    match n, hn with
    | 0, hn => simp [runLayers] at hn; subst hn; exact absurd rfl hr
    | 1, hn => simp [runLayers, evalGuard] at hn; subst hn; exact absurd rfl hr
    | k + 2, hn => exact ⟨k, by rw [key k] at hn; exact hn⟩
  · rintro ⟨k, hk⟩
    exact ⟨k + 2, by rw [key k]; exact hk⟩

set_option hygiene false in
/-- Rewrite the left copy of a sub-computation into the right one, then case on it. -/
macro "estep " t:term " from " pf:term : tactic => `(tactic| (
  rw [$pf:term]
  rcases hx : $t with ⟨o, s⟩
  cases o <;> try simp only))

set_option hygiene false in
/-- `estep` for a list result. -/
macro "lestep " t:term " from " pf:term : tactic => `(tactic| (
  rw [$pf:term]
  rcases hx : $t with ⟨vs | o, s⟩ <;> try simp only))

/-- Code without `proceed` does not read the continuation of the context. -/
theorem noProceed_indep (E : REnv) : ∀ n,
    (∀ c c' σ e, c.pos = none → c'.pos = none → c.stack = c'.stack → e.noProceed = true →
      evalR E n c σ e = evalR E n c' σ e) ∧
    (∀ c c' σ es i, c.pos = none → c'.pos = none → c.stack = c'.stack →
      Expr.noProceedL es = true → evalListR E n c σ es i = evalListR E n c' σ es i)
  | 0 => ⟨fun _ _ _ _ _ _ _ _ => rfl, fun _ _ _ _ _ _ _ _ _ => rfl⟩
  | n + 1 => by
    obtain ⟨ihE, ihL⟩ := noProceed_indep E n
    have hch : ∀ (c : Ctx) k, c.pos = none → (c.child k).pos = none := by
      intro c k h; simp [Ctx.child, h]
    refine ⟨?_, ?_⟩
    · intro c c' σ e hp hp' hs hnp
      have I := fun k σ e (h : e.noProceed = true) =>
        ihE (c.child k) (c'.child k) σ e (hch c k hp) (hch c' k hp') hs h
      cases e with
      | lit v => rfl
      | var x => rfl
      | cfEnter _ => rfl
      | cfExit _ => rfl
      | cfDepth _ => rfl
      | proceed _ => simp [Expr.noProceed] at hnp
      | assign x a =>
        simp only [Expr.noProceed] at hnp
        simp only [evalR]
        rw [I 0 σ a hnp]
      | ret a =>
        simp only [Expr.noProceed] at hnp
        simp only [evalR]
        rw [I 0 σ a hnp]
      | throw a =>
        simp only [Expr.noProceed] at hnp
        simp only [evalR]
        rw [I 0 σ a hnp]
      | emit a =>
        simp only [Expr.noProceed] at hnp
        simp only [evalR]
        rw [I 0 σ a hnp]
      | seq a b =>
        simp only [Expr.noProceed, Bool.and_eq_true] at hnp
        simp only [evalR]
        estep evalR E n (c'.child 0) σ a from I 0 σ a hnp.1
        rw [I 1 s b hnp.2]
      | letIn x a b =>
        simp only [Expr.noProceed, Bool.and_eq_true] at hnp
        simp only [evalR]
        estep evalR E n (c'.child 0) σ a from I 0 σ a hnp.1
        rw [I 1 _ b hnp.2]
      | tryCatch a x b =>
        simp only [Expr.noProceed, Bool.and_eq_true] at hnp
        simp only [evalR]
        estep evalR E n (c'.child 0) σ a from I 0 σ a hnp.1
        rw [I 1 _ b hnp.2]
      | tryFinally a b =>
        simp only [Expr.noProceed, Bool.and_eq_true] at hnp
        simp only [evalR]
        estep evalR E n (c'.child 0) σ a from I 0 σ a hnp.1
        all_goals rw [I 1 s b hnp.2]
      | ite i a b =>
        simp only [Expr.noProceed, Bool.and_eq_true] at hnp
        simp only [evalR]
        estep evalR E n (c'.child 0) σ i from I 0 σ i hnp.1.1
        rename_i v
        cases v <;> (try simp only)
        rename_i bb
        cases bb <;> (try simp only)
        · rw [I 2 s b hnp.2]
        · rw [I 1 s a hnp.1.2]
      | intrinsic op es =>
        simp only [Expr.noProceed] at hnp
        simp only [evalR]
        rw [ihL c c' σ es 0 hp hp' hs hnp]
      | call f es site =>
        simp only [Expr.noProceed] at hnp
        cases f with
        | aux _ _ _ =>
          simp only [evalR]
          rw [ihL c c' σ es 0 hp hp' hs hnp]
        | user s =>
          simp only [evalR, hp, hp']
          split
          · rfl
          lestep evalListR E n c' σ es 0 from ihL c c' σ es 0 hp hp' hs hnp
          rw [hs]
    · intro c c' σ es i hp hp' hs hnp
      cases es with
      | nil => rfl
      | cons e es =>
        simp only [Expr.noProceedL, Bool.and_eq_true] at hnp
        simp only [evalListR]
        estep evalR E n (c'.child i) σ e from ihE (c.child i) (c'.child i) σ e (hch c i hp)
          (hch c' i hp') hs hnp.1
        rw [ihL c c' s es (i + 1) hp hp' hs hnp.2]

/-- The layer has a constant guard (`l.guard = .tt`), so it always runs; with a guard that
evaluates to `false` the layer would be skipped and the lower layers would run. -/
theorem ref_around_skip : Statements.ref_around_skip := by
  intro E fr σ l g ls ls' t t' vs hgt hg hnp
  have hadv : ∀ n σ', runAdvice E n fr.stack σ' g fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs)) =
      runAdvice E n fr.stack σ' g fr.occ [] [] vs (some (⟨ls', t', fr⟩, vs)) := by
    intro n σ'
    match n with
    | 0 => rfl
    | n + 1 =>
      simp only [runAdvice, Option.isSome_some, Bool.or_true, ↓reduceIte]
      rw [(noProceed_indep E n).1 ⟨none, fr.stack, some (⟨ls, t, fr⟩, vs)⟩
          ⟨none, fr.stack, none⟩ _ _ rfl rfl rfl hnp,
        (noProceed_indep E n).1 ⟨none, fr.stack, some (⟨ls', t', fr⟩, vs)⟩
          ⟨none, fr.stack, none⟩ _ _ rfl rfl rfl hnp]
  have key : ∀ n, runLayers E n fr σ (l :: ls) t vs = runLayers E n fr σ (l :: ls') t' vs := by
    intro n
    match n with
    | 0 => rfl
    | n + 1 =>
      simp only [runLayers, hgt]
      match n with
      | 0 => rfl
      | n + 1 =>
        simp only [evalGuard]
        match n with
        | 0 => rfl
        | n + 1 => simp only [runLayer, hg, hadv]
  intro r _
  simp only [key]

theorem ref_framed_setup_first : Statements.ref_framed_setup_first := by
  intro E c σ σ1 π f es vs hpos o hfr n0 hn0
  refine ⟨?_, ?_⟩
  · simpa only [frameArgs_success hn0] using hn0
  intro r hr
  dsimp only
  have hL : ∀ k, n0 ≤ k → evalListR E k c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 = (.inl vs, σ1) := by
    intro k hk
    rw [(ref_mono_all E n0).2.1 k c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 hk (by simp [hn0]), hn0]
  constructor
  · rintro ⟨n, hn⟩
    match n, hn with
    | 0, hn => simp [evalR] at hn; subst hn; exact absurd rfl hr
    | k + 1, hn =>
      simp only [evalR, hpos] at hn
      simp only [o] at hfr
      simp only [hfr, ↓reduceIte] at hn
      rcases hx : evalListR E k c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 with ⟨vs' | out, s⟩
      · have hk : evalListR E (max k n0) c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 = evalListR E k c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 :=
          (ref_mono_all E k).2.1 _ c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 (Nat.le_max_left _ _) (by simp [hx])
        rw [hL _ (Nat.le_max_right _ _), hx] at hk
        simp only [Prod.mk.injEq, Sum.inl.injEq] at hk
        obtain ⟨rfl, rfl⟩ := hk
        simp only [hx] at hn
        exact ⟨k, hn⟩
      · simp only [hx] at hn
        by_cases ho : out = .oof
        · subst ho
          exact absurd (by rw [← hn]; exact unresolvedR_oof E k _ _ _ _) hr
        · have hk : evalListR E (max k n0) c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 = evalListR E k c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 :=
            (ref_mono_all E k).2.1 _ c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 (Nat.le_max_left _ _) (by simp [hx, ho])
          rw [hL _ (Nat.le_max_right _ _), hx] at hk
          simp at hk
  · rintro ⟨k, hk⟩
    refine ⟨max k n0 + 1, ?_⟩
    simp only [evalR, hpos]
    simp only [o] at hfr
    simp only [hfr, ↓reduceIte, hL _ (Nat.le_max_right _ _)]
    rw [(ref_mono_all E k).2.2.2.2.1 _ _ _ _ _ _ (Nat.le_max_left _ _) (by rw [hk]; exact hr), hk]

theorem ref_unframed_before_first : Statements.ref_unframed_before_first := by
  intro E c σ π f es i g ls n hp o hf hl
  dsimp only [o] at hf hl ⊢
  simp only [evalR, hp, hf, Bool.false_eq_true, ↓reduceIte]
  rw [hl]
  rw [runU_cons _ _ _ _ _ _ _ _ ⟨rfl, rfl, rfl⟩]
  rfl

theorem evalListR_lits (E : REnv) (c : Ctx) (σ : St) : ∀ (vs : List Val) (n i : Nat),
    evalListR E n c σ (vs.map .lit) i =
      if vs.length < n then (.inl vs, σ) else (.inr .oof, σ)
  | _, 0, _ => by simp [evalListR]
  | [], n + 1, _ => by simp [evalListR]
  | v :: vs, n + 1, i => by
    match n with
    | 0 => simp [evalListR, evalR]
    | k + 1 =>
      simp only [List.map_cons, evalListR, evalR]
      rw [evalListR_lits E c σ vs (k + 1) (i + 1)]
      by_cases h : vs.length < k + 1
      · simp [h]
      · have : ¬ (vs.length + 1 < k + 1 + 1) := by omega
        simp [h, this]

theorem ref_exec_proceed_rebinds : Statements.ref_exec_proceed_rebinds := by
  intro E s fr σ i d vs vs'
  have base : ∀ k, evalR E (k + 1) ⟨none, s, some (⟨[], .exec i d, fr⟩, vs)⟩ σ
      (.proceed (some (vs'.map .lit))) =
      if vs'.length < k then
        (if vs'.length = fr.occ.argc then runLayers E k fr σ [] (.exec i d) vs'
          else (.exn arityError, σ))
      else (.oof, σ) := by
    intro k
    simp only [evalR, evalListR_lits]
    by_cases h : vs'.length < k <;> simp [h]
  by_cases hlen : vs'.length = fr.occ.argc
  · simp only [hlen, ↓reduceIte]
    intro r hr
    dsimp only
    constructor
    · rintro ⟨n, hn⟩
      match n, hn with
      | 0, hn => simp [evalR] at hn; subst hn; exact absurd rfl hr
      | k + 1, hn =>
        rw [base k] at hn
        simp only [hlen, ↓reduceIte] at hn
        by_cases h : fr.occ.argc < k
        · simp only [h, ↓reduceIte] at hn
          match k, hn with
          | 0, hn => simp [runLayers] at hn; subst hn; exact absurd rfl hr
          | k + 1, hn => exact ⟨k, by simpa [runLayers] using hn⟩
        · simp only [h, ↓reduceIte] at hn
          subst hn; exact absurd rfl hr
    · rintro ⟨k, hk⟩
      refine ⟨max k fr.occ.argc + 2, ?_⟩
      rw [base, hlen]
      have : fr.occ.argc < max k fr.occ.argc + 1 := by omega
      simp only [this, ↓reduceIte, runLayers]
      rw [(ref_mono_all E k).2.2.2.1 _ _ _ _ _ (Nat.le_max_left _ _) (by rw [hk]; exact hr), hk]
  · simp only [hlen, ↓reduceIte]
    intro r hr
    dsimp only
    constructor
    · rintro ⟨n, hn⟩
      match n, hn with
      | 0, hn => simp [evalR] at hn; subst hn; exact absurd rfl hr
      | k + 1, hn =>
        rw [base k] at hn
        simp only [hlen, ↓reduceIte] at hn
        by_cases h : vs'.length < k
        · simp only [h, ↓reduceIte] at hn
          exact ⟨0, hn⟩
        · simp only [h, ↓reduceIte] at hn
          subst hn; exact absurd rfl hr
    · rintro ⟨_, hk⟩
      refine ⟨vs'.length + 2, ?_⟩
      rw [base]
      simp [hlen, hk]

/-! ### Correctness of the weave for Before and Around -/

theorem weave_correct_BA : Statements.weave_correct_BA := by
  intro cfg p ord hp hc ho _ hnc o
  have S := setting_weave (ord := ord) hp hc
  have hin := wovenProg_main (cfg := cfg) (ord := ord) hp
  have hσ : strip { St.init with globals := fun _ => none } =
      { St.init with globals := fun _ => none } := rfl
  obtain ⟨F, B⟩ := simulation S hp.2.2 hin hσ rfl
  simp only [refRun, refRunFrom, ho, wovenRun, wovenRunFrom, weave_eq ho, baseRunFrom, mainCtx]
  constructor
  · rintro ⟨n, hn⟩
    unfold toObs at hn
    split at hn
    · cases hn
    · rename_i hro
      simp only [Option.some.injEq] at hn
      subst hn
      obtain ⟨m, σ', hm, hs⟩ := F n _ rfl hro
      refine ⟨m, ?_⟩
      show toObs (eval (wovenProg cfg p ord) m _ (wE (weaveEnv cfg p ord) [1] p.main).1) = _
      rw [hm]
      simp only [toObs, hro, ↓reduceIte, hs.1, hs.2.1]
  · rintro ⟨m, hm⟩
    change toObs (eval (wovenProg cfg p ord) m _ (wE (weaveEnv cfg p ord) [1] p.main).1) = _ at hm
    unfold toObs at hm
    split at hm
    · cases hm
    · rename_i hro
      simp only [Option.some.injEq] at hm
      subst hm
      obtain ⟨n, σ', hn, hs⟩ := B m _ rfl hro
      refine ⟨n, ?_⟩
      rw [hn]
      simp only [toObs, hro, ↓reduceIte, hs.1, hs.2.1]

theorem ref_nil_equiv_base : Statements.ref_nil_equiv_base := by
  intro p hp
  have hc : WFConfig ⟨[], []⟩ :=
    ⟨fun _ h => (by cases h), fun _ _ _ h => (by simp [cflowTable] at h)⟩
  have h := weave_correct_BA ⟨[], []⟩ p [] hp hc rfl (fun _ h => by cases h) (fun _ h => by cases h)
  intro o
  rw [h o]
  simp only [wovenRun, wovenRunFrom, weave_nil p, baseRun]

end AspectWeaver.Proofs
