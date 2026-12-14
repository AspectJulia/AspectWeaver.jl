import AspectWeaver.Reference
import AspectWeaver.Weave
import AspectWeaver.Statements.Examples

/-!
# Statements: the headline theorem and its corollaries

Each statement is a `Prop` definition; its proof is given separately under the
same name.
-/

namespace AspectWeaver.Statements

open AspectWeaver AspectWeaver.Examples

/-- Headline. For a well-formed program and configuration with a valid precedence,
running `weave cfg p` under the base semantics gives the same outcome, observation
trace and final globals as running `p` under the reference semantics of `cfg`, for
every terminating run. -/
def weave_correct : Prop :=
  ∀ (cfg : Config) (p : Prog) (ord : List Nat),
    WFProg p → WFConfig cfg → cfg.order = .ok ord →
      ObsEquiv (refRun cfg p) (wovenRun cfg p)

/-- Invariant: precedence constraints are validated before generators are called;
`weave` fails exactly when the precedence is invalid (docs: weave.md, "Getting only the
AST with `weave`"). -/
def weave_error_iff : Prop :=
  ∀ (cfg : Config) (p : Prog) (e : PrecError), weave cfg p = .error e ↔ cfg.order = .error e

/-- Every property of all terminating reference runs holds for all terminating runs of
the woven program. -/
def weave_transfer : Prop :=
  ∀ (cfg : Config) (p : Prog) (ord : List Nat) (P : Obs → Prop),
    WFProg p → WFConfig cfg → cfg.order = .ok ord →
      (∀ n o, refRun cfg p n = some o → P o) → ∀ n o, wovenRun cfg p n = some o → P o

/-- Invariant: one layer per Aspect, the higher outside; `precedence=[:A => :B]` makes
A's layer wrap B's whatever the registration order (docs: advices.md, "Aspect
precedence"; test/precedence.jl, "Explicit aspect precedence"). -/
def woven_precedence_nesting : Prop :=
  ∀ v : Int,
    ∃ n o, wovenRun ⟨[labeledAspect "b", labeledAspect "a"], [("a", "b")]⟩ (workProg v) n =
        some o ∧ o.view = (.val (.int v), nestTrace ["a", "b"])

/-- Invariant: execution runs AfterReturning on normal exit, including an explicit
`return`, AfterThrowing with the same exception on failure, and After on both
(docs: control-flow.md, "Advice at exit"; test/control_flow.jl, "Execution completion
paths"). -/
def woven_completion_paths : Prop :=
  ∀ e v : Val,
    (∃ n o, wovenRun exitConfig (bodyProg (.throw (.lit e))) n = some o ∧
      o.view = (.exn e, [e, s "after"])) ∧
    (∃ n o, wovenRun exitConfig (bodyProg (.seq (.ret (.lit v)) (.lit .unit))) n = some o ∧
      o.view = (.val v, [v, s "after"]))

/-- Invariant: evaluation of call arguments is within the exception-monitoring scope,
with or without argument information, and the original exception reaches the caller
(docs: control-flow.md, "Advice at exit"; test/control_flow.jl, "Exception identity,
origin and argument coverage"). -/
def woven_argument_monitoring : Prop :=
  ∀ (e : Val) (withArgs : Bool),
    ∃ n o, wovenRun (monitorConfig withArgs) (originProg e) n = some o ∧
      o.view = (.exn e, [s "origin", e, s "after"])

/-- Invariant: `CFlow` holds inside an executing entry, decided per layer at run time
(docs: pointcuts.md, "Runtime conditions"; test/cflow.jl). -/
def woven_cflow_recursion : Prop :=
  ∀ k : Nat,
    ∃ n o, wovenRun (cflowConfig (.cflow 0 (.exec (some "f")))) (recursionProg k) n = some o ∧
      o.view = (.val .unit, countdown k)

end AspectWeaver.Statements
