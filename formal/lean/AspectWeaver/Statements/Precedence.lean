import AspectWeaver.Aspect

/-!
# Statements: Aspect precedence

Each statement is a `Prop` definition; its proof is given separately under the
same name.
-/

namespace AspectWeaver.Statements

open AspectWeaver

/-- Invariant: names and constraints are validated before weaving; duplicate names,
unknown names, self-constraints and cycles are rejected (docs: advices.md, "Aspect
precedence"). "Some permutation satisfies every constraint" is the absence of a
cycle in the constraint graph. -/
def order_ok_iff : Prop :=
  ∀ (names : List (Option String)) (cons : List (String × String)),
    (∃ ord, precOrder names cons = .ok ord) ↔ PrecValid names cons

/-- Invariant: every registered Aspect, matched or not, takes part in the order
(docs: advices.md, "Aspect precedence"). -/
def order_perm : Prop :=
  ∀ (names : List (Option String)) (cons : List (String × String)) (ord : List Nat),
    precOrder names cons = .ok ord → ord.Perm (List.range names.length)

/-- Invariant: `precedence=[:A => :B]` gives A precedence over B (docs: advices.md,
"Aspect precedence"). -/
def order_respects : Prop :=
  ∀ (names : List (Option String)) (cons : List (String × String)) (ord : List Nat),
    precOrder names cons = .ok ord → Respects (edgesOf names cons) ord

/-- Invariant: within what the constraints allow, the order favors the smaller
registration position (docs: advices.md, "Aspect precedence"). The order is the
lexicographically least permutation that satisfies every constraint. -/
def order_lex_least : Prop :=
  ∀ (names : List (Option String)) (cons : List (String × String)) (ord ord' : List Nat),
    precOrder names cons = .ok ord →
      ord'.Perm (List.range names.length) → Respects (edgesOf names cons) ord' →
        lexLe ord ord' = true

/-- Invariant: without constraints the first registration has the highest precedence
(docs: advices.md, "Aspect precedence"). -/
def order_nil : Prop :=
  ∀ names : List (Option String),
    NamesUnique names → precOrder names [] = .ok (List.range names.length)

/-- Invariant: specifying the same constraint more than once is allowed (docs:
advices.md, "Aspect precedence"). -/
def order_dup : Prop :=
  ∀ (names : List (Option String)) (cons : List (String × String)),
    precOrder names (cons ++ cons) = precOrder names cons

/-- Invariant: the Aspects that match a position are applied in the resolved order,
highest outermost; unmatched Aspects still shape that order (docs: advices.md,
"Aspect precedence"). -/
def layersAt_sublist : Prop :=
  ∀ (cfg : Config) (ord : List Nat) (os : List Occ) (o : Occ),
    ((layersAt cfg ord os o).map (·.index)).Sublist ord

end AspectWeaver.Statements
