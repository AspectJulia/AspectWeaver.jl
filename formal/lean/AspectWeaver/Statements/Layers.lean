import AspectWeaver.Reference
import AspectWeaver.Weave

/-!
# Statements: Before and Around layers

Each statement is a `Prop` definition; its proof is given separately under the
same name. `FuelEq` compares fuel-indexed computations on their results that do not
run out of fuel.
-/

namespace AspectWeaver.Statements

open AspectWeaver

/-- Infrastructure: a base result that does not run out of fuel is the same with
more fuel. -/
def base_fuel_mono : Prop :=
  ∀ (p : Prog) (n m : Nat) (σ : St) (e : Expr),
    n ≤ m → (eval p n σ e).1 ≠ .oof → eval p m σ e = eval p n σ e

/-- Infrastructure: the same for the reference semantics. -/
def ref_fuel_mono : Prop :=
  ∀ (E : REnv) (n m : Nat) (c : Ctx) (σ : St) (e : Expr),
    n ≤ m → (evalR E n c σ e).1 ≠ .oof → evalR E m c σ e = evalR E n c σ e

/-- Invariant: weaving changes nothing where no Advice applies; with no Aspects the
reference semantics is the base semantics (docs: weave.md, "Getting only the AST
with `weave`"). -/
def ref_nil_equiv_base : Prop :=
  ∀ p : Prog, WFProg p → ObsEquiv (refRun ⟨[], []⟩ p) (baseRun p)

/-- Invariant: `weave` returns a new program and leaves code without Advice as it
was; with no Aspects it returns its input (docs: weave.md, "Getting only the AST with
`weave`"). -/
def weave_nil : Prop :=
  ∀ p : Prog, weave ⟨[], []⟩ p = .ok p

/-- Invariant: positions that no Aspect selects and no control-flow condition enters
keep their code (docs: weave.md, "Getting only the AST with `weave`"). The program is
well formed: `proceed` appears only in Advice, so no program code sits under a
`proceed` that the occurrence walk does not enter. -/
def weave_unmatched : Prop :=
  ∀ (cfg : Config) (p : Prog) (ord : List Nat),
    WFProg p → cfg.order = .ok ord →
      (∀ o ∈ occs p, layersAt cfg ord (occs p) o = [] ∧ entryIds cfg (occs p) o = []) →
        weave cfg p = .ok p

/-- Invariant: Advice of one Aspect forms one layer; Before runs before the lower
layers, which run inside it (docs: advices.md, "Order and exit-time Advice"). A layer
with only Before is Before followed by the lower layers. -/
def ref_before_order : Prop :=
  ∀ (E : REnv) (fr : Frame) (σ : St) (i : Nat) (g : Gen) (ls : List Layer) (t : Target)
    (vs : List Val),
    FuelEq (fun n => runLayers E n fr σ (⟨i, .tt, { before := some g }⟩ :: ls) t vs)
      (fun n =>
        match runAdvice E n fr.stack σ g fr.occ [] [] vs none with
        | (.val _, σ1) => runLayers E n fr σ1 ls t vs
        | r => r)

/-- Invariant: if Around never calls `proceed`, the lower layers and the original
processing do not run (docs: advices.md, "Running the call"). The layer runs: its
runtime condition is `true` (a layer whose condition is false is skipped). -/
def ref_around_skip : Prop :=
  ∀ (E : REnv) (fr : Frame) (σ : St) (l : Layer) (g : Gen) (ls ls' : List Layer)
    (t t' : Target) (vs : List Val),
    l.guard = .tt → l.adv.around = some g → (g.code fr.occ).noProceed = true →
      FuelEq (fun n => runLayers E n fr σ (l :: ls) t vs)
        (fun n => runLayers E n fr σ (l :: ls') t' vs)

/-- Invariant: the callee and each argument expression of a call with Around,
argument-reading Advice or a runtime condition are evaluated once each, before the
layers; `proceed` never evaluates them again (docs: advices.md, "Handling call
arguments"). -/
def ref_framed_setup_first : Prop :=
  ∀ (E : REnv) (c : Ctx) (σ σ1 : St) (π : Pos) (f : NamedCall) (es : List Expr) (vs : List Val),
    c.pos = some π →
      let o : Occ := ⟨.call, π, f, es.length⟩
      framed (E.layers o) (E.entries o) = true →
        ∀ n, evalListR E n c σ ((E.prog.resolve (.user f.name) f.site).frameArgs es) 0 = (.inl vs, σ1) →
          evalListR E n c σ es 0 = (.inl vs, σ1) ∧
          FuelEq (fun n => evalR E n c σ (.call (.user f.name) es f.site))
            (fun n => runLayers E n
              ⟨o, !(E.entries o).isEmpty, pushIf (!(E.entries o).isEmpty) o c.stack⟩
              σ1 (E.layers o) (.call f) vs)

/-- With an unframed Before-only outer layer, the lower call (including operand
evaluation) starts in the state returned by Before. An abrupt Before stops it. -/
def ref_unframed_before_first : Prop :=
  ∀ (E : REnv) (c : Ctx) (σ : St) (π : Pos) (f : NamedCall) (es : List Expr)
    (i : Nat) (g : Gen) (ls : List Layer) (n : Nat),
    c.pos = some π →
      let o : Occ := ⟨.call, π, f, es.length⟩
      framed (E.layers o) (E.entries o) = false →
        E.layers o = ⟨i, .tt, { before := some g }⟩ :: ls →
          evalR E (n + 2) c σ (.call (.user f.name) es f.site) =
            match runAdvice E n c.stack σ g o [] [] [] none with
            | (.val _, s) => runU E n c s ls f es o
            | r => r

/-- Invariant: for execution, `proceed(args)` runs the body of the selected method
with new bindings, without re-dispatching; a mismatched count is an error (docs:
advices.md, "Running the function body (execution)"). -/
def ref_exec_proceed_rebinds : Prop :=
  ∀ (E : REnv) (s : List Occ) (fr : Frame) (σ : St) (i : Nat) (d : FunDef)
    (vs vs' : List Val),
    FuelEq
      (fun n => evalR E n ⟨none, s, some (⟨[], .exec i d, fr⟩, vs)⟩ σ
        (.proceed (some (vs'.map .lit))))
      (fun n => if vs'.length = fr.occ.argc then runTarget E n fr σ (.exec i d) vs'
        else (.exn arityError, σ))

/-- Invariant: one layer per Aspect, the higher outside, `proceed` running the lower
layers and the original call or execution zero or more times (docs: advices.md,
"Around"). The weave preserves the reference semantics for configurations with only
Before and Around Advice and no runtime conditions. -/
def weave_correct_BA : Prop :=
  ∀ (cfg : Config) (p : Prog) (ord : List Nat),
    WFProg p → WFConfig cfg → cfg.order = .ok ord → NoExitAdvice cfg → NoRuntimeCond cfg →
      ObsEquiv (refRun cfg p) (wovenRun cfg p)

end AspectWeaver.Statements
