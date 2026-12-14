import AspectWeaver.Statements.Precedence

/-!
# Proofs: Aspect precedence

Proofs of the statements of `Statements/Precedence.lean`.
-/

namespace AspectWeaver.Proofs.Precedence

open AspectWeaver

/-! ## Sublists and positions -/

theorem sub_of_idx : ∀ (l : List Nat) (i j a b : Nat),
    l[i]? = some a → l[j]? = some b → i < j → [a, b].Sublist l := by
  intro l
  induction l with
  | nil => intro i j a b h; simp at h
  | cons x l ih =>
    intro i j a b h1 h2 h
    cases i with
    | zero =>
      cases j with
      | zero => omega
      | succ j =>
        simp at h1 h2
        subst h1
        exact List.Sublist.cons_cons _ (List.singleton_sublist.2 (List.mem_of_getElem? h2))
    | succ i =>
      cases j with
      | zero => omega
      | succ j =>
        simp at h1 h2
        exact List.Sublist.cons _ (ih i j a b h1 h2 (by omega))

theorem idx_of_sub : ∀ (l : List Nat) (a b : Nat), [a, b].Sublist l →
    ∃ i j : Nat, l[i]? = some a ∧ l[j]? = some b ∧ i < j := by
  intro l
  induction l with
  | nil => intro a b h; simp at h
  | cons x l ih =>
    intro a b h
    rcases List.sublist_cons_iff.1 h with h | ⟨r, hr, hs⟩
    · obtain ⟨i, j, h1, h2, h3⟩ := ih a b h
      exact ⟨i + 1, j + 1, by simpa using h1, by simpa using h2, by omega⟩
    · simp at hr
      obtain ⟨rfl, rfl⟩ := hr
      obtain ⟨j, hj⟩ := List.mem_iff_getElem?.1 (List.singleton_sublist.1 hs)
      exact ⟨0, j + 1, by simp, by simpa using hj, by omega⟩

theorem respects_iff (E : List (Nat × Nat)) (ord : List Nat) :
    Respects E ord ↔ ∀ e ∈ E, [e.1, e.2].Sublist ord := by
  constructor
  · intro h e he
    obtain ⟨i, j, h1, h2, h3⟩ := h e he
    exact sub_of_idx ord i j _ _ h1 h2 h3
  · intro h e he
    exact idx_of_sub ord _ _ (h e he)

/-! ## Kahn's algorithm -/

def elig (E : List (Nat × Nat)) (placed : List Nat) (i : Nat) : Bool :=
  E.all (fun e => e.2 != i || placed.contains e.1)

theorem elig_iff (E : List (Nat × Nat)) (placed : List Nat) (i : Nat) :
    elig E placed i = true ↔ ∀ e ∈ E, e.2 = i → e.1 ∈ placed := by
  unfold elig
  simp only [List.all_eq_true, Bool.or_eq_true, bne_iff_ne, ne_eq,
    List.contains_iff_mem]
  constructor
  · intro h e he h2
    rcases h e he with h | h
    · exact absurd h2 h
    · exact h
  · intro h e he
    by_cases h2 : e.2 = i
    · exact Or.inr (h e he h2)
    · exact Or.inl h2

theorem kahn_nilrem (E : List (Nat × Nat)) (f : Nat) (placed : List Nat) :
    kahn E f placed [] = some placed := by
  cases f <;> rfl

theorem kahn_zero (E : List (Nat × Nat)) (placed : List Nat) (r : Nat) (rs : List Nat) :
    kahn E 0 placed (r :: rs) = none := rfl

theorem kahn_step_none (E : List (Nat × Nat)) (f : Nat) (placed : List Nat) (r : Nat)
    (rs : List Nat) (h : (r :: rs).find? (elig E placed) = none) :
    kahn E (f + 1) placed (r :: rs) = none := by
  simp only [kahn]
  have h' : (r :: rs).find? (fun i => E.all (fun e => e.2 != i || placed.contains e.1)) = none := h
  rw [h']

theorem kahn_step_some (E : List (Nat × Nat)) (f : Nat) (placed : List Nat) (r : Nat)
    (rs : List Nat) (i : Nat) (h : (r :: rs).find? (elig E placed) = some i) :
    kahn E (f + 1) placed (r :: rs) = kahn E f (placed ++ [i]) ((r :: rs).erase i) := by
  simp only [kahn]
  have h' : (r :: rs).find? (fun i => E.all (fun e => e.2 != i || placed.contains e.1))
      = some i := h
  rw [h']

theorem kahn_struct (E : List (Nat × Nat)) : ∀ (f : Nat) (placed rem o : List Nat),
    kahn E f placed rem = some o → ∃ t, o = placed ++ t ∧ t.Perm rem := by
  intro f
  induction f with
  | zero =>
    intro placed rem o h
    cases rem with
    | nil => rw [kahn_nilrem] at h; cases h; exact ⟨[], by simp, List.Perm.refl _⟩
    | cons r rs => rw [kahn_zero] at h; cases h
  | succ f ih =>
    intro placed rem o h
    cases rem with
    | nil => rw [kahn_nilrem] at h; cases h; exact ⟨[], by simp, List.Perm.refl _⟩
    | cons r rs =>
      cases hf : (r :: rs).find? (elig E placed) with
      | none => rw [kahn_step_none E f placed r rs hf] at h; cases h
      | some i =>
        rw [kahn_step_some E f placed r rs i hf] at h
        obtain ⟨t, h1, h2⟩ := ih _ _ _ h
        have hi := List.mem_of_find?_eq_some hf
        refine ⟨i :: t, by simp [h1], ?_⟩
        exact (List.Perm.cons i h2).trans (List.perm_cons_erase hi).symm

theorem kahn_perm (E : List (Nat × Nat)) (f : Nat) (placed rem o : List Nat)
    (h : kahn E f placed rem = some o) : o.Perm (placed ++ rem) := by
  obtain ⟨t, h1, h2⟩ := kahn_struct E f placed rem o h
  subst h1
  exact List.Perm.append_left _ h2

theorem kahn_inv (E : List (Nat × Nat)) : ∀ (f : Nat) (placed rem o : List Nat),
    kahn E f placed rem = some o →
    (∀ e ∈ E, e.2 ∈ placed → [e.1, e.2].Sublist placed) →
    ∀ e ∈ E, e.2 ∈ o → [e.1, e.2].Sublist o := by
  intro f
  induction f with
  | zero =>
    intro placed rem o h hinv
    cases rem with
    | nil => rw [kahn_nilrem] at h; cases h; exact hinv
    | cons r rs => rw [kahn_zero] at h; cases h
  | succ f ih =>
    intro placed rem o h hinv
    cases rem with
    | nil => rw [kahn_nilrem] at h; cases h; exact hinv
    | cons r rs =>
      cases hf : (r :: rs).find? (elig E placed) with
      | none => rw [kahn_step_none E f placed r rs hf] at h; cases h
      | some i =>
        rw [kahn_step_some E f placed r rs i hf] at h
        have hel := (elig_iff _ _ _).1 (List.find?_some hf)
        refine ih _ _ _ h ?_
        intro e he hmem
        by_cases h2 : e.2 ∈ placed
        · exact (hinv e he h2).trans (List.sublist_append_left _ _)
        · have hE : e.2 = i := by
            rcases List.mem_append.1 hmem with h | h
            · exact absurd h h2
            · simpa using h
          have h1 := hel e he hE
          have := List.Sublist.append (List.singleton_sublist.2 h1) (List.Sublist.refl [i])
          rw [← hE] at this
          rw [← hE]
          simpa using this

/-- Smallest-first: the first eligible element of a sorted list is at most any eligible one. -/
theorem find_le (p : Nat → Bool) (rem : List Nat) (i h : Nat)
    (hs : rem.Pairwise (· < ·)) (hf : rem.find? p = some i) (hh : h ∈ rem) (hp : p h = true) :
    i ≤ h := by
  obtain ⟨_, as, bs, he, hno⟩ := List.find?_eq_some_iff_append.1 hf
  subst he
  rw [List.pairwise_append] at hs
  obtain ⟨_, hs2, hs3⟩ := hs
  rcases List.mem_append.1 hh with h1 | h1
  · have := hno h h1
    simp [hp] at this
  · rcases List.mem_cons.1 h1 with h2 | h2
    · omega
    · have := (List.pairwise_cons.1 hs2).1 h h2
      omega


theorem lexLe_cons_same (a : Nat) (l m : List Nat) : lexLe (a :: l) (a :: m) = lexLe l m := by
  simp [lexLe]

/-- The greedy choice is lexicographically least among the orders compatible with the
placed prefix. -/
theorem kahn_lex (E : List (Nat × Nat)) : ∀ (f : Nat) (placed rem o : List Nat),
    kahn E f placed rem = some o → rem.Pairwise (· < ·) →
    ∀ ord : List Nat, ord.Perm rem →
    (∀ e ∈ E, e.2 ∈ rem → e.1 ∈ placed ∨ [e.1, e.2].Sublist ord) →
    ∃ t, o = placed ++ t ∧ lexLe t ord = true := by
  intro f
  induction f with
  | zero =>
    intro placed rem o h
    cases rem with
    | nil => rw [kahn_nilrem] at h; cases h; intros; exact ⟨[], by simp, rfl⟩
    | cons r rs => rw [kahn_zero] at h; cases h
  | succ f ih =>
    intro placed rem o h hs ord hp hc
    cases rem with
    | nil => rw [kahn_nilrem] at h; cases h; exact ⟨[], by simp, rfl⟩
    | cons r rs =>
      cases hf : (r :: rs).find? (elig E placed) with
      | none => rw [kahn_step_none E f placed r rs hf] at h; cases h
      | some i =>
        rw [kahn_step_some E f placed r rs i hf] at h
        have hi := List.mem_of_find?_eq_some hf
        obtain ⟨t', h1, h2⟩ := kahn_struct E f _ _ o h
        have hnd : ord.Nodup := hp.nodup_iff.2 (hs.imp (fun {a b} hab => Nat.ne_of_lt hab))
        cases ord with
        | nil => exact absurd (hp.length_eq) (by simp)
        | cons hd ot =>
          have hhm : hd ∈ r :: rs := hp.subset (by simp)
          have hnot : hd ∉ ot := (List.nodup_cons.1 hnd).1
          have hel : elig E placed hd = true := by
            rw [elig_iff]
            intro e he he2
            rcases hc e he (he2 ▸ hhm) with h3 | h3
            · exact h3
            · exfalso
              have := List.mem_cons.1 (h3.subset (by simp : e.2 ∈ [e.1, e.2]))
              rw [he2] at this
              rcases List.sublist_cons_iff.1 h3 with h4 | ⟨r', hr', hs'⟩
              · exact hnot (h4.subset (by simp [he2]))
              · simp at hr'
                obtain ⟨h5, rfl⟩ := hr'
                rw [he2] at hs'
                exact hnot (List.singleton_sublist.1 hs')
          have hle := find_le _ _ i hd hs hf hhm hel
          rcases Nat.lt_or_ge i hd with hlt | hge
          · refine ⟨i :: t', by simp [h1], ?_⟩
            simp [lexLe, hlt]
          · have hieq : i = hd := by omega
            subst hieq
            have hp' : ot.Perm ((r :: rs).erase i) :=
              List.Perm.cons_inv (hp.trans (List.perm_cons_erase hi))
            have hs' : ((r :: rs).erase i).Pairwise (· < ·) := hs.sublist (List.erase_sublist)
            have hc' : ∀ e ∈ E, e.2 ∈ (r :: rs).erase i →
                e.1 ∈ placed ++ [i] ∨ [e.1, e.2].Sublist ot := by
              intro e he hm
              rcases hc e he (List.mem_of_mem_erase hm) with h3 | h3
              · exact Or.inl (List.mem_append.2 (Or.inl h3))
              · rcases List.sublist_cons_iff.1 h3 with h4 | ⟨r', hr', hs''⟩
                · exact Or.inr h4
                · simp at hr'
                  exact Or.inl (List.mem_append.2 (Or.inr (by simp [hr'.1])))
            obtain ⟨t2, h6, h7⟩ := ih _ _ _ h hs' ot hp' hc'
            refine ⟨i :: t2, ?_, ?_⟩
            · rw [h6]; simp
            · rw [lexLe_cons_same]; exact h7

theorem before_of_nodup : ∀ (as bs : List Nat) (a x : Nat),
    (as ++ x :: bs).Nodup → [a, x].Sublist (as ++ x :: bs) → a ∈ as := by
  intro as
  induction as with
  | nil =>
    intro bs a x hnd hs
    exfalso
    have hx := (List.nodup_cons.1 hnd).1
    rcases List.sublist_cons_iff.1 (by simpa using hs : [a, x].Sublist (x :: bs)) with h | ⟨r, hr, h⟩
    · exact hx (h.subset (by simp))
    · simp at hr
      obtain ⟨_, rfl⟩ := hr
      exact hx (List.singleton_sublist.1 h)
  | cons y as ih =>
    intro bs a x hnd hs
    rw [List.cons_append] at hs hnd
    rcases List.sublist_cons_iff.1 hs with h | ⟨r, hr, h⟩
    · exact List.mem_cons_of_mem _ (ih bs a x (List.nodup_cons.1 hnd).2 h)
    · simp at hr
      simp [hr.1]

/-- A valid order exists, so Kahn's algorithm is never stuck. -/
theorem kahn_succeeds (E : List (Nat × Nat)) (ord : List Nat) (hnd : ord.Nodup)
    (hE : ∀ e ∈ E, [e.1, e.2].Sublist ord) :
    ∀ (f : Nat) (placed rem : List Nat), rem.length ≤ f →
    (∀ y, y ∈ ord ↔ y ∈ placed ∨ y ∈ rem) → ∃ o, kahn E f placed rem = some o := by
  intro f
  induction f with
  | zero =>
    intro placed rem hl _
    cases rem with
    | nil => exact ⟨_, kahn_nilrem _ _ _⟩
    | cons r rs => simp at hl
  | succ f ih =>
    intro placed rem hl hm
    cases rem with
    | nil => exact ⟨_, kahn_nilrem _ _ _⟩
    | cons r rs =>
      obtain ⟨x, hx⟩ : ∃ x, ord.find? (fun a => decide (a ∈ r :: rs)) = some x := by
        cases hc : ord.find? (fun a => decide (a ∈ r :: rs)) with
        | some x => exact ⟨x, rfl⟩
        | none =>
          exfalso
          exact (List.find?_eq_none.1 hc) r ((hm r).2 (Or.inr (by simp))) (by simp)
      have hxp := List.find?_some hx
      obtain ⟨_, as, bs, hsplit, hno⟩ := List.find?_eq_some_iff_append.1 hx
      have hxr : x ∈ r :: rs := by simpa using hxp
      have helig : elig E placed x = true := by
        rw [elig_iff]
        intro e he he2
        have h1 := hE e he
        rw [he2, hsplit] at h1
        rw [hsplit] at hnd
        have ha := before_of_nodup as bs e.1 x hnd h1
        have hna := hno e.1 ha
        simp at hna
        have hm1 : e.1 ∈ ord := by rw [hsplit]; exact List.mem_append.2 (Or.inl ha)
        rcases (hm e.1).1 hm1 with h | h
        · exact h
        · exact absurd h (by simpa using hna)
      obtain ⟨i, hi⟩ : ∃ i, (r :: rs).find? (elig E placed) = some i := by
        cases hc : (r :: rs).find? (elig E placed) with
        | some i => exact ⟨i, rfl⟩
        | none => exact absurd helig (List.find?_eq_none.1 hc x hxr)
      rw [kahn_step_some E f placed r rs i hi]
      have hmi := List.mem_of_find?_eq_some hi
      refine ih _ _ ?_ ?_
      · rw [List.length_erase_of_mem hmi]; simp at hl ⊢; omega
      · intro y
        rw [hm y]
        have := (List.perm_cons_erase hmi).mem_iff (a := y)
        simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at this ⊢
        constructor
        · rintro (h | h)
          · exact Or.inl (Or.inl h)
          · rcases this.1 h with h | h
            · exact Or.inl (Or.inr h)
            · exact Or.inr h
        · rintro ((h | h) | h)
          · exact Or.inl h
          · exact Or.inr (this.2 (Or.inl h))
          · exact Or.inr (this.2 (Or.inr h))


/-! ## Validation -/

theorem resolve_lt (names : List (Option String)) (s : String) (i : Nat)
    (h : resolveName names s = some i) : i < names.length := by
  unfold resolveName at h
  obtain ⟨h1, _⟩ := List.findIdx?_eq_some_iff_getElem.1 h
  exact h1

theorem firstDup_none : ∀ (l : List (Option String)) (seen : List String),
    firstDup l seen = none →
    (∀ (i : Nat) (s : String), l[i]? = some (some s) → s ∉ seen) ∧
    (∀ (i j : Nat) (s : String), l[i]? = some (some s) → l[j]? = some (some s) → i = j) := by
  intro l
  induction l with
  | nil => intro seen _; exact ⟨fun i s h => by simp at h, fun i j s h => by simp at h⟩
  | cons x r ih =>
    intro seen h
    cases x with
    | none =>
      simp only [firstDup] at h
      obtain ⟨h1, h2⟩ := ih seen h
      refine ⟨?_, ?_⟩
      · intro i s hi
        cases i with
        | zero => simp at hi
        | succ i => exact h1 i s (by simpa using hi)
      · intro i j s hi hj
        cases i with
        | zero => simp at hi
        | succ i =>
          cases j with
          | zero => simp at hj
          | succ j => have := h2 i j s (by simpa using hi) (by simpa using hj); omega
    | some s' =>
      simp only [firstDup] at h
      by_cases hc : s' ∈ seen
      · simp [hc] at h
      · simp [hc] at h
        obtain ⟨h1, h2⟩ := ih (s' :: seen) h
        refine ⟨?_, ?_⟩
        · intro i s hi
          cases i with
          | zero =>
            simp at hi
            subst hi
            exact hc
          | succ i =>
            have := h1 i s (by simpa using hi)
            exact fun hm => this (List.mem_cons_of_mem _ hm)
        · intro i j s hi hj
          cases i with
          | zero =>
            simp at hi
            subst hi
            cases j with
            | zero => rfl
            | succ j =>
              exact absurd (by simp) (h1 j s' (by simpa using hj))
          | succ i =>
            cases j with
            | zero =>
              simp at hj
              subst hj
              exact absurd (by simp) (h1 i s' (by simpa using hi))
            | succ j => have := h2 i j s (by simpa using hi) (by simpa using hj); omega

theorem firstDup_some : ∀ (l : List (Option String)) (seen : List String) (s : String),
    firstDup l seen = some s →
    (s ∈ seen ∧ ∃ i : Nat, l[i]? = some (some s)) ∨
    ∃ i j : Nat, i ≠ j ∧ l[i]? = some (some s) ∧ l[j]? = some (some s) := by
  intro l
  induction l with
  | nil => intro seen s h; simp [firstDup] at h
  | cons x r ih =>
    intro seen s h
    cases x with
    | none =>
      simp only [firstDup] at h
      rcases ih seen s h with ⟨h1, i, hi⟩ | ⟨i, j, h1, h2, h3⟩
      · exact Or.inl ⟨h1, i + 1, by simpa using hi⟩
      · exact Or.inr ⟨i + 1, j + 1, by omega, by simpa using h2, by simpa using h3⟩
    | some s' =>
      simp only [firstDup] at h
      by_cases hc : s' ∈ seen
      · simp [hc] at h
        subst h
        exact Or.inl ⟨hc, 0, by simp⟩
      · simp [hc] at h
        rcases ih (s' :: seen) s h with ⟨h1, i, hi⟩ | ⟨i, j, h1, h2, h3⟩
        · by_cases hs : s = s'
          · subst hs
            exact Or.inr ⟨0, i + 1, by omega, by simp, by simpa using hi⟩
          · refine Or.inl ⟨?_, i + 1, by simpa using hi⟩
            rcases List.mem_cons.1 h1 with h | h
            · exact absurd h hs
            · exact h
        · exact Or.inr ⟨i + 1, j + 1, by omega, by simpa using h2, by simpa using h3⟩

theorem cc_ok : ∀ (names : List (Option String)) (cons : List (String × String))
    (es : List (Nat × Nat)), checkConstraints names cons = .ok es →
    ConsKnown names cons ∧ ConsNoSelf cons ∧ es = edgesOf names cons := by
  intro names cons
  induction cons with
  | nil =>
    intro es h
    simp only [checkConstraints] at h
    cases h
    exact ⟨fun c hc => by simp at hc, fun c hc => by simp at hc, rfl⟩
  | cons c cs ih =>
    intro es h
    obtain ⟨a, b⟩ := c
    simp only [checkConstraints] at h
    cases ha : resolveName names a with
    | none => simp [ha] at h
    | some i =>
      cases hb : resolveName names b with
      | none => simp [ha, hb] at h
      | some j =>
        simp only [ha, hb] at h
        by_cases hab : a = b
        · simp [hab] at h
        · simp only [hab, ite_false] at h
          cases hcs : checkConstraints names cs with
          | error e => simp [hcs] at h
          | ok es' =>
            simp only [hcs] at h
            cases h
            obtain ⟨k1, k2, k3⟩ := ih es' hcs
            refine ⟨?_, ?_, ?_⟩
            · intro c' hc'
              rcases List.mem_cons.1 hc' with rfl | hc'
              · simp [ha, hb]
              · exact k1 c' hc'
            · intro c' hc'
              rcases List.mem_cons.1 hc' with rfl | hc'
              · exact hab
              · exact k2 c' hc'
            · simp only [edgesOf, List.filterMap_cons, ha, hb]
              rw [k3]
              rfl

theorem cc_total : ∀ (names : List (Option String)) (cons : List (String × String)),
    ConsKnown names cons → ConsNoSelf cons → ∃ es, checkConstraints names cons = .ok es := by
  intro names cons
  induction cons with
  | nil => intros; exact ⟨[], rfl⟩
  | cons c cs ih =>
    intro hk hn
    obtain ⟨a, b⟩ := c
    obtain ⟨hka, hkb⟩ := hk (a, b) (by simp)
    obtain ⟨i, hi⟩ := Option.isSome_iff_exists.1 hka
    obtain ⟨j, hj⟩ := Option.isSome_iff_exists.1 hkb
    have hab : a ≠ b := hn (a, b) (by simp)
    obtain ⟨es, hes⟩ := ih (fun c hc => hk c (List.mem_cons_of_mem _ hc))
      (fun c hc => hn c (List.mem_cons_of_mem _ hc))
    refine ⟨(i, j) :: es, ?_⟩
    simp only [checkConstraints, hi, hj, hab, ite_false, hes]

theorem cc_append (names : List (Option String)) : ∀ (xs ys : List (String × String)),
    checkConstraints names (xs ++ ys) =
      (match checkConstraints names xs with
       | .error e => .error e
       | .ok es => match checkConstraints names ys with
         | .error e => .error e
         | .ok es' => .ok (es ++ es')) := by
  intro xs ys
  induction xs with
  | nil =>
    simp only [List.nil_append, checkConstraints]
    cases checkConstraints names ys <;> rfl
  | cons c cs ih =>
    obtain ⟨a, b⟩ := c
    simp only [List.cons_append, checkConstraints]
    cases ha : resolveName names a with
    | none => simp
    | some i =>
      cases hb : resolveName names b with
      | none => simp
      | some j =>
        by_cases hab : a = b
        · simp [hab]
        · simp only [hab, ite_false, ih]
          cases checkConstraints names cs with
          | error e => simp
          | ok es =>
            cases checkConstraints names ys <;> simp

/-! ## Unpacking `precOrder` -/

theorem precOrder_ok (names : List (Option String)) (cons : List (String × String))
    (ord : List Nat) (h : precOrder names cons = .ok ord) :
    firstDup names [] = none ∧ ∃ es, checkConstraints names cons = .ok es ∧
      kahn es names.length [] (List.range names.length) = some ord := by
  unfold precOrder at h
  cases h1 : firstDup names [] with
  | some s => simp [h1] at h
  | none =>
    simp only [h1] at h
    cases h2 : checkConstraints names cons with
    | error e => simp [h2] at h
    | ok es =>
      simp only [h2] at h
      cases h3 : kahn es names.length [] (List.range names.length) with
      | none => simp [h3] at h
      | some o =>
        simp only [h3] at h
        cases h
        exact ⟨rfl, es, rfl, h3⟩

theorem precOrder_of (names : List (Option String)) (cons : List (String × String))
    (es : List (Nat × Nat)) (ord : List Nat) (h1 : firstDup names [] = none)
    (h2 : checkConstraints names cons = .ok es)
    (h3 : kahn es names.length [] (List.range names.length) = some ord) :
    precOrder names cons = .ok ord := by
  unfold precOrder
  simp only [h1, h2, h3]

theorem edges_lt (names : List (Option String)) (cons : List (String × String)) :
    ∀ e ∈ edgesOf names cons, e.1 < names.length ∧ e.2 < names.length := by
  intro e he
  unfold edgesOf at he
  obtain ⟨c, _, hc⟩ := List.mem_filterMap.1 he
  cases ha : resolveName names c.1 with
  | none => simp [ha] at hc
  | some i =>
    cases hb : resolveName names c.2 with
    | none => simp [ha, hb] at hc
    | some j =>
      simp only [ha, hb] at hc
      cases hc
      exact ⟨resolve_lt _ _ _ ha, resolve_lt _ _ _ hb⟩

theorem respects_of_kahn (names : List (Option String)) (cons : List (String × String))
    (es : List (Nat × Nat)) (ord : List Nat) (hes : es = edgesOf names cons)
    (h : kahn es names.length [] (List.range names.length) = some ord) :
    ord.Perm (List.range names.length) ∧ Respects (edgesOf names cons) ord := by
  have hp := kahn_perm es _ _ _ _ h
  simp only [List.nil_append] at hp
  refine ⟨hp, ?_⟩
  rw [respects_iff]
  have := kahn_inv es _ _ _ _ h (by intro e _ hm; simp at hm)
  intro e he
  rw [← hes] at he
  refine this e he ?_
  rw [hp.mem_iff, List.mem_range]
  rw [hes] at he
  exact (edges_lt names cons e he).2

theorem firstDup_of_unique (names : List (Option String)) (hu : NamesUnique names) :
    firstDup names [] = none := by
  cases hfd : firstDup names [] with
  | none => rfl
  | some s =>
    rcases firstDup_some _ _ _ hfd with ⟨h, _⟩ | ⟨i, j, hij, hi, hj⟩
    · simp at h
    · exact absurd (hu i j s hi hj) hij

/-! ## The statements -/

theorem order_ok_iff : Statements.order_ok_iff := by
  intro names cons
  constructor
  · rintro ⟨ord, h⟩
    obtain ⟨h1, es, h2, h3⟩ := precOrder_ok _ _ _ h
    obtain ⟨hk, hn, hes⟩ := cc_ok _ _ _ h2
    obtain ⟨hp, hr⟩ := respects_of_kahn _ _ _ _ hes h3
    obtain ⟨hu1, hu2⟩ := firstDup_none _ _ h1
    exact ⟨fun i j s hi hj => hu2 i j s hi hj, hk, hn, ord, hp, hr⟩
  · rintro ⟨hu, hk, hn, ord', hp, hr⟩
    have h1 := firstDup_of_unique names hu
    obtain ⟨es, h2⟩ := cc_total _ _ hk hn
    obtain ⟨_, _, hes⟩ := cc_ok _ _ _ h2
    have hnd : ord'.Nodup := hp.nodup_iff.2 List.nodup_range
    have hE : ∀ e ∈ es, [e.1, e.2].Sublist ord' := by
      rw [hes]; exact (respects_iff _ _).1 hr
    obtain ⟨o, ho⟩ := kahn_succeeds es ord' hnd hE names.length [] (List.range names.length)
      (by simp) (by intro y; rw [hp.mem_iff]; simp)
    exact ⟨o, precOrder_of _ _ es o h1 h2 ho⟩

theorem order_perm : Statements.order_perm := by
  intro names cons ord h
  obtain ⟨_, es, _, h3⟩ := precOrder_ok _ _ _ h
  have := kahn_perm es _ _ _ _ h3
  simpa using this

theorem order_respects : Statements.order_respects := by
  intro names cons ord h
  obtain ⟨_, es, h2, h3⟩ := precOrder_ok _ _ _ h
  obtain ⟨_, _, hes⟩ := cc_ok _ _ _ h2
  exact (respects_of_kahn _ _ _ _ hes h3).2

theorem order_lex_least : Statements.order_lex_least := by
  intro names cons ord ord' h hp hr
  obtain ⟨h1, es, h2, h3⟩ := precOrder_ok _ _ _ h
  obtain ⟨_, _, hes⟩ := cc_ok _ _ _ h2
  have hr' := (respects_iff _ _).1 hr
  rw [← hes] at hr'
  obtain ⟨t, ht, hl⟩ := kahn_lex es _ _ _ _ h3 List.pairwise_lt_range ord' hp
    (fun e he _ => Or.inr (hr' e he))
  simpa [ht] using hl

theorem kahn_nil : ∀ (f : Nat) (placed rem : List Nat), rem.length ≤ f →
    kahn [] f placed rem = some (placed ++ rem) := by
  intro f
  induction f with
  | zero =>
    intro placed rem hl
    cases rem with
    | nil => simp [kahn_nilrem]
    | cons r rs => simp at hl
  | succ f ih =>
    intro placed rem hl
    cases rem with
    | nil => simp [kahn_nilrem]
    | cons r rs =>
      have hf : (r :: rs).find? (elig [] placed) = some r := by
        simp [elig]
      rw [kahn_step_some [] f placed r rs r hf]
      simp only [List.erase_cons_head]
      have := ih (placed ++ [r]) rs (by simpa using hl)
      simpa using this

theorem order_nil : Statements.order_nil := by
  intro names hu
  refine precOrder_of names [] [] _ (firstDup_of_unique names hu) rfl ?_
  simpa using kahn_nil names.length [] (List.range names.length) (by simp)

theorem kahn_congr (E E' : List (Nat × Nat)) (hE : ∀ p : Nat × Nat → Bool, E.all p = E'.all p) :
    ∀ (f : Nat) (placed rem : List Nat), kahn E f placed rem = kahn E' f placed rem := by
  intro f
  induction f with
  | zero =>
    intro placed rem
    cases rem with
    | nil => rw [kahn_nilrem, kahn_nilrem]
    | cons r rs => rfl
  | succ f ih =>
    intro placed rem
    cases rem with
    | nil => rw [kahn_nilrem, kahn_nilrem]
    | cons r rs =>
      have hq : (r :: rs).find? (elig E placed) = (r :: rs).find? (elig E' placed) := by
        have : elig E placed = elig E' placed := by
          funext i; exact hE _
        rw [this]
      cases hf : (r :: rs).find? (elig E' placed) with
      | none =>
        rw [kahn_step_none E f placed r rs (hq.trans hf), kahn_step_none E' f placed r rs hf]
      | some i =>
        rw [kahn_step_some E f placed r rs i (hq.trans hf),
          kahn_step_some E' f placed r rs i hf, ih]

theorem order_dup : Statements.order_dup := by
  intro names cons
  unfold precOrder
  cases h1 : firstDup names [] with
  | some s => rfl
  | none =>
    simp only []
    rw [cc_append]
    cases h2 : checkConstraints names cons with
    | error e => rfl
    | ok es =>
      simp only []
      rw [kahn_congr (es ++ es) es (by intro p; simp [List.all_append])]

theorem layersAt_filter_sublist (g : Nat → Option Layer)
    (hg : ∀ i l, g i = some l → l.index = i) :
    ∀ ord : List Nat, ((ord.filterMap g).map (·.index)).Sublist ord := by
  intro ord
  induction ord with
  | nil => simp
  | cons i r ih =>
    rw [List.filterMap_cons]
    cases hgi : g i with
    | none => exact List.Sublist.cons _ ih
    | some l =>
      simp only [List.map_cons, hg i l hgi]
      exact List.Sublist.cons_cons _ ih

theorem layersAt_sublist : Statements.layersAt_sublist := by
  intro cfg ord os o
  unfold layersAt
  refine layersAt_filter_sublist _ ?_ ord
  intro i l hl
  cases ha : cfg.aspects[i]? with
  | none => simp [ha] at hl
  | some a =>
    simp only [ha] at hl
    split at hl
    · cases hl
    · cases hl; rfl

end AspectWeaver.Proofs.Precedence
