---------------------------- MODULE TaskLocalSlot ----------------------------
(***************************************************************************)
(* Saving and restoring one task_local_storage key (TaskLocalSaved in     *)
(* src/weaving/util.jl), as call_generator does for the generator         *)
(* location key and include_static_child for SOURCE_PATH. Levels nest: a *)
(* generator may run a weave whose generators set the key again. A level  *)
(* ends normally or by an exception; both run the same finally block.     *)
(*                                                                         *)
(* joinpoint_location(jp) reads the key and answers only when the stored  *)
(* join point is jp; level k passes its own join point k.                  *)
(*                                                                         *)
(* RestoreByPresence = TRUE is task_local_restore!: it restores presence   *)
(* and value. FALSE restores as code that treats a stored nothing as an   *)
(* absent key ("nothing" deletes the key).                                  *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS MaxDepth, RestoreByPresence

Absent == [present |-> FALSE, value |-> "nothing"]

VARIABLES
    initial,   \* the key before the first level
    tls,       \* [present, value] of the key
    saved,     \* the TaskLocalSaved of each open level
    restoredOk,\* every restore gave back the state before its level (spec only)
    readsOk    \* every joinpoint_location answer was right (spec only)

vars == <<initial, tls, saved, restoredOk, readsOk>>

Init ==
    /\ initial \in {Absent, [present |-> TRUE, value |-> "nothing"],
                    [present |-> TRUE, value |-> "other"]}
    /\ tls = initial
    /\ saved = <<>>
    /\ restoredOk = TRUE
    /\ readsOk = TRUE

Enter ==
    /\ Len(saved) < MaxDepth
    /\ saved' = Append(saved, tls)                       \* task_local_save
    /\ tls' = [present |-> TRUE, value |-> Len(saved) + 1] \* set to (jp, locate)
    /\ UNCHANGED <<initial, restoredOk, readsOk>>

Restore(s) ==
    IF RestoreByPresence THEN s
    ELSE IF s.value = "nothing" THEN Absent ELSE s

(* Normal return or exception: the finally block restores the saved state. *)
Leave ==
    /\ saved # <<>>
    /\ LET s == saved[Len(saved)]
       IN /\ tls' = Restore(s)
          /\ restoredOk' = (restoredOk /\ Restore(s) = s)
    /\ saved' = SubSeq(saved, 1, Len(saved) - 1)
    /\ UNCHANGED <<initial, readsOk>>

(* The generator of the innermost level, or a generator that kept the join *)
(* point of an outer level, calls joinpoint_location(j).                   *)
Read(j) ==
    /\ saved # <<>>
    /\ LET answered == tls.present /\ tls.value = j
       IN readsOk' = (readsOk /\ answered = (j = Len(saved)))
    /\ UNCHANGED <<initial, tls, saved, restoredOk>>

Next == Enter \/ Leave \/ \E j \in 1..MaxDepth : Read(j)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
RestoresExactly == restoredOk
(* With no level open, the key is as it was before the first one. *)
IdleIsInitial == saved = <<>> => tls = initial
LocationOnlyForCurrent == readsOk

(* Witness: must be VIOLATED, so that the deepest nesting is reached. *)
W_Deepest == ~(Len(saved) = MaxDepth)

=============================================================================
