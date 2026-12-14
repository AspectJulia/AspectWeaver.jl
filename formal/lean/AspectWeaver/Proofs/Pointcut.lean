import AspectWeaver.Statements.Pointcut

/-!
# Proofs: Pointcut selection

Proofs of the statements of `AspectWeaver.Statements.Pointcut`.
-/

namespace AspectWeaver.Proofs

open AspectWeaver

/-! ### Document order of positions -/

theorem posLt_sib : ∀ (q : Pos) (i j : Nat) (r s : Pos), i < j →
    posLt (q ++ i :: r) (q ++ j :: s) = true
  | [], i, j, r, s, h => by simp [posLt, h]
  | a :: q, i, j, r, s, h => by simp [posLt, posLt_sib q i j r s h]

theorem posLt_pre : ∀ (q : Pos) (j : Nat) (r : Pos), posLt q (q ++ j :: r) = true
  | [], j, r => by simp [posLt]
  | a :: q, j, r => by simp [posLt, posLt_pre q j r]

abbrev Ord (l : List Occ) : Prop := l.Pairwise (fun a b => posLt a.pos b.pos = true)

/-- Every occurrence is at `π ++ r`, and the list is in document order. -/
def Inv (π : Pos) (l : List Occ) : Prop :=
  (∀ o ∈ l, ∃ r, o.pos = π ++ r) ∧ Ord l

/-- Every occurrence is at `π ++ j :: r` with `i ≤ j`, and the list is in document order. -/
def InvR (π : Pos) (i : Nat) (l : List Occ) : Prop :=
  (∀ o ∈ l, ∃ j r, i ≤ j ∧ o.pos = π ++ j :: r) ∧ Ord l

theorem invR_app {π : Pos} {i : Nat} {l rest : List Occ}
    (h1 : Inv (π ++ [i]) l) (h2 : InvR π (i + 1) rest) : InvR π i (l ++ rest) := by
  refine ⟨?_, ?_⟩
  · intro o ho
    rcases List.mem_append.1 ho with ho | ho
    · obtain ⟨r, hr⟩ := h1.1 o ho
      exact ⟨i, r, Nat.le_refl _, by simp [hr]⟩
    · obtain ⟨j, r, hj, hr⟩ := h2.1 o ho
      exact ⟨j, r, by omega, hr⟩
  · unfold Ord
    rw [List.pairwise_append]
    refine ⟨h1.2, h2.2, ?_⟩
    intro a ha b hb
    obtain ⟨r, hr⟩ := h1.1 a ha
    obtain ⟨j, s, hj, hs⟩ := h2.1 b hb
    have ha' : a.pos = π ++ i :: r := by simp [hr]
    rw [ha', hs]
    exact posLt_sib π i j r s (by omega)

theorem invR_of_inv {π : Pos} {i : Nat} {l : List Occ} (h : Inv (π ++ [i]) l) :
    InvR π i l := by
  have := invR_app (rest := []) h ⟨by simp, List.Pairwise.nil⟩
  simpa using this

theorem inv_of_invR {π : Pos} {l : List Occ} (h : InvR π 0 l) : Inv π l := by
  refine ⟨?_, h.2⟩
  intro o ho
  obtain ⟨j, r, _, hr⟩ := h.1 o ho
  exact ⟨j :: r, by simp [hr]⟩

theorem inv_child {π : Pos} {l : List Occ} (h : Inv (π ++ [0]) l) : Inv π l :=
  inv_of_invR (invR_of_inv h)

theorem inv_two {π : Pos} {l₁ l₂ : List Occ} (h₁ : Inv (π ++ [0]) l₁)
    (h₂ : Inv (π ++ [1]) l₂) : Inv π (l₁ ++ l₂) :=
  inv_of_invR (invR_app h₁ (invR_of_inv h₂))

theorem inv_three {π : Pos} {l₁ l₂ l₃ : List Occ} (h₁ : Inv (π ++ [0]) l₁)
    (h₂ : Inv (π ++ [1]) l₂) (h₃ : Inv (π ++ [2]) l₃) : Inv π (l₁ ++ l₂ ++ l₃) := by
  rw [List.append_assoc]
  exact inv_of_invR (invR_app h₁ (invR_app h₂ (invR_of_inv h₃)))

theorem inv_head {π : Pos} {o : Occ} {rest : List Occ} (ho : o.pos = π)
    (h : InvR π 0 rest) : Inv π (o :: rest) := by
  refine ⟨?_, ?_⟩
  · intro x hx
    rcases List.mem_cons.1 hx with rfl | hx
    · exact ⟨[], by simp [ho]⟩
    · exact (inv_of_invR h).1 x hx
  · unfold Ord
    rw [List.pairwise_cons]
    refine ⟨?_, h.2⟩
    intro b hb
    obtain ⟨j, r, _, hr⟩ := h.1 b hb
    rw [ho, hr]
    exact posLt_pre π j r

mutual
theorem occsE_inv (π : Pos) (e : Expr) : Inv π (occsE π e) := by
  cases e with
  | lit _ => simp [occsE, Inv, Ord]
  | var _ => simp [occsE, Inv, Ord]
  | proceed _ => simp [occsE, Inv, Ord]
  | cfEnter _ => simp [occsE, Inv, Ord]
  | cfExit _ => simp [occsE, Inv, Ord]
  | cfDepth _ => simp [occsE, Inv, Ord]
  | assign _ a => simp only [occsE]; exact inv_child (occsE_inv _ a)
  | ret a => simp only [occsE]; exact inv_child (occsE_inv _ a)
  | throw a => simp only [occsE]; exact inv_child (occsE_inv _ a)
  | emit a => simp only [occsE]; exact inv_child (occsE_inv _ a)
  | letIn _ a b => simp only [occsE]; exact inv_two (occsE_inv _ a) (occsE_inv _ b)
  | seq a b => simp only [occsE]; exact inv_two (occsE_inv _ a) (occsE_inv _ b)
  | tryCatch a _ b => simp only [occsE]; exact inv_two (occsE_inv _ a) (occsE_inv _ b)
  | tryFinally a b => simp only [occsE]; exact inv_two (occsE_inv _ a) (occsE_inv _ b)
  | ite c t f =>
    simp only [occsE]
    exact inv_three (occsE_inv _ c) (occsE_inv _ t) (occsE_inv _ f)
  | intrinsic _ es => simp only [occsE]; exact inv_of_invR (occsL_inv π 0 es)
  | call f es site =>
    cases f with
    | user s =>
      simp only [occsE, List.singleton_append]
      exact inv_head rfl (occsL_inv π 0 es)
    | aux p l r =>
      simp only [occsE, List.nil_append]
      exact inv_of_invR (occsL_inv π 0 es)

theorem occsL_inv (π : Pos) (i : Nat) (es : List Expr) : InvR π i (occsL π i es) := by
  cases es with
  | nil => simp [occsL, InvR, Ord]
  | cons e es =>
    simp only [occsL]
    exact invR_app (occsE_inv _ e) (occsL_inv π (i + 1) es)
end

/-! ### Indexed functions -/

theorem indexed_bound {α : Type} : ∀ (l : List α) (n : Nat) (x : Nat × α),
    x ∈ indexed l n → n ≤ x.1
  | [], n, x, h => by simp [indexed] at h
  | a :: l, n, x, h => by
    simp only [indexed, List.mem_cons] at h
    rcases h with rfl | h
    · exact Nat.le_refl _
    · have := indexed_bound l (n + 1) x h
      omega

theorem indexed_pairwise {α : Type} : ∀ (l : List α) (n : Nat),
    (indexed l n).Pairwise (fun a b => a.1 < b.1)
  | [], n => by simp [indexed]
  | a :: l, n => by
    simp only [indexed, List.pairwise_cons]
    refine ⟨?_, indexed_pairwise l (n + 1)⟩
    intro b hb
    have := indexed_bound l (n + 1) b hb
    omega

theorem occsFun_inv (x : Nat × FunDef) :
    (∀ o ∈ occsFun x, ∃ r, o.pos = [0] ++ x.1 :: r) ∧ Ord (occsFun x) := by
  obtain ⟨i, d⟩ := x
  unfold occsFun
  cases hn : d.name with
  | aux p l r => simp [hn, Ord]
  | user s =>
    simp only [hn]
    have h := occsE_inv [0, i, 0] d.body
    refine ⟨?_, ?_⟩
    · intro o ho
      rcases List.mem_cons.1 ho with rfl | ho
      · exact ⟨[], by simp⟩
      · obtain ⟨r, hr⟩ := h.1 o ho
        exact ⟨0 :: r, by simp [hr]⟩
    · unfold Ord
      rw [List.pairwise_cons]
      refine ⟨?_, h.2⟩
      intro b hb
      obtain ⟨r, hr⟩ := h.1 b hb
      have : b.pos = [0, i] ++ 0 :: r := by simp [hr]
      simpa [this] using posLt_pre [0, i] 0 r

/-! ### The statements -/

theorem occs_docOrder : Statements.occs_docOrder := by
  intro p
  unfold occs
  have hm := occsE_inv [1] p.main
  have hf : ∀ x ∈ indexed p.funs 0, (∀ o ∈ occsFun x, ∃ r, o.pos = [0] ++ x.1 :: r) ∧
      Ord (occsFun x) := fun x _ => occsFun_inv x
  rw [List.pairwise_append]
  refine ⟨?_, hm.2, ?_⟩
  · rw [List.pairwise_flatMap]
    refine ⟨fun x hx => (hf x hx).2, ?_⟩
    have hp := indexed_pairwise p.funs 0
    refine List.Pairwise.imp_of_mem ?_ hp
    intro a b ha hb hab x hx y hy
    obtain ⟨r, hr⟩ := (hf a ha).1 x hx
    obtain ⟨s, hs⟩ := (hf b hb).1 y hy
    rw [hr, hs]
    exact posLt_sib [0] a.1 b.1 r s hab
  · intro a ha b hb
    rw [List.mem_flatMap] at ha
    obtain ⟨x, hx, hax⟩ := ha
    obtain ⟨r, hr⟩ := (hf x hx).1 a hax
    obtain ⟨s, hs⟩ := hm.1 b hb
    have : b.pos = [] ++ 1 :: s := by simp [hs]
    rw [hr, this]
    have := posLt_sib [] 0 1 (x.1 :: r) s (by omega)
    simpa using this

theorem select_docOrder : Statements.select_docOrder := by
  intro pc p
  unfold select
  exact List.Pairwise.filter _ (occs_docOrder p)

/-! ### Guards and selection -/

theorem or'_isFF (g h : Guard) : (g.or' h).isFF = (g.isFF && h.isFF) := by
  cases g <;> cases h <;> simp [Guard.or', Guard.isFF]

theorem and'_isFF (g h : Guard) : (g.and' h).isFF = (g.isFF || h.isFF) := by
  cases g <;> cases h <;> simp [Guard.and', Guard.isFF]

theorem or'_eval (v : RCond → Bool) (g h : Guard) :
    (g.or' h).evalWith v = (g.evalWith v || h.evalWith v) := by
  cases g <;> cases h <;> simp [Guard.or', Guard.evalWith]

theorem and'_eval (v : RCond → Bool) (g h : Guard) :
    (g.and' h).evalWith v = (g.evalWith v && h.evalWith v) := by
  cases g <;> cases h <;> simp [Guard.and', Guard.evalWith]

theorem mem_select (pc : Pointcut) (p : Prog) (o : Occ) :
    o ∈ select pc p ↔ o ∈ occs p ∧ (guardAt (occs p) pc o).isFF = false := by
  simp [select]

theorem select_congr {pc pc' : Pointcut} (p : Prog)
    (h : ∀ o, (guardAt (occs p) pc o).isFF = (guardAt (occs p) pc' o).isFF) :
    select pc p = select pc' p := by
  unfold select
  apply List.filter_congr
  intro o _
  rw [h o]

theorem select_or_mem : Statements.select_or_mem := by
  intro a b p o
  simp only [mem_select, guardAt, or'_isFF]
  cases (guardAt (occs p) a o).isFF <;> cases (guardAt (occs p) b o).isFF <;> simp

theorem select_and_mem : Statements.select_and_mem := by
  intro a b p o
  simp only [mem_select, guardAt, and'_isFF]
  cases (guardAt (occs p) a o).isFF <;> cases (guardAt (occs p) b o).isFF <;> simp

theorem select_except_mem : Statements.select_except_mem := by
  intro a b p o
  simp only [mem_select, guardAt]
  cases hb : b.selects (occs p) o <;> simp [Guard.isFF]

theorem select_or_comm : Statements.select_or_comm := by
  intro a b p
  apply select_congr
  intro o
  simp only [guardAt, or'_isFF]
  exact Bool.and_comm _ _

theorem select_or_assoc : Statements.select_or_assoc := by
  intro a b c p
  apply select_congr
  intro o
  simp only [guardAt, or'_isFF]
  exact Bool.and_assoc _ _ _

theorem select_and_comm : Statements.select_and_comm := by
  intro a b p
  apply select_congr
  intro o
  simp only [guardAt, and'_isFF]
  exact Bool.or_comm _ _

theorem select_and_assoc : Statements.select_and_assoc := by
  intro a b c p
  apply select_congr
  intro o
  simp only [guardAt, and'_isFF]
  exact Bool.or_assoc _ _ _

theorem select_and_or_distrib : Statements.select_and_or_distrib := by
  intro a b c p
  apply select_congr
  intro o
  simp only [guardAt, and'_isFF, or'_isFF]
  cases (guardAt (occs p) a o).isFF <;> cases (guardAt (occs p) b o).isFF <;>
    cases (guardAt (occs p) c o).isFF <;> simp

theorem guard_or_and_eval : Statements.guard_or_and_eval := by
  intro v os a b o
  exact ⟨by simp only [guardAt]; exact or'_eval _ _ _,
    by simp only [guardAt]; exact and'_eval _ _ _⟩

theorem within_strict : Statements.within_strict := by
  intro a sc p o
  simp only [mem_select, guardAt]
  by_cases hex : ∃ o' ∈ occs p, sc.selects (occs p) o' = true ∧
      isStrictPrefix o'.pos o.pos = true
  · have hany : (occs p).any (fun o' => sc.selects (occs p) o' &&
        isStrictPrefix o'.pos o.pos) = true := by
      obtain ⟨o', h1, h2, h3⟩ := hex
      exact List.any_eq_true.2 ⟨o', h1, by simp [h2, h3]⟩
    simp only [hany, ite_true, hex]
    simp
  · have hany : (occs p).any (fun o' => sc.selects (occs p) o' &&
        isStrictPrefix o'.pos o.pos) = false := by
      cases h : (occs p).any (fun o' => sc.selects (occs p) o' &&
          isStrictPrefix o'.pos o.pos)
      · rfl
      · obtain ⟨o', h1, h2⟩ := List.any_eq_true.1 h
        simp only [Bool.and_eq_true] at h2
        exact absurd ⟨o', h1, h2.1, h2.2⟩ hex
    simp [hany, hex, Guard.isFF]

theorem static_guard_exact : Statements.static_guard_exact := by
  intro sc os o
  induction sc with
  | call n a => simp [Pointcut.ofStatic, guardAt, SPointcut.selects]
  | exec n => simp [Pointcut.ofStatic, guardAt, SPointcut.selects]
  | or a b iha ihb =>
    simp only [Pointcut.ofStatic, guardAt, SPointcut.selects, iha, ihb]
    by_cases ha : a.selects os o = true <;> by_cases hb : b.selects os o = true <;>
      simp [ha, hb, Guard.or']
  | and a b iha ihb =>
    simp only [Pointcut.ofStatic, guardAt, SPointcut.selects, iha, ihb]
    by_cases ha : a.selects os o = true <;> by_cases hb : b.selects os o = true <;>
      simp [ha, hb, Guard.and']
  | except a b iha ihb =>
    simp only [Pointcut.ofStatic, guardAt, SPointcut.selects, iha]
    by_cases ha : a.selects os o = true <;> by_cases hb : b.selects os o = true <;>
      simp [ha, hb]
  | within a s iha ihs =>
    simp only [Pointcut.ofStatic, guardAt, SPointcut.selects, iha]
    by_cases ha : a.selects os o = true <;>
      by_cases hs : os.any (fun o' => s.selects os o' && isStrictPrefix o'.pos o.pos) = true <;>
      simp [ha, hs]

end AspectWeaver.Proofs
