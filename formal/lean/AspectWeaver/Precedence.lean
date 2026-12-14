import AspectWeaver.Syntax

/-!
# Aspect precedence

Aspects are numbered by registration position. Names are optional; constraints
`a => b` refer to names and mean that `a` has precedence over `b`. Validation
rejects duplicate names, unknown names and self-constraints, in that order; the
order is then built by placing, at each step, the eligible Aspect with the smallest
registration position, where an Aspect is eligible once every Aspect constrained to
precede it is placed. A cycle leaves Aspects that never become eligible.
-/

namespace AspectWeaver

inductive PrecError where
  | duplicateName (s : String)
  | unknownName (s : String)
  | selfConstraint (s : String)
  | cycle
  deriving DecidableEq, Repr

/-- The first name that appears a second time. -/
def firstDup : List (Option String) → List String → Option String
  | [], _ => none
  | none :: r, seen => firstDup r seen
  | some s :: r, seen => if seen.contains s then some s else firstDup r (s :: seen)

/-- Registration position of a name. -/
def resolveName (names : List (Option String)) (s : String) : Option Nat :=
  names.findIdx? (· == some s)

def checkConstraints (names : List (Option String)) :
    List (String × String) → Except PrecError (List (Nat × Nat))
  | [] => .ok []
  | (a, b) :: cs =>
    match resolveName names a, resolveName names b with
    | none, _ => .error (.unknownName a)
    | _, none => .error (.unknownName b)
    | some i, some j =>
      if a = b then .error (.selfConstraint a)
      else match checkConstraints names cs with
        | .ok es => .ok ((i, j) :: es)
        | .error e => .error e

/-- Kahn's algorithm choosing the smallest eligible registration position. -/
def kahn (edges : List (Nat × Nat)) : Nat → List Nat → List Nat → Option (List Nat)
  | _, placed, [] => some placed
  | 0, _, _ :: _ => none
  | f + 1, placed, rem@(_ :: _) =>
    match rem.find? (fun i => edges.all (fun e => e.2 != i || placed.contains e.1)) with
    | none => none
    | some i => kahn edges f (placed ++ [i]) (rem.erase i)

/-- The precedence order, highest first, as registration positions. -/
def precOrder (names : List (Option String)) (cons : List (String × String)) :
    Except PrecError (List Nat) :=
  match firstDup names [] with
  | some s => .error (.duplicateName s)
  | none =>
    match checkConstraints names cons with
    | .error e => .error e
    | .ok es =>
      match kahn es names.length [] (List.range names.length) with
      | some o => .ok o
      | none => .error .cycle

/-- The constraint edges whose names resolve. -/
def edgesOf (names : List (Option String)) (cons : List (String × String)) :
    List (Nat × Nat) :=
  cons.filterMap fun c =>
    match resolveName names c.1, resolveName names c.2 with
    | some i, some j => some (i, j)
    | _, _ => none

def NamesUnique (names : List (Option String)) : Prop :=
  ∀ (i j : Nat) (s : String), names[i]? = some (some s) → names[j]? = some (some s) → i = j

def ConsKnown (names : List (Option String)) (cons : List (String × String)) : Prop :=
  ∀ c ∈ cons, (resolveName names c.1).isSome ∧ (resolveName names c.2).isSome

def ConsNoSelf (cons : List (String × String)) : Prop :=
  ∀ c ∈ cons, c.1 ≠ c.2

/-- Every edge `a => b` puts `a` before `b` in `ord`. -/
def Respects (edges : List (Nat × Nat)) (ord : List Nat) : Prop :=
  ∀ e ∈ edges, ∃ i j : Nat, ord[i]? = some e.1 ∧ ord[j]? = some e.2 ∧ i < j

/-- Valid precedence input. The last conjunct (some permutation satisfies every
constraint) is equivalent to the constraint graph having no cycle. -/
def PrecValid (names : List (Option String)) (cons : List (String × String)) : Prop :=
  NamesUnique names ∧ ConsKnown names cons ∧ ConsNoSelf cons ∧
    ∃ ord, ord.Perm (List.range names.length) ∧ Respects (edgesOf names cons) ord

/-- Lexicographic `≤` on lists of positions. -/
def lexLe : List Nat → List Nat → Bool
  | [], _ => true
  | _ :: _, [] => false
  | a :: as, b :: bs => a < b || (a == b && lexLe as bs)

end AspectWeaver
