------------------------- MODULE ExecutionFallthrough -------------------------
(***************************************************************************)
(* The execution exit state of woven code (EXECUTION_* in                  *)
(* src/weaving/joinpoint/execfunction.jl, set and read in emit.jl).        *)
(*                                                                         *)
(* An outer Around layer calls proceed any number of times; each proceed  *)
(* runs the inner AppendBack layer, which sets the state to NORMAL, calls *)
(* its own proceed (one frame call of the original body, which ends by    *)
(* `return` or by its last statement and sets the state with              *)
(* execution_exit_state), and then runs its added code only when the      *)
(* state is not RETURNED. The Around value sets the state back to NORMAL. *)
(*                                                                         *)
(* With ConcurrentProceeds the outer layer runs its proceeds in Tasks      *)
(* that interleave, sharing the one state Ref of the method invocation.   *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS MaxProceeds, ConcurrentProceeds

VARIABLES
    raw,        \* an outer AppendBack consumes the value unconverted
    ends,       \* how each frame call ends: "return" or "fall"
    state,      \* the Ref: "returned", "normal", "raw"
    pcs,        \* per proceed: "wait", "set", "frame", "read", "done"
    appended,   \* proceeds whose AppendBack code ran
    started     \* proceeds the outer layer started

vars == <<raw, ends, state, pcs, appended, started>>

Calls == 1..MaxProceeds

Init ==
    /\ raw \in BOOLEAN
    /\ ends \in [Calls -> {"return", "fall"}]
    /\ state = "normal"                 \* RefValue{UInt8}(EXECUTION_NORMAL) at entry
    /\ pcs = [c \in Calls |-> "wait"]
    /\ appended = {}
    /\ started = 0

ExitState(c) == IF ends[c] = "fall" THEN (IF raw THEN "raw" ELSE "normal") ELSE "returned"

(* The outer layer starts proceed c; sequential proceeds wait for the last. *)
Start(c) ==
    /\ pcs[c] = "wait"
    /\ c = started + 1
    /\ IF ConcurrentProceeds \/ c = 1 THEN TRUE ELSE pcs[c - 1] = "done"
    /\ pcs' = [pcs EXCEPT ![c] = "set"]
    /\ started' = c
    /\ UNCHANGED <<raw, ends, state, appended>>

Run(c) ==
    \/ /\ pcs[c] = "set"                \* layer code: set_state(NORMAL)
       /\ state' = "normal"
       /\ pcs' = [pcs EXCEPT ![c] = "frame"]
       /\ UNCHANGED appended
    \/ /\ pcs[c] = "frame"              \* the frame call
       /\ state' = ExitState(c)
       /\ pcs' = [pcs EXCEPT ![c] = "read"]
       /\ UNCHANGED appended
    \/ /\ pcs[c] = "read"               \* proceeds: state !== RETURNED
       /\ appended' = IF state # "returned" THEN appended \cup {c} ELSE appended
       /\ state' = "normal"             \* the Around value: set_state(NORMAL)
       /\ pcs' = [pcs EXCEPT ![c] = "done"]

Next == \E c \in Calls : Start(c) \/ (Run(c) /\ UNCHANGED <<raw, ends, started>>)

Spec == Init /\ [][Next]_vars

(* AppendBack code follows exactly the frame calls that fell through. *)
AppendedIffFell ==
    \A c \in Calls : pcs[c] = "done" => (c \in appended <=> ends[c] = "fall")

(* Between proceeds the state is NORMAL again. *)
NormalBetween == (\A c \in Calls : pcs[c] \in {"wait", "done"}) => state = "normal"

W_AllDone == ~(\A c \in Calls : pcs[c] = "done")

=============================================================================
