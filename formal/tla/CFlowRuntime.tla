---------------------------- MODULE CFlowRuntime ----------------------------
(***************************************************************************)
(* Runtime control-flow state of woven code (src/weaving/pipeline/        *)
(* cflow_state.jl, emitted by emit.jl).                                   *)
(*                                                                         *)
(* Two condition kinds share one model:                                    *)
(*   - per-Task (propagate_tasks=false): a Dict in task_local_storage,     *)
(*     created on first entry, incremented by cflow_enter!, decremented    *)
(*     and deleted at 0 by cflow_exit! in a finally block;                 *)
(*   - scoped (propagate_tasks=true): an immutable count table published   *)
(*     in a ScopedValue; an entry builds a new table for the scope of its *)
(*     body, which ends on any exit. A Task inherits the scope current    *)
(*     when it is created; capture_cflow_context snapshots it and         *)
(*     with_cflow_context replaces it for the extent of a call.            *)
(*                                                                         *)
(* Each Task runs a stack of frames: a woven join point that enters the   *)
(* control-flow ids registered at its position, or a with_cflow_context   *)
(* call. Leaving a frame normally and by an exception run the same finally *)
(* code, so one Return action covers both. Tasks interleave arbitrarily.  *)
(*                                                                         *)
(* At every entry the woven guards of CFlow(i) and CFlowBelow(i) are      *)
(* evaluated as emitted (depth >= 1, depth >= threshold with threshold 2  *)
(* at a position that is itself an entry of i) and compared with their    *)
(* meaning on the abstract chain of active entries.                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxTasks,      \* Tasks that may exist, the first one included
    MaxDepth,      \* frames per Task
    MaxContexts,   \* captured CFlowContext values
    Dedup          \* add_cflow_entry! keeps each id once per position

Ids == {1, 2}
Propagated == {2}          \* id 2 belongs to a propagate_tasks=true condition

(* Positions and the ids their Aspects register, in registration order.   *)
(* "pD" registers one shared CFlow value twice (two Aspects use it).       *)
Positions == {"pL", "pS", "pB", "pN", "pD"}
Registered(p) ==
    CASE p = "pL" -> <<1>>
      [] p = "pS" -> <<2>>
      [] p = "pB" -> <<1, 2>>
      [] p = "pN" -> <<>>
      [] p = "pD" -> <<1, 1>>

RECURSIVE DedupSeq(_)
DedupSeq(s) ==
    IF s = <<>> THEN <<>>
    ELSE LET r == DedupSeq(SubSeq(s, 1, Len(s) - 1))
             x == s[Len(s)]
         IN IF \E k \in DOMAIN r : r[k] = x THEN r ELSE Append(r, x)

Entries(p) == IF Dedup THEN DedupSeq(Registered(p)) ELSE Registered(p)
LocalEntries(p) == SelectSeq(Entries(p), LAMBDA i : i \notin Propagated)
ScopedEntries(p) == SelectSeq(Entries(p), LAMBDA i : i \in Propagated)
EntrySet(p) == {Entries(p)[k] : k \in DOMAIN Entries(p)}   \* has_cflow_entry
Occ(s, i) == Cardinality({k \in DOMAIN s : s[k] = i})

(* The per-Task Dict: a function whose domain is the set of stored keys.  *)
EmptyDict == [i \in {} |-> 0]
Get(d, i) == IF i \in DOMAIN d THEN d[i] ELSE 0
EnterOne(d, i) == [k \in DOMAIN d \cup {i} |-> IF k = i THEN Get(d, i) + 1 ELSE d[k]]
ExitOne(d, i) ==
    IF d[i] = 1 THEN [k \in DOMAIN d \ {i} |-> d[k]] ELSE [d EXCEPT ![i] = @ - 1]

RECURSIVE EnterAll(_, _)
EnterAll(d, s) == IF s = <<>> THEN d ELSE EnterAll(EnterOne(d, Head(s)), Tail(s))

(* cflow_exit! in reverse entry order; a missing key is a KeyError.       *)
RECURSIVE ExitRev(_, _)
ExitRev(r, s) ==
    IF s = <<>> THEN r
    ELSE LET i == s[Len(s)]
             next == IF i \in DOMAIN r.d
                     THEN [d |-> ExitOne(r.d, i), err |-> r.err]
                     ELSE [d |-> r.d, err |-> TRUE]
         IN ExitRev(next, SubSeq(s, 1, Len(s) - 1))

(* A scoped table: a count per id, 0 for an id the memory does not hold.  *)
EmptyScope == [i \in Ids |-> 0]
AddScoped(v, s) == [i \in Ids |-> v[i] + Occ(s, i)]

TaskIds == 1..MaxTasks

VARIABLES
    live,       \* Tasks created so far
    stack,      \* frames of each Task
    tls,        \* [present, d]: the task_local_storage slot of each Task
    scope,      \* current scoped table of each Task
    inherited,  \* scoped table at the creation of each Task (spec only)
    contexts,   \* captured CFlowContext values
    keyError,   \* a cflow_exit! found no key
    guardWrong  \* a woven guard disagreed with its meaning

vars == <<live, stack, tls, scope, inherited, contexts, keyError, guardWrong>>

Init ==
    /\ live = {1}
    /\ stack = [t \in TaskIds |-> <<>>]
    /\ tls = [t \in TaskIds |-> [present |-> FALSE, d |-> EmptyDict]]
    /\ scope = [t \in TaskIds |-> EmptyScope]
    /\ inherited = [t \in TaskIds |-> EmptyScope]
    /\ contexts = {}
    /\ keyError = FALSE
    /\ guardWrong = FALSE

(* The depth a guard reads: cflow_depth or cflow_scoped_depth.            *)
Depth(i, slot, table) ==
    IF i \in Propagated THEN table[i]
    ELSE IF slot.present THEN Get(slot.d, i) ELSE 0

(* Abstract meaning. Per-Task ids: an entry frame of this Task. Scoped    *)
(* ids: an entry frame above the last with_cflow_context frame, or the    *)
(* base table (inherited or applied) that holds the id.                   *)
EntersAt(st, k, i) == st[k].kind = "entry" /\ i \in EntrySet(st[k].pos)
LastWith(st) ==
    IF \E k \in DOMAIN st : st[k].kind = "with"
    THEN CHOOSE k \in DOMAIN st : st[k].kind = "with" /\ \A j \in DOMAIN st : st[j].kind = "with" => j <= k
    ELSE 0
Base(t, st) == IF LastWith(st) = 0 THEN inherited[t] ELSE st[LastWith(st)].ctx
ActiveBelow(t, st, i, top) ==
    IF i \in Propagated
    THEN Base(t, st)[i] > 0 \/ \E k \in (LastWith(st) + 1)..top : EntersAt(st, k, i)
    ELSE \E k \in 1..top : EntersAt(st, k, i)

GuardsAgree(t, p, slot, table, st) ==
    \A i \in Ids :
        LET depth == Depth(i, slot, table)
            threshold == IF i \in EntrySet(p) THEN 2 ELSE 1
        IN /\ (depth >= 1) = ActiveBelow(t, st, i, Len(st))
           /\ (depth >= threshold) = ActiveBelow(t, st, i, Len(st) - 1)

(* A woven join point at position p: scoped entry, then per-Task entries, *)
(* then the guards of its layers.                                          *)
Call(t, p) ==
    /\ t \in live
    /\ Len(stack[t]) < MaxDepth
    /\ LET le == LocalEntries(p)
           se == ScopedEntries(p)
           slot == IF le = <<>> THEN tls[t]
                   ELSE [present |-> TRUE,
                         d |-> EnterAll(IF tls[t].present THEN tls[t].d ELSE EmptyDict, le)]
           table == IF se = <<>> THEN scope[t] ELSE AddScoped(scope[t], se)
           st == Append(stack[t], [kind |-> "entry", pos |-> p, ctx |-> EmptyScope,
                                   saved |-> scope[t]])
       IN /\ tls' = [tls EXCEPT ![t] = slot]
          /\ scope' = [scope EXCEPT ![t] = table]
          /\ stack' = [stack EXCEPT ![t] = st]
          /\ guardWrong' = (guardWrong \/ ~GuardsAgree(t, p, slot, table, st))
    /\ UNCHANGED <<live, inherited, contexts, keyError>>

(* Leaving the top frame by a normal return or an exception.              *)
Return(t) ==
    /\ t \in live
    /\ stack[t] # <<>>
    /\ LET f == stack[t][Len(stack[t])]
           le == IF f.kind = "entry" THEN LocalEntries(f.pos) ELSE <<>>
           r == ExitRev([d |-> tls[t].d, err |-> FALSE], le)
       IN /\ tls' = IF le = <<>> THEN tls ELSE [tls EXCEPT ![t].d = r.d]
          /\ keyError' = (keyError \/ (le # <<>> /\ r.err))
          /\ scope' = [scope EXCEPT ![t] = f.saved]
    /\ stack' = [stack EXCEPT ![t] = SubSeq(@, 1, Len(@) - 1)]
    /\ UNCHANGED <<live, inherited, contexts, guardWrong>>

Capture(t) ==
    /\ t \in live
    /\ Cardinality(contexts \cup {scope[t]}) <= MaxContexts
    /\ contexts' = contexts \cup {scope[t]}
    /\ UNCHANGED <<live, stack, tls, scope, inherited, keyError, guardWrong>>

WithContext(t, c) ==
    /\ t \in live
    /\ Len(stack[t]) < MaxDepth
    /\ stack' = [stack EXCEPT ![t] = Append(@, [kind |-> "with", pos |-> "pN", ctx |-> c,
                                                saved |-> scope[t]])]
    /\ scope' = [scope EXCEPT ![t] = c]
    /\ UNCHANGED <<live, tls, inherited, contexts, keyError, guardWrong>>

(* A child Task: inherits the current scope, never task_local_storage.    *)
Spawn(t) ==
    /\ t \in live
    /\ Cardinality(live) < MaxTasks
    /\ LET u == Cardinality(live) + 1
       IN /\ live' = live \cup {u}
          /\ scope' = [scope EXCEPT ![u] = scope[t]]
          /\ inherited' = [inherited EXCEPT ![u] = scope[t]]
    /\ UNCHANGED <<stack, tls, contexts, keyError, guardWrong>>

Next ==
    \E t \in TaskIds :
        \/ \E p \in Positions : Call(t, p)
        \/ Return(t)
        \/ Capture(t)
        \/ \E c \in contexts : WithContext(t, c)
        \/ Spawn(t)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants *)

NoKeyError == ~keyError

GuardSemantics == ~guardWrong

RECURSIVE LocalCount(_, _)
LocalCount(st, i) ==
    IF st = <<>> THEN 0
    ELSE LocalCount(SubSeq(st, 1, Len(st) - 1), i)
         + (IF st[Len(st)].kind = "entry" THEN Occ(LocalEntries(st[Len(st)].pos), i) ELSE 0)

(* The Dict holds exactly the entries of this Task's active frames.       *)
PerTaskCounts ==
    \A t \in live, i \in Ids \ Propagated :
        (IF tls[t].present THEN Get(tls[t].d, i) ELSE 0) = LocalCount(stack[t], i)

NoZeroKey == \A t \in live : \A i \in DOMAIN tls[t].d : tls[t].d[i] >= 1

RECURSIVE ScopeAfter(_, _)
ScopeAfter(base, st) ==
    IF st = <<>> THEN base
    ELSE LET below == ScopeAfter(base, SubSeq(st, 1, Len(st) - 1))
             f == st[Len(st)]
         IN IF f.kind = "with" THEN f.ctx ELSE AddScoped(below, ScopedEntries(f.pos))

(* The scoped table is the inherited one with each frame applied in order. *)
ScopedCounts == \A t \in live : scope[t] = ScopeAfter(inherited[t], stack[t])

(* Returning to the bottom leaves no trace of the frames.                 *)
RestoredWhenIdle ==
    \A t \in live : stack[t] = <<>> =>
        /\ \A i \in DOMAIN tls[t].d : FALSE
        /\ scope[t] = inherited[t]


(* Witnesses: each must be VIOLATED, so that these states are reached.    *)
W_ChildInherits == ~(\E t \in live : t > 1 /\ inherited[t][2] > 0 /\ stack[t] # <<>>)
W_RecursiveEntry == ~(\E t \in live : tls[t].present /\ Get(tls[t].d, 1) >= 2)
W_ContextApplied == ~(\E t \in live : \E k \in DOMAIN stack[t] :
                        stack[t][k].kind = "with" /\ stack[t][k].ctx[2] > 0)

=============================================================================
