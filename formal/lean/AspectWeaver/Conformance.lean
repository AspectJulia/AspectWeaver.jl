import AspectWeaver.Reference
import AspectWeaver.Weave

/-!
# Conformance scenarios

Scenarios C01 to C40. Each one is a small program with Aspects whose outcome and
trace are fixed as literals; C23 and C24 also fix the final value of the global `g`.
The same programs, with the same literals, are asserted
against the real `weave` in `test/model_conformance.jl`, which names each scenario by
the same ID. A scenario holds when both the reference semantics and the base
semantics of the woven program give the literal outcome and trace; the kernel checks
it during the build (`decide +kernel`).

The scenarios sample the agreement between the model and the implementation; they do
not prove it.
-/

namespace AspectWeaver.Conformance

open AspectWeaver

def s (x : String) : Val := .str x
def u (x : String) : Name := .user x
def emitS (x : String) : Expr := .emit (.lit (s x))
def int (i : Int) : Expr := .lit (.int i)
def callU (f : String) (es : List Expr) : Expr := .call (.user f) es
def fn (f : String) (ps : List String) (b : Expr) : FunDef := ⟨.user f, ps.map u, b⟩
def gen (c : Expr) : Gen := { code := fun _ => c }
def genA (c : Expr) : Gen := { withArgs := true, code := fun _ => c }

def fuel : Nat := 400

/-- Reference and woven runs both give `expected`. -/
def agree (cfg : Config) (p : Prog) (expected : Outcome × List Val) : Bool :=
  (refRun cfg p fuel).map Obs.view == some expected &&
    (wovenRun cfg p fuel).map Obs.view == some expected

def weaveFails (cfg : Config) (p : Prog) : Bool :=
  match weave cfg p with
  | .error _ => true
  | .ok _ => false

/-- A Before that records the first argument. -/
def argMark : Advice := { before := some (genA (.emit (.var (.arg 0)))) }

/-- `x(v) = v`, for the names given. -/
def identities (names : List String) : List FunDef := names.map (fun n => fn n ["x"] (.var (u "x")))

def seqs : List Expr → Expr
  | [] => .lit .unit
  | [e] => e
  | e :: es => .seq e (seqs es)

def onWork (adv : Advice) : Aspect := ⟨.exec (some "work"), adv, none⟩

/-! ## Pointcut composition -/

/-- `a(x) = x; b(x) = x; c(x) = x; a(1); b(2); c(3)` -/
def abcProg : Prog :=
  { funs := identities ["a", "b", "c"],
    main := seqs [callU "a" [int 1], callU "b" [int 2], callU "c" [int 3]] }

def ea : Pointcut := .exec (some "a")
def eb : Pointcut := .exec (some "b")

/-- C01: union selects what either side selects. -/
theorem c01 : agree ⟨[⟨.or ea eb, argMark, none⟩], []⟩ abcProg
    (.val (.int 3), [.int 1, .int 2]) = true := by decide +kernel

/-- C02: `Within` selects only inside its scope. -/
theorem c02 : agree ⟨[⟨.within (.call (some "leaf") none) (.exec (some "wrapper")), argMark, none⟩], []⟩
    { funs := [fn "leaf" ["x"] (.var (u "x")), fn "wrapper" ["x"] (callU "leaf" [.var (u "x")])],
      main := seqs [callU "leaf" [int 10], callU "wrapper" [int 20]] }
    (.val (.int 20), [.int 20]) = true := by decide +kernel

/-- C03: `Except` is a set difference. -/
theorem c03 : agree ⟨[⟨.except (.or ea eb) (.exec (some "b")), argMark, none⟩], []⟩ abcProg
    (.val (.int 3), [.int 1]) = true := by decide +kernel

/-- C04: a join point selected twice by a composite runs its Advice once. -/
theorem c04 : agree ⟨[⟨.or ea ea, argMark, none⟩], []⟩
    { funs := identities ["a"], main := callU "a" [int 1] }
    (.val (.int 1), [.int 1]) = true := by decide +kernel

/-! ## Precedence -/

/-- One layer with the Advice kinds Before, Around, AfterReturning and After. -/
def layer (x : String) : Aspect :=
  ⟨.exec (some "work"),
   { before := some (gen (emitS (x ++ "_before"))),
     around := some (gen (.seq (emitS (x ++ "_enter"))
       (.letIn (u "r") (.proceed none) (.seq (emitS (x ++ "_exit")) (.var (u "r")))))),
     afterReturning := some (gen (emitS (x ++ "_running"))),
     after := some (gen (emitS (x ++ "_after"))) },
   some x⟩

/-- `work() = (emit start; 41); work()` -/
def startProg : Prog :=
  { funs := [fn "work" [] (.seq (emitS "start") (int 41))], main := callU "work" [] }

/-- The trace of layers `xs`, highest first. -/
def nested (xs : List String) : List Val :=
  xs.flatMap (fun x => [s (x ++ "_before"), s (x ++ "_enter")]) ++ [s "start"] ++
    xs.reverse.flatMap (fun x => [s (x ++ "_exit"), s (x ++ "_running"), s (x ++ "_after")])

/-- C05: without constraints the first registration has the highest precedence. -/
theorem c05 : agree ⟨[layer "a", layer "b"], []⟩ startProg (.val (.int 41), nested ["a", "b"]) =
    true := by decide +kernel

/-- C06: a constraint overrides registration order. -/
theorem c06 : agree ⟨[layer "b", layer "a"], [("a", "b")]⟩ startProg
    (.val (.int 41), nested ["a", "b"]) = true := by decide +kernel

/-- C07: a cyclic constraint is rejected. -/
theorem c07 : weaveFails ⟨[layer "a", layer "b"], [("a", "b"), ("b", "a")]⟩ startProg = true := by
  decide +kernel

/-! ## Nested Around and `proceed` -/

/-- `work() = (emit body; 4); work()` -/
def bodyProg : Prog :=
  { funs := [fn "work" [] (.seq (emitS "body") (int 4))], main := callU "work" [] }

def enterThenProceed (x : String) : Gen := gen (.seq (emitS x) (.proceed none))

/-- C08: an Around that never calls `proceed` skips the lower layers. -/
theorem c08 : agree ⟨[onWork { before := some (gen (emitS "high_before")), around := some (gen (int 12)) },
      onWork { before := some (gen (emitS "low_before")) }], []⟩ bodyProg
    (.val (.int 12), [s "high_before"]) = true := by decide +kernel

/-- C09: `proceed` once runs each layer once. -/
theorem c09 : agree ⟨[onWork { around := some (enterThenProceed "outer") },
      onWork { around := some (enterThenProceed "inner") }], []⟩ bodyProg
    (.val (.int 4), [s "outer", s "inner", s "body"]) = true := by decide +kernel

/-- C10: `proceed` twice runs the lower layers, with their callbacks, twice. -/
theorem c10 : agree ⟨[onWork { around := some (gen (.seq (emitS "outer")
          (.prim .add [.proceed none, .proceed none]))) },
      onWork { before := some (gen (emitS "before")), around := some (enterThenProceed "inner"),
               afterReturning := some (gen (emitS "running")), after := some (gen (emitS "after")) }], []⟩
    bodyProg
    (.val (.int 8),
      [s "outer", s "before", s "inner", s "body", s "running", s "after",
       s "before", s "inner", s "body", s "running", s "after"]) = true := by decide +kernel

/-- C11: the operands of a call are evaluated once, however often `proceed` runs. -/
theorem c11 : agree ⟨[⟨.call (some "target") none,
      { around := some (gen (.prim .add [.proceed none, .proceed none])) }, none⟩], []⟩
    { funs := [fn "target" ["x"] (.seq (emitS "body") (.var (u "x")))],
      main := callU "target" [.seq (emitS "operand") (int 3)] }
    (.val (.int 6), [s "operand", s "body", s "body"]) = true := by decide +kernel

/-! ## Completion Advice on each exit path -/

def workProg (body : Expr) : Prog :=
  { funs := [fn "work" [] body], main := callU "work" [] }

/-- AfterReturning records the value, AfterThrowing the exception, After a marker. -/
def exitAdvice : Advice :=
  { afterReturning := some (gen (.emit (.var .result))),
    afterThrowing := some (gen (.emit (.var .exn))),
    after := some (gen (emitS "after")) }

/-- C12: normal exit runs AfterReturning, then After. -/
theorem c12 : agree ⟨[onWork exitAdvice], []⟩ (workProg (int 42))
    (.val (.int 42), [.int 42, s "after"]) = true := by decide +kernel

/-- C13: a failure runs AfterThrowing, then After, and keeps the exception. -/
theorem c13 : agree ⟨[onWork exitAdvice], []⟩ (workProg (.throw (.lit (s "E"))))
    (.exn (s "E"), [s "E", s "after"]) = true := by decide +kernel

/-- C14: an explicit `return` is a normal exit. -/
theorem c14 : agree ⟨[onWork exitAdvice], []⟩ (workProg (.ret (int 42)))
    (.val (.int 42), [.int 42, s "after"]) = true := by decide +kernel

/-- C15: a failing AfterReturning reaches AfterThrowing, then After. -/
theorem c15 : agree ⟨[onWork { exitAdvice with afterReturning := some (gen (.throw (.lit (s "F")))) }], []⟩
    (workProg (int 1)) (.exn (s "F"), [s "F", s "after"]) = true := by decide +kernel

/-- C16: a failing AfterThrowing still runs After; its exception leaves. -/
theorem c16 : agree ⟨[onWork { exitAdvice with
      afterThrowing := some (gen (.seq (.emit (.var .exn)) (.throw (.lit (s "F"))))) }], []⟩
    (workProg (.throw (.lit (s "E")))) (.exn (s "F"), [s "E", s "after"]) = true := by decide +kernel

/-- C17: a failing After takes precedence. -/
theorem c17 : agree ⟨[onWork { exitAdvice with
      after := some (gen (.seq (emitS "after") (.throw (.lit (s "G"))))) }], []⟩
    (workProg (.throw (.lit (s "E")))) (.exn (s "G"), [s "E", s "after"]) = true := by decide +kernel

/-! ## Runtime conditions -/

def targetCalls (cond : RCond) : Config := ⟨[⟨.cond (.call (some "target") none) cond, argMark, none⟩], []⟩

/-- C18: `RuntimeArgs` is decided on each entry. -/
theorem c18 : agree (targetCalls (.args [.int] false))
    { funs := identities ["target"],
      main := seqs [callU "target" [int 1], callU "target" [.lit (s "s")], callU "target" [int 2]] }
    (.val (.int 2), [.int 1, .int 2]) = true := by decide +kernel

/-- C19: `RuntimeIf` calls the predicate with the argument information. -/
theorem c19 : agree (targetCalls (.test "positive"))
    { funs := identities ["target"] ++ [fn "positive" ["x"] (.prim .gt [.var (u "x"), int 0])],
      main := seqs [callU "target" [int 1], callU "target" [int (-1)], callU "target" [int 2]] }
    (.val (.int 2), [.int 1, .int 2]) = true := by decide +kernel

/-- `f(n) = n > 0 ? f(n - 1) : nothing; f(2)` -/
def recursive : Prog :=
  { funs := [fn "f" ["n"]
      (.ite (.prim .gt [.var (u "n"), int 0])
        (callU "f" [.prim .sub [.var (u "n"), int 1]]) (.lit .unit))],
    main := callU "f" [int 2] }

def inF (c : RCond) : Config := ⟨[⟨.cond (.exec (some "f")) c, argMark, none⟩], []⟩

/-- C20: `CFlow` includes the entry, in recursion. -/
theorem c20 : agree (inF (.cflow 0 (.exec (some "f")))) recursive
    (.val .unit, [.int 2, .int 1, .int 0]) = true := by decide +kernel

/-- C21: `CFlowBelow` excludes the entry, in recursion. -/
theorem c21 : agree (inF (.cflowBelow 0 (.exec (some "f")))) recursive
    (.val .unit, [.int 1, .int 0]) = true := by decide +kernel

/-- `target(x) = (emit x; x); target((emit arg; -5))` -/
def replacedProg : Prog :=
  { funs := [fn "target" ["x"] (.seq (.emit (.var (u "x"))) (.var (u "x"))),
             fn "positive" ["x"] (.prim .gt [.var (u "x"), int 0])],
    main := callU "target" [.seq (emitS "arg") (int (-5))] }

/-- C22: an outer Around proceeds with the original arguments, then with `(5,)`; the
inner `RuntimeIf` is decided again on the replaced arguments. A guard fixed at the
first `proceed` would give `[arg, -5, 5]`; one fixed at the last, `[arg, before, -5,
before, 5]`. -/
theorem c22 : agree ⟨[⟨.call (some "target") none,
      { around := some (gen (.seq (.proceed none) (.proceed (some [int 5])))) }, none⟩,
    ⟨.cond (.call (some "target") none) (.test "positive"),
      { before := some (gen (emitS "before")) }, none⟩], []⟩
    replacedProg (.val (.int 5), [s "arg", .int (-5), s "before", .int 5]) = true := by
  decide +kernel

/-! ## Final globals -/

/-- `agree`, and both runs end with the global `x` bound to `v`. -/
def agreeGlobal (cfg : Config) (p : Prog) (expected : Outcome × List Val) (x : String)
    (v : Option Val) : Bool :=
  agree cfg p expected &&
    (refRun cfg p fuel).map (fun o => o.globals (u x)) == some v &&
    (wovenRun cfg p fuel).map (fun o => o.globals (u x)) == some v

/-- `work() = (g = 7; body); g = 0; work()` -/
def globalProg (body : Expr) : Prog :=
  { funs := [fn "work" [] (.seq (.assign (u "g") (int 7)) body)],
    main := .seq (.assign (u "g") (int 0)) (callU "work" []) }

def beforeWork : Config := ⟨[onWork { before := some (gen (emitS "before")) }], []⟩

/-- C23: a global written before a normal exit keeps its value. -/
theorem c23 : agreeGlobal beforeWork (globalProg (int 42))
    (.val (.int 42), [s "before"]) "g" (some (.int 7)) = true := by decide +kernel

/-- C24: a global written before an exception keeps its value. -/
theorem c24 : agreeGlobal beforeWork (globalProg (.throw (.lit (s "E"))))
    (.exn (s "E"), [s "before"]) "g" (some (.int 7)) = true := by decide +kernel

/-- `work() = body; g = 0; work()`: the program of C23 and C24 without the write. -/
def unwrittenProg (body : Expr) : Prog :=
  { funs := [fn "work" [] body],
    main := .seq (.assign (u "g") (int 0)) (callU "work" []) }

/-- Without the write, the outcome and trace of C23 still agree, and only the global
comparison rejects the run. -/
theorem c23_unwritten_agrees : agree beforeWork (unwrittenProg (int 42))
    (.val (.int 42), [s "before"]) = true := by decide +kernel

theorem c23_unwritten_rejected : agreeGlobal beforeWork (unwrittenProg (int 42))
    (.val (.int 42), [s "before"]) "g" (some (.int 7)) = false := by decide +kernel

/-- The same for C24. -/
theorem c24_unwritten_agrees : agree beforeWork (unwrittenProg (.throw (.lit (s "E"))))
    (.exn (s "E"), [s "before"]) = true := by decide +kernel

theorem c24_unwritten_rejected : agreeGlobal beforeWork
    (unwrittenProg (.throw (.lit (s "E")))) (.exn (s "E"), [s "before"]) "g"
    (some (.int 7)) = false := by decide +kernel

/-! ## Scalars and generated exceptions -/

def scalar (e : Expr) (out : Outcome) : Bool :=
  agree ⟨[], []⟩ { funs := [], main := e } (out, [])

/-- C25: numeric promotion and equality distinguish result types. -/
theorem c25 : (scalar (.prim .sub [.lit (.bool true), .lit (.bool true)]) (.val (.int 0)) &&
    scalar (.prim .eq [.lit (.bool true), int 1]) (.val (.bool true)) &&
    scalar (.prim .not [int 1]) (.exn (.error .methodError))) = true := by decide +kernel

/-- C26: 64-bit signed addition and subtraction wrap at either endpoint. -/
theorem c26 : (scalar (.prim .add [int 9223372036854775807, int 1]) (.val (.int (-9223372036854775808))) &&
    scalar (.prim .sub [int (-9223372036854775808), int 1]) (.val (.int 9223372036854775807))) = true := by
  decide +kernel

def caught (body : Expr) : Prog :=
  let handler := .seq (.emit (.var (u "e"))) (.throw (.var (u "e")))
  { (workProg body) with main := .tryCatch (callU "work" []) (u "e") handler }

/-- C27: AfterThrowing, catch and rethrow preserve an error class or a user string. -/
theorem c27 : (agree ⟨[onWork exitAdvice], []⟩ (caught (.ite (int 1) (int 2) (int 3)))
    (.exn (.error .typeError), [.error .typeError, s "after", .error .typeError]) &&
    agree ⟨[onWork exitAdvice], []⟩ (caught (.throw (.lit (s "TypeError"))))
      (.exn (s "TypeError"), [s "TypeError", s "after", s "TypeError"])) = true := by decide +kernel

/-- C28: Int guards exclude Bool even when true == 1. -/
theorem c28 : agree (targetCalls (.args [.int] false))
    { funs := identities ["target"], main := seqs [callU "target" [.lit (.bool true)], callU "target" [int 1]] }
    (.val (.int 1), [.int 1]) = true := by decide +kernel

/-! ## Named calls and source operators -/

def aroundTarget (body : Expr) : Config :=
  ⟨[⟨.call (some "target") none, { around := some (gen (.seq (emitS "around") body)) }, none⟩], []⟩

def effectfulCall (funs : List FunDef) (timing : CallTiming) : Prog :=
  ⟨funs, callU "target" [.seq (emitS "arg") (int 1)], timing⟩

/-- C29: name failure precedes Around even when Around replaces the call. -/
theorem c29 : (agree (aroundTarget (int 42)) (effectfulCall [] .early) (.exn undefError, []) &&
    agree (aroundTarget (int 42)) (effectfulCall [] .late) (.exn undefError, [s "arg"])) = true := by
  decide +kernel

/-- C30: a bound name can skip dispatch. Proceed exposes the wrong arity. -/
theorem c30 : (agree (aroundTarget (int 42)) (effectfulCall [fn "target" [] (int 0)] .early)
    (.val (.int 42), [s "arg", s "around"]) &&
    agree (aroundTarget (.proceed none)) (effectfulCall [fn "target" [] (int 0)] .early)
      (.exn (.error .methodError), [s "arg", s "around"])) = true := by decide +kernel

/-- C31: generated guards and repeated proceed add no source call occurrences. -/
theorem c31 : agree ⟨[⟨.call none none, { before := some { code := fun o => emitS o.name } }, none⟩,
    ⟨.cond (.cond (.call none none) (.cflow 0 (.call (some "+") none))) (.args [.int, .int] false),
      { around := some (gen (.seq (emitS "around") (.prim .add [.proceed none, .proceed none]))) }, none⟩], []⟩
    { funs := [], main := .prim .add [int 1, int 2] } (.val (.int 6), [s "+", s "around"]) = true := by
  decide +kernel

/-- C32: the source spelling of > and the order of its operands are observable. -/
theorem c32 : agree ⟨[⟨.call (some ">") none, { before := some (gen (emitS ">")) }, none⟩], []⟩
    { funs := [fn "left" [] (.seq (emitS "left") (int 3)), fn "right" [] (.seq (emitS "right") (int 2))],
      main := .prim .gt [callU "left" [], callU "right" []] }
    (.val (.bool true), [s ">", s "left", s "right"]) = true := by decide +kernel

/-! ## Caller locals at actual entry to the operand list -/

def localCall (second : Expr) : Prog :=
  let call := callU "target" [.seq (emitS "arg") (.assign (u "x") (.var (u "seed"))),
    .seq (emitS "second") second, .seq (emitS "third") (int 30)]
  let probe := fn "probe" [] (.letIn (u "x") (int 1) (.tryFinally call (.assign (u "seen") (.var (u "x")))))
  { funs := [probe, fn "target" ["a","b","c"] (.seq (emitS "target") (.var (u "a")))],
    main := .seq (.assign (u "seed") (int 2)) (callU "probe" []) }

def setSeed (framed : Bool) (last : Expr := .lit .unit) : Config :=
  let action := seqs [emitS "before", .assign (u "seed") (int 7), last]
  ⟨[⟨.call (some "target") none,
    { before := some { withArgs := framed, code := fun _ => action } }, none⟩], []⟩

/-- C33: unframed Before changes the global read by the first operand. -/
theorem c33 : agreeGlobal (setSeed false) (localCall (int 20))
    (.val (.int 7), (["before","arg","second","third","target"] : List String).map s)
    "seen" (some (.int 7)) = true := by decide +kernel

/-- C34: framed operands complete before Before and retain the first local write. -/
theorem c34 : agreeGlobal (setSeed true) (localCall (int 20))
    (.val (.int 2), (["arg","second","third","before","target"] : List String).map s)
    "seen" (some (.int 2)) = true := by decide +kernel

/-- C35: a later throwing operand retains the write and skips the suffix. -/
theorem c35 : agreeGlobal (setSeed true) (localCall (.throw (.lit (s "stop"))))
    (.exn (s "stop"), [s "arg", s "second"]) "seen" (some (.int 2)) = true := by decide +kernel

/-- C36: abrupt unframed Before skips the operands and preserves the initial local. -/
theorem c36 : agreeGlobal (setSeed false (.throw (.lit (s "stop")))) (localCall (int 20))
    (.exn (s "stop"), [s "before"]) "seen" (some (.int 1)) = true := by decide +kernel

/-! ## Source arithmetic through a single Around -/

/-- Mark each operand as it is evaluated, and observe the exit path of the source call. -/
def operatorCase (name : String) (xs : List Val) (out : Outcome) : Bool :=
  let args := (indexed xs 1).map fun (i, x) => Expr.seq (.emit (int i)) (.lit x)
  let advice : Advice :=
    { around := some (enterThenProceed "around")
      afterReturning := some (gen (.seq (emitS "returning") (.emit (.var .result))))
      afterThrowing := some (gen (.seq (emitS "throwing") (.emit (.var .exn))))
      after := some (gen (emitS "after")) }
  let check := fun tag v => agree ⟨[⟨.call (some name) none, advice, none⟩], []⟩
    { funs := [], main := callU name args }
    (out, ((List.range' 1 xs.length).map fun i => Val.int (.ofNat i)) ++ [s "around", s tag, v, s "after"])
  match out with
  | .val v => check "returning" v
  | .exn v => check "throwing" v
  | _ => false

/-- C37: unary arithmetic promotes Bool and preserves the machine integer boundary. -/
theorem c37 : (operatorCase "-" [.int 3] (.val (.int (-3))) &&
    operatorCase "+" [.int 3] (.val (.int 3)) &&
    operatorCase "-" [.int (-9223372036854775808)] (.val (.int (-9223372036854775808))) &&
    operatorCase "+" [.bool true] (.val (.int 1)) &&
    operatorCase "-" [.bool true] (.val (.int (-1))) &&
    operatorCase "+" [.bool false] (.val (.int 0)) &&
    operatorCase "-" [.bool false] (.val (.int 0))) = true := by decide +kernel

/-- C38: the source sum is selected once, including when an intermediate sum wraps. -/
theorem c38 : (operatorCase "+" [.int 1, .int 2, .int 3] (.val (.int 6)) &&
    operatorCase "+" [.bool true, .bool false, .bool true, .bool true] (.val (.int 3)) &&
    operatorCase "+" [.int 9223372036854775807, .bool true, .int 1] (.val (.int (-9223372036854775807))) &&
    operatorCase "+" [.int 0, .int 1, .int 2, .int 3, .int 4, .int 5] (.val (.int 15))) = true := by
  decide +kernel

/-- C39: even a type mismatch at an early operand waits for the later operands to finish. -/
theorem c39 : (operatorCase "+" [] (.exn noFunction) &&
    operatorCase "-" [] (.exn noFunction) &&
    operatorCase "-" [.int 7, .int 2, .int 1] (.exn noFunction) &&
    operatorCase "+" [.str "x"] (.exn noFunction) &&
    operatorCase "-" [.unit] (.exn noFunction) &&
    operatorCase "+" [.int 1, .str "x", .bool true, .int 4] (.exn noFunction) &&
    operatorCase "+" [.int 1, .int 2, .str "x", .int 4] (.exn noFunction)) = true := by decide +kernel

/-! ## Lookup at the source call site -/

/-- Both calls have the same spelling and one effectful argument. Each handler
surrounds the call to the probe, so a failure cannot skip the second probe. -/
def mixedCalls (timing : CallTiming) (defs : List FunDef := []) (operand : Expr := int 1) : Prog :=
  let probe (site : LookupSite) (tag : String) := Expr.call (.user "target") [.seq (emitS tag) operand] site
  let caughtProbe (f : String) := Expr.tryCatch (callU f []) (u "e") (.emit (.var (u "e")))
  { funs := [fn "global_probe" [] (probe .ordinary "global_arg"),
             fn "captured_probe" [] (probe .captured "local_arg")] ++ defs,
    main := .seq (caughtProbe "global_probe") (caughtProbe "captured_probe"), timing := timing }

/-- C40: Julia 1.10 reads the captured binding before its argument and the global
afterwards. Julia 1.13 reads both first. Neither missing call enters Around. -/
theorem c40 : ([CallTiming.late, .early].all fun timing =>
    let p := mixedCalls timing
    let expected := (Outcome.val .unit, (if timing == .late then [s "global_arg"] else []) ++
      [undefError, undefError])
    (baseRun p fuel).map Obs.view == some expected &&
      agree (aroundTarget (.proceed none)) p expected) = true := by decide +kernel

/-- Without a frame Before still runs at both sites. A throwing operand wins
over late lookup only at the global site. -/
theorem c40_unframed : (let cfg : Config :=
      ⟨[⟨.call (some "target") none, { before := some (gen (emitS "before")) }, none⟩], []⟩
    let fail := Expr.throw (.lit (s "stop"))
    agree cfg (mixedCalls .late [] fail)
      (.val .unit, [s "before", s "global_arg", s "stop", s "before", undefError]) &&
    agree (aroundTarget (.proceed none)) (mixedCalls .late [] fail)
      (.val .unit, [s "global_arg", s "stop", undefError])) = true := by decide +kernel

/-- Bound calls enter their frame after the argument. A missing ordinary name
inside Around keeps its own lookup order, including inside the captured probe. -/
theorem c40_advice : (let defs := identities ["target"]
    let body := callU "absent" [.seq (emitS "advice_arg") (int 2)]
    agree (aroundTarget (.proceed none)) (mixedCalls .late defs)
      (.val (.int 1), [s "global_arg", s "around", s "local_arg", s "around"]) &&
    agree (aroundTarget body) (mixedCalls .late defs)
      (.val .unit, [s "global_arg", s "around", s "advice_arg", undefError,
                    s "local_arg", s "around", s "advice_arg", undefError]) &&
    agree (aroundTarget (.call (.user "absent") [emitS "advice_arg"] .captured)) (mixedCalls .late defs)
      (.val .unit, [s "global_arg", s "around", undefError, s "local_arg", s "around", undefError]) &&
    agree (aroundTarget (.proceed none)) (mixedCalls .late defs (.throw (.lit (s "stop"))))
      (.val .unit, [s "global_arg", s "stop", s "local_arg", s "stop"])) = true := by decide +kernel

end AspectWeaver.Conformance
