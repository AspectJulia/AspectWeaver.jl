import AspectWeaver.Aspect

/-!
# Reference semantics

Interprets the input program directly under a configuration. It evaluates like the
base semantics and, at every call and execution occurrence, runs the layers of the
Aspects that select it.

* `Ctx.pos` is the position of the expression in the input program, or `none` in
  Advice code: calls in Advice code are not call occurrences, but the executions they
  reach still are.
* A framed call enters its layers once its name and operands have been resolved.
  A missing name fails before the operands on early lookup and after them on late
  lookup. Unconditional exit Advice observes either setup failure, inner first,
  with `unit` standing for unavailable argument information.
* An unframed call (only Advice that reads no arguments, no Around, no condition)
  keeps the native call inside its layers, so Before runs before the operands.
* A layer runs Before, then Around (with `proceed` continuing into the lower layers)
  or the lower layers, then AfterReturning; AfterThrowing observes exceptions from all
  of these and After runs on every exit (`finish`).
* `proceed` is defunctionalized: the context holds the remaining layers, the target
  and the current arguments.
* Control-flow conditions are read from the stack of active entry occurrences.
-/

namespace AspectWeaver

structure REnv where
  cfg : Config
  ord : List Nat
  prog : Prog
  os : List Occ

def REnv.layers (E : REnv) (o : Occ) : List Layer := layersAt E.cfg E.ord E.os o

def REnv.entries (E : REnv) (o : Occ) : List Nat := entryIds E.cfg E.os o

/-- What the innermost layer runs: a program function, or the body of an execution
with new bindings (no new dispatch). -/
inductive Target where
  | call (f : String)
  | exec (i : Nat) (d : FunDef)

/-- The occurrence whose layers are running. `stack` holds the active control-flow
entry occurrences, innermost first; it includes `occ` when `pushed`. -/
structure Frame where
  occ : Occ
  pushed : Bool
  stack : List Occ

structure Cont where
  rest : List Layer
  target : Target
  frame : Frame

structure Ctx where
  pos : Option Pos
  stack : List Occ
  proceed : Option (Cont × List Val)

def Ctx.child (c : Ctx) (k : Nat) : Ctx := { c with pos := c.pos.map (· ++ [k]) }

def findUserAux (f : String) : List (Nat × FunDef) → Option (Nat × FunDef)
  | [] => none
  | (i, d) :: r => if d.name = .user f then some (i, d) else findUserAux f r

def findUser (p : Prog) (f : String) : Option (Nat × FunDef) :=
  findUserAux f (indexed p.funs 0)

def pushIf (pushed : Bool) (o : Occ) (s : List Occ) : List Occ :=
  if pushed then o :: s else s

/-- AfterReturning, AfterThrowing and After of one layer applied to the outcome of
the layer body. `run g lead vals σ` runs the Advice code `g` with the leading
parameters `lead` bound to `vals`. -/
def finish (run : Gen → List Name → List Val → St → Outcome × St) (adv : Advice)
    (σ : St) (o : Outcome) : Outcome × St :=
  let r1 : Outcome × St :=
    match o, adv.afterReturning with
    | .val v, some g =>
      match run g [.result] [v] σ with
      | (.val _, σ') => (.val v, σ')
      | r => r
    | o, _ => (o, σ)
  let r2 : Outcome × St :=
    match r1.1, adv.afterThrowing with
    | .exn e, some g =>
      match run g [.exn] [e] r1.2 with
      | (.val _, σ') => (.exn e, σ')
      | r => r
    | o, _ => (o, r1.2)
  match r2.1, adv.after with
  | .oof, _ => r2
  | o, some g =>
    match run g [] [] r2.2 with
    | (.val _, σ') => (o, σ')
    | r => r
  | _, none => r2

mutual
def evalR (E : REnv) : Nat → Ctx → St → Expr → Outcome × St
  | 0, _, σ, _ => (.oof, σ)
  | n + 1, c, σ, e =>
    match e with
    | .lit v => (.val v, σ)
    | .var x =>
      match σ.read x with
      | some v => (.val v, σ)
      | none => (.exn undefError, σ)
    | .assign x e =>
      match evalR E n (c.child 0) σ e with
      | (.val v, σ1) => (.val v, σ1.write x v)
      | r => r
    | .letIn x e b =>
      match evalR E n (c.child 0) σ e with
      | (.val v, σ1) =>
        let r := evalR E n (c.child 1) (σ1.push x v) b
        (r.1, r.2.pop)
      | r => r
    | .seq a b =>
      match evalR E n (c.child 0) σ a with
      | (.val _, σ1) => evalR E n (c.child 1) σ1 b
      | r => r
    | .ite i t f =>
      match evalR E n (c.child 0) σ i with
      | (.val (.bool true), σ1) => evalR E n (c.child 1) σ1 t
      | (.val (.bool false), σ1) => evalR E n (c.child 2) σ1 f
      | (.val _, σ1) => (.exn typeError, σ1)
      | r => r
    | .intrinsic op es =>
      match evalListR E n c σ es 0 with
      | (.inl vs, σ1) =>
        match op.apply vs with
        | .ok v => (.val v, σ1)
        | .error x => (.exn x, σ1)
      | (.inr o, σ1) => (o, σ1)
    | .call f es site =>
      match f, c.pos with
      | .user s, some π =>
        let o : Occ := ⟨.call, π, s, es.length⟩
        let L := E.layers o
        let ids := E.entries o
        if framed L ids then
          match evalListR E n c σ ((E.prog.resolve (.user s) site).frameArgs es) 0 with
          | (.inl vs, σ1) =>
            let pushed := !ids.isEmpty
            runLayers E n ⟨o, pushed, pushIf pushed o c.stack⟩ σ1 L (.call s) vs
          | (.inr out, σ1) =>
            unresolvedR E n c.stack σ1 ((L.filter (·.guard.isTT)).reverse) o out
        else runU E n c σ L ⟨s, site⟩ es o
      | .user s, none =>
        if E.prog.resolve (.user s) site = .missingEarly then (.exn undefError, σ) else
        match evalListR E n c σ es 0 with
        | (.inl vs, σ1) => callR E n c.stack σ1 s vs
        | (.inr o, σ1) => (o, σ1)
      | .aux .., _ =>
        match evalListR E n c σ es 0 with
        | (.inl _, σ1) => (.exn noFunction, σ1)
        | (.inr o, σ1) => (o, σ1)
    | .ret e =>
      match evalR E n (c.child 0) σ e with
      | (.val v, σ1) => (.ret v, σ1)
      | r => r
    | .throw e =>
      match evalR E n (c.child 0) σ e with
      | (.val v, σ1) => (.exn v, σ1)
      | r => r
    | .tryCatch b x h =>
      match evalR E n (c.child 0) σ b with
      | (.exn v, σ1) =>
        let r := evalR E n (c.child 1) (σ1.push x v) h
        (r.1, r.2.pop)
      | r => r
    | .tryFinally b fin =>
      match evalR E n (c.child 0) σ b with
      | (.oof, σ1) => (.oof, σ1)
      | (o, σ1) =>
        match evalR E n (c.child 1) σ1 fin with
        | (.val _, σ2) => (o, σ2)
        | r => r
    | .emit e =>
      match evalR E n (c.child 0) σ e with
      | (.val v, σ1) => (.val .unit, σ1.emit v)
      | r => r
    | .proceed none =>
      match c.proceed with
      | some (k, vs) => runLayers E n k.frame σ k.rest k.target vs
      | none => (.exn proceedError, σ)
    | .proceed (some es) =>
      match c.proceed with
      | some (k, _) =>
        match evalListR E n c σ es 0 with
        | (.inl vs, σ1) =>
          if vs.length = k.frame.occ.argc then runLayers E n k.frame σ1 k.rest k.target vs
          else (.exn arityError, σ1)
        | (.inr o, σ1) => (o, σ1)
      | none => (.exn proceedError, σ)
    | .cfEnter id => (.val .unit, σ.enter id)
    | .cfExit id => (.val .unit, σ.exit id)
    | .cfDepth id => (.val (.int (σ.cflow id)), σ)

/-- Operands left to right; operand `k` is child `i + k` of the context position. -/
def evalListR (E : REnv) : Nat → Ctx → St → List Expr → Nat → (List Val ⊕ Outcome) × St
  | 0, _, σ, _, _ => (.inr .oof, σ)
  | _ + 1, _, σ, [], _ => (.inl [], σ)
  | n + 1, c, σ, e :: es, i =>
    match evalR E n (c.child i) σ e with
    | (.val v, σ1) =>
      match evalListR E n c σ1 es (i + 1) with
      | (.inl vs, σ2) => (.inl (v :: vs), σ2)
      | r => r
    | (o, σ1) => (.inr o, σ1)

/-- A call of the program function `f`: its execution occurrence and layers. -/
def callR (E : REnv) : Nat → List Occ → St → String → List Val → Outcome × St
  | 0, _, σ, _, _ => (.oof, σ)
  | n + 1, stack, σ, f, vs =>
    match findUser E.prog f with
    | none => ((FName.user f).builtinOutcome vs, σ)
    | some (i, d) =>
      if d.params.length = vs.length then
        let o : Occ := ⟨.exec, [0, i], f, d.params.length⟩
        let ids := E.entries o
        let pushed := !ids.isEmpty
        runLayers E n ⟨o, pushed, pushIf pushed o stack⟩ σ (E.layers o) (.exec i d) vs
      else (.exn noFunction, σ)

def runTarget (E : REnv) : Nat → Frame → St → Target → List Val → Outcome × St
  | 0, _, σ, _, _ => (.oof, σ)
  | n + 1, fr, σ, .call f, vs => callR E n fr.stack σ f vs
  | n + 1, fr, σ, .exec i d, vs =>
    let r := evalR E n ⟨some [0, i, 0], fr.stack, none⟩
      { σ with locals := d.params.zip vs } d.body
    (match r.1 with
      | .ret v => .val v
      | o => o,
     { r.2 with locals := σ.locals })

def runLayers (E : REnv) : Nat → Frame → St → List Layer → Target → List Val →
    Outcome × St
  | 0, _, σ, _, _, _ => (.oof, σ)
  | n + 1, fr, σ, [], t, vs => runTarget E n fr σ t vs
  | n + 1, fr, σ, l :: ls, t, vs =>
    match evalGuard E n fr σ l.guard vs with
    | (.inl true, σ1) => runLayer E n fr σ1 l ls t vs
    | (.inl false, σ1) => runLayers E n fr σ1 ls t vs
    | (.inr o, σ1) => (o, σ1)

def runLayer (E : REnv) : Nat → Frame → St → Layer → List Layer → Target → List Val →
    Outcome × St
  | 0, _, σ, _, _, _, _ => (.oof, σ)
  | n + 1, fr, σ, l, ls, t, vs =>
    let r1 : Outcome × St :=
      match l.adv.before with
      | some g => runAdvice E n fr.stack σ g fr.occ [] [] vs none
      | none => (.val .unit, σ)
    let r2 : Outcome × St :=
      match r1.1 with
      | .val _ =>
        match l.adv.around with
        | some g => runAdvice E n fr.stack r1.2 g fr.occ [] [] vs (some (⟨ls, t, fr⟩, vs))
        | none => runLayers E n fr r1.2 ls t vs
      | o => (o, r1.2)
    finish (fun g lead vals σ' => runAdvice E n fr.stack σ' g fr.occ lead vals vs none)
      l.adv r2.2 r2.1

/-- Unframed call: each layer wraps the evaluation of the operands and the call. -/
def runU (E : REnv) : Nat → Ctx → St → List Layer → NamedCall → List Expr → Occ →
    Outcome × St
  | 0, _, σ, _, _, _, _ => (.oof, σ)
  | n + 1, c, σ, [], f, es, _ =>
    if E.prog.resolve (.user f.name) f.site = .missingEarly then (.exn undefError, σ) else
    match evalListR E n c σ es 0 with
    | (.inl vs, σ1) => callR E n c.stack σ1 f vs
    | (.inr o, σ1) => (o, σ1)
  | n + 1, c, σ, l :: ls, f, es, o =>
    let r1 : Outcome × St :=
      match l.adv.before with
      | some g => runAdvice E n c.stack σ g o [] [] [] none
      | none => (.val .unit, σ)
    let r2 : Outcome × St :=
      match r1.1 with
      | .val _ => runU E n c r1.2 ls f es o
      | out => (out, r1.2)
    finish (fun g lead vals σ' => runAdvice E n c.stack σ' g o lead vals [] none)
      l.adv r2.2 r2.1

/-- Exit Advice of the given layers (inner first) for a failure of name or operand resolution. -/
def unresolvedR (E : REnv) : Nat → List Occ → St → List Layer → Occ → Outcome →
    Outcome × St
  | 0, _, σ, _, _, _ => (.oof, σ)
  | _ + 1, _, σ, [], _, out => (out, σ)
  | n + 1, stack, σ, l :: ls, o, out =>
    let r := finish
      (fun g lead vals σ' =>
        runAdvice E n stack σ' g o lead vals (List.replicate o.argc .unit) none)
      l.adv σ out
    unresolvedR E n stack r.2 ls o r.1

def evalGuard (E : REnv) : Nat → Frame → St → Guard → List Val → (Bool ⊕ Outcome) × St
  | 0, _, σ, _, _ => (.inr .oof, σ)
  | _ + 1, _, σ, .tt, _ => (.inl true, σ)
  | _ + 1, _, σ, .ff, _ => (.inl false, σ)
  | n + 1, fr, σ, .and g h, vs =>
    match evalGuard E n fr σ g vs with
    | (.inl true, σ1) => evalGuard E n fr σ1 h vs
    | r => r
  | n + 1, fr, σ, .or g h, vs =>
    match evalGuard E n fr σ g vs with
    | (.inl false, σ1) => evalGuard E n fr σ1 h vs
    | r => r
  | _ + 1, fr, σ, .atom (.cflow id _), _ =>
    (.inl (fr.stack.any (fun x => (E.entries x).contains id)), σ)
  | _ + 1, fr, σ, .atom (.cflowBelow id _), _ =>
    (.inl ((if fr.pushed then fr.stack.drop 1 else fr.stack).any
      (fun x => (E.entries x).contains id)), σ)
  | _ + 1, _, σ, .atom (.args pats rest), vs => (.inl (matchArgs pats rest vs), σ)
  | n + 1, fr, σ, .atom (.test pred), vs =>
    match callR E n fr.stack σ pred vs with
    | (.val (.bool b), σ1) => (.inl b, σ1)
    | (.val _, σ1) => (.inr (.exn typeError), σ1)
    | (o, σ1) => (.inr o, σ1)

/-- Advice code as the body of a callback with fresh locals. -/
def runAdvice (E : REnv) : Nat → List Occ → St → Gen → Occ → List Name → List Val →
    List Val → Option (Cont × List Val) → Outcome × St
  | 0, _, σ, _, _, _, _, _, _ => (.oof, σ)
  | n + 1, stack, σ, g, o, lead, leadVals, vs, pr =>
    let withArgs := g.withArgs || pr.isSome
    let params := lead ++ (if withArgs then argNames o.argc else [])
    let vals := leadVals ++ (if withArgs then vs else [])
    let r := evalR E n ⟨none, stack, pr⟩ { σ with locals := params.zip vals } (g.code o)
    (match r.1 with
      | .ret v => .val v
      | o' => o',
     { r.2 with locals := σ.locals })
end

def refEnv (cfg : Config) (p : Prog) (ord : List Nat) : REnv := ⟨cfg, ord, p, occs p⟩

def mainCtx : Ctx := ⟨some [1], [], none⟩

/-- Run `main` of `p` under `cfg` from the given globals; `none` when out of fuel or
when the precedence is invalid. -/
def refRunFrom (cfg : Config) (p : Prog) (g : Name → Option Val) (n : Nat) : Option Obs :=
  match cfg.order with
  | .error _ => none
  | .ok ord => toObs (evalR (refEnv cfg p ord) n mainCtx { St.init with globals := g } p.main)

def refRun (cfg : Config) (p : Prog) (n : Nat) : Option Obs := refRunFrom cfg p (fun _ => none) n

end AspectWeaver
