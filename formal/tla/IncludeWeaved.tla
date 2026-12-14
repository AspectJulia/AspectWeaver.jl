---------------------------- MODULE IncludeWeaved ----------------------------
(***************************************************************************)
(* One include_weaved call (src/weaving/api/useasp.jl): the UseaspLoad    *)
(* phases UseaspPrefix -> UseaspActive, the statement checks of           *)
(* useasp_load!, the final count check of useasp_finish, and the          *)
(* task-local SOURCE_PATH that Base.include and include_static_child save *)
(* and restore around a file (TaskLocalSaved).                             *)
(*                                                                         *)
(* Init chooses the file: N top-level statements, each of one kind, the   *)
(* source read ahead (missing, shorter, equal or longer), whether a       *)
(* registration exists, whether mapexpr is identity and whether the       *)
(* caller had a SOURCE_PATH. A literal include evaluates a child file     *)
(* whose statements succeed, fail or include a grandchild; the include    *)
(* callbacks may throw before the child's SOURCE_PATH is set. An error     *)
(* unwinds every open file through its finally block.                     *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS N, MaxChildDepth

Kinds == {"plain", "fails", "include", "marker", "markerArgs", "parseError",
          "nestedMarker", "mapsToMarker", "drifted"}

ChildPath(d) == IF d = 1 THEN "c1" ELSE "c2"
Paths == {"file", "c1", "c2"}

VARIABLES
    file,        \* the statement kinds
    indexLen,    \* statements read ahead by useasp_source_index, 0 when unreadable
    registered,  \* setupasp ran in the module before the marker
    identity,    \* mapexpr === identity
    phase,       \* "prefix", "active", "unwinding", "failed", "done"
    pos,         \* statements passed to useasp_load! (UseaspLoad.position)
    markerAt,    \* position of the marker, 0 before it
    prefixLen,   \* length of UseaspLoad.prefix
    replayed,    \* prefix statements replayed into the collision context
    modes,       \* how each statement was evaluated: "native", "woven", "marker"
    frames,      \* open files: [path, saved], the included file at the bottom
    tls,         \* task-local SOURCE_PATH: "absent", "caller" or a path
    caller       \* SOURCE_PATH of the caller of include_weaved

vars == <<file, indexLen, registered, identity, phase, pos, markerAt, prefixLen,
          replayed, modes, frames, tls, caller>>

Init ==
    /\ file \in [1..N -> Kinds]
    /\ indexLen \in {0} \cup {N - 1, N, N + 1}
    /\ registered \in BOOLEAN
    /\ identity \in BOOLEAN
    /\ caller \in {"absent", "caller"}
    \* Base.include saves the caller's SOURCE_PATH and sets the file's.
    /\ frames = <<[path |-> "file", saved |-> caller]>>
    /\ tls = "file"
    /\ phase = "prefix"
    /\ pos = 0
    /\ markerAt = 0
    /\ prefixLen = 0
    /\ replayed = 0
    /\ modes = <<>>

Top == frames[Len(frames)]
InChild == Len(frames) > 1
Static == <<file, indexLen, registered, identity, caller>>

Fail ==
    /\ phase' = "unwinding"
    /\ UNCHANGED <<frames, tls>>

(* Open a child file: include callbacks run first, then SOURCE_PATH is set. *)
EnterChild(d) ==
    \/ /\ phase' = "unwinding"                 \* a callback throws
       /\ UNCHANGED <<frames, tls>>
    \/ /\ frames' = Append(frames, [path |-> ChildPath(d), saved |-> tls])
       /\ tls' = ChildPath(d)
       /\ UNCHANGED phase

(* useasp_load! on the next top-level statement, then its evaluation. *)
Load ==
    /\ phase \in {"prefix", "active"}
    /\ ~InChild
    /\ pos < N
    /\ LET k == file[pos + 1]
           p == pos + 1
           mismatch == indexLen = 0 \/ p > indexLen \/ k = "drifted"
           evalMode == IF phase = "prefix" THEN "native" ELSE "woven"
       IN /\ pos' = p
          /\ IF k = "parseError"
             \* Passed through; native evaluation raises the syntax error.
             THEN /\ modes' = Append(modes, "native")
                  /\ Fail
                  /\ UNCHANGED <<markerAt, prefixLen, replayed>>
             ELSE IF mismatch
             THEN /\ Fail /\ UNCHANGED <<modes, markerAt, prefixLen, replayed>>
             ELSE IF k \in {"marker", "markerArgs"}
             THEN IF k = "markerArgs" \/ phase = "active" \/ ~registered
                  THEN /\ Fail /\ UNCHANGED <<modes, markerAt, prefixLen, replayed>>
                  ELSE /\ phase' = "active"            \* useasp_activate!
                       /\ markerAt' = p
                       /\ replayed' = prefixLen
                       /\ prefixLen' = 0
                       /\ modes' = Append(modes, "marker")
                       /\ UNCHANGED <<frames, tls>>
             ELSE IF k = "nestedMarker" \/ (k = "mapsToMarker" /\ ~identity)
             THEN /\ Fail /\ UNCHANGED <<modes, markerAt, prefixLen, replayed>>
             ELSE /\ modes' = Append(modes, evalMode)
                  /\ prefixLen' = IF phase = "prefix" THEN prefixLen + 1 ELSE prefixLen
                  /\ UNCHANGED <<markerAt, replayed>>
                  /\ CASE k = "fails" -> Fail
                       [] k = "include" -> EnterChild(1)
                       [] OTHER -> UNCHANGED <<phase, frames, tls>>
    /\ UNCHANGED Static

ChildStep ==
    /\ phase \in {"prefix", "active"}
    /\ InChild
    /\ \/ Fail                                                   \* a child statement throws
       \/ Len(frames) <= MaxChildDepth /\ EnterChild(Len(frames))  \* a nested literal include
       \/ /\ frames' = SubSeq(frames, 1, Len(frames) - 1)        \* the child ends
          /\ tls' = Top.saved
          /\ UNCHANGED phase
    /\ UNCHANGED <<pos, markerAt, prefixLen, replayed, modes>>
    /\ UNCHANGED Static

(* Each open file's finally block restores the SOURCE_PATH it saved. *)
Unwind ==
    /\ phase = "unwinding"
    /\ frames' = SubSeq(frames, 1, Len(frames) - 1)
    /\ tls' = Top.saved
    /\ phase' = IF Len(frames) = 1 THEN "failed" ELSE phase
    /\ UNCHANGED <<pos, markerAt, prefixLen, replayed, modes>>
    /\ UNCHANGED Static

(* Base.include returns; useasp_finish compares the counts. *)
Finish ==
    /\ phase \in {"prefix", "active"}
    /\ ~InChild
    /\ pos = N
    /\ IF indexLen # 0 /\ pos # indexLen
       THEN Fail
       ELSE /\ phase' = "done"
            /\ frames' = <<>>
            /\ tls' = Top.saved
    /\ UNCHANGED <<pos, markerAt, prefixLen, replayed, modes>>
    /\ UNCHANGED Static

Next == Load \/ ChildStep \/ Unwind \/ Finish

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
Count(S) == Cardinality(S)
Markers == {k \in 1..N : file[k] \in {"marker", "markerArgs"}}

(* Statements before the marker run natively, statements after it are woven. *)
ModesFollowMarker ==
    \A k \in DOMAIN modes :
        modes[k] = IF k = markerAt THEN "marker"
                   ELSE IF file[k] = "parseError" \/ markerAt = 0 \/ k < markerAt
                        THEN "native" ELSE "woven"

(* The marker replays exactly the statements kept before it. *)
ReplayIsPrefix ==
    markerAt # 0 => replayed = Count({k \in 1..(markerAt - 1) : file[k] # "parseError"})

MarkerNeedsRegistration == markerAt # 0 => registered

(* A completed load had at most one marker, a valid one, and every statement. *)
DoneIsComplete ==
    phase = "done" =>
        /\ pos = N
        /\ Count(Markers) <= 1
        /\ \A k \in 1..N : file[k] \notin {"markerArgs", "parseError", "nestedMarker", "fails", "drifted"}
        /\ \A k \in 1..N : file[k] = "mapsToMarker" => identity
        /\ (indexLen = 0 => \A k \in 1..N : FALSE)

(* SOURCE_PATH names the innermost open file, and the caller's afterwards. *)
SourcePathDiscipline ==
    /\ frames # <<>> => tls = Top.path
    /\ phase \in {"done", "failed"} => tls = caller

(* Every saved SOURCE_PATH is the path of the file below, or the caller's. *)
SavedChain ==
    \A k \in DOMAIN frames :
        frames[k].saved = IF k = 1 THEN caller ELSE frames[k - 1].path

-----------------------------------------------------------------------------
(* Witnesses: each must be VIOLATED (one TLC run per witness), which shows *)
(* that the invariants above are checked on states where they matter.     *)
W_DoneWoven == ~(phase = "done" /\ markerAt > 1 /\ \E k \in DOMAIN modes : modes[k] = "woven")
W_GrandchildWoven == ~(phase = "active" /\ Len(frames) = 3)
W_FailedFromGrandchild == ~(phase = "unwinding" /\ Len(frames) = 3 /\ caller = "caller")
W_ReplayedTwo == ~(phase = "done" /\ replayed = 2)

=============================================================================
