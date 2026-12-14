import AspectWeaver.Syntax

/-!
# Join point occurrences and Pointcuts

Occurrences are the call and execution join points of the input program, listed by
a pre-order walk, which is document order. Each position holds at most one join
point.

A Pointcut has a static part, which selects occurrences, and runtime conditions.
`guardAt` reduces the static part at one occurrence and returns the remaining
runtime guard: `ff` means not selected, `tt` means selected unconditionally. Like
the product, `and`/`or` drop neutral constants and a deciding constant absorbs the
whole chain, so a runtime condition next to a static `tt` in a union is never run.
Exclusions, `Within` scopes and control-flow entries are `SPointcut`s, which have
no runtime conditions by construction.
-/

namespace AspectWeaver

inductive OccKind where
  | call | exec
  deriving DecidableEq, Repr

structure Occ where
  kind : OccKind
  pos : Pos
  name : String
  argc : Nat
  deriving DecidableEq, Repr

mutual
def occsE (π : Pos) : Expr → List Occ
  | .lit _ | .var _ | .proceed _ | .cfEnter _ | .cfExit _ | .cfDepth _ => []
  | .assign _ e | .ret e | .throw e | .emit e => occsE (π ++ [0]) e
  | .letIn _ a b | .seq a b | .tryCatch a _ b | .tryFinally a b =>
    occsE (π ++ [0]) a ++ occsE (π ++ [1]) b
  | .ite c t f => occsE (π ++ [0]) c ++ occsE (π ++ [1]) t ++ occsE (π ++ [2]) f
  | .intrinsic _ es => occsL π 0 es
  | .call f es _ =>
    (match f with
      | .user s => [⟨.call, π, s, es.length⟩]
      | .aux .. => []) ++ occsL π 0 es

def occsL (π : Pos) : Nat → List Expr → List Occ
  | _, [] => []
  | i, e :: es => occsE (π ++ [i]) e ++ occsL π (i + 1) es
end

def occsFun : Nat × FunDef → List Occ
  | (i, d) =>
    match d.name with
    | .user s => ⟨.exec, [0, i], s, d.params.length⟩ :: occsE [0, i, 0] d.body
    | .aux .. => []

/-- All join point occurrences of the program in document order. -/
def occs (p : Prog) : List Occ :=
  (indexed p.funs 0).flatMap occsFun ++ occsE [1] p.main

/-- A Pointcut without runtime conditions. -/
inductive SPointcut where
  | call (name : Option String) (argc : Option Nat)
  | exec (name : Option String)
  | or (a b : SPointcut)
  | and (a b : SPointcut)
  | except (base excl : SPointcut)
  | within (a scope : SPointcut)
  deriving DecidableEq, Repr

def nameOk (n : Option String) (s : String) : Bool :=
  match n with
  | none => true
  | some m => m == s

def argcOk (n : Option Nat) (k : Nat) : Bool :=
  match n with
  | none => true
  | some m => m == k

def SPointcut.selects (os : List Occ) : SPointcut → Occ → Bool
  | .call n a, o => o.kind == .call && nameOk n o.name && argcOk a o.argc
  | .exec n, o => o.kind == .exec && nameOk n o.name
  | .or a b, o => a.selects os o || b.selects os o
  | .and a b, o => a.selects os o && b.selects os o
  | .except a b, o => a.selects os o && !b.selects os o
  | .within a s, o =>
    os.any (fun o' => s.selects os o' && isStrictPrefix o'.pos o.pos) && a.selects os o

/-- Runtime conditions. -/
inductive RCond where
  /-- `CFlow(entry)`: some active occurrence selected by `entry` encloses this one. -/
  | cflow (id : Nat) (entry : SPointcut)
  /-- `CFlowBelow(entry)`: as `cflow`, excluding the current occurrence itself. -/
  | cflowBelow (id : Nat) (entry : SPointcut)
  /-- `RuntimeArgs(pats...)`, `rest` for a trailing `:...`. -/
  | args (pats : List TyPat) (rest : Bool)
  /-- `RuntimeIf(pred)`: calls the program function `pred` with the arguments. -/
  | test (pred : String)
  deriving DecidableEq, Repr

inductive Pointcut where
  | call (name : Option String) (argc : Option Nat)
  | exec (name : Option String)
  | or (a b : Pointcut)
  | and (a b : Pointcut)
  | except (base : Pointcut) (excl : SPointcut)
  | within (a : Pointcut) (scope : SPointcut)
  | cond (a : Pointcut) (c : RCond)
  deriving DecidableEq, Repr

def Pointcut.ofStatic : SPointcut → Pointcut
  | .call n a => .call n a
  | .exec n => .exec n
  | .or a b => .or (ofStatic a) (ofStatic b)
  | .and a b => .and (ofStatic a) (ofStatic b)
  | .except a b => .except (ofStatic a) b
  | .within a s => .within (ofStatic a) s

/-- The runtime guard left after static reduction. -/
inductive Guard where
  | tt | ff
  | atom (c : RCond)
  | and (g h : Guard)
  | or (g h : Guard)
  deriving DecidableEq, Repr

def Guard.isFF : Guard → Bool
  | .ff => true
  | _ => false

def Guard.isTT : Guard → Bool
  | .tt => true
  | _ => false

/-- Conjunction with constant folding. -/
def Guard.and' : Guard → Guard → Guard
  | .ff, _ => .ff
  | _, .ff => .ff
  | .tt, g => g
  | g, .tt => g
  | g, h => .and g h

/-- Disjunction with constant folding. -/
def Guard.or' : Guard → Guard → Guard
  | .tt, _ => .tt
  | _, .tt => .tt
  | .ff, g => g
  | g, .ff => g
  | g, h => .or g h

/-- Evaluation of a guard under a valuation of its runtime conditions. -/
def Guard.evalWith (v : RCond → Bool) : Guard → Bool
  | .tt => true
  | .ff => false
  | .atom c => v c
  | .and g h => g.evalWith v && h.evalWith v
  | .or g h => g.evalWith v || h.evalWith v

def guardAt (os : List Occ) : Pointcut → Occ → Guard
  | .call n a, o => if o.kind == .call && nameOk n o.name && argcOk a o.argc then .tt else .ff
  | .exec n, o => if o.kind == .exec && nameOk n o.name then .tt else .ff
  | .or a b, o => (guardAt os a o).or' (guardAt os b o)
  | .and a b, o => (guardAt os a o).and' (guardAt os b o)
  | .except a b, o => if b.selects os o then .ff else guardAt os a o
  | .within a s, o =>
    if os.any (fun o' => s.selects os o' && isStrictPrefix o'.pos o.pos) then guardAt os a o
    else .ff
  | .cond a c, o => (guardAt os a o).and' (.atom c)

/-- The statically selected occurrences (candidates), in document order. -/
def select (pc : Pointcut) (p : Prog) : List Occ :=
  (occs p).filter (fun o => !(guardAt (occs p) pc o).isFF)

def RCond.cflowEntry : RCond → List (Nat × SPointcut)
  | .cflow id e | .cflowBelow id e => [(id, e)]
  | _ => []

/-- The control-flow conditions of a Pointcut with their entries. -/
def Pointcut.cflows : Pointcut → List (Nat × SPointcut)
  | .call .. | .exec _ => []
  | .or a b | .and a b => a.cflows ++ b.cflows
  | .except a _ | .within a _ => a.cflows
  | .cond a c => a.cflows ++ c.cflowEntry

end AspectWeaver
