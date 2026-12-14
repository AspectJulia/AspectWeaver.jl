import AspectWeaver.Weave

/-!
# Balanced control-flow counters in woven code

`CB e` says that the control-flow counters appear in `e` only as `cfWrap`: every
`cfEnter` is matched by a `cfExit` in a final block. Base evaluation of such code, in a
program whose functions are all balanced, ends with the counters it started with
(`cb_eval`, `cfPres_all`). Every function and the main expression of `weave cfg p` are
balanced (`wovenProg_cb`).
-/

namespace AspectWeaver.Proofs

open AspectWeaver

inductive CB : Expr → Prop
  | lit (v : Val) : CB (.lit v)
  | var (x : Name) : CB (.var x)
  | assign (x : Name) {e : Expr} : CB e → CB (.assign x e)
  | letIn (x : Name) {a b : Expr} : CB a → CB b → CB (.letIn x a b)
  | seq {a b : Expr} : CB a → CB b → CB (.seq a b)
  | ite {c a b : Expr} : CB c → CB a → CB b → CB (.ite c a b)
  | intrinsic (op : Prim) {es : List Expr} : (∀ e ∈ es, CB e) → CB (.intrinsic op es)
  | call (f : FName) {es : List Expr} {site : LookupSite} : (∀ e ∈ es, CB e) → CB (.call f es site)
  | ret {e : Expr} : CB e → CB (.ret e)
  | throw {e : Expr} : CB e → CB (.throw e)
  | tryCatch {a : Expr} (x : Name) {b : Expr} : CB a → CB b → CB (.tryCatch a x b)
  | tryFinally {a b : Expr} : CB a → CB b → CB (.tryFinally a b)
  | emit {e : Expr} : CB e → CB (.emit e)
  | proceed (es : Option (List Expr)) : CB (.proceed es)
  | cfDepth (id : Nat) : CB (.cfDepth id)
  | wrap (ids : List Nat) {c : Expr} : CB c → CB (cfWrap ids c)

/-! ## Counter arithmetic -/

def entF : List Nat → (Nat → Nat) → (Nat → Nat)
  | [], f => f
  | a :: as, f => entF as (fun k => if k = a then f k + 1 else f k)

def extF : List Nat → (Nat → Nat) → (Nat → Nat)
  | [], f => f
  | a :: as, f => extF as (fun k => if k = a then f k - 1 else f k)

theorem extF_append : ∀ (l1 l2 : List Nat) (f : Nat → Nat),
    extF (l1 ++ l2) f = extF l2 (extF l1 f)
  | [], _, _ => rfl
  | _ :: as, l2, _ => extF_append as l2 _

theorem extF_entF : ∀ (ids : List Nat) (f : Nat → Nat), extF ids.reverse (entF ids f) = f
  | [], _ => rfl
  | a :: as, f => by
    simp only [List.reverse_cons, entF, extF_append, extF_entF as]
    funext k
    simp only [extF]
    split <;> simp_all

/-! ## Evaluation of the counter code -/

section Eval

variable {q : Prog}

theorem write_cflow (σ : St) (x : Name) (v : Val) : (σ.write x v).cflow = σ.cflow := by
  unfold St.write; split <;> rfl

theorem eval_enters : ∀ (ids : List Nat) (m : Nat) (σ : St) (B : Expr) (r : Outcome × St),
    eval q m σ (seqAll (ids.map .cfEnter) B) = r → r.1 ≠ .oof →
      ∃ m', m' ≤ m ∧ eval q m' { σ with cflow := entF ids σ.cflow } B = r
  | [], m, σ, B, r, h, _ => ⟨m, Nat.le_refl _, by cases σ; simpa [entF, seqAll] using h⟩
  | a :: as, m, σ, B, r, h, hr => by
    match m, h with
    | 0, h => simp [eval] at h; subst h; exact absurd rfl hr
    | 1, h => simp [eval, seqAll] at h; subst h; exact absurd rfl hr
    | m + 2, h =>
      simp only [List.map_cons, seqAll, eval] at h
      obtain ⟨m', hm, h'⟩ := eval_enters as (m + 1) (σ.enter a) B r h hr
      exact ⟨m', by omega, by simpa [St.enter, entF] using h'⟩

theorem eval_exits : ∀ (ids : List Nat) (m : Nat) (σ : St) (r : Outcome × St),
    eval q m σ (seqAll (ids.map .cfExit) (.lit .unit)) = r → r.1 ≠ .oof →
      r.2.cflow = extF ids σ.cflow
  | [], m, σ, r, h, hr => by
    match m, h with
    | 0, h => simp [eval] at h; subst h; exact absurd rfl hr
    | m + 1, h => simp [seqAll, eval] at h; subst h; rfl
  | a :: as, m, σ, r, h, hr => by
    match m, h with
    | 0, h => simp [eval] at h; subst h; exact absurd rfl hr
    | 1, h => simp [eval, seqAll] at h; subst h; exact absurd rfl hr
    | m + 2, h =>
      simp only [List.map_cons, seqAll, eval] at h
      have := eval_exits as (m + 1) (σ.exit a) r h hr
      rw [this]; rfl

/-- Calls at fuel `n` keep the counters. -/
def CfPres (q : Prog) (n : Nat) : Prop :=
  ∀ σ f vs, (callFun q n σ f vs).1 ≠ .oof → (callFun q n σ f vs).2.cflow = σ.cflow

/-- An expression at fuel at most `N` keeps the counters. -/
def EPres (q : Prog) (N : Nat) (e : Expr) : Prop :=
  ∀ m, m ≤ N → ∀ σ, (eval q m σ e).1 ≠ .oof → (eval q m σ e).2.cflow = σ.cflow

theorem list_pres {N : Nat} : ∀ (es : List Expr), (∀ e ∈ es, EPres q N e) →
    ∀ m, m ≤ N → ∀ σ, (evalList q m σ es).1 ≠ .inr .oof → (evalList q m σ es).2.cflow = σ.cflow
  | [], _, m, hm, σ, h => by
    match m with
    | 0 => simp [evalList] at h
    | m + 1 => rfl
  | e :: es, he, m, hm, σ, h => by
    match m with
    | 0 => simp [evalList] at h
    | m + 1 =>
      simp only [evalList] at h ⊢
      have h1 := he e (List.mem_cons_self ..) m (by omega) σ
      rcases hx : eval q m σ e with ⟨o, s⟩
      simp only [hx] at h h1
      cases o with
      | val v =>
        simp only at h ⊢
        have h2 := list_pres es (fun e' h' => he e' (List.mem_cons_of_mem _ h')) m (by omega) s
        rcases hy : evalList q m s es with ⟨vs | o', s'⟩
        · simp only [hy] at h2
          simp only
          rw [h2 (by simp), h1 (by simp)]
        · simp only [hy] at h h2
          simp only at h h2 ⊢
          rw [h2 h, h1 (by simp)]
      | oof => simp at h
      | exn v => simp only at h ⊢; exact h1 (by simp)
      | ret v => simp only at h ⊢; exact h1 (by simp)

theorem cb_eval {N : Nat} (hC : ∀ m < N, CfPres q m) : ∀ e, CB e → EPres q N e := by
  intro e hcb
  induction hcb with
  | lit v =>
    intro m _ σ _
    match m with
    | 0 => rfl
    | m + 1 => rfl
  | var x =>
    intro m _ σ _
    match m with
    | 0 => rfl
    | m + 1 => simp only [eval]; split <;> rfl
  | proceed es =>
    intro m _ σ _
    match m with
    | 0 => rfl
    | m + 1 => rfl
  | cfDepth id =>
    intro m _ σ _
    match m with
    | 0 => rfl
    | m + 1 => rfl
  | assign x _ ih =>
    intro m hm σ h
    match m with
    | 0 => simp [eval] at h
    | m + 1 =>
      simp only [eval] at h ⊢
      have h1 := ih m (by omega) σ
      rcases hx : eval q m σ _ with ⟨o, s⟩
      simp only [hx] at h h1
      cases o <;> simp only at h h1 ⊢ <;> first
        | exact absurd rfl h
        | exact h1 (by simp)
        | (rw [write_cflow]; exact h1 (by simp))
  | ret _ ih =>
    intro m hm σ h
    match m with
    | 0 => simp [eval] at h
    | m + 1 =>
      simp only [eval] at h ⊢
      have h1 := ih m (by omega) σ
      rcases hx : eval q m σ _ with ⟨o, s⟩
      simp only [hx] at h h1
      cases o <;> simp only at h h1 ⊢ <;> first | exact absurd rfl h | exact h1 (by simp)
  | throw _ ih =>
    intro m hm σ h
    match m with
    | 0 => simp [eval] at h
    | m + 1 =>
      simp only [eval] at h ⊢
      have h1 := ih m (by omega) σ
      rcases hx : eval q m σ _ with ⟨o, s⟩
      simp only [hx] at h h1
      cases o <;> simp only at h h1 ⊢ <;> first | exact absurd rfl h | exact h1 (by simp)
  | emit _ ih =>
    intro m hm σ h
    match m with
    | 0 => simp [eval] at h
    | m + 1 =>
      simp only [eval] at h ⊢
      have h1 := ih m (by omega) σ
      rcases hx : eval q m σ _ with ⟨o, s⟩
      simp only [hx] at h h1
      cases o <;> simp only at h h1 ⊢ <;> first | exact absurd rfl h | exact h1 (by simp)
  | seq _ _ iha ihb =>
    intro m hm σ h
    match m with
    | 0 => simp [eval] at h
    | m + 1 =>
      simp only [eval] at h ⊢
      have h1 := iha m (by omega) σ
      rcases hx : eval q m σ _ with ⟨o, s⟩
      simp only [hx] at h h1
      cases o <;> simp only at h h1 ⊢ <;> first
        | exact absurd rfl h
        | exact h1 (by simp)
        | rw [ihb m (by omega) s h, h1 (by simp)]
  | letIn x _ _ iha ihb =>
    intro m hm σ h
    match m with
    | 0 => simp [eval] at h
    | m + 1 =>
      simp only [eval] at h ⊢
      have h1 := iha m (by omega) σ
      rcases hx : eval q m σ _ with ⟨o, s⟩
      simp only [hx] at h h1
      cases o <;> simp only at h h1 ⊢ <;> first
        | exact absurd rfl h
        | exact h1 (by simp)
        | (rw [St.pop, ihb m (by omega) _ h]; exact h1 (by simp))
  | tryCatch x _ _ iha ihb =>
    intro m hm σ h
    match m with
    | 0 => simp [eval] at h
    | m + 1 =>
      simp only [eval] at h ⊢
      have h1 := iha m (by omega) σ
      rcases hx : eval q m σ _ with ⟨o, s⟩
      simp only [hx] at h h1
      cases o <;> simp only at h h1 ⊢ <;> first
        | exact absurd rfl h
        | exact h1 (by simp)
        | (rw [St.pop, ihb m (by omega) _ h]; exact h1 (by simp))
  | tryFinally _ _ iha ihb =>
    intro m hm σ h
    match m with
    | 0 => simp [eval] at h
    | m + 1 =>
      simp only [eval] at h ⊢
      have h1 := iha m (by omega) σ
      rcases hx : eval q m σ _ with ⟨o, s⟩
      simp only [hx] at h h1
      have h2 := ihb m (by omega) s
      cases o <;> simp only at h h1 ⊢
      all_goals first
        | exact absurd rfl h
        | (rcases hy : eval q m s _ with ⟨o', s'⟩
           simp only [hy] at h h2
           cases o' <;> simp only at h h2 ⊢ <;> first
             | exact absurd rfl h
             | rw [h2 (by simp), h1 (by simp)])
  | ite _ _ _ ihc iha ihb =>
    intro m hm σ h
    match m with
    | 0 => simp [eval] at h
    | m + 1 =>
      simp only [eval] at h ⊢
      have h1 := ihc m (by omega) σ
      rcases hx : eval q m σ _ with ⟨o, s⟩
      simp only [hx] at h h1
      cases o with
      | val v =>
        cases v with
        | bool b =>
          cases b <;> simp only at h ⊢
          · rw [ihb m (by omega) s h, h1 (by simp)]
          · rw [iha m (by omega) s h, h1 (by simp)]
        | _ => simp only at h ⊢; exact h1 (by simp)
      | oof => simp at h
      | _ => simp only at h ⊢; exact h1 (by simp)
  | intrinsic op _ ih =>
    intro m hm σ h
    match m with
    | 0 => simp [eval] at h
    | m + 1 =>
      simp only [eval] at h ⊢
      have h1 := list_pres _ ih m (by omega) σ
      rcases hx : evalList q m σ _ with ⟨vs | o, s⟩
      · simp only [hx] at h h1
        simp only at h h1 ⊢
        split <;> exact h1 (by simp)
      · simp only [hx] at h h1
        simp only at h h1 ⊢
        exact h1 (by simpa using h)
  | call f _ ih =>
    intro m hm σ h
    match m with
    | 0 => simp [eval] at h
    | m + 1 =>
      simp only [eval] at h ⊢
      split <;> rename_i hx <;> simp only [hx, ↓reduceIte] at h
      · exact hC m (by omega) σ f [] h
      have h1 := list_pres _ ih m (by omega) σ
      rcases hx : evalList q m σ _ with ⟨vs | o, s⟩
      · simp only [hx] at h h1
        simp only at h h1 ⊢
        rw [hC m (by omega) s f vs h, h1 (by simp)]
      · simp only [hx] at h h1
        simp only at h h1 ⊢
        exact h1 (by simpa using h)
  | wrap ids _ ih =>
    intro m hm σ h
    unfold cfWrap at h ⊢
    by_cases hid : ids.isEmpty = true
    · simp only [hid, ↓reduceIte] at h ⊢
      exact ih m hm σ h
    · simp only [hid, Bool.false_eq_true, ↓reduceIte] at h ⊢
      obtain ⟨m', hm', he⟩ := eval_enters ids m σ _ _ rfl h
      rw [← he] at h ⊢
      match m', h with
      | 0, h => simp [eval] at h
      | m' + 1, h =>
        simp only [eval] at h ⊢
        have h1 := ih m' (by omega) { σ with cflow := entF ids σ.cflow }
        rcases hx : eval q m' { σ with cflow := entF ids σ.cflow } _ with ⟨o, s⟩
        simp only [hx] at h h1
        have hs : s.cflow = entF ids σ.cflow := by
          cases o <;> first | exact absurd rfl h | exact h1 (by simp)
        cases o <;> simp only at h ⊢
        all_goals first
          | exact absurd rfl h
          | (rcases hy : eval q m' s (seqAll (ids.reverse.map .cfExit) (.lit .unit)) with ⟨o', s'⟩
             simp only [hy] at h
             have h3 := eval_exits ids.reverse m' s _ hy
             cases o' <;> simp only at h h3 ⊢ <;> first
               | exact absurd rfl h
               | rw [h3 (by simp), hs, extF_entF])

theorem cfPres_all (hq : ∀ d ∈ q.funs, CB d.body) : ∀ N, CfPres q N := by
  have key : ∀ N, ∀ k < N, CfPres q k := by
    intro N
    induction N with
    | zero => intro k hk; omega
    | succ N ih =>
      intro k hk σ f vs h
      match k with
      | 0 => simp [callFun] at h
      | k + 1 =>
        simp only [callFun] at h ⊢
        rcases hf : findFun q f with _ | d
        · rfl
        · simp only [hf] at h
          simp only
          split
          · rename_i hl
            simp only [hl, ↓reduceIte] at h
            have hd : d ∈ q.funs := List.mem_of_find?_eq_some hf
            have := cb_eval (N := k) (fun m hm => ih m (by omega)) d.body (hq d hd) k
              (Nat.le_refl _) { σ with locals := d.params.zip vs }
              (by intro h'; apply h; simp only [h'])
            exact this
          · rfl
  exact fun N => key (N + 1) N (by omega)

end Eval

/-! ## Woven code is balanced -/

mutual
/-- No control-flow counter operation. -/
def noEE : Expr → Bool
  | .lit _ | .var _ | .proceed none => true
  | .cfEnter _ | .cfExit _ | .cfDepth _ => false
  | .assign _ e | .ret e | .throw e | .emit e => noEE e
  | .letIn _ a b | .seq a b | .tryCatch a _ b | .tryFinally a b => noEE a && noEE b
  | .ite c a b => noEE c && noEE a && noEE b
  | .intrinsic _ es | .call _ es _ | .proceed (some es) => noEEL es

def noEEL : List Expr → Bool
  | [] => true
  | e :: es => noEE e && noEEL es
end

theorem noEEL_iff : ∀ es : List Expr, noEEL es = true ↔ ∀ e ∈ es, noEE e = true
  | [] => by simp [noEEL]
  | e :: es => by simp [noEEL, noEEL_iff es]

mutual
theorem cb_of_noEE : ∀ e : Expr, noEE e = true → CB e
  | .lit v, _ => .lit v
  | .var x, _ => .var x
  | .proceed es, _ => .proceed es
  | .cfDepth _, h => by simp [noEE] at h
  | .cfEnter _, h => by simp [noEE] at h
  | .cfExit _, h => by simp [noEE] at h
  | .assign x e, h => .assign x (cb_of_noEE e (by simpa [noEE] using h))
  | .ret e, h => .ret (cb_of_noEE e (by simpa [noEE] using h))
  | .throw e, h => .throw (cb_of_noEE e (by simpa [noEE] using h))
  | .emit e, h => .emit (cb_of_noEE e (by simpa [noEE] using h))
  | .letIn x a b, h => by
    simp only [noEE, Bool.and_eq_true] at h
    exact .letIn x (cb_of_noEE a h.1) (cb_of_noEE b h.2)
  | .seq a b, h => by
    simp only [noEE, Bool.and_eq_true] at h
    exact .seq (cb_of_noEE a h.1) (cb_of_noEE b h.2)
  | .tryCatch a x b, h => by
    simp only [noEE, Bool.and_eq_true] at h
    exact .tryCatch x (cb_of_noEE a h.1) (cb_of_noEE b h.2)
  | .tryFinally a b, h => by
    simp only [noEE, Bool.and_eq_true] at h
    exact .tryFinally (cb_of_noEE a h.1) (cb_of_noEE b h.2)
  | .ite c a b, h => by
    simp only [noEE, Bool.and_eq_true] at h
    exact .ite (cb_of_noEE c h.1.1) (cb_of_noEE a h.1.2) (cb_of_noEE b h.2)
  | .intrinsic op es, h => .intrinsic op (cbL_of_noEE es (by simpa [noEE] using h))
  | .call f es site, h => .call f (cbL_of_noEE es (by simpa [noEE] using h))

theorem cbL_of_noEE : ∀ es : List Expr, noEEL es = true → ∀ e ∈ es, CB e
  | [], _, _, he => by simp at he
  | e :: es, h, x, hx => by
    simp only [noEEL, Bool.and_eq_true] at h
    rcases List.mem_cons.1 hx with hxe | hx
    · rw [hxe]; exact cb_of_noEE e h.1
    · exact cbL_of_noEE es h.2 x hx
end

mutual
theorem noEE_of_userOK : ∀ e : Expr, e.userOK = true → noEE e = true
  | .lit _, _ | .var _, _ => rfl
  | .cfEnter _, h | .cfExit _, h | .cfDepth _, h | .proceed _, h => by simp [Expr.userOK] at h
  | .assign _ e, h | .ret e, h | .throw e, h | .emit e, h => by
    simp only [Expr.userOK, Bool.and_eq_true] at h
    simp only [noEE]
    first | exact noEE_of_userOK e h | exact noEE_of_userOK e h.2
  | .letIn _ a b, h | .seq a b, h | .tryCatch a _ b, h | .tryFinally a b, h => by
    simp only [Expr.userOK, Bool.and_eq_true] at h
    simp only [noEE, Bool.and_eq_true]
    first
      | exact ⟨noEE_of_userOK a h.1, noEE_of_userOK b h.2⟩
      | exact ⟨noEE_of_userOK a h.1.2, noEE_of_userOK b h.2⟩
  | .ite c a b, h => by
    simp only [Expr.userOK, Bool.and_eq_true] at h
    simp only [noEE, Bool.and_eq_true]
    exact ⟨⟨noEE_of_userOK c h.1.1, noEE_of_userOK a h.1.2⟩, noEE_of_userOK b h.2⟩
  | .intrinsic _ es, h => by
    simp only [Expr.userOK] at h
    simp only [noEE]; exact noEEL_of_userOKL es h
  | .call _ es _, h => by
    simp only [Expr.userOK, Bool.and_eq_true] at h
    simp only [noEE]; exact noEEL_of_userOKL es h.2

theorem noEEL_of_userOKL : ∀ es : List Expr, Expr.userOKL es = true → noEEL es = true
  | [], _ => rfl
  | e :: es, h => by
    simp only [Expr.userOKL, Bool.and_eq_true] at h
    simp only [noEEL, Bool.and_eq_true]
    exact ⟨noEE_of_userOK e h.1, noEEL_of_userOKL es h.2⟩
end

mutual
theorem noEE_of_adviceOK (b : Bool) : ∀ e : Expr, e.adviceOK b = true → noEE e = true
  | .lit _, _ | .var _, _ | .proceed none, _ => rfl
  | .cfEnter _, h | .cfExit _, h | .cfDepth _, h => by simp [Expr.adviceOK] at h
  | .proceed (some es), h => by
    simp only [Expr.adviceOK, Bool.and_eq_true] at h
    simp only [noEE]; exact noEEL_of_adviceOKL b es h.2
  | .assign _ e, h | .ret e, h | .throw e, h | .emit e, h => by
    simp only [Expr.adviceOK, Bool.and_eq_true] at h
    simp only [noEE]
    first | exact noEE_of_adviceOK b e h | exact noEE_of_adviceOK b e h.2
  | .letIn _ x y, h | .seq x y, h | .tryCatch x _ y, h | .tryFinally x y, h => by
    simp only [Expr.adviceOK, Bool.and_eq_true] at h
    simp only [noEE, Bool.and_eq_true]
    first
      | exact ⟨noEE_of_adviceOK b x h.1, noEE_of_adviceOK b y h.2⟩
      | exact ⟨noEE_of_adviceOK b x h.1.2, noEE_of_adviceOK b y h.2⟩
  | .ite c x y, h => by
    simp only [Expr.adviceOK, Bool.and_eq_true] at h
    simp only [noEE, Bool.and_eq_true]
    exact ⟨⟨noEE_of_adviceOK b c h.1.1, noEE_of_adviceOK b x h.1.2⟩, noEE_of_adviceOK b y h.2⟩
  | .intrinsic _ es, h => by
    simp only [Expr.adviceOK] at h
    simp only [noEE]; exact noEEL_of_adviceOKL b es h
  | .call _ es _, h => by
    simp only [Expr.adviceOK, Bool.and_eq_true] at h
    simp only [noEE]; exact noEEL_of_adviceOKL b es h.2

theorem noEEL_of_adviceOKL (b : Bool) : ∀ es : List Expr, Expr.adviceOKL b es = true → noEEL es = true
  | [], _ => rfl
  | e :: es, h => by
    simp only [Expr.adviceOKL, Bool.and_eq_true] at h
    simp only [noEEL, Bool.and_eq_true]
    exact ⟨noEE_of_adviceOK b e h.1, noEEL_of_adviceOKL b es h.2⟩
end

theorem noEEL_argVars (n : Nat) : noEEL (argVars n) = true := by
  rw [noEEL_iff]
  intro e he
  simp only [argVars, List.mem_map] at he
  obtain ⟨_, _, rfl⟩ := he
  rfl

mutual
theorem noEE_subst (K : FName) (a : Nat) : ∀ e : Expr, noEE e = true →
    noEE (substProceed K a e) = true
  | .lit _, _ | .var _, _ => rfl
  | .cfDepth _, h => by simp [noEE] at h
  | .proceed none, _ => by simp only [substProceed, noEE]; exact noEEL_argVars a
  | .proceed (some es), h => by
    simp only [noEE] at h
    simp only [substProceed, noEE]; exact noEEL_subst K a es h
  | .cfEnter _, h | .cfExit _, h => by simp [noEE] at h
  | .assign _ e, h | .ret e, h | .throw e, h | .emit e, h => by
    simp only [noEE] at h
    simp only [substProceed, noEE]; exact noEE_subst K a e h
  | .letIn _ x y, h | .seq x y, h | .tryCatch x _ y, h | .tryFinally x y, h => by
    simp only [noEE, Bool.and_eq_true] at h
    simp only [substProceed, noEE, Bool.and_eq_true]
    exact ⟨noEE_subst K a x h.1, noEE_subst K a y h.2⟩
  | .ite c x y, h => by
    simp only [noEE, Bool.and_eq_true] at h
    simp only [substProceed, noEE, Bool.and_eq_true]
    exact ⟨⟨noEE_subst K a c h.1.1, noEE_subst K a x h.1.2⟩, noEE_subst K a y h.2⟩
  | .intrinsic _ es, h | .call _ es _, h => by
    simp only [noEE] at h
    simp only [substProceed, noEE]; exact noEEL_subst K a es h

theorem noEEL_subst (K : FName) (a : Nat) : ∀ es : List Expr, noEEL es = true →
    noEEL (substProceedL K a es) = true
  | [], _ => rfl
  | e :: es, h => by
    simp only [noEEL, Bool.and_eq_true] at h
    simp only [substProceedL, noEEL, Bool.and_eq_true]
    exact ⟨noEE_subst K a e h.1, noEEL_subst K a es h.2⟩
end

def CBL (es : List Expr) : Prop := ∀ e ∈ es, CB e

theorem cbl_nil : CBL [] := fun _ h => by cases h

theorem cbl_cons {e : Expr} {es : List Expr} (h1 : CB e) (h2 : CBL es) : CBL (e :: es) := by
  intro x hx
  rcases List.mem_cons.1 hx with hx | hx
  · rw [hx]; exact h1
  · exact h2 x hx

theorem cbl_append {a b : List Expr} (ha : CBL a) (hb : CBL b) : CBL (a ++ b) := by
  intro x hx
  rcases List.mem_append.1 hx with hx | hx
  · exact ha x hx
  · exact hb x hx

theorem cbl_argVars (n : Nat) : CBL (argVars n) := cbL_of_noEE _ (noEEL_argVars n)

theorem cbl_units (n : Nat) : CBL (List.replicate n (Expr.lit .unit)) := by
  intro e he
  rw [List.eq_of_mem_replicate he]
  exact .lit _

theorem cb_advCall (o : Occ) (j : Nat) (r : Role) (g : Gen) {lead args : List Expr}
    (hl : CBL lead) (ha : CBL args) : CB (advCall o j r g lead args) := by
  unfold advCall
  refine .call _ (cbl_append hl ?_)
  split
  · exact ha
  · exact cbl_nil

theorem cb_guardCode (ids : List Nat) : ∀ (g : Guard) (xs : List Expr), CBL xs →
    CB (guardCode ids g xs)
  | .tt, _, _ => .lit _
  | .ff, _, _ => .lit _
  | .and g h, xs, hx => .ite (cb_guardCode ids g xs hx) (cb_guardCode ids h xs hx) (.lit _)
  | .or g h, xs, hx => .ite (cb_guardCode ids g xs hx) (.lit _) (cb_guardCode ids h xs hx)
  | .atom (.cflow _ _), _, _ => .intrinsic _ (cbl_cons (.lit _) (cbl_cons (.cfDepth _) cbl_nil))
  | .atom (.cflowBelow _ _), _, _ => .intrinsic _ (cbl_cons (.lit _) (cbl_cons (.cfDepth _) cbl_nil))
  | .atom (.args _ _), _, hx => .intrinsic _ hx
  | .atom (.test _), _, hx => .ite (.call _ hx) (.lit _) (.lit _)

theorem cbl_var1 (x : Name) : CBL [.var x] := cbl_cons (.var x) cbl_nil

theorem cb_layerCode (o : Occ) (j : Nat) (adv : Advice) {args : List Expr} {inner : Expr}
    (ha : CBL args) (hi : CB inner) : CB (layerCode o j adv args inner) := by
  rcases adv with ⟨b, a, ar, at', af⟩
  cases b <;> cases ar <;> cases at' <;> cases af <;> simp only [layerCode]
  all_goals repeat' (first
    | exact hi
    | exact cb_advCall _ _ _ _ cbl_nil ha
    | exact cb_advCall _ _ _ _ (cbl_var1 _) ha
    | apply CB.letIn | apply CB.seq | apply CB.tryCatch | apply CB.tryFinally
    | apply CB.throw | apply CB.var)

theorem cb_umWrap (o : Occ) (flag : Name) : ∀ (ums : List (Nat × Layer)) (b : Expr), CB b →
    CB (umWrap o flag ums b)
  | [], _, hb => hb
  | (j, l) :: rest, b, hb => by
    simp only [umWrap]
    apply cb_umWrap o flag rest
    rcases l with ⟨i, g, ⟨bf, a, ar, at', af⟩⟩
    cases at' <;> cases af <;> simp only []
    all_goals repeat' (first
      | exact hb
      | exact cb_advCall _ _ _ _ cbl_nil (cbl_units _)
      | exact cb_advCall _ _ _ _ (cbl_var1 _) (cbl_units _)
      | apply CB.tryCatch | apply CB.tryFinally | apply CB.seq | apply CB.ite
      | apply CB.throw | apply CB.var | apply CB.lit)

theorem cb_letsAll : ∀ (xs : List Name) (es : List Expr) (b : Expr), CBL es → CB b →
    CB (letsAll xs es b)
  | [], [], _, _, hb => hb
  | [], _ :: _, _, _, hb => hb
  | _ :: _, [], _, _, hb => hb
  | x :: xs, e :: es, b, he, hb => by
    simp only [letsAll]
    exact .letIn x (he e (List.mem_cons_self ..))
      (cb_letsAll xs es b (fun y hy => he y (List.mem_cons_of_mem _ hy)) hb)

theorem cb_layerDefs (o : Occ) (j : Nat) {adv : Advice} (hwf : adv.WF) :
    ∀ d ∈ layerDefs o j adv, CB d.body := by
  rcases adv with ⟨b, a, ar, at', af⟩
  obtain ⟨hb, ha, har, hat, haf⟩ := hwf
  intro d hd
  cases b <;> cases a <;> cases ar <;> cases at' <;> cases af <;>
    simp only [layerDefs, Option.map, Option.toList, List.nil_append, List.append_nil,
      List.cons_append, List.mem_cons, List.mem_nil_iff, or_false] at hd
  all_goals (repeat' (first | (rcases hd with rfl | hd) | (subst hd))) <;> first
    | exact cb_of_noEE _ (noEE_of_adviceOK false _ (hb o))
    | exact cb_of_noEE _ (noEE_subst _ _ _ (noEE_of_adviceOK true _ (ha o)))
    | exact cb_of_noEE _ (noEE_of_adviceOK false _ (har o))
    | exact cb_of_noEE _ (noEE_of_adviceOK false _ (hat o))
    | exact cb_of_noEE _ (noEE_of_adviceOK false _ (haf o))
    | (simp at hd)

theorem cb_kDefs (o : Occ) (ids : List Nat) {tgt : Expr} (ht : CB tgt) :
    ∀ (L : List Layer) (j : Nat), (∀ l ∈ L, l.adv.WF) → ∀ d ∈ kDefs o ids tgt j L, CB d.body
  | [], j, _, d, hd => by
    simp only [kDefs, List.mem_singleton] at hd
    subst hd; exact ht
  | l :: ls, j, hL, d, hd => by
    simp only [kDefs, List.cons_append, List.mem_cons, List.mem_append] at hd
    rcases hd with rfl | hd | hd
    · refine .ite (cb_guardCode ids _ _ (cbl_argVars _)) (cb_layerCode _ _ _ (cbl_argVars _) ?_)
        (.call _ (cbl_argVars _))
      split
      · exact .call _ (cbl_argVars _)
      · exact .call _ (cbl_argVars _)
    · exact cb_layerDefs o j (hL l (List.mem_cons_self ..)) d hd
    · exact cb_kDefs o ids ht ls (j + 1) (fun l' h => hL l' (List.mem_cons_of_mem _ h)) d hd

theorem cb_unframedCode (o : Occ) (f : NamedCall) {es : List Expr} (hes : CBL es) :
    ∀ (j : Nat) (L : List Layer), CB (unframedCode o f es j L)
  | _, [] => .call _ hes
  | j, l :: ls => cb_layerCode o j l.adv cbl_nil (cb_unframedCode o f hes (j + 1) ls)

theorem cb_unframedDefs (o : Occ) : ∀ (j : Nat) (L : List Layer), (∀ l ∈ L, l.adv.WF) →
    ∀ d ∈ unframedDefs o j L, CB d.body
  | _, [], _, d, hd => by simp [unframedDefs] at hd
  | j, l :: ls, hL, d, hd => by
    simp only [unframedDefs, List.mem_append] at hd
    rcases hd with hd | hd
    · exact cb_layerDefs o j (hL l (List.mem_cons_self ..)) d hd
    · exact cb_unframedDefs o (j + 1) ls (fun l' h => hL l' (List.mem_cons_of_mem _ h)) d hd

/-- Woven code and helpers of an expression are balanced. -/
def WCB (r : Expr × List FunDef) : Prop := CB r.1 ∧ ∀ d ∈ r.2, CB d.body

theorem cb_callCode (W : WEnv) (hW : ∀ o, ∀ l ∈ W.layers o, l.adv.WF) (o : Occ) (f : NamedCall)
    {es : List Expr} (hes : CBL es) : WCB (callCode W o f es) := by
  unfold callCode
  dsimp only
  split
  · exact ⟨.call _ hes, fun _ h => by cases h⟩
  · split
    · have hargs : CBL ((W.resolve (.user f.name) f.site).frameArgs es) := by
        have hfail : CBL [.throw (.lit undefError)] := by
          intro e he
          simp only [List.mem_singleton] at he
          subst e
          exact .throw (.lit _)
        cases W.resolve (.user f.name) f.site with
        | bound => exact hes
        | missingEarly => exact hfail
        | missingLate => exact cbl_append hes hfail
      refine ⟨.letIn _ (.lit _) (cb_umWrap _ _ _ _ (cb_letsAll _ _ _ hargs
        (.seq (.assign _ (.lit _)) (.wrap _ (.call _ ?_))))), ?_⟩
      · intro e he
        simp only [List.mem_map] at he
        obtain ⟨_, _, rfl⟩ := he
        exact .var _
      · exact cb_kDefs o _ (.call _ (cbl_argVars _)) _ 0 (hW o)
    · exact ⟨cb_unframedCode o f hes 0 _, cb_unframedDefs o 0 _ (hW o)⟩

theorem wcb_append {a b : List FunDef} (ha : ∀ d ∈ a, CB d.body) (hb : ∀ d ∈ b, CB d.body) :
    ∀ d ∈ a ++ b, CB d.body := by
  intro d hd
  rcases List.mem_append.1 hd with hd | hd
  · exact ha d hd
  · exact hb d hd

section WCB

variable (W : WEnv) (hW : ∀ o, ∀ l ∈ W.layers o, l.adv.WF)
include hW

mutual
theorem wcb_wE : ∀ (π : Pos) (e : Expr), e.userOK = true → WCB (wE W π e)
  | _, .lit _, _ => ⟨.lit _, fun _ h => by cases h⟩
  | _, .var _, _ => ⟨.var _, fun _ h => by cases h⟩
  | _, .cfEnter _, h | _, .cfExit _, h | _, .cfDepth _, h | _, .proceed _, h => by
    simp [Expr.userOK] at h
  | π, .assign x a, h => by
    simp only [Expr.userOK, Bool.and_eq_true] at h
    have := wcb_wE (π ++ [0]) a h.2
    exact ⟨.assign x this.1, this.2⟩
  | π, .ret a, h => by
    simp only [Expr.userOK] at h
    have := wcb_wE (π ++ [0]) a h
    exact ⟨.ret this.1, this.2⟩
  | π, .throw a, h => by
    simp only [Expr.userOK] at h
    have := wcb_wE (π ++ [0]) a h
    exact ⟨.throw this.1, this.2⟩
  | π, .emit a, h => by
    simp only [Expr.userOK] at h
    have := wcb_wE (π ++ [0]) a h
    exact ⟨.emit this.1, this.2⟩
  | π, .letIn x a b, h => by
    simp only [Expr.userOK, Bool.and_eq_true] at h
    have h1 := wcb_wE (π ++ [0]) a h.1.2
    have h2 := wcb_wE (π ++ [1]) b h.2
    exact ⟨.letIn x h1.1 h2.1, wcb_append h1.2 h2.2⟩
  | π, .seq a b, h => by
    simp only [Expr.userOK, Bool.and_eq_true] at h
    have h1 := wcb_wE (π ++ [0]) a h.1
    have h2 := wcb_wE (π ++ [1]) b h.2
    exact ⟨.seq h1.1 h2.1, wcb_append h1.2 h2.2⟩
  | π, .tryCatch a x b, h => by
    simp only [Expr.userOK, Bool.and_eq_true] at h
    have h1 := wcb_wE (π ++ [0]) a h.1.2
    have h2 := wcb_wE (π ++ [1]) b h.2
    exact ⟨.tryCatch x h1.1 h2.1, wcb_append h1.2 h2.2⟩
  | π, .tryFinally a b, h => by
    simp only [Expr.userOK, Bool.and_eq_true] at h
    have h1 := wcb_wE (π ++ [0]) a h.1
    have h2 := wcb_wE (π ++ [1]) b h.2
    exact ⟨.tryFinally h1.1 h2.1, wcb_append h1.2 h2.2⟩
  | π, .ite c a b, h => by
    simp only [Expr.userOK, Bool.and_eq_true] at h
    have h0 := wcb_wE (π ++ [0]) c h.1.1
    have h1 := wcb_wE (π ++ [1]) a h.1.2
    have h2 := wcb_wE (π ++ [2]) b h.2
    exact ⟨.ite h0.1 h1.1 h2.1, wcb_append (wcb_append h0.2 h1.2) h2.2⟩
  | π, .intrinsic op es, h => by
    simp only [Expr.userOK] at h
    have := wcb_wL π 0 es h
    exact ⟨.intrinsic op this.1, this.2⟩
  | π, .call f es site, h => by
    simp only [Expr.userOK, Bool.and_eq_true] at h
    obtain ⟨hf, hes⟩ := h
    have hl := wcb_wL π 0 es hes
    cases f with
    | aux _ _ _ => simp [FName.isUser] at hf
    | user s =>
      simp only [wE]
      have hc := cb_callCode W hW ⟨.call, π, s, es.length⟩ ⟨s, site⟩ hl.1
      exact ⟨hc.1, wcb_append hl.2 hc.2⟩

theorem wcb_wL : ∀ (π : Pos) (i : Nat) (es : List Expr), Expr.userOKL es = true →
    CBL (wL W π i es).1 ∧ ∀ d ∈ (wL W π i es).2, CB d.body
  | _, _, [], _ => ⟨cbl_nil, fun _ h => by cases h⟩
  | π, i, e :: es, h => by
    have _wf := hW
    simp only [Expr.userOKL, Bool.and_eq_true] at h
    have h1 := wcb_wE (π ++ [i]) e h.1
    have h2 := wcb_wL π (i + 1) es h.2
    exact ⟨cbl_cons h1.1 h2.1, wcb_append h1.2 h2.2⟩
end

theorem wcb_wFun (i : Nat) (d : FunDef) (hd : d.body.userOK = true) :
    CB (wFun W i d).1.body ∧ ∀ x ∈ (wFun W i d).2, CB x.body := by
  have hb := wcb_wE W hW [0, i, 0] d.body hd
  unfold wFun
  split
  · dsimp only
    split
    · exact hb
    · refine ⟨.wrap _ (.call _ ?_), wcb_append (wcb_append hb.2
        (cb_kDefs _ _ (.call _ (cbl_argVars _)) _ 0 (hW _))) ?_⟩
      · intro e he
        simp only [List.mem_map] at he
        obtain ⟨_, _, rfl⟩ := he
        exact .var _
      · intro x hx
        simp only [List.mem_singleton] at hx
        subst hx; exact hb.1
  · exact ⟨cb_of_noEE _ (noEE_of_userOK _ hd), fun _ h => by cases h⟩

theorem wcb_wFuns : ∀ (fs : List FunDef) (i : Nat), (∀ d ∈ fs, d.body.userOK = true) →
    (∀ d ∈ (wFuns W i fs).1, CB d.body) ∧ ∀ d ∈ (wFuns W i fs).2, CB d.body
  | [], _, _ => ⟨fun _ h => by simp [wFuns] at h, fun _ h => by simp [wFuns] at h⟩
  | d :: ds, i, h => by
    simp only [wFuns]
    have h1 := wcb_wFun W hW i d (h d (List.mem_cons_self ..))
    have h2 := wcb_wFuns ds (i + 1) (fun d' hd' => h d' (List.mem_cons_of_mem _ hd'))
    refine ⟨fun x hx => ?_, wcb_append h1.2 h2.2⟩
    rcases List.mem_cons.1 hx with hx | hx
    · rw [hx]; exact h1.1
    · exact h2.1 x hx

end WCB

theorem layersAt_wf {cfg : Config} (hc : WFConfig cfg) (ord : List Nat) (os : List Occ) (o : Occ) :
    ∀ l ∈ layersAt cfg ord os o, l.adv.WF := by
  intro l hl
  unfold layersAt at hl
  rw [List.mem_filterMap] at hl
  obtain ⟨i, _, hi⟩ := hl
  split at hi
  · cases hi
  · rename_i a ha
    have hmem := List.mem_of_getElem? ha
    dsimp only at hi
    split at hi
    · cases hi
    · simp only [Option.some.injEq] at hi
      subst hi
      exact hc.1 a hmem

/-- Every function and the main expression of the woven program are balanced. -/
theorem weave_cb {cfg : Config} {p q : Prog} (hp : WFProg p) (hc : WFConfig cfg)
    (hw : weave cfg p = .ok q) : (∀ d ∈ q.funs, CB d.body) ∧ CB q.main := by
  unfold weave at hw
  split at hw
  · cases hw
  · rename_i ord _
    simp only [Except.ok.injEq] at hw
    subst hw
    have hW : ∀ o, ∀ l ∈ ((weaveEnv cfg p ord) : WEnv).layers o, l.adv.WF :=
      fun o => layersAt_wf hc ord (occs p) o
    have hf := wcb_wFuns (weaveEnv cfg p ord) hW p.funs 0 (fun d hd => (hp.1 d hd).2.2.2)
    have hm := wcb_wE (weaveEnv cfg p ord) hW [1] p.main hp.2.2
    exact ⟨wcb_append (wcb_append hf.1 hf.2) hm.2, hm.1⟩

end AspectWeaver.Proofs
