import Lean.Elab.Command
import Lean.Util.CollectAxioms
import AspectWeaver

open Lean in
private def provedStatement? (thm : TheoremVal) : Option Name := do
  let body := thm.type.getForallBody
  let .const statement levels := body.getAppFn | none
  -- A proof of a family must quantify every index and universe independently.
  let binders := (List.range thm.type.getForallArity).map mkBVar
  guard (body.getAppArgs.toList.isPerm binders)
  guard (levels.all (fun level => level.isParam) && levels.eraseDups == levels)
  return statement

open Lean Elab Command in
elab "#audit_theorems" targets:ident+ : command => do
  let env ← getEnv
  let allowed := [``propext, ``Classical.choice, ``Quot.sound]
  let mut covered : NameSet := {}
  let mut checked : NameSet := {}
  for id in targets do
    let name ← resolveGlobalConstNoOverload id
    let some (.thmInfo thm) := env.find? name
      | throwErrorAt id "audit target '{name}' must be a theorem"
    if checked.contains name then
      throwErrorAt id "duplicate audit target '{name}'"
    checked := checked.insert name
    if let some statement := provedStatement? thm then
      covered := covered.insert statement
    let deps := (← collectAxioms name).qsort Name.lt
    let forbidden := deps.filter (!allowed.contains ·)
    unless forbidden.isEmpty do
      throwErrorAt id "'{name}' depends on forbidden axioms: {forbidden.toList}"
    logInfoAt id m!"'{name}' depends on axioms: {deps.toList}"

  -- These relations describe operand evaluation inside ref_call_caller_locals.
  let predicates := [``AspectWeaver.Statements.OperandPrefix, ``AspectWeaver.Statements.CallerLocalsAt]
  for (name, decl) in env.constants do
    if name.getPrefix == `AspectWeaver.Statements && !predicates.contains name &&
        !covered.contains name then
      let isStatement ← liftTermElabM do
        Meta.forallTelescopeReducing decl.type (fun _ result => pure result.isProp) (whnfType := true)
      if isStatement then
        throwError "missing audit target for statement '{name}'"
  logInfo m!"axiom audit: {targets.size} theorems passed (allowed: {allowed})"

namespace AspectWeaver.Proofs

#audit_theorems
  -- Headline (`Proofs/Headline.lean`, `Proofs/Corollaries.lean`)
  weave_correct
  weave_error_iff
  weave_transfer
  woven_precedence_nesting
  woven_completion_paths
  woven_argument_monitoring
  woven_cflow_recursion

  -- Pointcuts (`Proofs/Pointcut.lean`)
  occs_docOrder
  select_docOrder
  select_or_mem
  select_and_mem
  select_except_mem
  select_or_comm
  select_or_assoc
  select_and_comm
  select_and_assoc
  select_and_or_distrib
  guard_or_and_eval
  within_strict
  static_guard_exact

  -- Precedence (`Proofs/Precedence.lean`)
  Precedence.order_ok_iff
  Precedence.order_perm
  Precedence.order_respects
  Precedence.order_lex_least
  Precedence.order_nil
  Precedence.order_dup
  Precedence.layersAt_sublist

  -- Layers (`Proofs/Fuel.lean`, `Proofs/Layers.lean`)
  base_fuel_mono
  ref_fuel_mono
  weave_nil
  weave_unmatched
  ref_before_order
  ref_around_skip
  ref_framed_setup_first
  ref_unframed_before_first
  ref_exec_proceed_rebinds
  weave_correct_BA
  ref_nil_equiv_base

  -- Completion (`Proofs/Completion.lean`)
  finish_normal
  finish_target_throws
  finish_ar_throws
  finish_at_throws
  finish_after_throws
  finish_ret
  ref_exec_return_normal
  ref_setup_failure
  ref_exit_inner_first
  ref_call_caller_locals
  weave_correct_exit

  -- Runtime conditions (`Proofs/Dynamic.lean`)
  ref_cflow_recursion
  ref_guard_false_skips
  ref_guard_current_args
  weave_cflow_restored
  weave_correct_from

  -- Signed integer results in the recursion examples
  countdown_sub
  AspectWeaver.Examples.countdown_fitsInt64

end AspectWeaver.Proofs
