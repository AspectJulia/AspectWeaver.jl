import AspectWeaver.Proofs.Simulation
import AspectWeaver.Statements.Completion

/-!
# Proofs: completion Advice

Proofs of the statements of `AspectWeaver.Statements.Completion`. The `finish_*`
statements unfold `finish` step by step (`fin1`, `fin2`, `fin3`). The reference
statements use fuel monotonicity (`Proofs.Fuel`). `weave_correct_exit` is the simulation
of `Proofs.Simulation` with exit Advice (extension A).
-/

namespace AspectWeaver.Proofs

open AspectWeaver

/-! ### Exit Advice of one layer -/

theorem finish_normal : Statements.finish_normal := by
  intro run adv σ σ1 σ2 v u1 u2 gr ga har haf h1 h2
  have e1 : fin1 run adv.afterReturning σ (.val v) = (.val v, σ1) := by
    rw [har]; simp only [fin1, h1]
  rw [finish_eq, e1, fin2_ne _ _ _ (by simp), haf, fin3_some _ _ _ (by simp), h2]

theorem finish_target_throws : Statements.finish_target_throws := by
  intro run adv σ σ1 σ2 e u1 u2 gt ga hat haf h1 h2
  have e2 : fin2 run adv.afterThrowing (.exn e, σ) = (.exn e, σ1) := by
    rw [hat]; simp only [fin2, h1]
  rw [finish_eq, fin1_nv _ _ _ (by simp), e2, haf, fin3_some _ _ _ (by simp), h2]

theorem finish_ar_throws : Statements.finish_ar_throws := by
  intro run adv σ σ1 σ2 σ3 v e' u2 u3 gr gt ga har hat haf h1 h2 h3
  have e1 : fin1 run adv.afterReturning σ (.val v) = (.exn e', σ1) := by
    rw [har]; simp only [fin1, h1]
  have e2 : fin2 run adv.afterThrowing (.exn e', σ1) = (.exn e', σ2) := by
    rw [hat]; simp only [fin2, h2]
  rw [finish_eq, e1, e2, haf, fin3_some _ _ _ (by simp), h3]

theorem finish_at_throws : Statements.finish_at_throws := by
  intro run adv σ σ1 σ2 e f u2 gt ga hat haf h1 h2
  have e2 : fin2 run adv.afterThrowing (.exn e, σ) = (.exn f, σ1) := by
    rw [hat]; simp only [fin2, h1]
  rw [finish_eq, fin1_nv _ _ _ (by simp), e2, haf, fin3_some _ _ _ (by simp), h2]

theorem finish_after_throws : Statements.finish_after_throws := by
  intro run adv σ σ1 σ2 o o1 g ga haf h1 ho1 h2
  rw [finish_eq] at h1 ⊢
  simp only [fin3_none] at h1
  rw [h1, haf, fin3_some _ _ _ ho1, h2]

theorem finish_ret : Statements.finish_ret := by
  intro run adv σ v
  rw [finish_eq, fin1_nv _ _ _ (by simp), fin2_ne _ _ _ (by simp)]
  cases adv.after with
  | none => rfl
  | some ga => rw [fin3_some _ _ _ (by simp)]; rfl

/-! ### Exit paths in the reference semantics -/

theorem ref_exec_return_normal : Statements.ref_exec_return_normal := by
  intro E n fr σ σ1 i d vs v h
  rw [runTarget_exec, h]
  rfl

theorem ref_setup_failure : Statements.ref_setup_failure := by
  intro E c σ σ1 π f es out hpos o hfr hout hex r hr
  obtain ⟨n0, hn0⟩ := hex
  dsimp only
  have hL : ∀ k, n0 ≤ k → evalListR E k c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 = (.inr out, σ1) := by
    intro k hk
    rw [(ref_mono_all E n0).2.1 k c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 hk (by simp [hn0, hout]), hn0]
  constructor
  · rintro ⟨n, hn⟩
    match n, hn with
    | 0, hn => simp [evalR] at hn; subst hn; exact absurd rfl hr
    | k + 1, hn =>
      simp only [evalR, hpos] at hn
      simp only [o] at hfr
      simp only [hfr, ↓reduceIte] at hn
      rcases hx : evalListR E k c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 with ⟨vs' | out', s⟩
      · have hk : evalListR E (max k n0) c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 = evalListR E k c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 :=
          (ref_mono_all E k).2.1 _ c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 (Nat.le_max_left _ _) (by simp [hx])
        rw [hL _ (Nat.le_max_right _ _), hx] at hk
        simp at hk
      · simp only [hx] at hn
        by_cases ho : out' = .oof
        · subst ho
          exact absurd (by rw [← hn]; exact unresolvedR_oof E k _ _ _ _) hr
        · have hk : evalListR E (max k n0) c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 = evalListR E k c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 :=
            (ref_mono_all E k).2.1 _ c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 (Nat.le_max_left _ _) (by simp [hx, ho])
          rw [hL _ (Nat.le_max_right _ _), hx] at hk
          simp only [Prod.mk.injEq, Sum.inr.injEq] at hk
          obtain ⟨rfl, rfl⟩ := hk
          exact ⟨k, hn⟩
  · rintro ⟨k, hk⟩
    refine ⟨max k n0 + 1, ?_⟩
    simp only [evalR, hpos]
    simp only [o] at hfr
    simp only [hfr, ↓reduceIte, hL _ (Nat.le_max_right _ _)]
    rw [(ref_mono_all E k).2.2.2.2.2.2.2.1 _ _ _ _ _ _ (Nat.le_max_left _ _)
      (by rw [hk]; exact hr), hk]

theorem ref_exit_inner_first : Statements.ref_exit_inner_first := by
  intro E fr σ l ls t vs hb ha
  have hL1 : ∀ k σ1, runLayer E (k + 1) fr σ1 l ls t vs =
      finish (fun g lead vals σ' => runAdvice E k fr.stack σ' g fr.occ lead vals vs none) l.adv
        (runLayers E k fr σ1 ls t vs).2 (runLayers E k fr σ1 ls t vs).1 := by
    intro k σ1
    simp only [runLayer, hb, ha]
  have hrun : ∀ k k', k ≤ k' → ∀ g lead vals σ',
      (runAdvice E k fr.stack σ' g fr.occ lead vals vs none).1 ≠ .oof →
      runAdvice E k' fr.stack σ' g fr.occ lead vals vs none =
        runAdvice E k fr.stack σ' g fr.occ lead vals vs none :=
    fun k k' hk g lead vals σ' h =>
      (ref_mono_all E k).2.2.2.2.2.2.2.2.2 k' _ _ _ _ _ _ _ _ hk h
  intro r hr
  constructor
  · rintro ⟨n, hn⟩
    match n, hn with
    | 0, hn => simp [runLayers] at hn; subst hn; exact absurd rfl hr
    | 1, hn => simp [runLayers, evalGuard] at hn; subst hn; exact absurd rfl hr
    | k + 2, hn =>
      refine ⟨k + 1, ?_⟩
      simp only [runLayers] at hn
      show (match evalGuard E (k + 1) fr σ l.guard vs with
        | (.inl true, σ1) =>
          let r := runLayers E (k + 1) fr σ1 ls t vs
          finish (fun g lead vals σ' => runAdvice E (k + 1) fr.stack σ' g fr.occ lead vals vs none)
            l.adv r.2 r.1
        | (.inl false, σ1) => runLayers E (k + 1) fr σ1 ls t vs
        | (.inr o, σ1) => (o, σ1)) = r
      rcases hg : evalGuard E (k + 1) fr σ l.guard vs with ⟨b | o, σ1⟩
      · rw [hg] at hn
        cases b
        · exact hn
        · simp only [] at hn ⊢
          rw [hL1] at hn
          obtain ⟨ho, he⟩ := finish_mono (hrun k (k + 1) (by omega)) l.adv _ _
            (by rw [hn]; exact hr)
          rw [(ref_mono_all E k).2.2.2.2.1 (k + 1) fr σ1 ls t vs (by omega) ho, he]
          exact hn
      · rw [hg] at hn
        exact hn
  · rintro ⟨n, hn⟩
    refine ⟨n + 2, ?_⟩
    simp only [] at hn
    rcases hg : evalGuard E n fr σ l.guard vs with ⟨b | o, σ1⟩
    · have hg' : evalGuard E (n + 1) fr σ l.guard vs = (.inl b, σ1) := by
        rw [(ref_mono_all E n).2.2.2.2.2.2.2.2.1 _ _ _ _ _ (by omega) (by rw [hg]; simp), hg]
      simp only [runLayers, hg']
      rw [hg] at hn
      cases b
      · simp only [] at hn ⊢
        rw [(ref_mono_all E n).2.2.2.2.1 _ _ _ _ _ _ (by omega) (by rw [hn]; exact hr), hn]
      · simp only [] at hn ⊢
        rw [hL1]
        exact hn
    · rw [hg] at hn
      simp only [] at hn
      subst hn
      have ho : o ≠ .oof := hr
      have hg' : evalGuard E (n + 1) fr σ l.guard vs = (.inr o, σ1) := by
        rw [(ref_mono_all E n).2.2.2.2.2.2.2.2.1 _ _ _ _ _ (by omega)
          (by rw [hg]; simpa using ho), hg]
      simp only [runLayers, hg']

/-! ### The caller's locals after a call -/

open AspectWeaver.Statements

private theorem prefix_of_eval (E : REnv) (c : Ctx) : ∀ n σ es i a t,
    evalListR E n c σ es i = (a, t) → a ≠ .inr .oof →
    OperandPrefix E c n σ es i (operandCount E c n σ es i) a t
  | 0, _, _, _, _, _, h, ht => by
    simp only [evalListR, Prod.mk.injEq] at h; exact (ht h.1.symm).elim
  | n+1, σ, [], i, a, t, h, _ => by
    cases h; exact .nil
  | n+1, σ, e :: es, i, a, t, h, ht => by
    simp only [evalListR] at h
    rcases he : evalR E n (c.child i) σ e with ⟨v | v | v | _, s⟩ <;>
      simp only [he] at h <;> simp only [operandCount, he]
    · rcases hs : evalListR E n c s es (i+1) with ⟨vs | out, sf⟩ <;>
        rw [hs] at h <;> cases h
      · exact .cons he (prefix_of_eval E c _ _ _ _ _ _ hs (by simp))
      · exact .cons he (prefix_of_eval E c _ _ _ _ _ _ hs ht)
    · cases h; exact .exn he
    · cases h; exact .ret he
    · cases h; exact (ht rfl).elim

private theorem reached_locals {E : REnv} {c σ es n a s final}
    (h : evalListR E n c σ es 0 = (a, s)) (ht : a ≠ .inr .oof) (hl : final = s.locals) :
    CallerLocalsAt E c es σ.locals final (some (n, σ)) := by
  simp only [CallerLocalsAt, h]
  exact ⟨True.intro, prefix_of_eval E c _ _ _ _ _ _ h ht, hl⟩

private theorem runU_locals (E : REnv) : ∀ n c σ L f es o (r : Outcome × St),
    runU E n c σ L f es o = r → r.1 ≠ .oof →
    CallerLocalsAt E c es σ.locals r.2.locals (unframedOperandStart E c f o n σ L)
  | 0, _, _, _, _, _, _, r, h, hr => by simp [runU] at h; subst h; exact absurd rfl hr
  | n+1, c, σ, [], f, es, o, r, h, hr => by
    simp only [runU] at h
    simp only [unframedOperandStart, resolvedOperandStart]
    split at h
    · rename_i he
      simp only [he, ↓reduceIte, CallerLocalsAt, ← h]
    · rename_i he
      simp only [he, ↓reduceIte]
      rcases hx : evalListR E n c σ es 0 with ⟨vs | out, s⟩ <;> rw [hx] at h
      · apply reached_locals hx (by simp)
        rw [← h]; exact (ref_restore E n).1 _ _ _ _
      · subst h; exact reached_locals hx (by simpa using hr) rfl
  | n+1, c, σ, l :: ls, f, es, o, r, h, hr => by
    rw [runU_cons_fin] at h
    have hrun : ∀ g lead vals σ', (runAdvice E n c.stack σ' g o lead vals [] none).2.locals =
        σ'.locals := fun g lead vals σ' => (ref_restore E n).2.2.2.2.1 _ _ _ _ _ _ _ _
    rcases hu : uStep E n c σ l ls f es o with ⟨ou, su⟩
    rw [hu] at h
    have hl : r.2.locals = su.locals := by rw [← h]; exact finish_locals hrun _ _ _
    have ht : ou ≠ .oof := by
      intro h0; subst h0; rw [finish_oof] at h; subst h; exact hr rfl
    rw [hl]
    unfold uStep at hu
    cases hb : l.adv.before with
    | none =>
      simp only [hb] at hu
      simpa only [unframedOperandStart, hb] using runU_locals E n c σ ls f es o _ hu ht
    | some g =>
      rcases ha : runAdvice E n c.stack σ g o [] [] [] none with ⟨oa, sa⟩
      have hlA := hrun g [] [] σ
      rw [ha] at hlA
      cases oa <;> simp only [hb, ha] at hu <;> simp only [unframedOperandStart, hb, ha]
      · rw [← hlA]; exact runU_locals E n c sa ls f es o _ hu ht
      all_goals cases hu; exact hlA

/-- Appending a pure name-resolution failure preserves the state left by the
actual operands, including the prefix up to an abrupt exit. -/
theorem lateFailure_prefix (E : REnv) (c : Ctx) : ∀ n (σ : St) es i,
    let full := evalListR E n c σ (es ++ [.throw (.lit undefError)]) i
    let args := evalListR E n c σ es i
    full.1 ≠ .inr .oof → args.2 = full.2 ∧ args.1 ≠ .inr .oof
  | 0, _, _, _ => by simp [evalListR]
  | n+1, σ, [], i => by
    cases n with
    | zero => simp [evalListR, evalR]
    | succ n => cases n <;> simp [evalListR, evalR]
  | n+1, σ, e :: es, i => by
    simp only [List.cons_append, evalListR]
    rcases he : evalR E n (c.child i) σ e with ⟨v | v | v | _, s⟩ <;> try simp
    have ih := lateFailure_prefix E c n s es (i+1)
    rcases hf : evalListR E n c s (es ++ [.throw (.lit undefError)]) (i+1) with ⟨vs | out, sf⟩ <;>
      rcases ha : evalListR E n c s es (i+1) with ⟨ws | o, sa⟩ <;>
      simpa [hf, ha] using ih

private theorem framed_locals {E : REnv} {n c σ es a s final} {f : NamedCall}
    (h : evalListR E n c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 = (a, s))
    (ht : a ≠ .inr .oof) (hl : final = s.locals) :
    CallerLocalsAt E c es σ.locals final (resolvedOperandStart E n σ f) := by
  cases he : E.prog.resolve (.user f.name) f.site with
  | bound =>
    simp only [he, NameResolution.frameArgs] at h
    exact (by simpa [resolvedOperandStart, he] using reached_locals h ht hl)
  | missingEarly =>
    simp only [he, NameResolution.frameArgs] at h
    have hx : (evalListR E n c σ [.throw (.lit undefError)] 0).2 = σ := by
      cases n with
      | zero => rfl
      | succ n => cases n with
        | zero => rfl
        | succ n => cases n <;> rfl
    rw [h] at hx
    simpa [resolvedOperandStart, he, CallerLocalsAt] using hl.trans (congrArg St.locals hx)
  | missingLate =>
    simp only [he, NameResolution.frameArgs] at h
    have hp := lateFailure_prefix E c n σ es 0
    rw [h] at hp
    obtain ⟨hs, hb⟩ := hp ht
    have eq : evalListR E n c σ es 0 = ((evalListR E n c σ es 0).1, s) := Prod.ext rfl hs
    have ha := reached_locals eq hb hl
    simpa [resolvedOperandStart, he] using ha

theorem ref_call_caller_locals : Statements.ref_call_caller_locals := by
  intro E n c σ σ' f es o h ho
  match n, h with
  | 0, h => cases h; exact (ho rfl).elim
  | k + 1, h =>
    simp only [evalR] at h
    cases hp : c.pos with
    | none =>
      simp only [hp] at h
      exact (by simpa [callOperandStart, hp, unframedOperandStart] using
        runU_locals E (k + 1) c σ [] f es ⟨.call, [], f, es.length⟩ (o, σ') h ho)
    | some π =>
      simp only [hp] at h
      simp only [callOperandStart, hp]
      split at h
      · rename_i hf
        simp only [hf, ↓reduceIte]
        rcases hx : evalListR E k c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 with ⟨vs | out, s⟩ <;>
          simp only [hx] at h
        · apply framed_locals hx (by simp)
          rw [← (ref_restore E k).2.2.1 _ s _ _ vs, h]
        · have ht : out ≠ .oof := by
            rintro rfl
            have hh := unresolvedR_oof E k c.stack s
              (((E.layers ⟨.call, π, f, es.length⟩).filter (·.guard.isTT)).reverse)
              ⟨.call, π, f, es.length⟩
            rw [h] at hh
            exact ho hh
          apply framed_locals hx (by simpa using ht)
          rw [← (ref_restore E k).2.2.2.2.2.1 c.stack s _ _ out, h]
      · rename_i hf
        simp only [hf]
        exact runU_locals E k c σ _ f es _ (o, σ') h ho

/-! ### Correctness of the weave with exit Advice -/

theorem weave_correct_exit : Statements.weave_correct_exit := by
  intro cfg p ord hp hc ho hnc o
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

end AspectWeaver.Proofs
