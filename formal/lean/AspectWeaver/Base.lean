import AspectWeaver.Syntax

/-!
# Base semantics

A definitional interpreter with fuel. Every recursive call consumes one unit of
fuel; running out gives `Outcome.oof`. Evaluation is left to right and a non-value
outcome of a subterm propagates, except where a handler takes it:

* a function call turns `ret v` into the value `v` (the function boundary) and
  restores the caller's locals on every outcome;
* `tryCatch` handles only exceptions; `ret` passes through it;
* `tryFinally` runs its final block after a value, an exception or a `ret`; a
  non-value outcome of the final block replaces the pending one;
* out of fuel propagates without running handlers.
-/

namespace AspectWeaver

inductive Outcome where
  | val (v : Val)
  | exn (v : Val)
  | ret (v : Val)
  | oof
  deriving DecidableEq, Repr

structure St where
  globals : Name → Option Val
  /-- A stack of local bindings; the innermost binding comes first. -/
  locals : List (Name × Val)
  trace : List Val
  /-- Control-flow counters, one per condition id. -/
  cflow : Nat → Nat

def St.init : St := ⟨fun _ => none, [], [], fun _ => 0⟩

def lookupLocal (x : Name) : List (Name × Val) → Option Val
  | [] => none
  | (y, v) :: r => if x = y then some v else lookupLocal x r

def updateLocal (x : Name) (v : Val) : List (Name × Val) → Option (List (Name × Val))
  | [] => none
  | (y, w) :: r =>
    if x = y then some ((y, v) :: r)
    else match updateLocal x v r with
      | some r' => some ((y, w) :: r')
      | none => none

/-- Locals first, then globals. -/
def St.read (σ : St) (x : Name) : Option Val :=
  match lookupLocal x σ.locals with
  | some v => some v
  | none => σ.globals x

/-- Update the innermost local binding of `x`, or else the global `x`. -/
def St.write (σ : St) (x : Name) (v : Val) : St :=
  match updateLocal x v σ.locals with
  | some ls => { σ with locals := ls }
  | none => { σ with globals := fun y => if y = x then some v else σ.globals y }

def St.push (σ : St) (x : Name) (v : Val) : St := { σ with locals := (x, v) :: σ.locals }

def St.pop (σ : St) : St := { σ with locals := σ.locals.drop 1 }

def St.emit (σ : St) (v : Val) : St := { σ with trace := σ.trace ++ [v] }

def St.enter (σ : St) (id : Nat) : St :=
  { σ with cflow := fun k => if k = id then σ.cflow k + 1 else σ.cflow k }

def St.exit (σ : St) (id : Nat) : St :=
  { σ with cflow := fun k => if k = id then σ.cflow k - 1 else σ.cflow k }

def findFun (p : Prog) (f : FName) : Option FunDef :=
  p.funs.find? (fun d => d.name == f)

/-- A missing name aborts before or after its operands. A declared function
is resolved regardless of whether its method accepts the actual argument count. -/
inductive NameResolution where
  | bound | missingEarly | missingLate
  deriving DecidableEq

def Prog.resolve (p : Prog) (name : FName) (site : LookupSite := .ordinary) : NameResolution :=
  match name with
  | .aux .. => .bound
  | .user f =>
    if (findFun p (.user f)).isSome || (FName.user f).builtin?.isSome then .bound else
      match site, p.timing with
      | .ordinary, .late => .missingLate
      | _, _ => .missingEarly

theorem Prog.missingEarly_find {p : Prog} {f : FName} {site : LookupSite} (h : p.resolve f site = .missingEarly) :
    findFun p f = none := by
  cases f with
  | aux _ _ _ => contradiction
  | user s =>
    cases hf : findFun p (.user s) with
    | none => rfl
    | some d => simp [Prog.resolve, hf] at h

/-- An undeclared operator dispatches on the evaluated values without introducing
a source execution occurrence for its built-in implementation. -/
def FName.builtinOutcome (f : FName) (vs : List Val) : Outcome :=
  match f.builtin? with
  | none => .exn undefError
  | some op => match op.apply vs with
    | .ok v => .val v
    | .error x => .exn x

@[simp] theorem FName.builtinOutcome_ne_oof (f : FName) (vs : List Val) :
    f.builtinOutcome vs ≠ .oof := by
  unfold FName.builtinOutcome
  split
  · simp
  · split <;> simp

theorem Prog.missingEarly_outcome {p : Prog} {f : FName} {site : LookupSite} (h : p.resolve f site = .missingEarly)
    (vs : List Val) : f.builtinOutcome vs = .exn undefError := by
  cases f with
  | aux _ _ _ => contradiction
  | user s =>
    cases hb : (FName.user s).builtin? with
    | none => simp [FName.builtinOutcome, hb]
    | some op => simp [Prog.resolve, hb] at h

/-- The frame cannot enter on a missing name. Appending the failure on late lookup
preserves the positions and effects of all original operands. -/
def NameResolution.frameArgs (r : NameResolution) (es : List Expr) : List Expr :=
  match r with
  | .bound => es
  | .missingEarly => [.throw (.lit undefError)]
  | .missingLate => es ++ [.throw (.lit undefError)]

def FName.arityFailure : FName → Val
  | .user _ => noFunction
  | .aux .. => arityError

mutual
def eval (p : Prog) : Nat → St → Expr → Outcome × St
  | 0, σ, _ => (.oof, σ)
  | n + 1, σ, e =>
    match e with
    | .lit v => (.val v, σ)
    | .var x =>
      match σ.read x with
      | some v => (.val v, σ)
      | none => (.exn undefError, σ)
    | .assign x e =>
      match eval p n σ e with
      | (.val v, σ1) => (.val v, σ1.write x v)
      | r => r
    | .letIn x e b =>
      match eval p n σ e with
      | (.val v, σ1) =>
        let r := eval p n (σ1.push x v) b
        (r.1, r.2.pop)
      | r => r
    | .seq a b =>
      match eval p n σ a with
      | (.val _, σ1) => eval p n σ1 b
      | r => r
    | .ite c t f =>
      match eval p n σ c with
      | (.val (.bool true), σ1) => eval p n σ1 t
      | (.val (.bool false), σ1) => eval p n σ1 f
      | (.val _, σ1) => (.exn typeError, σ1)
      | r => r
    | .intrinsic op es =>
      match evalList p n σ es with
      | (.inl vs, σ1) =>
        match op.apply vs with
        | .ok v => (.val v, σ1)
        | .error x => (.exn x, σ1)
      | (.inr o, σ1) => (o, σ1)
    | .call f es site =>
      if p.resolve f site = .missingEarly then callFun p n σ f [] else
      match evalList p n σ es with
      | (.inl vs, σ1) => callFun p n σ1 f vs
      | (.inr o, σ1) => (o, σ1)
    | .ret e =>
      match eval p n σ e with
      | (.val v, σ1) => (.ret v, σ1)
      | r => r
    | .throw e =>
      match eval p n σ e with
      | (.val v, σ1) => (.exn v, σ1)
      | r => r
    | .tryCatch b x h =>
      match eval p n σ b with
      | (.exn v, σ1) =>
        let r := eval p n (σ1.push x v) h
        (r.1, r.2.pop)
      | r => r
    | .tryFinally b fin =>
      match eval p n σ b with
      | (.oof, σ1) => (.oof, σ1)
      | (o, σ1) =>
        match eval p n σ1 fin with
        | (.val _, σ2) => (o, σ2)
        | r => r
    | .emit e =>
      match eval p n σ e with
      | (.val v, σ1) => (.val .unit, σ1.emit v)
      | r => r
    | .proceed _ => (.exn proceedError, σ)
    | .cfEnter id => (.val .unit, σ.enter id)
    | .cfExit id => (.val .unit, σ.exit id)
    | .cfDepth id => (.val (.int (σ.cflow id)), σ)

def evalList (p : Prog) : Nat → St → List Expr → (List Val ⊕ Outcome) × St
  | 0, σ, _ => (.inr .oof, σ)
  | _ + 1, σ, [] => (.inl [], σ)
  | n + 1, σ, e :: es =>
    match eval p n σ e with
    | (.val v, σ1) =>
      match evalList p n σ1 es with
      | (.inl vs, σ2) => (.inl (v :: vs), σ2)
      | r => r
    | (o, σ1) => (.inr o, σ1)

def callFun (p : Prog) : Nat → St → FName → List Val → Outcome × St
  | 0, σ, _, _ => (.oof, σ)
  | n + 1, σ, f, vs =>
    match findFun p f with
    | none => (f.builtinOutcome vs, σ)
    | some d =>
      if d.params.length = vs.length then
        let r := eval p n { σ with locals := d.params.zip vs } d.body
        (match r.1 with
          | .ret v => .val v
          | o => o,
         { r.2 with locals := σ.locals })
      else (.exn f.arityFailure, σ)
end

/-- What a terminating run shows: its outcome, its trace and its final globals. -/
structure Obs where
  outcome : Outcome
  trace : List Val
  globals : Name → Option Val

/-- Outcome and trace only, for decidable checks. -/
def Obs.view (o : Obs) : Outcome × List Val := (o.outcome, o.trace)

def toObs (r : Outcome × St) : Option Obs :=
  if r.1 = .oof then none else some ⟨r.1, r.2.trace, r.2.globals⟩

/-- Run `main` from the given globals; `none` when out of fuel. -/
def baseRunFrom (p : Prog) (g : Name → Option Val) (n : Nat) : Option Obs :=
  toObs (eval p n { St.init with globals := g } p.main)

def baseRun (p : Prog) (n : Nat) : Option Obs := baseRunFrom p (fun _ => none) n

/-- Two fuel-indexed runs terminate with the same observations. -/
def ObsEquiv (r₁ r₂ : Nat → Option Obs) : Prop :=
  ∀ o, (∃ n, r₁ n = some o) ↔ (∃ m, r₂ m = some o)

/-- Two fuel-indexed computations reach the same non-out-of-fuel results. -/
def FuelEq {α : Type} (f g : Nat → Outcome × α) : Prop :=
  ∀ r : Outcome × α, r.1 ≠ .oof → ((∃ n, f n = r) ↔ (∃ n, g n = r))

end AspectWeaver
