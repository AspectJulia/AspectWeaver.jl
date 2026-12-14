import AspectWeaver.Reference
import AspectWeaver.Weave

/-!
# Statements: completion Advice

Each statement is a `Prop` definition; its proof is given separately under the
same name. The `finish_*` statements describe the exit Advice of one layer for any
way `run` executes Advice code.
-/

namespace AspectWeaver.Statements

open AspectWeaver

/-- Invariant: on normal exit AfterReturning receives the value and After runs; the
value of the layer is unchanged (docs: control-flow.md, "Advice at exit"). -/
def finish_normal : Prop :=
  ∀ (run : Gen → List Name → List Val → St → Outcome × St) (adv : Advice) (σ σ1 σ2 : St)
    (v u1 u2 : Val) (gr ga : Gen),
    adv.afterReturning = some gr → adv.after = some ga →
      run gr [.result] [v] σ = (.val u1, σ1) → run ga [] [] σ1 = (.val u2, σ2) →
        finish run adv σ (.val v) = (.val v, σ2)

/-- Invariant: a failure of Before, Around or the target runs AfterThrowing then After,
and the original exception reaches the caller (docs: control-flow.md, "Advice at
exit", failure table). -/
def finish_target_throws : Prop :=
  ∀ (run : Gen → List Name → List Val → St → Outcome × St) (adv : Advice) (σ σ1 σ2 : St)
    (e u1 u2 : Val) (gt ga : Gen),
    adv.afterThrowing = some gt → adv.after = some ga →
      run gt [.exn] [e] σ = (.val u1, σ1) → run ga [] [] σ1 = (.val u2, σ2) →
        finish run adv σ (.exn e) = (.exn e, σ2)

/-- Invariant: a failure of AfterReturning runs AfterThrowing then After, and the
AfterReturning exception reaches the caller (docs: control-flow.md, failure table). -/
def finish_ar_throws : Prop :=
  ∀ (run : Gen → List Name → List Val → St → Outcome × St) (adv : Advice) (σ σ1 σ2 σ3 : St)
    (v e' u2 u3 : Val) (gr gt ga : Gen),
    adv.afterReturning = some gr → adv.afterThrowing = some gt → adv.after = some ga →
      run gr [.result] [v] σ = (.exn e', σ1) → run gt [.exn] [e'] σ1 = (.val u2, σ2) →
        run ga [] [] σ2 = (.val u3, σ3) →
          finish run adv σ (.val v) = (.exn e', σ3)

/-- Invariant: a failure of AfterThrowing runs After, and the AfterThrowing exception
reaches the caller (docs: control-flow.md, failure table). -/
def finish_at_throws : Prop :=
  ∀ (run : Gen → List Name → List Val → St → Outcome × St) (adv : Advice) (σ σ1 σ2 : St)
    (e f u2 : Val) (gt ga : Gen),
    adv.afterThrowing = some gt → adv.after = some ga →
      run gt [.exn] [e] σ = (.exn f, σ1) → run ga [] [] σ1 = (.val u2, σ2) →
        finish run adv σ (.exn e) = (.exn f, σ2)

/-- Invariant: a failure of After takes precedence over the exception or value in
flight (docs: control-flow.md, failure table). -/
def finish_after_throws : Prop :=
  ∀ (run : Gen → List Name → List Val → St → Outcome × St) (adv : Advice) (σ σ1 σ2 : St)
    (o o1 : Outcome) (g : Val) (ga : Gen),
    adv.after = some ga →
      finish run { adv with after := none } σ o = (o1, σ1) → o1 ≠ .oof →
        run ga [] [] σ1 = (.exn g, σ2) →
          finish run adv σ o = (.exn g, σ2)

/-- Invariant: an explicit `return` in an execution body is the normal return of the
function; its value is what exit Advice observes (docs: control-flow.md, "Advice at
exit"). -/
def ref_exec_return_normal : Prop :=
  ∀ (E : REnv) (n : Nat) (fr : Frame) (σ σ1 : St) (i : Nat) (d : FunDef) (vs : List Val)
    (v : Val),
    evalR E n ⟨some [0, i, 0], fr.stack, none⟩ { σ with locals := d.params.zip vs } d.body =
        (.ret v, σ1) →
      runTarget E (n + 1) fr σ (.exec i d) vs = (.val v, { σ1 with locals := σ.locals })

/-- Invariant: a `return` that leaves a layer (for example from a call argument) runs
After, not AfterThrowing, and keeps the `return` (docs: control-flow.md, "Receiving the
final state of a layer", `Transferred`). -/
def finish_ret : Prop :=
  ∀ (run : Gen → List Name → List Val → St → Outcome × St) (adv : Advice) (σ : St) (v : Val),
    finish run adv σ (.ret v) =
      match adv.after with
      | none => (.ret v, σ)
      | some ga =>
        match run ga [] [] σ with
        | (.val _, σ1) => (.ret v, σ1)
        | r => r

/-- Invariant: evaluation of the callee and arguments is within the exception-monitoring
scope; when it fails before the layers are entered, the exit Advice of every layer
without a runtime condition observes the failure, inner first, without argument
information (docs: control-flow.md, "Advice at exit"). -/
def ref_setup_failure : Prop :=
  ∀ (E : REnv) (c : Ctx) (σ σ1 : St) (π : Pos) (f : NamedCall) (es : List Expr) (out : Outcome),
    c.pos = some π →
      let o : Occ := ⟨.call, π, f, es.length⟩
      framed (E.layers o) (E.entries o) = true → out ≠ .oof →
        (∃ n, evalListR E n c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 = (.inr out, σ1)) →
          FuelEq (fun n => evalR E n c σ (.call (.user f.name) es f.site))
            (fun n => unresolvedR E n c.stack σ1
              (((E.layers o).filter (·.guard.isTT)).reverse) o out)

/-- Invariant: with several Aspects the exit Advice of an inner layer runs first, and
the outcome leaving it is what the outer layer's exit Advice observes (docs:
control-flow.md, "Advice at exit"). -/
def ref_exit_inner_first : Prop :=
  ∀ (E : REnv) (fr : Frame) (σ : St) (l : Layer) (ls : List Layer) (t : Target)
    (vs : List Val),
    l.adv.before = none → l.adv.around = none →
      FuelEq (fun n => runLayers E n fr σ (l :: ls) t vs)
        (fun n =>
          match evalGuard E n fr σ l.guard vs with
          | (.inl true, σ1) =>
            let r := runLayers E n fr σ1 ls t vs
            finish (fun g lead vals σ' => runAdvice E n fr.stack σ' g fr.occ lead vals vs none)
              l.adv r.2 r.1
          | (.inl false, σ1) => runLayers E n fr σ1 ls t vs
          | (.inr o, σ1) => (o, σ1))

/-- Source operands entered in a terminating evaluation, including an operand that
throws or transfers control. Each step fixes the child position, fuel and entire state. -/
inductive OperandPrefix (E : REnv) (c : Ctx) :
    Nat → St → List Expr → Nat → Nat → (List Val ⊕ Outcome) → St → Prop where
  | nil : OperandPrefix E c (n + 1) σ [] i 0 (.inl []) σ
  | cons : evalR E n (c.child i) σ e = (.val v, s) →
      OperandPrefix E c n s es (i + 1) k a t →
      OperandPrefix E c (n + 1) σ (e :: es) i (k + 1) (a.map (v :: ·) id) t
  | exn : evalR E n (c.child i) σ e = (.exn v, s) →
      OperandPrefix E c (n + 1) σ (e :: es) i 1 (.inr (.exn v)) s
  | ret : evalR E n (c.child i) σ e = (.ret v, s) →
      OperandPrefix E c (n + 1) σ (e :: es) i 1 (.inr (.ret v)) s

/-- The counter counts a failing operand once; later operands never start. -/
def operandCount (E : REnv) (c : Ctx) : Nat → St → List Expr → Nat → Nat
  | 0, _, _, _ | _ + 1, _, [], _ => 0
  | n + 1, σ, e :: es, i =>
    match evalR E n (c.child i) σ e with
    | (.val _, s) => operandCount E c n s es (i + 1) + 1
    | _ => 1

/-- Fuel and state at entry to the original operand list; early resolution skips it. -/
def resolvedOperandStart (E : REnv) (n : Nat) (σ : St) (f : NamedCall) : Option (Nat × St) :=
  if E.prog.resolve (.user f.name) f.site = .missingEarly then none else some (n, σ)

/-- In an unframed call each successful Before passes its full state to the next
layer. An abrupt Before skips the operands. Exit Advice runs on the way back out. -/
def unframedOperandStart (E : REnv) (c : Ctx) (f : NamedCall) (o : Occ) :
    Nat → St → List Layer → Option (Nat × St)
  | 0, _, _ => none
  | n + 1, σ, [] => resolvedOperandStart E n σ f
  | n + 1, σ, l :: ls =>
    match l.adv.before with
    | none => unframedOperandStart E c f o n σ ls
    | some g =>
      match runAdvice E n c.stack σ g o [] [] [] none with
      | (.val _, s) => unframedOperandStart E c f o n s ls
      | _ => none

def callOperandStart (E : REnv) (c : Ctx) (σ : St) (f : NamedCall) (es : List Expr) :
    Nat → Option (Nat × St)
  | 0 => none
  | n + 1 =>
    match c.pos with
    | none => resolvedOperandStart E n σ f
    | some π =>
      let o : Occ := ⟨.call, π, f, es.length⟩
      if framed (E.layers o) (E.entries o) then resolvedOperandStart E n σ f
      else unframedOperandStart E c f o n σ (E.layers o)

/-- A reached list, including an empty list, has one fixed start. The prefix
derivation ends in the state of the actual list evaluation. -/
def CallerLocalsAt (E : REnv) (c : Ctx) (es : List Expr)
    (initial final : List (Name × Val)) : Option (Nat × St) → Prop
  | none => final = initial
  | some (k, s) =>
    let (a, t) := evalListR E k c s es 0
    s.locals = initial ∧ OperandPrefix E c k s es 0 (operandCount E c k s es 0) a t ∧
      final = t.locals

/-- The call fixes its operand entry state, remaining fuel and evaluated prefix.
A skipped list leaves the initial locals; a reached list leaves its final locals. -/
def ref_call_caller_locals : Prop :=
  ∀ (E : REnv) (n : Nat) (c : Ctx) (σ σ' : St) (f : NamedCall) (es : List Expr) (o : Outcome),
    evalR E n c σ (.call (.user f.name) es f.site) = (o, σ') → o ≠ .oof →
      CallerLocalsAt E c es σ.locals σ'.locals (callOperandStart E c σ f es n)

/-- Invariant: completion paths of call and execution are preserved (docs:
control-flow.md). The weave preserves the reference semantics for configurations
without runtime conditions. -/
def weave_correct_exit : Prop :=
  ∀ (cfg : Config) (p : Prog) (ord : List Nat),
    WFProg p → WFConfig cfg → cfg.order = .ok ord → NoRuntimeCond cfg →
      ObsEquiv (refRun cfg p) (wovenRun cfg p)

end AspectWeaver.Statements
