import AspectWeaver.Proofs.Layers
import AspectWeaver.Proofs.Balance
import AspectWeaver.Statements.Dynamic

namespace AspectWeaver.Proofs

open AspectWeaver AspectWeaver.Examples

section Recursion

abbrev RE (c : RCond) (k : Nat) : REnv := refEnv (cflowConfig c) (recursionProg k) [0]

def oE : Occ := ⟨.exec, [0, 0], "f", 1⟩
def oC : Occ := ⟨.call, [0, 0, 0, 1], "f", 1⟩
def fBody : Expr :=
  .ite (.prim .gt [.var (u "n"), .lit (.int 0)])
    (callU "f" [.prim .sub [.var (u "n"), .lit (.int 1)]]) (.lit .unit)
def fDef : FunDef := fn "f" ["n"] fBody
def gB : Gen := { withArgs := true, code := fun _ => .emit (.var (.arg 0)) }
def lE (c : RCond) : Layer := ⟨0, .atom c, { before := some gB }⟩

theorem countdown_succ (m : Nat) :
    countdown (m + 1) = .int ((m + 1 : Nat) : Int) :: countdown m := by
  simp [countdown, List.range_succ]

theorem re_layE (c : RCond) (k : Nat) : (RE c k).layers oE = [lE c] := rfl
theorem re_layC (c : RCond) (k : Nat) : (RE c k).layers oC = [] := rfl

theorem re_callR (c : RCond) (k n : Nat) (s : List Occ) (σ : St) (v : Val) :
    callR (RE c k) (n + 1) s σ "f" [v] =
      runLayers (RE c k) n ⟨oE, !((RE c k).entries oE).isEmpty,
        pushIf (!((RE c k).entries oE).isEmpty) oE s⟩ σ [lE c] (.exec 0 fDef) [v] := rfl

theorem re_layers (c : RCond) (k n : Nat) (fr : Frame) (σ : St) (t : Target) (vs : List Val)
    (b : Bool) (hg : evalGuard (RE c k) n fr σ (.atom c) vs = (.inl b, σ)) :
    runLayers (RE c k) (n + 1) fr σ [lE c] t vs =
      if b then runLayer (RE c k) n fr σ (lE c) [] t vs else runLayers (RE c k) n fr σ [] t vs := by
  simp only [runLayers, lE]
  rw [hg]
  cases b <;> rfl

theorem re_adv (c : RCond) (k n : Nat) (st : List Occ) (σ : St) (o : Occ) (v : Val)
    (ho : o.argc = 1) :
    runAdvice (RE c k) (n + 3) st σ gB o [] [] [v] none = (.val .unit, σ.emit v) := by
  obtain ⟨ok, op, on, oa⟩ := o
  simp only at ho; subst ho
  rfl

theorem re_before (c : RCond) (k n : Nat) (fr : Frame) (σ : St) (t : Target) (v : Val)
    (ho : fr.occ.argc = 1) :
    runLayer (RE c k) (n + 4) fr σ (lE c) [] t [v] =
      runLayers (RE c k) (n + 3) fr (σ.emit v) [] t [v] := by
  simp only [runLayer, lE]
  rw [finish_noExit _ ⟨rfl, rfl, rfl⟩]
  simp only [re_adv c k n _ σ _ v ho]

theorem re_target (c : RCond) (k n : Nat) (fr : Frame) (σ : St) (v : Val) :
    runLayers (RE c k) (n + 2) fr σ [] (.exec 0 fDef) [v] =
      (conv (evalR (RE c k) n ⟨some [0, 0, 0], fr.stack, none⟩
          { σ with locals := [(u "n", v)] } fBody).1,
       { (evalR (RE c k) n ⟨some [0, 0, 0], fr.stack, none⟩
          { σ with locals := [(u "n", v)] } fBody).2 with locals := σ.locals }) := rfl

theorem re_cond (c : RCond) (k n : Nat) (st : List Occ) (σ : St) (i : Int) :
    evalR (RE c k) (n + 5) ⟨some [0, 0, 0, 0], st, none⟩ { σ with locals := [(u "n", .int i)] }
      (.prim .gt [.var (u "n"), .lit (.int 0)]) =
      (.val (.bool (decide (0 < i))), { σ with locals := [(u "n", .int i)] }) := by
  show (if framed ((RE c k).layers _) ((RE c k).entries _) then _ else _) = _
  split <;> rfl

theorem re_body0 (c : RCond) (k n : Nat) (st : List Occ) (σ : St) :
    evalR (RE c k) (n + 6) ⟨some [0, 0, 0], st, none⟩ { σ with locals := [(u "n", .int 0)] } fBody =
      (.val .unit, { σ with locals := [(u "n", .int 0)] }) := by
  unfold fBody
  rw [evalR]
  erw [re_cond c k n st σ 0]
  rfl

theorem re_sub (c : RCond) (k n : Nat) (st : List Occ) (σ : St) (i : Int) :
    evalR (RE c k) (n + 5) ⟨some [0, 0, 0, 1, 0], st, none⟩ { σ with locals := [(u "n", .int i)] }
      (.prim .sub [.var (u "n"), .lit (.int 1)]) =
      (.val (.int (intResult i 1 (i - 1))), { σ with locals := [(u "n", .int i)] }) := by
  show (if framed ((RE c k).layers _) ((RE c k).entries _) then _ else _) = _
  split <;> rfl

def tBr : Expr := callU "f" [.prim .sub [.var (u "n"), .lit (.int 1)]]

theorem re_ite (c : RCond) (k n : Nat) (st : List Occ) (σ : St) (i : Int) (hi : 0 < i) :
    evalR (RE c k) (n + 9) ⟨some [0, 0, 0], st, none⟩ { σ with locals := [(u "n", .int i)] } fBody =
      evalR (RE c k) (n + 8) ⟨some [0, 0, 0, 1], st, none⟩ { σ with locals := [(u "n", .int i)] }
        tBr := by
  have h1 := re_cond c k (n + 3) st σ i
  simp only [decide_eq_true hi] at h1
  have h2 : evalR (RE c k) (n + 9) ⟨some [0, 0, 0], st, none⟩ { σ with locals := [(u "n", .int i)] } fBody =
      (match evalR (RE c k) (n + 8) ⟨some [0, 0, 0, 0], st, none⟩
          { σ with locals := [(u "n", .int i)] } (.prim .gt [.var (u "n"), .lit (.int 0)]) with
        | (.val (.bool true), σ1) => evalR (RE c k) (n + 8) ⟨some [0, 0, 0, 1], st, none⟩ σ1 tBr
        | (.val (.bool false), σ1) => evalR (RE c k) (n + 8) ⟨some [0, 0, 0, 2], st, none⟩ σ1 (.lit .unit)
        | (.val _, σ1) => (.exn typeError, σ1)
        | r => r) := rfl
  rw [h2, h1]

theorem re_bodyU (c : RCond) (k n : Nat) (st : List Occ) (σ : St) (i : Int)
    (hent : (RE c k).entries oC = []) :
    evalR (RE c k) (n + 8) ⟨some [0, 0, 0, 1], st, none⟩ { σ with locals := [(u "n", .int i)] } tBr =
      callR (RE c k) (n + 6) st { σ with locals := [(u "n", .int i)] } "f"
        [.int (intResult i 1 (i - 1))] := by
  show (if framed ((RE c k).layers oC) ((RE c k).entries oC) then _ else _) = _
  rw [re_layC, hent]
  change (match evalListR (RE c k) (n + 6) ⟨some [0, 0, 0, 1], st, none⟩
      { σ with locals := [(u "n", .int i)] } [.prim .sub [.var (u "n"), .lit (.int 1)]] 0 with
    | (.inl vs, σ1) => callR (RE c k) (n + 6) st σ1 "f" vs
    | (.inr o, σ1) => (o, σ1)) = _
  rw [evalListR]
  erw [re_sub c k n st σ i]
  rfl

theorem int_succ_sub (m : Nat) : ((m + 1 : Nat) : Int) - 1 = (m : Int) := by omega

theorem countdown_sub (m : Nat) :
    intResult ((m + 1 : Nat) : Int) 1 (((m + 1 : Nat) : Int) - 1) = (m : Int) := by
  rw [int_succ_sub]
  unfold intResult fitsInt64
  split <;> simp_all <;> omega

abbrev c1 : RCond := .cflow 0 (.exec (some "f"))

theorem c1_entE (k : Nat) : (RE c1 k).entries oE = [0] := rfl
theorem c1_entC (k : Nat) : (RE c1 k).entries oC = [] := rfl

theorem rec_c1 (k : Nat) : ∀ (m : Nat) (s : List Occ) (σ : St), ∃ N0, ∀ N, N0 ≤ N →
    callR (RE c1 k) N s σ "f" [.int (m : Int)] =
      (.val .unit, { σ with trace := σ.trace ++ countdown m }) := by
  intro m
  induction m with
  | zero =>
    intro s σ
    rw [show ((0 : Nat) : Int) = 0 from rfl]
    refine ⟨20, fun N hN => ?_⟩
    obtain ⟨M, rfl⟩ : ∃ M, N = M + 20 := ⟨N - 20, by omega⟩
    rw [re_callR, c1_entE]
    simp only [List.isEmpty_cons, Bool.not_false, pushIf, ↓reduceIte]
    rw [re_layers c1 k (M + 18) _ σ _ _ true rfl]
    simp only [↓reduceIte]
    rw [re_before c1 k (M + 14) _ σ _ _ rfl,
      re_target c1 k (M + 15), re_body0]
    cases σ; rfl
  | succ m ih =>
    intro s σ
    obtain ⟨N0, hN0⟩ := ih (oE :: s) { σ.emit (.int ((m + 1 : Nat) : Int)) with
      locals := [(u "n", .int ((m + 1 : Nat) : Int))] }
    refine ⟨N0 + 20, fun N hN => ?_⟩
    obtain ⟨M, rfl⟩ : ∃ M, N = M + 20 := ⟨N - 20, by omega⟩
    rw [re_callR, c1_entE]
    simp only [List.isEmpty_cons, Bool.not_false, pushIf, ↓reduceIte]
    rw [re_layers c1 k (M + 18) _ σ _ _ true rfl]
    simp only [↓reduceIte]
    rw [re_before c1 k (M + 14) _ σ _ _ rfl,
      re_target c1 k (M + 15), re_ite c1 k (M + 6) _ _ _ (by omega), re_bodyU c1 k (M + 6) _ _ _ rfl,
      countdown_sub, hN0 _ (by omega)]
    cases σ
    simp [St.emit, conv, countdown_succ]

abbrev c2 : RCond := .cflowBelow 0 (.exec (some "f"))
abbrev c3 : RCond := .cflowBelow 0 (.call (some "f") none)

theorem c2_entE (k : Nat) : (RE c2 k).entries oE = [0] := rfl
theorem c3_entE (k : Nat) : (RE c3 k).entries oE = [] := rfl
theorem c3_entC (k : Nat) : (RE c3 k).entries oC = [0] := rfl

theorem c3_bodyF (k n : Nat) (st : List Occ) (σ : St) (i : Int) :
    evalR (RE c3 k) (n + 8) ⟨some [0, 0, 0, 1], st, none⟩ { σ with locals := [(u "n", .int i)] } tBr =
      callR (RE c3 k) (n + 5) (oC :: st) { σ with locals := [(u "n", .int i)] } "f"
        [.int (intResult i 1 (i - 1))] :=
  rfl

/-- The stack holds an entry of condition `0`. -/
def HasE (c : RCond) (k : Nat) (s : List Occ) : Bool := s.any (fun x => ((RE c k).entries x).contains 0)

theorem rec_c2 (k : Nat) : ∀ (m : Nat) (s : List Occ) (σ : St), ∃ N0, ∀ N, N0 ≤ N →
    callR (RE c2 k) N s σ "f" [.int (m : Int)] =
      (.val .unit, { σ with trace := σ.trace ++
        (if HasE c2 k s then countdown m else (countdown m).drop 1) }) := by
  intro m
  induction m with
  | zero =>
    intro s σ
    rw [show ((0 : Nat) : Int) = 0 from rfl]
    refine ⟨20, fun N hN => ?_⟩
    obtain ⟨M, rfl⟩ : ∃ M, N = M + 20 := ⟨N - 20, by omega⟩
    rw [re_callR, c2_entE]
    simp only [List.isEmpty_cons, Bool.not_false, pushIf, ↓reduceIte]
    rw [re_layers c2 k (M + 18) _ σ _ _ (HasE c2 k s) rfl]
    cases hb : HasE c2 k s
    · simp only [Bool.false_eq_true, ↓reduceIte]
      rw [re_target c2 k (M + 16), re_body0]
      cases σ; simp [countdown, conv]
    · simp only [↓reduceIte]
      rw [re_before c2 k (M + 14) _ σ _ _ rfl, re_target c2 k (M + 15), re_body0]
      cases σ; rfl
  | succ m ih =>
    intro s σ
    obtain ⟨N0, hN0⟩ := ih (oE :: s) { σ.emit (.int ((m + 1 : Nat) : Int)) with
      locals := [(u "n", .int ((m + 1 : Nat) : Int))] }
    obtain ⟨N1, hN1⟩ := ih (oE :: s) { σ with locals := [(u "n", .int ((m + 1 : Nat) : Int))] }
    have hE : HasE c2 k (oE :: s) = true := by simp [HasE, c2_entE]
    refine ⟨N0 + N1 + 20, fun N hN => ?_⟩
    obtain ⟨M, rfl⟩ : ∃ M, N = M + 20 := ⟨N - 20, by omega⟩
    rw [re_callR, c2_entE]
    simp only [List.isEmpty_cons, Bool.not_false, pushIf, ↓reduceIte]
    rw [re_layers c2 k (M + 18) _ σ _ _ (HasE c2 k s) rfl]
    cases hb : HasE c2 k s
    · simp only [Bool.false_eq_true, ↓reduceIte]
      rw [re_target c2 k (M + 16), re_ite c2 k (M + 7) _ _ _ (by omega),
        re_bodyU c2 k (M + 7) _ _ _ rfl, countdown_sub, hN1 _ (by omega), hE]
      cases σ
      simp [conv, countdown_succ]
    · simp only [↓reduceIte]
      rw [re_before c2 k (M + 14) _ σ _ _ rfl, re_target c2 k (M + 15),
        re_ite c2 k (M + 6) _ _ _ (by omega), re_bodyU c2 k (M + 6) _ _ _ rfl, countdown_sub,
        hN0 _ (by omega), hE]
      cases σ
      simp [St.emit, conv, countdown_succ]

theorem rec_c3 (k : Nat) : ∀ (m : Nat) (s : List Occ) (σ : St), HasE c3 k s = true → ∃ N0, ∀ N, N0 ≤ N →
    callR (RE c3 k) N s σ "f" [.int (m : Int)] =
      (.val .unit, { σ with trace := σ.trace ++ countdown m }) := by
  intro m
  induction m with
  | zero =>
    intro s σ hs
    rw [show ((0 : Nat) : Int) = 0 from rfl]
    refine ⟨20, fun N hN => ?_⟩
    obtain ⟨M, rfl⟩ : ∃ M, N = M + 20 := ⟨N - 20, by omega⟩
    rw [re_callR, c3_entE]
    simp only [List.isEmpty_nil, Bool.not_true, pushIf, Bool.false_eq_true, ↓reduceIte]
    rw [re_layers c3 k (M + 18) _ σ _ _ true (by rw [← hs]; rfl)]
    simp only [↓reduceIte]
    rw [re_before c3 k (M + 14) _ σ _ _ rfl, re_target c3 k (M + 15), re_body0]
    cases σ; rfl
  | succ m ih =>
    intro s σ hs
    have hC : HasE c3 k (oC :: s) = true := by simp [HasE, c3_entC]
    obtain ⟨N0, hN0⟩ := ih (oC :: s) { σ.emit (.int ((m + 1 : Nat) : Int)) with
      locals := [(u "n", .int ((m + 1 : Nat) : Int))] } hC
    refine ⟨N0 + 20, fun N hN => ?_⟩
    obtain ⟨M, rfl⟩ : ∃ M, N = M + 20 := ⟨N - 20, by omega⟩
    rw [re_callR, c3_entE]
    simp only [List.isEmpty_nil, Bool.not_true, pushIf, Bool.false_eq_true, ↓reduceIte]
    rw [re_layers c3 k (M + 18) _ σ _ _ true (by rw [← hs]; rfl)]
    simp only [↓reduceIte]
    rw [re_before c3 k (M + 14) _ σ _ _ rfl, re_target c3 k (M + 15),
      re_ite c3 k (M + 6) _ _ _ (by omega), c3_bodyF k (M + 6), countdown_sub, hN0 _ (by omega)]
    cases σ
    simp [St.emit, conv, countdown_succ]

def oM : Occ := ⟨.call, [1], "f", 1⟩

theorem main_u (c : RCond) (k n : Nat) (σ : St) (hent : (RE c k).entries oM = []) :
    evalR (RE c k) (n + 4) mainCtx σ (recursionProg k).main =
      callR (RE c k) (n + 2) [] σ "f" [.int (k : Int)] := by
  show (if framed ((RE c k).layers oM) ((RE c k).entries oM) then _ else _) = _
  rw [show (RE c k).layers oM = [] from rfl, hent]
  rfl

theorem main_c3 (k n : Nat) (σ : St) :
    evalR (RE c3 k) (n + 5) mainCtx σ (recursionProg k).main =
      callR (RE c3 k) (n + 2) [oM] σ "f" [.int (k : Int)] := rfl

end Recursion

theorem refRun_RE (c : RCond) (k n : Nat) :
    refRun (cflowConfig c) (recursionProg k) n =
      toObs (evalR (RE c k) n mainCtx { St.init with globals := fun _ => none }
        (recursionProg k).main) := rfl

theorem ref_cflow_recursion : Statements.ref_cflow_recursion := by
  intro k
  refine ⟨?_, ?_, ?_⟩
  · obtain ⟨N0, h⟩ := rec_c1 k k [] { St.init with globals := fun _ => none }
    refine ⟨N0 + 4, ⟨.val .unit, countdown k, fun _ => none⟩, ?_, rfl⟩
    rw [refRun_RE, main_u c1 k N0 _ rfl, h _ (by omega)]
    rfl
  · obtain ⟨N0, h⟩ := rec_c2 k k [] { St.init with globals := fun _ => none }
    refine ⟨N0 + 4, ⟨.val .unit, (countdown k).drop 1, fun _ => none⟩, ?_, rfl⟩
    rw [refRun_RE, main_u c2 k N0 _ rfl, h _ (by omega)]
    rfl
  · obtain ⟨N0, h⟩ := rec_c3 k k [oM] { St.init with globals := fun _ => none } rfl
    refine ⟨N0 + 5, ⟨.val .unit, countdown k, fun _ => none⟩, ?_, rfl⟩
    rw [refRun_RE, main_c3 k N0, h _ (by omega)]
    rfl

/-! ### Guards in the reference semantics -/

theorem ref_guard_false_skips : Statements.ref_guard_false_skips := by
  intro E fr σ σ1 l ls t vs ⟨n0, hn0⟩ r hr
  have hG : ∀ k, n0 ≤ k → evalGuard E k fr σ l.guard vs = (.inl false, σ1) := fun k hk => by
    rw [(ref_mono_all E n0).2.2.2.2.2.2.2.2.1 k fr σ l.guard vs hk (by simp [hn0]), hn0]
  constructor
  · rintro ⟨n, hn⟩
    match n, hn with
    | 0, hn => simp [runLayers] at hn; subst hn; exact absurd rfl hr
    | k + 1, hn =>
      simp only [runLayers] at hn
      rcases hx : evalGuard E k fr σ l.guard vs with ⟨b | o, s⟩
      · have hk := (ref_mono_all E k).2.2.2.2.2.2.2.2.1 (max k n0) fr σ l.guard vs
          (Nat.le_max_left _ _) (by simp [hx])
        rw [hG _ (Nat.le_max_right _ _), hx] at hk
        simp only [Prod.mk.injEq, Sum.inl.injEq] at hk
        obtain ⟨rfl, rfl⟩ := hk
        rw [hx] at hn
        exact ⟨k, hn⟩
      · rw [hx] at hn
        simp only at hn
        by_cases ho : o = .oof
        · subst ho; subst hn; exact absurd rfl hr
        · have hk := (ref_mono_all E k).2.2.2.2.2.2.2.2.1 (max k n0) fr σ l.guard vs
            (Nat.le_max_left _ _) (by simp [hx, ho])
          rw [hG _ (Nat.le_max_right _ _), hx] at hk
          simp at hk
  · rintro ⟨k, hk⟩
    simp only at hk
    refine ⟨max k n0 + 1, ?_⟩
    simp only [runLayers, hG _ (Nat.le_max_right _ _)]
    rw [(ref_mono_all E k).2.2.2.2.1 _ _ _ _ _ _ (Nat.le_max_left _ _) (by rw [hk]; exact hr), hk]

theorem ref_guard_current_args : Statements.ref_guard_current_args := by
  intro E s fr σ l ls t vs vs'
  have base : ∀ k, evalR E (k + 1) ⟨none, s, some (⟨l :: ls, t, fr⟩, vs)⟩ σ
      (.proceed (some (vs'.map .lit))) =
      if vs'.length < k then
        (if vs'.length = fr.occ.argc then runLayers E k fr σ (l :: ls) t vs'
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
          exact ⟨k, hn⟩
        · simp only [h, ↓reduceIte] at hn
          subst hn; exact absurd rfl hr
    · rintro ⟨k, hk⟩
      refine ⟨max k (fr.occ.argc + 1) + 1, ?_⟩
      rw [base, hlen]
      have : fr.occ.argc < max k (fr.occ.argc + 1) := by omega
      simp only [this, ↓reduceIte]
      rw [(ref_mono_all E k).2.2.2.2.1 _ _ _ _ _ _ (Nat.le_max_left _ _) (by rw [hk]; exact hr), hk]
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

/-! ### Restoring the control-flow counters -/

theorem weave_cflow_restored : Statements.weave_cflow_restored := by
  intro cfg p q hp hc hw n σ h
  obtain ⟨hq, hm⟩ := weave_cb hp hc hw
  exact cb_eval (N := n) (fun m _ => cfPres_all hq m) q.main hm n (Nat.le_refl _) σ h

/-! ### Correctness of the weave with runtime conditions -/

theorem weave_correct_from : Statements.weave_correct_from := by
  intro cfg p ord g hp hc ho o
  have S := setting_weave (ord := ord) hp hc
  have hin := wovenProg_main (cfg := cfg) (ord := ord) hp
  have hσ : strip { St.init with globals := g } = { St.init with globals := g } := rfl
  obtain ⟨F, B⟩ := simulation S hp.2.2 hin hσ rfl
  simp only [refRunFrom, ho, wovenRunFrom, weave_eq ho, baseRunFrom, mainCtx]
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
