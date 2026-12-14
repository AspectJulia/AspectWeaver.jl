---------------------------- MODULE WeavePipeline ----------------------------
(***************************************************************************)
(* The steps of one weave (src/weaving/api/weave.jl) with its diagnostics *)
(* context (DiagnosticContext, record_issue!, recorded_last) and the      *)
(* preview stage that try_preview_weave reports (PREVIEW_STAGES,           *)
(* advance_stage and failure_stage in src/tools/preview.jl).                *)
(*                                                                         *)
(* The caller may supply records from an earlier weave. Selection may    *)
(* record a match, then emit may reject up to two hits and continue.     *)
(* The model keeps only the kind and exception identity of each record. *)
(* A step that records its failure records the                           *)
(* exception it then throws; the handler of weave records :internal_error *)
(* only when recorded_last is false. The observer callbacks before, input *)
(* and emit advance the stage; in :full detail the before and input       *)
(* callbacks first keep a copy, which may itself fail. Before this change *)
(* the :full stage was inferred from which copies were assigned; the      *)
(* model checks that the explicit stage agrees with that inference.       *)
(*                                                                         *)
(* RecordsThrown = FALSE lets a step record one exception and throw       *)
(* another, which the record-once rule does not allow.                    *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS RecordsThrown

Steps == <<"validate", "preprocess", "before", "introduce", "input", "select",
           "emitcb", "emit", "post", "size">>
Stages == <<"input", "preprocess", "introduction", "selection", "weave">>
StageIndex(s) == CHOOSE i \in 1..5 : Stages[i] = s

(* An earlier weave may have recorded the same object a callback throws. *)
CallbackError == CHOOSE i \in DOMAIN Steps : Steps[i] = "before"
PriorRecords == <<[kind |-> "invalid_input", err |-> CallbackError]>>
Match == [kind |-> "matched", err |-> 0]

(* How a step may fail: the kind it records before throwing, or "none". *)
Failures(step, detail) ==
    CASE step = "validate" -> {"invalid_input"}
      [] step = "preprocess" -> {"none"}
      [] step = "before" -> IF detail = "full" THEN {"none"} ELSE {}
      [] step = "introduce" -> {"none"}
      [] step = "input" -> IF detail = "full" THEN {"none"} ELSE {}
      [] step = "select" -> {"invalid_input", "unsupported", "none"}
      [] step = "emitcb" -> {}
      [] step = "emit" -> {"invalid_input", "unsupported", "internal_error", "output_limit", "none"}
      [] step = "post" -> {"none"}
      [] step = "size" -> {"output_limit"}

VARIABLES
    detail,      \* "full" (copies kept) or "counts"
    i,           \* index of the next step; Len(Steps) + 1 when done
    outcome,     \* "running", "returned", "failed"
    records,     \* the diagnostic records: [kind, err]
    entryRecords,   \* caller's records at entry to weave
    beforeFailure,  \* records just before the failing operation
    lastError,   \* last recorded exception, 0 for none
    thrown,      \* exception that left weave, 0 for none
    failedAt,    \* step that failed
    failedKind,  \* what it recorded
    stage,       \* explicit preview stage
    beforeKept,  \* :full: before[] assigned
    inputKept,   \* :full: input[] assigned
    emitting     \* :full: emit callback ran

vars == <<detail, i, outcome, records, entryRecords, beforeFailure,
          lastError, thrown, failedAt, failedKind, stage,
          beforeKept, inputKept, emitting>>

Init ==
    /\ detail \in {"full", "counts"}
    /\ i = 1
    /\ outcome = "running"
    /\ entryRecords \in {<<>>, PriorRecords}
    /\ records = entryRecords
    /\ beforeFailure = <<>>
    /\ lastError = 0
    /\ thrown = 0
    /\ failedAt = "none"
    /\ failedKind = "none"
    /\ stage = "preprocess"
    /\ beforeKept = FALSE
    /\ inputKept = FALSE
    /\ emitting = FALSE

Advance(s) == IF StageIndex(s) > StageIndex(stage) THEN s ELSE "invalid"

(* A step completes; callbacks keep their copy and advance the stage. *)
Succeed ==
    /\ outcome = "running"
    /\ i <= Len(Steps)
    /\ LET step == Steps[i]
       IN /\ stage' = CASE step = "before" -> Advance("introduction")
                        [] step = "input" -> Advance("selection")
                        [] step = "emitcb" -> Advance("weave")
                        [] OTHER -> stage
          /\ beforeKept' = (beforeKept \/ (step = "before" /\ detail = "full"))
          /\ inputKept' = (inputKept \/ (step = "input" /\ detail = "full"))
          /\ emitting' = (emitting \/ step = "emitcb")
          /\ records' \in IF step = "select" THEN {records, Append(records, Match)}
                          ELSE {records}
    /\ i' = i + 1
    /\ outcome' = IF i = Len(Steps) THEN "returned" ELSE "running"
    /\ UNCHANGED <<detail, entryRecords, beforeFailure, lastError, thrown, failedAt, failedKind>>

(* Non-strict emit records a fresh exception for each rejected hit and retries. *)
RejectHit ==
    /\ outcome = "running"
    /\ Steps[i] = "emit"
    /\ LET added == Len(records) - Len(entryRecords)
           err == Len(Steps) + added
       IN /\ added \in 1..2
          /\ records[Len(entryRecords) + 1] = Match
          /\ records' = Append(records, [kind |-> "unsupported", err |-> err])
          /\ lastError' = err
    /\ UNCHANGED <<detail, i, outcome, entryRecords, beforeFailure, thrown, failedAt,
                   failedKind, stage, beforeKept, inputKept, emitting>>

(* A step fails with exception i (each step throws its own object). *)
Fail ==
    /\ outcome = "running"
    /\ i <= Len(Steps)
    /\ \E kind \in Failures(Steps[i], detail), other \in {TRUE, FALSE} :
        \* Validation has its own catch, outside the handler that uses recorded_last.
        /\ (other => ~RecordsThrown /\ kind # "none" /\ Steps[i] # "validate")
        /\ LET err == i
               recorded == IF kind = "none" THEN records
                           ELSE Append(records, [kind |-> kind, err |-> IF other THEN 100 + i ELSE err])
               last == IF kind = "none" THEN lastError ELSE IF other THEN 100 + i ELSE err
           IN \* the handler of weave: recorded_last(context, err) || record :internal_error
              /\ records' = IF Steps[i] = "validate" \/ last = err THEN recorded
                            ELSE Append(recorded, [kind |-> "internal_error", err |-> err])
              /\ lastError' = err
              /\ thrown' = err
        /\ failedKind' = kind
    /\ failedAt' = Steps[i]
    /\ beforeFailure' = records
    /\ outcome' = "failed"
    /\ UNCHANGED <<detail, i, entryRecords, stage, beforeKept, inputKept, emitting>>

Next == Succeed \/ RejectHit \/ Fail

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
EntryPreserved == SubSeq(records, 1, Len(entryRecords)) = entryRecords

RecordOnce ==
    outcome = "failed" =>
        /\ Len(records) = Len(beforeFailure) + 1
        /\ SubSeq(records, 1, Len(beforeFailure)) = beforeFailure
        /\ records[Len(records)].err = thrown

(* :internal_error is recorded exactly for failures no step recorded. *)
InternalOnlyIfUnrecorded ==
    outcome = "failed" =>
        records[Len(records)].kind =
            (IF failedKind = "none" THEN "internal_error" ELSE failedKind)

StageValid == stage # "invalid"

(* The :full inference used before (emitting, input[], before[]) agrees. *)
InferredStage ==
    IF emitting THEN "weave"
    ELSE IF inputKept THEN "selection"
    ELSE IF beforeKept THEN "introduction" ELSE "preprocess"
FullStageAgrees == detail = "full" => stage = InferredStage

(* failure_stage: the record of the failure refines the stage. *)
FailureStage ==
    LET matches == {k \in DOMAIN records : records[k].err = thrown}
        last == CHOOSE k \in matches : \A j \in matches : j <= k
        invalid == IF matches = {} THEN FALSE ELSE records[last].kind = "invalid_input"
    IN CASE stage = "preprocess" -> IF invalid THEN "input" ELSE "preprocess"
         [] stage = "selection" -> IF invalid THEN "selection" ELSE "weave"
         [] OTHER -> stage

Expected ==
    CASE failedAt = "validate" -> "input"
      [] failedAt \in {"preprocess", "before"} -> "preprocess"
      [] failedAt \in {"introduce", "input"} -> "introduction"
      [] failedAt = "select" -> IF failedKind = "invalid_input" THEN "selection" ELSE "weave"
      [] OTHER -> "weave"

FailureStageExpected == outcome = "failed" => FailureStage = Expected

(* The stage only moves forward. *)
StageMonotone == [][stage' # "invalid" => StageIndex(stage') >= StageIndex(stage)]_vars

(* Witnesses: each must be VIOLATED. *)
W_FailInEmit == ~(outcome = "failed" /\ failedAt = "emit" /\ detail = "full")
W_Returned == ~(outcome = "returned")
W_InternalRecorded == ~(outcome = "failed" /\ failedKind = "none" /\ failedAt = "select")
W_RejectedThenLimited ==
    ~(outcome = "failed" /\ entryRecords = <<>> /\ failedAt = "size" /\
      [k \in DOMAIN records |-> records[k].kind] =
          <<"matched", "unsupported", "unsupported", "output_limit">>)
W_PriorException ==
    ~(outcome = "failed" /\ entryRecords = PriorRecords /\ failedAt = "before" /\
      thrown = CallbackError /\ records = Append(entryRecords, [kind |-> "internal_error", err |-> thrown]))

=============================================================================
