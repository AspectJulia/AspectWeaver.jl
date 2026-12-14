--------------------------- MODULE CompletionMonitor ---------------------------
(***************************************************************************)
(* The AfterCompletion monitor that emit generates around a layer          *)
(* (`completed` in src/weaving/pipeline/emit.jl, the COMPLETION states):   *)
(*                                                                         *)
(*   state = TRANSFERRED                                                   *)
(*   try                                                                   *)
(*       try value = body; state = RETURNED                                *)
(*       catch e; state = THREW; notify(Threw(e)); rethrow() end           *)
(*   finally                                                               *)
(*       state === TRANSFERRED && notify(Transferred())                   *)
(*   end                                                                   *)
(*   notify(Returned(value))          # :layer phase only                  *)
(*                                                                         *)
(* Every notification is gated: by the layer's runtime condition, and in  *)
(* the :setup phase (failures before the layers are entered) by !entered. *)
(* Init chooses the body's outcome, the phase, `entered`, the condition   *)
(* and which notifications throw; the monitor then runs to its end.       *)
(***************************************************************************)
EXTENDS Naturals, Sequences

VARIABLES
    outcome,   \* body: "value", "throw" or "transfer" (return/break/continue/@goto)
    phase,     \* "layer" or "setup"
    entered,   \* setup phase: the layers were entered
    condition, \* the layer's runtime condition
    throwing,  \* notifications whose callback throws
    pc,        \* program counter of the generated code
    state,     \* COMPLETION_TRANSFERRED, COMPLETION_RETURNED, COMPLETION_THREW
    pending,   \* what leaves the current handler: "none", "body", "callback", "transfer"
    notified   \* notifications that ran

vars == <<outcome, phase, entered, condition, throwing, pc, state, pending, notified>>

Init ==
    /\ outcome \in {"value", "throw", "transfer"}
    /\ phase \in {"layer", "setup"}
    /\ entered \in BOOLEAN
    /\ condition \in BOOLEAN
    /\ throwing \in SUBSET {"Returned", "Threw", "Transferred"}
    /\ pc = "start"
    /\ state = "transferred"
    /\ pending = "none"
    /\ notified = <<>>

Gate == condition /\ (phase = "setup" => ~entered)
Static == <<outcome, phase, entered, condition, throwing>>

(* notify(kind): runs the callback when the gate holds; it may throw. *)
Notify(kind, otherwise) ==
    IF Gate
    THEN /\ notified' = Append(notified, kind)
         /\ pending' = IF kind \in throwing THEN "callback" ELSE otherwise
    ELSE /\ UNCHANGED notified
         /\ pending' = otherwise

Step ==
    \/ /\ pc = "start"
       /\ pc' = "body"
       /\ state' = "transferred"
       /\ UNCHANGED <<pending, notified>>
    \/ /\ pc = "body"
       /\ CASE outcome = "value" -> state' = "returned" /\ pc' = "finally" /\ pending' = "none"
            [] outcome = "throw" -> pc' = "catch" /\ UNCHANGED <<state, pending>>
            [] outcome = "transfer" -> pc' = "finally" /\ pending' = "transfer" /\ UNCHANGED state
       /\ UNCHANGED notified
    \/ /\ pc = "catch"
       /\ state' = "threw"
       /\ Notify("Threw", "body")            \* rethrow() unless the callback threw
       /\ pc' = "finally"
    \/ /\ pc = "finally"
       /\ IF state = "transferred"
          THEN Notify("Transferred", pending)
          ELSE UNCHANGED <<pending, notified>>
       /\ pc' = "after"
       /\ UNCHANGED state
    \/ /\ pc = "after"
       /\ IF pending = "none" /\ phase = "layer"
          THEN Notify("Returned", "none")
          ELSE UNCHANGED <<pending, notified>>
       /\ pc' = "end"
       /\ UNCHANGED state

Next == Step /\ UNCHANGED Static

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

-----------------------------------------------------------------------------
Expected == CASE outcome = "value" -> "Returned"
              [] outcome = "throw" -> "Threw"
              [] outcome = "transfer" -> "Transferred"

(* The outcome is notified once, as its own kind; never in :setup after entry; *)
(* a :setup monitor does not notify a value.                                 *)
NotifiedOnce ==
    pc = "end" =>
        IF Gate /\ ~(phase = "setup" /\ outcome = "value")
        THEN notified = <<Expected>>
        ELSE notified = <<>>

(* What leaves the monitor: the body's exception or transfer, the value, or *)
(* the exception of a callback that threw.                                  *)
Leaves ==
    pc = "end" =>
        pending = IF Gate /\ Len(notified) = 1 /\ notified[1] \in throwing
                  THEN "callback"
                  ELSE CASE outcome = "value" -> "none"
                         [] outcome = "throw" -> "body"
                         [] outcome = "transfer" -> "transfer"

Terminates == <>(pc = "end")

=============================================================================
