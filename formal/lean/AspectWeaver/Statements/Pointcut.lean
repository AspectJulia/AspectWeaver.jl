import AspectWeaver.Pointcut

/-!
# Statements: Pointcut selection

Each statement is a `Prop` definition; its proof is given separately under the
same name. Each doc comment names the behavior invariant it formalizes.
-/

namespace AspectWeaver.Statements

open AspectWeaver

/-- Invariant: a Pointcut selects from the original syntax, in document order and
without duplicates (docs: pointcuts.md, "Combining Pointcuts"). Occurrences are
listed in strictly increasing document order. -/
def occs_docOrder : Prop :=
  ∀ p : Prog, (occs p).Pairwise (fun a b => posLt a.pos b.pos = true)

/-- Invariant: one composite Pointcut applies Advice once per join point, in
document order (docs: pointcuts.md, "Combining Pointcuts"). -/
def select_docOrder : Prop :=
  ∀ (pc : Pointcut) (p : Prog), (select pc p).Pairwise (fun a b => posLt a.pos b.pos = true)

/-- Invariant: `a | b` selects the positions either one selects (docs: pointcuts.md,
"Combining Pointcuts"). -/
def select_or_mem : Prop :=
  ∀ (a b : Pointcut) (p : Prog) (o : Occ),
    o ∈ select (.or a b) p ↔ o ∈ select a p ∨ o ∈ select b p

/-- Invariant: `a & b` selects the positions both select (docs: pointcuts.md,
"Combining Pointcuts"). -/
def select_and_mem : Prop :=
  ∀ (a b : Pointcut) (p : Prog) (o : Occ),
    o ∈ select (.and a b) p ↔ o ∈ select a p ∧ o ∈ select b p

/-- Invariant: `Except(base, exclude)` selects what `base` selects and `exclude` does
not; the exclusion is static (docs: pointcuts.md, "Set difference"). -/
def select_except_mem : Prop :=
  ∀ (a : Pointcut) (b : SPointcut) (p : Prog) (o : Occ),
    o ∈ select (.except a b) p ↔ o ∈ select a p ∧ b.selects (occs p) o = false

/-- Invariant: union is commutative as a selection (docs: pointcuts.md, "Combining
Pointcuts"). -/
def select_or_comm : Prop :=
  ∀ (a b : Pointcut) (p : Prog), select (.or a b) p = select (.or b a) p

/-- Invariant: union is associative as a selection. -/
def select_or_assoc : Prop :=
  ∀ (a b c : Pointcut) (p : Prog), select (.or (.or a b) c) p = select (.or a (.or b c)) p

/-- Invariant: intersection is commutative as a selection. -/
def select_and_comm : Prop :=
  ∀ (a b : Pointcut) (p : Prog), select (.and a b) p = select (.and b a) p

/-- Invariant: intersection is associative as a selection. -/
def select_and_assoc : Prop :=
  ∀ (a b c : Pointcut) (p : Prog),
    select (.and (.and a b) c) p = select (.and a (.and b c)) p

/-- Invariant: intersection distributes over union as a selection. -/
def select_and_or_distrib : Prop :=
  ∀ (a b c : Pointcut) (p : Prog),
    select (.and a (.or b c)) p = select (.or (.and a b) (.and a c)) p

/-- Invariant: dynamic conditions are decided per layer at run time; static reduction
keeps the Boolean meaning of `|` and `&` (docs: pointcuts.md, "Runtime conditions"). -/
def guard_or_and_eval : Prop :=
  ∀ (v : RCond → Bool) (os : List Occ) (a b : Pointcut) (o : Occ),
    (guardAt os (.or a b) o).evalWith v =
        ((guardAt os a o).evalWith v || (guardAt os b o).evalWith v) ∧
      (guardAt os (.and a b) o).evalWith v =
        ((guardAt os a o).evalWith v && (guardAt os b o).evalWith v)

/-- Invariant: `Within(scope)` selects positions inside, in the source, the positions
`scope` selects, excluding those positions themselves (docs: pointcuts.md,
"Combining conditions"). -/
def within_strict : Prop :=
  ∀ (a : Pointcut) (sc : SPointcut) (p : Prog) (o : Occ),
    o ∈ select (.within a sc) p ↔
      o ∈ select a p ∧
        ∃ o' ∈ occs p, sc.selects (occs p) o' = true ∧ isStrictPrefix o'.pos o.pos = true

/-- Invariant: without runtime conditions, selection is decided at weave time (docs:
pointcuts.md, "Runtime conditions"). -/
def static_guard_exact : Prop :=
  ∀ (sc : SPointcut) (os : List Occ) (o : Occ),
    guardAt os (Pointcut.ofStatic sc) o = if sc.selects os o then .tt else .ff

end AspectWeaver.Statements
