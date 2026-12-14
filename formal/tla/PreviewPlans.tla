---------------------------- MODULE PreviewPlans ----------------------------
(***************************************************************************)
(* Status changes of the plans a preview observer keeps (PLAN_TRANSITIONS *)
(* and plan_transition in src/tools/preview.jl). An OccurrencePlan is      *)
(* observed :planned, :skipped_inactive or :skipped_unsupported; a        *)
(* CFlowEntryPlan :applied or :rejected. Events arrive in any order and   *)
(* any number of times: "generated" (a rejected @generated function is    *)
(* dropped, withdraw!) and "unsupported" (emit rejects the hit of the     *)
(* plan's Aspect, reject_planned!, occurrence plans only).                 *)
(***************************************************************************)
EXTENDS Naturals

Transitions == {<<"planned", "generated", "skipped_generated">>,
                <<"planned", "unsupported", "skipped_unsupported">>,
                <<"applied", "generated", "rejected">>}

PlanTransition(s, e) ==
    IF \E t \in Transitions : t[1] = s /\ t[2] = e
    THEN (CHOOSE t \in Transitions : t[1] = s /\ t[2] = e)[3]
    ELSE s

VARIABLES occurrence, entry, changes

vars == <<occurrence, entry, changes>>

Init ==
    /\ occurrence \in {"planned", "skipped_inactive", "skipped_unsupported"}
    /\ entry \in {"applied", "rejected"}
    /\ changes = 0

Generated ==
    /\ occurrence' = PlanTransition(occurrence, "generated")
    /\ entry' = PlanTransition(entry, "generated")
    /\ changes' = changes + (IF occurrence' # occurrence THEN 1 ELSE 0)
                          + (IF entry' # entry THEN 1 ELSE 0)

Unsupported ==
    /\ occurrence' = PlanTransition(occurrence, "unsupported")
    /\ UNCHANGED entry
    /\ changes' = changes + (IF occurrence' # occurrence THEN 1 ELSE 0)

Next == changes < 4 /\ (Generated \/ Unsupported)

Spec == Init /\ [][Next]_vars

Final == {"skipped_inactive", "skipped_unsupported", "skipped_generated", "rejected"}

(* Only :planned and :applied change; every other status is final. *)
FinalStays == [][/\ occurrence \in Final => occurrence' = occurrence
                 /\ entry \in Final => entry' = entry]_vars

(* Each plan changes at most once. *)
AtMostOneChange == changes <= 2

(* A withdrawn plan says why: generated rejection or unsupported hit. *)
TypeOK ==
    /\ occurrence \in {"planned", "skipped_inactive", "skipped_unsupported", "skipped_generated"}
    /\ entry \in {"applied", "rejected"}

=============================================================================
