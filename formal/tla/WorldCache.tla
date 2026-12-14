----------------------------- MODULE WorldCache -----------------------------
(***************************************************************************)
(* WorldStampedCache (src/weaving/pipeline/preprocess.jl), used for       *)
(* GENERIC_DEEPCOPY: under its lock a lookup reads the world counter,     *)
(* empties the entries when the stamp differs and takes the world as the  *)
(* stamp, then computes a missing entry. The answer depends on the method *)
(* table, which every method definition changes, advancing the world.    *)
(*                                                                         *)
(* Session 0 precompiles the package: its lookups fill the cache, and the *)
(* package image keeps entries and stamp. Session 1 loads the image; its  *)
(* world numbering starts anywhere, so it may reach the saved stamp with *)
(* a different method table. ResetAtLoad is the __init__ of Weaving,      *)
(* which sets the stamp to NO_WORLD. Threads interleave; the world may   *)
(* advance between any two steps of a lookup.                              *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Threads, MaxWorld, ResetAtLoad

Keys == {"T1", "T2"}
NoWorld == 99

(* The answer of `generic_deepcopy` for key k in world w of session s.    *)
(* Any function that changes with the method table serves; this one      *)
(* differs between sessions for the same world number.                    *)
Truth(s, w, k) == (s + w + (IF k = "T1" THEN 0 ELSE 1)) % 2

Compute(s, w, k) == Truth(s, w, k)
FlippedCompute(s, w, k) == 1 - Truth(s, w, k)

VARIABLES
    session,  \* 0 precompiling, 1 after loading the image
    world,    \* Base.get_world_counter()
    stamp,    \* cache.stamp
    entries,  \* cache.entries: key -> [answer, session, world it was computed in]
    holder,   \* thread holding the lock, or "none"
    pc,       \* per thread: "idle", "check", "lookup"
    key,      \* per thread: the key looked up
    start,    \* per thread: the world when the lookup began (spec only)
    returned  \* singleton observation just after a lookup returns, otherwise empty

vars == <<session, world, stamp, entries, holder, pc, key, start, returned>>

Init ==
    /\ session = 0
    /\ world = 1
    /\ stamp = NoWorld
    /\ entries = [k \in {} |-> 0]
    /\ holder = "none"
    /\ pc = [t \in Threads |-> "idle"]
    /\ key = [t \in Threads |-> "T1"]
    /\ start = [t \in Threads |-> 0]
    /\ returned = {}

Static == <<session>>

(* A method definition anywhere in the process. *)
Define ==
    /\ world < MaxWorld
    /\ world' = world + 1
    /\ returned' = {}
    /\ UNCHANGED <<session, stamp, entries, holder, pc, key, start>>

Begin(t, k) ==
    /\ pc[t] = "idle"
    /\ holder = "none"
    /\ holder' = t
    /\ pc' = [pc EXCEPT ![t] = "check"]
    /\ key' = [key EXCEPT ![t] = k]
    /\ start' = [start EXCEPT ![t] = world]
    /\ returned' = {}
    /\ UNCHANGED <<session, world, stamp, entries>>

Check(t) ==
    /\ pc[t] = "check"
    /\ IF stamp # world
       THEN /\ entries' = [k \in {} |-> 0]
            /\ stamp' = world
       ELSE UNCHANGED <<entries, stamp>>
    /\ pc' = [pc EXCEPT ![t] = "lookup"]
    /\ returned' = {}
    /\ UNCHANGED <<session, world, holder, key, start>>

(* get!(f, entries, key): compute with the current method table if missing. *)
Lookup(t) ==
    /\ pc[t] = "lookup"
    /\ LET k == key[t]
           e == IF k \in DOMAIN entries THEN entries[k]
                ELSE [answer |-> Compute(session, world, k), session |-> session, world |-> world]
       IN /\ entries' = [x \in DOMAIN entries \cup {k} |-> IF x = k THEN e ELSE entries[x]]
          /\ returned' = {[key |-> k, answer |-> e.answer, session |-> e.session,
                           world |-> e.world, began |-> start[t], hit |-> k \in DOMAIN entries]}
    /\ holder' = "none"
    /\ pc' = [pc EXCEPT ![t] = "idle"]
    /\ UNCHANGED <<session, world, stamp, key, start>>

(* The image is written and loaded in a new process; __init__ runs. *)
Load ==
    /\ session = 0
    /\ holder = "none"
    /\ session' = 1
    /\ \E w \in 1..MaxWorld : world' = w
    /\ stamp' = IF ResetAtLoad THEN NoWorld ELSE stamp
    /\ returned' = {}
    /\ UNCHANGED <<entries, holder, pc, key, start>>

Next ==
    \/ Define
    \/ Load
    \/ \E t \in Threads :
        \/ \E k \in Keys : Begin(t, k)
        \/ Check(t)
        \/ Lookup(t)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* A Define after Check may advance the world before a cached hit returns. *)
NoStaleAnswer ==
    \A r \in returned : r.session = session /\ r.world \in r.began..world

AnswerMatchesTruth ==
    \A r \in returned : r.answer = Truth(r.session, r.world, r.key)

(* An entry may be computed after the lookup has taken the stamp. *)
EntriesMatchStamp ==
    stamp # NoWorld => \A k \in DOMAIN entries : entries[k].session = session /\ entries[k].world >= stamp

MutualExclusion == Cardinality({t \in Threads : pc[t] # "idle"}) <= 1

W_Loaded == ~(session = 1 /\ DOMAIN entries # {} /\ stamp # NoWorld)
W_Hit == ~(\E r \in returned : r.hit)
W_Miss == ~(\E r \in returned : ~r.hit)
W_WorldAdvanced == ~(\E r \in returned : r.hit /\ r.world < world)

=============================================================================
