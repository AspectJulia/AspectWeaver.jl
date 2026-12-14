import AspectWeaver.Reference
import AspectWeaver.Weave
import AspectWeaver.Statements.Examples

/-!
# Sanity cases

Concrete programs on which the reference semantics and the base semantics of the
woven program give the expected outcome and trace. Each expectation is taken from
the cited Julia test or user documentation page; tests written with `@AdviceRewrite`
are adapted to an equivalent Around. Every case is checked by the kernel (`decide`).
-/

namespace AspectWeaver.Sanity

open AspectWeaver

def s (x : String) : Val := .str x
def u (x : String) : Name := .user x
def emitS (x : String) : Expr := .emit (.lit (s x))
def callU (f : String) (es : List Expr) : Expr := .call (.user f) es
def fn (f : String) (ps : List String) (b : Expr) : FunDef := ⟨.user f, ps.map u, b⟩
def gen (c : Expr) : Gen := { code := fun _ => c }
def genA (c : Expr) : Gen := { withArgs := true, code := fun _ => c }

def fuel : Nat := 400

/-- Reference and woven runs both give `expected`. -/
def agree (cfg : Config) (p : Prog) (expected : Outcome × List Val) : Bool :=
  (refRun cfg p fuel).map Obs.view == some expected &&
    (wovenRun cfg p fuel).map Obs.view == some expected

/-! ## Nested Around (test/runtime_around.jl, "Runtime Around nesting, legacy
composition and exits") -/

def workProg : Prog :=
  { funs := [fn "work" [] (.seq (emitS "body") (.lit (.int 4)))], main := callU "work" [] }

def outerAround : Gen := gen (.seq (emitS "outer") (.prim .add [.proceed none, .proceed none]))
def innerAround : Gen := gen (.seq (emitS "inner") (.proceed none))
def callbacks (around : Option Gen) : Advice :=
  { before := some (gen (emitS "before")), around,
    afterReturning := some (gen (emitS "running")), after := some (gen (emitS "after")) }
def onWork (adv : Advice) : Aspect := ⟨.exec (some "work"), adv, none⟩

/-- Lines 140-150: Around `p() + p()` with callbacks, inside it Around `p()`. -/
example : agree ⟨[onWork (callbacks (some outerAround)), onWork { around := some innerAround }], []⟩
    workProg (.val (.int 8),
      [s "before", s "outer", s "inner", s "body", s "inner", s "body", s "running", s "after"]) =
    true := by decide +kernel

/-- Lines 152-173: the callbacks on the lower layer run once per `proceed`. -/
example : agree ⟨[onWork { around := some outerAround }, onWork (callbacks (some innerAround))], []⟩
    workProg (.val (.int 8),
      [s "outer", s "before", s "inner", s "body", s "running", s "after",
       s "before", s "inner", s "body", s "running", s "after"]) = true := by decide +kernel

/-- Lines 195-201: an Around that never calls `proceed`. -/
example : agree ⟨[onWork (callbacks (some (gen (.lit (.int 12)))))], []⟩ workProg
    (.val (.int 12), [s "before", s "running", s "after"]) = true := by decide +kernel

/-! ## Exception identity and argument coverage (test/control_flow.jl, "Exception
identity, origin and argument coverage", lines 107-152) -/

def problem : Val := s "target failure"

def originProg : Prog :=
  { funs := [fn "origin" [] (.seq (emitS "origin") (.throw (.lit problem))),
             fn "target" ["x"] (.seq (emitS "target") (.var (u "x")))],
    main := callU "target" [callU "origin" []] }

/-- AfterThrowing that records whether it received the original exception. -/
def throwingCode (withArgs : Bool) : Expr :=
  let same := .prim .eq [.var .exn, .lit problem]
  let check := if withArgs then .ite (.prim .eq [.var (.arg 0), .lit .unit]) same (.lit (.bool false))
    else same
  .ite check (emitS "throwing") (emitS "wrong")

def exitAdvice (withArgs : Bool) : Advice :=
  { afterThrowing := some { withArgs, code := fun _ => throwingCode withArgs },
    after := some { withArgs, code := fun _ => emitS "after" },
    afterReturning := some (gen (emitS "running")) }

/-- Without argument information: the operands are evaluated inside the layer. -/
example : agree ⟨[⟨.call (some "target") none, exitAdvice false, none⟩], []⟩ originProg
    (.exn problem, [s "origin", s "throwing", s "after"]) = true := by decide +kernel

/-- With argument information: the operand failure reaches the exit Advice before the
layer is entered, with `nothing` (`unit`) as argument information. -/
example : agree ⟨[⟨.call (some "target") none, exitAdvice true, none⟩], []⟩ originProg
    (.exn problem, [s "origin", s "throwing", s "after"]) = true := by decide +kernel

/-! ## Execution completion paths (test/control_flow.jl, "Execution completion paths",
lines 1-60) -/

def completionProg (body : Expr) : Prog :=
  { funs := [fn "work" [] body], main := callU "work" [] }

def runningAfter : Advice :=
  { afterReturning := some (gen (.emit (.var .result))), after := some (gen (emitS "after")) }

example : agree ⟨[onWork runningAfter], []⟩ (completionProg (.lit (.int 42)))
    (.val (.int 42), [.int 42, s "after"]) = true := by decide +kernel

example : agree ⟨[onWork runningAfter], []⟩ (completionProg (.ret (.lit (.int 42))))
    (.val (.int 42), [.int 42, s "after"]) = true := by decide +kernel

example : agree ⟨[onWork runningAfter], []⟩
    (completionProg (.tryFinally (.ret (.lit (.int 42))) (emitS "finally")))
    (.val (.int 42), [s "finally", .int 42, s "after"]) = true := by decide +kernel

example : agree ⟨[onWork runningAfter], []⟩
    (completionProg (.tryCatch (.throw (.lit (s "caught"))) (u "e") (.ret (.lit (.int 42)))))
    (.val (.int 42), [.int 42, s "after"]) = true := by decide +kernel

/-! ## Failure table (docs/src/en/control-flow.md, "Advice at exit", lines 11-16) -/

/-- The target throws `E`, AfterThrowing throws `F`, After throws `G`: `G` leaves. -/
example : agree ⟨[onWork
      { afterThrowing := some (gen (.seq (.emit (.var .exn)) (.throw (.lit (s "F"))))),
        after := some (gen (.seq (emitS "after") (.throw (.lit (s "G"))))) }], []⟩
    (completionProg (.throw (.lit (s "E"))))
    (.exn (s "G"), [s "E", s "after"]) = true := by decide +kernel

/-- AfterReturning throws `F`: AfterThrowing receives `F`, then After; `F` leaves. -/
example : agree ⟨[onWork
      { afterReturning := some (gen (.throw (.lit (s "F")))),
        afterThrowing := some (gen (.emit (.var .exn))),
        after := some (gen (emitS "after")) }], []⟩
    (completionProg (.lit (.int 1)))
    (.exn (s "F"), [s "F", s "after"]) = true := by decide +kernel

/-! ## Precedence (test/precedence.jl, "Explicit aspect precedence", lines 1-70;
`@ADRewrite` enter/exit adapted to an Around) -/

def labeled (x : String) (pc : Pointcut := .exec (some "work")) : Aspect :=
  ⟨pc,
   { before := some (gen (emitS (x ++ "_before"))),
     around := some (gen (.seq (emitS (x ++ "_enter"))
       (.letIn (u "r") (.proceed none) (.seq (emitS (x ++ "_exit")) (.var (u "r")))))),
     afterReturning := some (gen (emitS (x ++ "_running"))),
     afterThrowing := some (gen (emitS (x ++ "_throwing"))),
     after := some (gen (emitS (x ++ "_after"))) },
   some x⟩

def semanticProg : Prog :=
  { funs := [fn "work" [] (.seq (emitS "start") (.seq (emitS "finish") (.lit (.int 41))))],
    main := callU "work" [] }

/-- The expected trace for layers `xs`, highest first. -/
def nested (xs : List String) : List Val :=
  xs.flatMap (fun x => [s (x ++ "_before"), s (x ++ "_enter")]) ++ [s "start", s "finish"] ++
    xs.reverse.flatMap (fun x => [s (x ++ "_exit"), s (x ++ "_running"), s (x ++ "_after")])

example : agree ⟨[labeled "a", labeled "b"], []⟩ semanticProg
    (.val (.int 41), nested ["a", "b"]) = true := by decide +kernel

example : agree ⟨[labeled "b", labeled "a"], [("a", "b")]⟩ semanticProg
    (.val (.int 41), nested ["a", "b"]) = true := by decide +kernel

/-- Lines 59-60: an earlier registration released by a constraint moves ahead. -/
example : agree ⟨[labeled "a", labeled "b", labeled "c"], [("b", "a")]⟩ semanticProg
    (.val (.int 41), nested ["b", "a", "c"]) = true := by decide +kernel

/-- Lines 61-64: a chain of constraints. -/
example : agree ⟨[labeled "a", labeled "b", labeled "c"], [("a", "b"), ("b", "c")]⟩ semanticProg
    (.val (.int 41), nested ["a", "b", "c"]) = true := by decide +kernel

/-- Lines 65-66: a repeated constraint. -/
example : agree ⟨[labeled "a", labeled "b"], [("a", "b"), ("a", "b")]⟩ semanticProg
    (.val (.int 41), nested ["a", "b"]) = true := by decide +kernel

/-- Lines 67-69: an unmatched Aspect still orders the others. -/
example : agree ⟨[labeled "b", labeled "a", labeled "missing" (.exec (some "absent"))],
      [("a", "missing"), ("missing", "b")]⟩ semanticProg
    (.val (.int 41), nested ["a", "b"]) = true := by decide +kernel

def weaveFails (cfg : Config) (p : Prog) : Bool :=
  match weave cfg p with
  | .error _ => true
  | .ok _ => false

/-- docs/src/en/advices.md, "Aspect precedence", line 169: duplicate names, unknown
names, self-constraints and cycles are rejected. -/
example : weaveFails ⟨[labeled "a", labeled "b"], [("a", "b"), ("b", "a")]⟩ semanticProg = true :=
  by decide +kernel
example : weaveFails ⟨[labeled "a", labeled "b"], [("a", "z")]⟩ semanticProg = true := by decide +kernel
example : weaveFails ⟨[labeled "a", labeled "b"], [("a", "a")]⟩ semanticProg = true := by decide +kernel
example : weaveFails ⟨[labeled "a", labeled "a"], []⟩ semanticProg = true := by decide +kernel

/-! ## Control-flow conditions (test/cflow.jl, "CFlow includes and CFlowBelow excludes
the entry", lines 16-29) -/

/-- `f(n) = n > 0 ? f(n - 1) : nothing; f(k)` -/
def recProg (k : Int) : Prog :=
  { funs := [fn "f" ["n"]
      (.ite (.prim .gt [.var (u "n"), .lit (.int 0)])
        (callU "f" [.prim .sub [.var (u "n"), .lit (.int 1)]]) (.lit .unit))],
    main := callU "f" [.lit (.int k)] }

def markArg : Advice := { before := some (genA (.emit (.var (.arg 0)))) }

def cflowCfg (c : RCond) : Config := ⟨[⟨.cond (.exec (some "f")) c, markArg, none⟩], []⟩

example : agree (cflowCfg (.cflow 0 (.exec (some "f")))) (recProg 2)
    (.val .unit, [.int 2, .int 1, .int 0]) = true := by decide +kernel

example : agree (cflowCfg (.cflowBelow 0 (.exec (some "f")))) (recProg 2)
    (.val .unit, [.int 1, .int 0]) = true := by decide +kernel

/-- A call entry is a different join point from the execution it reaches. -/
example : agree (cflowCfg (.cflowBelow 0 (.call (some "f") none))) (recProg 2)
    (.val .unit, [.int 2, .int 1, .int 0]) = true := by decide +kernel

/-- The counters are back to zero after the woven run. -/
def wovenCounter (cfg : Config) (p : Prog) (id : Nat) : Option Nat :=
  match weave cfg p with
  | .ok q => some ((eval q fuel St.init q.main).2.cflow id)
  | .error _ => none

example : wovenCounter (cflowCfg (.cflow 0 (.exec (some "f")))) (recProg 2) 0 = some 0 := by
  decide +kernel

/-- `RuntimeArgs` decided per layer entry (docs/src/en/pointcuts.md, "Runtime
conditions", lines 443-461, with integers and strings). -/
example : agree ⟨[⟨.cond (.call (some "target") none) (.args [.str] false), markArg, none⟩], []⟩
    { funs := [fn "target" ["x"] (.var (u "x"))],
      main := .seq (callU "target" [.lit (.int 2)]) (callU "target" [.lit (s "text")]) }
    (.val (s "text"), [s "text"]) = true := by decide +kernel

/-! ## Caller scope (test/monitor_scope.jl, "Monitor failures preserve partial argument
bindings", lines 137-169, with a local variable) -/

def scopeProg : Prog :=
  { funs := [fn "identity" ["v"] (.var (u "v"))],
    main := .letIn (u "x") (.lit (.int 0))
      (.seq (.tryCatch
          (callU "identity" [.seq (.assign (u "x") (.lit (.int 2))) (.throw (.lit problem))])
          (u "err") (.lit .unit))
        (.emit (.var (u "x")))) }

def scopeAdvice (withArgs : Bool) : Advice :=
  { afterThrowing := some { withArgs, code := fun _ => .emit (.var .exn) },
    after := some { withArgs, code := fun _ => emitS "after" } }

example : agree ⟨[⟨.call (some "identity") none, scopeAdvice false, none⟩], []⟩ scopeProg
    (.val .unit, [problem, s "after", .int 2]) = true := by decide +kernel

example : agree ⟨[⟨.call (some "identity") none, scopeAdvice true, none⟩], []⟩ scopeProg
    (.val .unit, [problem, s "after", .int 2]) = true := by decide +kernel

/-! ## No Aspects (docs/src/en/weave.md, "Getting only the AST with `weave`",
lines 94-99) -/

def identityProg : Prog :=
  { funs := [fn "identity" ["v"] (.var (u "v"))], main := callU "identity" [.lit (.int 3)] }

example : weave ⟨[], []⟩ identityProg = .ok identityProg := rfl

example : (baseRun identityProg fuel).map Obs.view = some (.val (.int 3), []) := by decide +kernel

/-! ## Instances of the statement families

The program families of `AspectWeaver.Examples` at fixed parameters, in both
semantics, so the corollary statements are checked on concrete cases. -/

open AspectWeaver.Examples in
example : agree ⟨[labeledAspect "b", labeledAspect "a"], [("a", "b")]⟩ (Examples.workProg 41)
    (.val (.int 41), nestTrace ["a", "b"]) = true := by decide +kernel

open AspectWeaver.Examples in
example : agree exitConfig (bodyProg (.throw (.lit (s "E")))) (.exn (s "E"), [s "E", s "after"]) =
    true := by decide +kernel

open AspectWeaver.Examples in
example : agree exitConfig (bodyProg (.seq (.ret (.lit (.int 7))) (.lit .unit)))
    (.val (.int 7), [.int 7, s "after"]) = true := by decide +kernel

open AspectWeaver.Examples in
example : agree (monitorConfig false) (Examples.originProg (s "E")) (.exn (s "E"), [s "origin", s "E", s "after"]) =
    true := by decide +kernel

open AspectWeaver.Examples in
example : agree (monitorConfig true) (Examples.originProg (s "E")) (.exn (s "E"), [s "origin", s "E", s "after"]) =
    true := by decide +kernel

open AspectWeaver.Examples in
example : agree (cflowConfig (.cflow 0 (.exec (some "f")))) (recursionProg 3)
    (.val .unit, countdown 3) = true := by decide +kernel

open AspectWeaver.Examples in
example : agree (cflowConfig (.cflowBelow 0 (.exec (some "f")))) (recursionProg 3)
    (.val .unit, (countdown 3).drop 1) = true := by decide +kernel

open AspectWeaver.Examples in
example : agree (cflowConfig (.cflowBelow 0 (.call (some "f") none))) (recursionProg 3)
    (.val .unit, countdown 3) = true := by decide +kernel

open AspectWeaver.Examples in
example : agree (cflowConfig (.cflow 0 (.exec (some "f")))) (recursionProg 0)
    (.val .unit, countdown 0) = true := by decide +kernel

end AspectWeaver.Sanity
