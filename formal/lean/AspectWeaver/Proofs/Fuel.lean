import AspectWeaver.Statements.Layers

namespace AspectWeaver.Proofs

open AspectWeaver

set_option hygiene false in
/-- Case on the result of the sub-computation `t` at the smaller fuel: out of fuel
contradicts `h`; otherwise rewrite the larger-fuel copy by `ih`. -/
macro "fstep " t:term " with " ih:term : tactic => `(tactic| (
  have hih := $ih
  rcases hx : $t with ⟨o, s⟩
  cases o <;> simp only [hx] at h ⊢ <;>
    first
    | (exact absurd rfl h)
    | (rw [hih (by simp [hx]), hx]; try simp only)
  all_goals try clear hih))

set_option hygiene false in
/-- `fstep` for a list result. -/
macro "lstep " t:term " with " ih:term : tactic => `(tactic| (
  have hih := $ih
  rcases hx : $t with ⟨vs | o, s⟩ <;> (try cases o) <;> simp only [hx] at h ⊢ <;>
    first
    | (exact absurd rfl h)
    | (exact absurd (unresolvedR_oof _ _ _ _ _ _) h)
    | (rw [hih (by simp [hx]), hx]; try simp only)
  all_goals try clear hih))

theorem base_mono_all (p : Prog) : ∀ n,
    (∀ m σ e, n ≤ m → (eval p n σ e).1 ≠ .oof → eval p m σ e = eval p n σ e) ∧
    (∀ m σ es, n ≤ m → (evalList p n σ es).1 ≠ .inr .oof →
      evalList p m σ es = evalList p n σ es) ∧
    (∀ m σ f vs, n ≤ m → (callFun p n σ f vs).1 ≠ .oof →
      callFun p m σ f vs = callFun p n σ f vs)
  | 0 => by
    refine ⟨?_, ?_, ?_⟩ <;> intros <;> simp_all [eval, evalList, callFun]
  | n + 1 => by
    obtain ⟨ihE, ihL, ihC⟩ := base_mono_all p n
    refine ⟨?_, ?_, ?_⟩
    · intro m σ e hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      cases e with
      | lit v => rfl
      | var x => rfl
      | proceed _ => rfl
      | cfEnter _ => rfl
      | cfExit _ => rfl
      | cfDepth _ => rfl
      | assign x a =>
        simp only [eval] at h ⊢
        fstep eval p n σ a with ihE m σ a hm
      | ret a =>
        simp only [eval] at h ⊢
        fstep eval p n σ a with ihE m σ a hm
      | throw a =>
        simp only [eval] at h ⊢
        fstep eval p n σ a with ihE m σ a hm
      | emit a =>
        simp only [eval] at h ⊢
        fstep eval p n σ a with ihE m σ a hm
      | seq a b =>
        simp only [eval] at h ⊢
        fstep eval p n σ a with ihE m σ a hm
        rw [ihE m _ _ hm h]
      | letIn x a b =>
        simp only [eval] at h ⊢
        fstep eval p n σ a with ihE m σ a hm
        rw [ihE m _ _ hm h]
      | tryCatch a x b =>
        simp only [eval] at h ⊢
        fstep eval p n σ a with ihE m σ a hm
        rw [ihE m _ _ hm h]
      | tryFinally a b =>
        simp only [eval] at h ⊢
        fstep eval p n σ a with ihE m σ a hm
        all_goals
          fstep eval p n s b with ihE m s b hm
      | ite c a b =>
        simp only [eval] at h ⊢
        fstep eval p n σ c with ihE m σ c hm
        all_goals first
          | rfl
          | (rename_i v; cases v <;> (try simp only at h ⊢) <;> try (rename_i bb; cases bb <;>
              (try simp only at h ⊢) <;> rw [ihE m _ _ hm h]))
      | intrinsic op es =>
        simp only [eval] at h ⊢
        lstep evalList p n σ es with ihL m σ es hm
      | call f es site =>
        simp only [eval] at h ⊢
        split <;> rename_i hx <;> simp only [hx, ↓reduceIte] at h
        · exact ihC m _ _ _ hm h
        lstep evalList p n σ es with ihL m σ es hm
        rw [ihC m _ _ _ hm h]
    · intro m σ es hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      cases es with
      | nil => rfl
      | cons e es =>
        simp only [evalList] at h ⊢
        fstep eval p n σ e with ihE m σ e hm
        lstep evalList p n s es with ihL m s es hm
    · intro m σ f vs hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      simp only [callFun] at h ⊢
      split
      · rfl
      · rename_i d _
        split
        · have h' : (eval p n { σ with locals := d.params.zip vs } d.body).1 ≠ .oof := by
            intro h'
            simp_all
          rw [ihE m _ _ hm h']
        · rfl

theorem base_fuel_mono : Statements.base_fuel_mono :=
  fun p n m σ e hle h => (base_mono_all p n).1 m σ e hle h

end AspectWeaver.Proofs

namespace AspectWeaver.Proofs

open AspectWeaver

/-! ### Reference semantics -/

theorem finish_oof (run : Gen → List Name → List Val → St → Outcome × St) (adv : Advice)
    (σ : St) : finish run adv σ .oof = (.oof, σ) := by
  unfold finish
  cases adv.afterReturning <;> cases adv.afterThrowing <;> cases adv.after <;> rfl

abbrev RunF := Gen → List Name → List Val → St → Outcome × St

def fin1 (run : RunF) (ar : Option Gen) (σ : St) (o : Outcome) : Outcome × St :=
  match o, ar with
  | .val v, some g =>
    match run g [.result] [v] σ with
    | (.val _, σ') => (.val v, σ')
    | r => r
  | o, _ => (o, σ)

def fin2 (run : RunF) (at' : Option Gen) (r1 : Outcome × St) : Outcome × St :=
  match r1.1, at' with
  | .exn e, some g =>
    match run g [.exn] [e] r1.2 with
    | (.val _, σ') => (.exn e, σ')
    | r => r
  | o, _ => (o, r1.2)

def fin3 (run : RunF) (af : Option Gen) (r2 : Outcome × St) : Outcome × St :=
  match r2.1, af with
  | .oof, _ => r2
  | o, some g =>
    match run g [] [] r2.2 with
    | (.val _, σ') => (o, σ')
    | r => r
  | _, none => r2

theorem finish_eq (run : RunF) (adv : Advice) (σ : St) (o : Outcome) :
    finish run adv σ o =
      fin3 run adv.after (fin2 run adv.afterThrowing (fin1 run adv.afterReturning σ o)) := rfl

theorem fin1_mono {run run' : RunF}
    (hrun : ∀ g lead vals σ, (run g lead vals σ).1 ≠ .oof → run' g lead vals σ = run g lead vals σ)
    (ar : Option Gen) (σ : St) (o : Outcome) (h : (fin1 run ar σ o).1 ≠ .oof) :
    o ≠ .oof ∧ fin1 run' ar σ o = fin1 run ar σ o := by
  cases o <;> cases ar <;> simp only [fin1] at h ⊢
  all_goals first
    | (exact absurd rfl h)
    | (exact ⟨by simp, trivial⟩)
    | (refine ⟨by simp, ?_⟩
       rename_i v g
       rcases hx : run g [.result] [v] σ with ⟨o, s⟩
       cases o <;> simp only [hx] at h ⊢ <;>
         first | exact absurd rfl h | rw [hrun g [.result] [v] σ (by simp [hx]), hx])

theorem fin2_mono {run run' : RunF}
    (hrun : ∀ g lead vals σ, (run g lead vals σ).1 ≠ .oof → run' g lead vals σ = run g lead vals σ)
    (at' : Option Gen) (r : Outcome × St) (h : (fin2 run at' r).1 ≠ .oof) :
    r.1 ≠ .oof ∧ fin2 run' at' r = fin2 run at' r := by
  obtain ⟨o, σ⟩ := r
  cases o <;> cases at' <;> simp only [fin2] at h ⊢
  all_goals first
    | (exact absurd rfl h)
    | (exact ⟨by simp, trivial⟩)
    | (refine ⟨by simp, ?_⟩
       rename_i v g
       rcases hx : run g [.exn] [v] σ with ⟨o, s⟩
       cases o <;> simp only [hx] at h ⊢ <;>
         first | exact absurd rfl h | rw [hrun g [.exn] [v] σ (by simp [hx]), hx])

theorem fin3_mono {run run' : RunF}
    (hrun : ∀ g lead vals σ, (run g lead vals σ).1 ≠ .oof → run' g lead vals σ = run g lead vals σ)
    (af : Option Gen) (r : Outcome × St) (h : (fin3 run af r).1 ≠ .oof) :
    r.1 ≠ .oof ∧ fin3 run' af r = fin3 run af r := by
  obtain ⟨o, σ⟩ := r
  cases o <;> cases af <;> simp only [fin3] at h ⊢
  all_goals first
    | (exact absurd rfl h)
    | (exact ⟨by simp, trivial⟩)
    | (refine ⟨by simp, ?_⟩
       rename_i g
       rcases hx : run g [] [] σ with ⟨o, s⟩
       cases o <;> simp only [hx] at h ⊢ <;>
         first | exact absurd rfl h | rw [hrun g [] [] σ (by simp [hx]), hx])

theorem finish_mono {run run' : RunF}
    (hrun : ∀ g lead vals σ, (run g lead vals σ).1 ≠ .oof → run' g lead vals σ = run g lead vals σ)
    (adv : Advice) (σ : St) (o : Outcome) (h : (finish run adv σ o).1 ≠ .oof) :
    o ≠ .oof ∧ finish run' adv σ o = finish run adv σ o := by
  simp only [finish_eq] at h ⊢
  obtain ⟨h3, e3⟩ := fin3_mono hrun _ _ h
  obtain ⟨h2, e2⟩ := fin2_mono hrun _ _ h3
  obtain ⟨h1, e1⟩ := fin1_mono hrun _ _ _ h2
  exact ⟨h1, by rw [e1, e2, e3]⟩

theorem unresolvedR_oof (E : REnv) : ∀ n s σ ls o,
    (unresolvedR E n s σ ls o .oof).1 = .oof
  | 0, _, _, _, _ => rfl
  | _ + 1, _, _, [], _ => rfl
  | n + 1, s, σ, l :: ls, o => by
    simp only [unresolvedR, finish_oof]
    exact unresolvedR_oof E n s _ ls o

theorem ref_mono_all (E : REnv) : ∀ n,
    (∀ m c σ e, n ≤ m → (evalR E n c σ e).1 ≠ .oof → evalR E m c σ e = evalR E n c σ e) ∧
    (∀ m c σ es i, n ≤ m → (evalListR E n c σ es i).1 ≠ .inr .oof →
      evalListR E m c σ es i = evalListR E n c σ es i) ∧
    (∀ m s σ f vs, n ≤ m → (callR E n s σ f vs).1 ≠ .oof →
      callR E m s σ f vs = callR E n s σ f vs) ∧
    (∀ m fr σ t vs, n ≤ m → (runTarget E n fr σ t vs).1 ≠ .oof →
      runTarget E m fr σ t vs = runTarget E n fr σ t vs) ∧
    (∀ m fr σ ls t vs, n ≤ m → (runLayers E n fr σ ls t vs).1 ≠ .oof →
      runLayers E m fr σ ls t vs = runLayers E n fr σ ls t vs) ∧
    (∀ m fr σ l ls t vs, n ≤ m → (runLayer E n fr σ l ls t vs).1 ≠ .oof →
      runLayer E m fr σ l ls t vs = runLayer E n fr σ l ls t vs) ∧
    (∀ m c σ L f es o, n ≤ m → (runU E n c σ L f es o).1 ≠ .oof →
      runU E m c σ L f es o = runU E n c σ L f es o) ∧
    (∀ m s σ ls o out, n ≤ m → (unresolvedR E n s σ ls o out).1 ≠ .oof →
      unresolvedR E m s σ ls o out = unresolvedR E n s σ ls o out) ∧
    (∀ m fr σ g vs, n ≤ m → (evalGuard E n fr σ g vs).1 ≠ .inr .oof →
      evalGuard E m fr σ g vs = evalGuard E n fr σ g vs) ∧
    (∀ m s σ g o lead lv vs pr, n ≤ m → (runAdvice E n s σ g o lead lv vs pr).1 ≠ .oof →
      runAdvice E m s σ g o lead lv vs pr = runAdvice E n s σ g o lead lv vs pr)
  | 0 => by
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> intros <;>
      simp_all [evalR, evalListR, callR, runTarget, runLayers, runLayer, runU, unresolvedR,
        evalGuard, runAdvice]
  | n + 1 => by
    obtain ⟨ihE, ihL, ihC, ihT, ihLs, ihL1, ihU, ihUn, ihG, ihA⟩ := ref_mono_all E n
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro m c σ e hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      cases e with
      | lit v => rfl
      | var x => rfl
      | cfEnter _ => rfl
      | cfExit _ => rfl
      | cfDepth _ => rfl
      | assign x a =>
        simp only [evalR] at h ⊢
        fstep evalR E n (c.child 0) σ a with ihE m (c.child 0) σ a hm
      | ret a =>
        simp only [evalR] at h ⊢
        fstep evalR E n (c.child 0) σ a with ihE m (c.child 0) σ a hm
      | throw a =>
        simp only [evalR] at h ⊢
        fstep evalR E n (c.child 0) σ a with ihE m (c.child 0) σ a hm
      | emit a =>
        simp only [evalR] at h ⊢
        fstep evalR E n (c.child 0) σ a with ihE m (c.child 0) σ a hm
      | seq a b =>
        simp only [evalR] at h ⊢
        fstep evalR E n (c.child 0) σ a with ihE m (c.child 0) σ a hm
        rw [ihE m _ _ _ hm h]
      | letIn x a b =>
        simp only [evalR] at h ⊢
        fstep evalR E n (c.child 0) σ a with ihE m (c.child 0) σ a hm
        rw [ihE m _ _ _ hm h]
      | tryCatch a x b =>
        simp only [evalR] at h ⊢
        fstep evalR E n (c.child 0) σ a with ihE m (c.child 0) σ a hm
        rw [ihE m _ _ _ hm h]
      | tryFinally a b =>
        simp only [evalR] at h ⊢
        fstep evalR E n (c.child 0) σ a with ihE m (c.child 0) σ a hm
        all_goals
          fstep evalR E n (c.child 1) s b with ihE m (c.child 1) s b hm
      | ite i a b =>
        simp only [evalR] at h ⊢
        fstep evalR E n (c.child 0) σ i with ihE m (c.child 0) σ i hm
        all_goals first
          | rfl
          | (rename_i v; cases v <;> (try simp only at h ⊢) <;> try (rename_i bb; cases bb <;>
              (try simp only at h ⊢) <;> rw [ihE m _ _ _ hm h]))
      | intrinsic op es =>
        simp only [evalR] at h ⊢
        lstep evalListR E n c σ es 0 with ihL m c σ es 0 hm
      | proceed es =>
        cases es with
        | none =>
          simp only [evalR] at h ⊢
          rcases hp : c.proceed with _ | ⟨k, vs⟩ <;> simp only [hp] at h ⊢
          rw [ihLs m _ _ _ _ _ hm h]
        | some es =>
          simp only [evalR] at h ⊢
          rcases hp : c.proceed with _ | ⟨k, vs⟩ <;> simp only [hp] at h ⊢
          lstep evalListR E n c σ es 0 with ihL m c σ es 0 hm
          split
          · rename_i hlen
            simp only [hlen, ↓reduceIte] at h
            rw [ihLs m _ _ _ _ _ hm h]
          · rfl
      | call f es site =>
        cases f with
        | aux _ _ _ =>
          simp only [evalR] at h ⊢
          lstep evalListR E n c σ es 0 with ihL m c σ es 0 hm
        | user s =>
          rcases hp : c.pos with _ | π
          · simp only [evalR, hp] at h ⊢
            split <;> rename_i hx <;> simp only [hx, ↓reduceIte] at h
            · rfl
            lstep evalListR E n c σ es 0 with ihL m c σ es 0 hm
            rw [ihC m _ _ _ _ hm h]
          · simp only [evalR, hp] at h ⊢
            split
            · rename_i hfr
              simp only [hfr, ↓reduceIte] at h
              lstep evalListR E n c σ ((E.prog.resolve (.user s) site).frameArgs es) 0 with ihL m c σ ((E.prog.resolve (.user s) site).frameArgs es) 0 hm
              · rw [ihLs m _ _ _ _ _ hm h]
              all_goals rw [ihUn m _ _ _ _ _ hm h]
            · rename_i hfr
              simp only [hfr] at h
              rw [ihU m _ _ _ _ _ _ hm h]
    · intro m c σ es i hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      cases es with
      | nil => rfl
      | cons e es =>
        simp only [evalListR] at h ⊢
        fstep evalR E n (c.child i) σ e with ihE m (c.child i) σ e hm
        lstep evalListR E n c s es (i + 1) with ihL m c s es (i + 1) hm
    · intro m st σ f vs hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      simp only [callR] at h ⊢
      rcases hf : findUser E.prog f with _ | ⟨i, d⟩ <;> simp only [hf] at h ⊢
      by_cases hlen : d.params.length = vs.length
      · simp only [hlen, ↓reduceIte] at h ⊢
        rw [ihLs m _ _ _ _ _ hm h]
      · simp only [hlen, ↓reduceIte]
    · intro m fr σ t vs hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      cases t with
      | call f =>
        simp only [runTarget] at h ⊢
        rw [ihC m _ _ _ _ hm h]
      | exec i d =>
        simp only [runTarget] at h ⊢
        have h' : (evalR E n ⟨some [0, i, 0], fr.stack, none⟩
            { σ with locals := d.params.zip vs } d.body).1 ≠ .oof := by
          intro h'
          simp_all
        rw [ihE m _ _ _ hm h']
    · intro m fr σ ls t vs hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      cases ls with
      | nil =>
        simp only [runLayers] at h ⊢
        rw [ihT m _ _ _ _ hm h]
      | cons l ls =>
        simp only [runLayers] at h ⊢
        have hih := ihG m fr σ l.guard vs hm
        rcases hx : evalGuard E n fr σ l.guard vs with ⟨b | o, s⟩
        · cases b <;> simp only [hx] at h ⊢ <;> rw [hih (by simp [hx]), hx] <;> simp only
          · rw [ihLs m _ _ _ _ _ hm h]
          · rw [ihL1 m _ _ _ _ _ _ hm h]
        · simp only [hx] at h ⊢
          cases o <;> first | exact absurd rfl h | rw [hih (by simp [hx]), hx]
    · intro m fr σ l ls t vs hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      simp only [runLayer] at h ⊢
      have hfin := fun σ' o' (hh : (finish (fun g lead vals σ' =>
          runAdvice E n fr.stack σ' g fr.occ lead vals vs none) l.adv σ' o').1 ≠ .oof) =>
        finish_mono
          (run' := fun g lead vals σ' => runAdvice E m fr.stack σ' g fr.occ lead vals vs none)
          (fun g lead vals σ' h => ihA m _ _ _ _ _ _ _ _ hm h) l.adv σ' o' hh
      have h1 := (hfin _ _ h).1
      cases hb : l.adv.before <;> cases ha : l.adv.around <;> simp only [hb, ha] at h h1 ⊢
      · rw [ihLs m _ _ _ _ _ hm h1]
        exact (hfin _ _ h).2
      · rw [ihA m _ _ _ _ _ _ _ _ hm h1]
        exact (hfin _ _ h).2
      · rename_i g
        have hih := ihA m fr.stack σ g fr.occ [] [] vs none hm
        rcases hx : runAdvice E n fr.stack σ g fr.occ [] [] vs none with ⟨o, s⟩
        cases o <;> simp only [hx] at h h1 ⊢ <;>
          first
          | exact absurd rfl h1
          | (rw [hih (by simp [hx]), hx]; try simp only)
        all_goals first
          | (rw [ihLs m _ _ _ _ _ hm h1]; exact (hfin _ _ h).2)
          | exact (hfin _ _ h).2
      · rename_i g _
        have hih := ihA m fr.stack σ g fr.occ [] [] vs none hm
        rcases hx : runAdvice E n fr.stack σ g fr.occ [] [] vs none with ⟨o, s⟩
        cases o <;> simp only [hx] at h h1 ⊢ <;>
          first
          | exact absurd rfl h1
          | (rw [hih (by simp [hx]), hx]; try simp only)
        all_goals first
          | (rw [ihA m _ _ _ _ _ _ _ _ hm h1]; exact (hfin _ _ h).2)
          | exact (hfin _ _ h).2
    · intro m c σ L f es o hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      cases L with
      | nil =>
        simp only [runU] at h ⊢
        split <;> rename_i hx <;> simp only [hx, ↓reduceIte] at h
        · rfl
        lstep evalListR E n c σ es 0 with ihL m c σ es 0 hm
        rw [ihC m _ _ _ _ hm h]
      | cons l L =>
        simp only [runU] at h ⊢
        have hfin := fun σ' o' (hh : (finish (fun g lead vals σ' =>
            runAdvice E n c.stack σ' g o lead vals [] none) l.adv σ' o').1 ≠ .oof) =>
          finish_mono
            (run' := fun g lead vals σ' => runAdvice E m c.stack σ' g o lead vals [] none)
            (fun g lead vals σ' h => ihA m _ _ _ _ _ _ _ _ hm h) l.adv σ' o' hh
        have h1 := (hfin _ _ h).1
        cases hb : l.adv.before <;> simp only [hb] at h h1 ⊢
        · rw [ihU m _ _ _ _ _ _ hm h1]
          exact (hfin _ _ h).2
        · rename_i g
          have hih := ihA m c.stack σ g o [] [] [] none hm
          rcases hx : runAdvice E n c.stack σ g o [] [] [] none with ⟨o', s⟩
          cases o' <;> simp only [hx] at h h1 ⊢ <;>
            first
            | exact absurd rfl h1
            | (rw [hih (by simp [hx]), hx]; try simp only)
          all_goals first
            | (rw [ihU m _ _ _ _ _ _ hm h1]; exact (hfin _ _ h).2)
            | exact (hfin _ _ h).2
    · intro m st σ ls o out hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      cases ls with
      | nil => rfl
      | cons l ls =>
        simp only [unresolvedR] at h ⊢
        have hf : (finish (fun g lead vals σ' => runAdvice E n st σ' g o lead vals
            (List.replicate o.argc .unit) none) l.adv σ out).1 ≠ .oof := by
          intro hf
          apply h
          rw [hf]
          exact unresolvedR_oof E n st _ ls o
        obtain ⟨_, e⟩ := finish_mono
          (run' := fun g lead vals σ' => runAdvice E m st σ' g o lead vals
            (List.replicate o.argc .unit) none)
          (fun g lead vals σ' h => ihA m _ _ _ _ _ _ _ _ hm h) _ _ _ hf
        rw [e, ihUn m _ _ _ _ _ hm h]
    · intro m fr σ g vs hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      cases g with
      | tt => rfl
      | ff => rfl
      | atom rc =>
        cases rc with
        | cflow _ _ => rfl
        | cflowBelow _ _ => rfl
        | args _ _ => rfl
        | test pred =>
          simp only [evalGuard] at h ⊢
          have hih := ihC m fr.stack σ pred vs hm
          rcases hx : callR E n fr.stack σ pred vs with ⟨o, s⟩
          cases o <;> simp only [hx] at h ⊢
          all_goals first
            | exact absurd rfl h
            | (rw [hih (by simp [hx]), hx])
      | and g1 g2 =>
        simp only [evalGuard] at h ⊢
        have hih := ihG m fr σ g1 vs hm
        rcases hx : evalGuard E n fr σ g1 vs with ⟨b | o, s⟩
        · cases b <;> simp only [hx] at h ⊢ <;> rw [hih (by simp [hx]), hx] <;> simp only
          rw [ihG m _ _ _ _ hm h]
        · simp only [hx] at h ⊢
          cases o <;> first | exact absurd rfl h | rw [hih (by simp [hx]), hx]
      | or g1 g2 =>
        simp only [evalGuard] at h ⊢
        have hih := ihG m fr σ g1 vs hm
        rcases hx : evalGuard E n fr σ g1 vs with ⟨b | o, s⟩
        · cases b <;> simp only [hx] at h ⊢ <;> rw [hih (by simp [hx]), hx] <;> simp only
          rw [ihG m _ _ _ _ hm h]
        · simp only [hx] at h ⊢
          cases o <;> first | exact absurd rfl h | rw [hih (by simp [hx]), hx]
    · intro m st σ g o lead lv vs pr hm h
      obtain ⟨m, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
      have hm : n ≤ m := by omega
      simp only [runAdvice] at h ⊢
      have h' : (evalR E n ⟨none, st, pr⟩ { σ with locals := (lead ++ (if g.withArgs || pr.isSome then argNames o.argc else [])).zip (lv ++ (if g.withArgs || pr.isSome then vs else [])) } (g.code o)).1 ≠ .oof := by
        intro h'
        simp_all
      rw [ihE m _ _ _ hm h']

theorem ref_fuel_mono : Statements.ref_fuel_mono :=
  fun E n m c σ e hle h => (ref_mono_all E n).1 m c σ e hle h

end AspectWeaver.Proofs
