import AspectWeaver.Base
import AspectWeaver.Pointcut
import AspectWeaver.Precedence

/-!
# Advice, Aspects and layers

An Advice generator is a function from the join point to core code, as the Julia
generators are. Advice code runs as the body of a function with fresh locals, so a
`ret` in it ends only that callback. Its parameters are:

* AfterReturning: `Name.result`; AfterThrowing: `Name.exn`;
* then `Name.arg 0 .. argc-1` when the generator reads arguments (`withArgs`);
  Around code always receives them.

The Advice of one Aspect at one occurrence forms one layer. Layers are listed from
the highest precedence (outermost) to the lowest.
-/

namespace AspectWeaver

structure Gen where
  withArgs : Bool := false
  code : Occ → Expr

/-- At most one Advice of each kind. -/
structure Advice where
  before : Option Gen := none
  around : Option Gen := none
  afterReturning : Option Gen := none
  afterThrowing : Option Gen := none
  after : Option Gen := none

def Advice.isEmpty (a : Advice) : Bool :=
  a.before.isNone && a.around.isNone && a.afterReturning.isNone &&
    a.afterThrowing.isNone && a.after.isNone

def genReads : Option Gen → Bool
  | some g => g.withArgs
  | none => false

/-- Some Advice of the layer reads argument information. -/
def Advice.readsArgs (a : Advice) : Bool :=
  genReads a.before || genReads a.afterReturning || genReads a.afterThrowing ||
    genReads a.after

structure Aspect where
  pc : Pointcut
  adv : Advice
  name : Option String := none

structure Config where
  aspects : List Aspect
  prec : List (String × String) := []

def Config.order (cfg : Config) : Except PrecError (List Nat) :=
  precOrder (cfg.aspects.map (·.name)) cfg.prec

structure Layer where
  /-- Registration position of the Aspect. -/
  index : Nat
  guard : Guard
  adv : Advice

/-- The layers at an occurrence: the Aspects that select it, in precedence order. -/
def layersAt (cfg : Config) (ord : List Nat) (os : List Occ) (o : Occ) : List Layer :=
  ord.filterMap fun i =>
    match cfg.aspects[i]? with
    | none => none
    | some a =>
      let g := guardAt os a.pc o
      if g.isFF || a.adv.isEmpty then none else some ⟨i, g, a.adv⟩

/-- All control-flow conditions of the configuration with their entries. -/
def cflowTable (cfg : Config) : List (Nat × SPointcut) :=
  cfg.aspects.flatMap (·.pc.cflows)

/-- The control-flow condition ids for which `o` is an entry. -/
def entryIds (cfg : Config) (os : List Occ) (o : Occ) : List Nat :=
  dedup (((cflowTable cfg).filter (fun c => c.2.selects os o)).map (·.1))

/-- A call is framed when some layer needs its operands evaluated before the layers:
an Around, a runtime condition, Advice that reads arguments, or a control-flow entry.
An unframed call keeps the native call inside its layers. -/
def framed (L : List Layer) (ids : List Nat) : Bool :=
  !ids.isEmpty || L.any (fun l => !l.guard.isTT || l.adv.around.isSome || l.adv.readsArgs)

def Name.isUser : Name → Bool
  | .user _ => true
  | _ => false

def FName.isUser : FName → Bool
  | .user _ => true
  | _ => false

/-- Names that Advice code may read. -/
def Name.adviceReadable : Name → Bool
  | .gen .. => false
  | _ => true

mutual
/-- Program code: only program names, no `proceed`, no counters. -/
def Expr.userOK : Expr → Bool
  | .lit _ => true
  | .var x => x.isUser
  | .assign x e => x.isUser && e.userOK
  | .letIn x e b => x.isUser && e.userOK && b.userOK
  | .seq a b => a.userOK && b.userOK
  | .ite c t f => c.userOK && t.userOK && f.userOK
  | .intrinsic _ es => Expr.userOKL es
  | .call f es _ => f.isUser && Expr.userOKL es
  | .ret e | .throw e | .emit e => e.userOK
  | .tryCatch b x h => x.isUser && b.userOK && h.userOK
  | .tryFinally b f => b.userOK && f.userOK
  | .proceed _ | .cfEnter _ | .cfExit _ | .cfDepth _ => false

def Expr.userOKL : List Expr → Bool
  | [] => true
  | e :: es => e.userOK && Expr.userOKL es
end

mutual
/-- Advice code: binds and assigns only program names, reads program names and its
parameters, calls only program functions, has no counters, and has `proceed` only
when `around` holds. -/
def Expr.adviceOK (around : Bool) : Expr → Bool
  | .lit _ => true
  | .var x => x.adviceReadable
  | .assign x e => x.isUser && e.adviceOK around
  | .letIn x e b => x.isUser && e.adviceOK around && b.adviceOK around
  | .seq a b => a.adviceOK around && b.adviceOK around
  | .ite c t f => c.adviceOK around && t.adviceOK around && f.adviceOK around
  | .intrinsic _ es => Expr.adviceOKL around es
  | .call f es _ => f.isUser && Expr.adviceOKL around es
  | .ret e | .throw e | .emit e => e.adviceOK around
  | .tryCatch b x h => x.isUser && b.adviceOK around && h.adviceOK around
  | .tryFinally b f => b.adviceOK around && f.adviceOK around
  | .proceed none => around
  | .proceed (some es) => around && Expr.adviceOKL around es
  | .cfEnter _ | .cfExit _ | .cfDepth _ => false

def Expr.adviceOKL (around : Bool) : List Expr → Bool
  | [] => true
  | e :: es => e.adviceOK around && Expr.adviceOKL around es
end

mutual
def Expr.noProceed : Expr → Bool
  | .lit _ | .var _ | .cfEnter _ | .cfExit _ | .cfDepth _ => true
  | .assign _ e | .ret e | .throw e | .emit e => e.noProceed
  | .letIn _ a b | .seq a b | .tryCatch a _ b | .tryFinally a b => a.noProceed && b.noProceed
  | .ite c t f => c.noProceed && t.noProceed && f.noProceed
  | .intrinsic _ es | .call _ es _ => Expr.noProceedL es
  | .proceed _ => false

def Expr.noProceedL : List Expr → Bool
  | [] => true
  | e :: es => e.noProceed && Expr.noProceedL es
end

def genOK (around : Bool) : Option Gen → Prop
  | none => True
  | some g => ∀ o, (g.code o).adviceOK around = true

def Advice.WF (a : Advice) : Prop :=
  genOK false a.before ∧ genOK true a.around ∧ genOK false a.afterReturning ∧
    genOK false a.afterThrowing ∧ genOK false a.after

/-- Well-formed program: program names only, distinct function names and parameters. -/
def WFProg (p : Prog) : Prop :=
  (∀ d ∈ p.funs, d.name.isUser = true ∧ (∀ x ∈ d.params, x.isUser = true) ∧
      d.params.Nodup ∧ d.body.userOK = true) ∧
    (p.funs.map (·.name)).Nodup ∧ p.main.userOK = true

def Pointcut.hasCond : Pointcut → Bool
  | .call .. | .exec _ => false
  | .or a b | .and a b => a.hasCond || b.hasCond
  | .except a _ | .within a _ => a.hasCond
  | .cond .. => true

/-- No Aspect has AfterReturning, AfterThrowing or After. -/
def NoExitAdvice (cfg : Config) : Prop :=
  ∀ a ∈ cfg.aspects,
    a.adv.afterReturning = none ∧ a.adv.afterThrowing = none ∧ a.adv.after = none

/-- No Aspect has a runtime condition (so there are no control-flow entries either). -/
def NoRuntimeCond (cfg : Config) : Prop :=
  ∀ a ∈ cfg.aspects, a.pc.hasCond = false

/-- Well-formed configuration: well-formed Advice code, and one entry per control-flow
condition id. -/
def WFConfig (cfg : Config) : Prop :=
  (∀ a ∈ cfg.aspects, a.adv.WF) ∧
    ∀ i e e', (i, e) ∈ cflowTable cfg → (i, e') ∈ cflowTable cfg → e = e'

end AspectWeaver
