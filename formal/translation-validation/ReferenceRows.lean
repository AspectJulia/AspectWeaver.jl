import AspectWeaver.Conformance

open AspectWeaver AspectWeaver.Conformance

namespace TranslationValidation

def operandLabel (i : Nat) : String := if i == 1 then "operand" else "operand2"

def operand (i : Nat) (failure : String) : Expr :=
  let label := operandLabel i
  .seq (emitS label) (if failure == label then .throw (.lit (s label))
                      else int (if i == 1 then 3 else 5))

def program (arity : Nat) (failure : String) : Prog :=
  let count := u "count"
  let x := Expr.var (u "x")
  let value := if arity == 1 then x else Expr.prim .sub [x, .var (u "y")]
  let body := Expr.seq (emitS "body")
    (.seq (.assign count (.prim .add [.var count, int 1]))
      (.ite (.prim .eq [.var count, int (if failure == "body1" then 1
                                       else if failure == "body2" then 2 else -1)])
        (.throw (.lit (s failure))) value))
  let params := if arity == 1 then ["x"] else ["x", "y"]
  { funs := [fn "target" params body],
    main := .seq (.assign count (int 0))
      (callU "target" ((List.range arity).map fun k => operand (k + 1) failure)) }

def config (calls : Nat) : Config :=
  let advice := match calls with
    | 0 => int 12
    | 1 => Expr.proceed none
    | _ => Expr.prim .add [.proceed none, .proceed none]
  ⟨[⟨.call (some "target") none, { around := some (gen advice) }, none⟩], []⟩

def row (arity calls : Nat) (failure : String) (fuel : Nat) : IO Unit := do
  let key := s!"{arity}\t{calls}\t{failure}"
  let some obs := refRun (config calls) (program arity failure) fuel
    | IO.println s!"{key}\tunknown\tfuel"
      return
  let result ← match obs.outcome with
    | .val (.int i) => pure s!"val\t{i}"
    | .exn (.str e) => pure s!"exn\t{e}"
    | _ => throw (IO.userError "unexpected reference outcome")
  let trace ← obs.trace.mapM fun v => match v with
    | .str label => pure label
    | _ => throw (IO.userError "unexpected reference event")
  IO.println s!"{key}\t{result}\t{String.intercalate "," trace}"

end TranslationValidation

def main (args : List String) : IO Unit := do
  let [fuel] := args | throw (IO.userError "expected fuel")
  let some n := fuel.toNat? | throw (IO.userError "invalid fuel")
  for arity in [1, 2] do
    for calls in [0, 1, 2] do
      let failures := ["ok"] ++ ((List.range arity).map fun k =>
        TranslationValidation.operandLabel (k + 1)) ++
        ((List.range calls).map fun k => s!"body{k + 1}")
      for failure in failures do
        TranslationValidation.row arity calls failure n
