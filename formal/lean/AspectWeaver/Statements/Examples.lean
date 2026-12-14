import AspectWeaver.Aspect

/-!
# Example programs used by statements

Small program families, parameterized by values, on which statements fix concrete
traces. They follow the Julia tests named in each statement.
-/

namespace AspectWeaver.Examples

open AspectWeaver

def s (x : String) : Val := .str x
def u (x : String) : Name := .user x
def emitS (x : String) : Expr := .emit (.lit (s x))
def callU (f : String) (es : List Expr) : Expr := .call (.user f) es
def fn (f : String) (ps : List String) (b : Expr) : FunDef := ⟨.user f, ps.map u, b⟩
def gen (c : Expr) : Gen := { code := fun _ => c }

/-- `f(n) = n > 0 ? f(n - 1) : nothing; f(k)` -/
def recursionProg (k : Nat) : Prog :=
  { funs := [fn "f" ["n"]
      (.ite (.prim .gt [.var (u "n"), .lit (.int 0)])
        (callU "f" [.prim .sub [.var (u "n"), .lit (.int 1)]]) (.lit .unit))],
    main := callU "f" [.lit (.int k)] }

/-- A Before that emits the first argument, on the execution of `f`, guarded by `c`. -/
def cflowConfig (c : RCond) : Config :=
  ⟨[⟨.cond (.exec (some "f")) c,
     { before := some { withArgs := true, code := fun _ => .emit (.var (.arg 0)) } }, none⟩], []⟩

/-- `[k, k-1, ..., 0]` -/
def countdown (k : Nat) : List Val := ((List.range (k + 1)).reverse).map (fun i : Nat => .int (i : Int))

/-- Every argument in the abstract countdown is representable as a 64-bit Julia
`Int` exactly when the initial argument is representable. -/
theorem countdown_fitsInt64 (k : Nat) :
    (∀ i : Nat, i ≤ k → fitsInt64 (i : Int) = true) ↔ k ≤ 9223372036854775807 := by
  simp only [fitsInt64, Bool.and_eq_true, decide_eq_true_eq]
  constructor
  · intro h
    have := (h k (Nat.le_refl k)).2
    omega
  · intro hk i hi
    constructor <;> omega

/-- An Aspect on the execution of `work` whose every Advice emits its label. -/
def labeledAspect (x : String) : Aspect :=
  ⟨.exec (some "work"),
   { before := some (gen (emitS (x ++ "_before"))),
     around := some (gen (.seq (emitS (x ++ "_enter"))
       (.letIn (u "r") (.proceed none) (.seq (emitS (x ++ "_exit")) (.var (u "r")))))),
     afterReturning := some (gen (emitS (x ++ "_running"))),
     afterThrowing := some (gen (emitS (x ++ "_throwing"))),
     after := some (gen (emitS (x ++ "_after"))) },
   some x⟩

/-- `work() = (emit start; v); work()` -/
def workProg (v : Int) : Prog :=
  { funs := [fn "work" [] (.seq (emitS "start") (.lit (.int v)))], main := callU "work" [] }

/-- The trace of layers `xs` (highest first) around `work`. -/
def nestTrace (xs : List String) : List Val :=
  xs.flatMap (fun x => [s (x ++ "_before"), s (x ++ "_enter")]) ++ [s "start"] ++
    xs.reverse.flatMap (fun x => [s (x ++ "_exit"), s (x ++ "_running"), s (x ++ "_after")])

/-- Exit Advice on the execution of `work`: AfterReturning emits the value,
AfterThrowing the exception, After a marker. -/
def exitConfig : Config :=
  ⟨[⟨.exec (some "work"),
     { afterReturning := some (gen (.emit (.var .result))),
       afterThrowing := some (gen (.emit (.var .exn))),
       after := some (gen (emitS "after")) }, none⟩], []⟩

def bodyProg (body : Expr) : Prog := { funs := [fn "work" [] body], main := callU "work" [] }

/-- `origin() = (emit origin; throw e); target(x) = x; target(origin())` -/
def originProg (e : Val) : Prog :=
  { funs := [fn "origin" [] (.seq (emitS "origin") (.throw (.lit e))),
             fn "target" ["x"] (.var (u "x"))],
    main := callU "target" [callU "origin" []] }

/-- AfterThrowing emits the exception and After a marker on calls of `target`. -/
def monitorConfig (withArgs : Bool) : Config :=
  ⟨[⟨.call (some "target") none,
     { afterThrowing := some { withArgs, code := fun _ => .emit (.var .exn) },
       after := some { withArgs, code := fun _ => emitS "after" } }, none⟩], []⟩

end AspectWeaver.Examples
