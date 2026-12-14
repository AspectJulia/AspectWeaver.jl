import AspectWeaver.Proofs.Dynamic
import AspectWeaver.Statements.Headline

/-!
# Proofs: the headline theorem

`weave_correct` is `weave_correct_from` (`Proofs.Dynamic`) from empty initial globals. Its only
hypotheses are the well-formedness conditions of the statements: `WFProg p`,
`WFConfig cfg` and a valid precedence `cfg.order = .ok ord`.
-/

namespace AspectWeaver.Proofs

open AspectWeaver

/-- Headline: for a well-formed program and configuration with a valid precedence, every
terminating run of the woven program has the outcome, trace and final globals of a
terminating reference run, and conversely. -/
theorem weave_correct : Statements.weave_correct := by
  intro cfg p ord hp hc ho
  exact weave_correct_from cfg p ord (fun _ => none) hp hc ho

/-- `weave` fails exactly when the precedence is invalid, with the same error. -/
theorem weave_error_iff : Statements.weave_error_iff := by
  intro cfg p e
  unfold weave
  cases cfg.order with
  | error e' => simp
  | ok ord => simp

/-- Every property of all terminating reference runs holds for all terminating runs of
the woven program. -/
theorem weave_transfer : Statements.weave_transfer := by
  intro cfg p ord P hp hc ho href n o hw
  obtain ⟨m, hm⟩ := (weave_correct cfg p ord hp hc ho o).2 ⟨n, hw⟩
  exact href m o hm

end AspectWeaver.Proofs
