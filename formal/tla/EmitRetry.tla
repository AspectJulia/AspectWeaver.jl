------------------------------ MODULE EmitRetry ------------------------------
(* One position in emit_node, with a Before and an around-slot Rewrite on   *)
(* each layer. Before represents the eager generator kinds. Rewrite needs   *)
(* the inner expression, so it generates from the innermost layer outward. *)
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS Layers, TransferSeeds
ASSUME Layers = 1..Cardinality(Layers)

VARIABLES strict, cflow, genReject, rewriteReject,
          phase, kept, cursor, rejected, cache, runs, retries, reports, output
vars == <<strict, cflow, genReject, rewriteReject, phase, kept, cursor, rejected,
          cache, runs, retries, reports, output>>
Static == <<strict, cflow, genReject, rewriteReject>>
Kinds == {"before", "around"}

Init ==
    /\ strict \in BOOLEAN
    /\ cflow \in BOOLEAN
    /\ genReject \in SUBSET Layers
    /\ rewriteReject \in SUBSET Layers
    /\ phase = "generate"
    /\ kept = [i \in Layers |-> i]        \* current index -> original layer
    /\ cursor = 1
    /\ rejected = {}                     \* indices in the current pass
    /\ cache = [i \in Layers |-> {}]      \* assigned kinds at each current index
    /\ runs = [l \in Layers |-> [k \in Kinds |-> 0]]
    /\ retries = 0
    /\ reports = [l \in Layers |-> 0]
    /\ output = "none"

(* Only the cache controls whether generate calls the user's generator.
   Its observable call count stays with the original layer, even on rejection. *)
Fresh(k) == k \notin cache[cursor]
CountCall(k) ==
    runs' = IF Fresh(k) THEN [runs EXCEPT ![kept[cursor]][k] = @ + 1] ELSE runs

Reject ==
    /\ UNCHANGED cache
    /\ IF strict
       THEN /\ phase' = "failed" /\ UNCHANGED <<rejected, reports>>
       ELSE /\ phase' = IF phase = "rewrite" THEN "retry" ELSE "generate"
            /\ rejected' = rejected \cup {cursor}
            /\ reports' = [reports EXCEPT ![kept[cursor]] = @ + 1]

AcceptSlot(k) ==
    /\ cache' = [cache EXCEPT ![cursor] = @ \cup {k}]
    /\ UNCHANGED <<phase, rejected, reports>>

Generate ==
    /\ phase = "generate" /\ cursor <= Len(kept)
    /\ CountCall("before")
    /\ IF Fresh("before") /\ kept[cursor] \in genReject
       THEN Reject ELSE AcceptSlot("before")
    /\ cursor' = cursor + 1
    /\ UNCHANGED <<kept, retries, output, Static>>

EndGenerate ==
    /\ phase = "generate" /\ cursor > Len(kept)
    /\ phase' = IF rejected # {} THEN "retry" ELSE "rewrite"
    /\ cursor' = Len(kept)
    /\ UNCHANGED <<kept, rejected, cache, runs, retries, reports, output, Static>>

Rewrite ==
    /\ phase = "rewrite" /\ cursor > 0
    /\ CountCall("around")
    /\ IF Fresh("around") /\ kept[cursor] \in rewriteReject
       THEN Reject ELSE AcceptSlot("around")
    /\ cursor' = cursor - 1
    /\ UNCHANGED <<kept, retries, output, Static>>

(* retry_without_layers packs each kept layer's assigned slots into its new
   index. Empty non-cflow output returns immediately, without EmitAgain. *)
Retry ==
    /\ phase = "retry"
    /\ LET indices == SelectSeq([i \in 1..Len(kept) |-> i], LAMBDA i : i \notin rejected)
           emitAgain == Len(indices) > 0 \/ cflow
       IN /\ kept' = [j \in 1..Len(indices) |-> kept[indices[j]]]
          /\ cache' = [j \in 1..Len(indices) |-> IF TransferSeeds THEN cache[indices[j]] ELSE {}]
          /\ phase' = IF emitAgain THEN "generate" ELSE "done"
          /\ output' = IF emitAgain THEN output ELSE "original"
          /\ retries' = IF emitAgain THEN retries + 1 ELSE retries
    /\ cursor' = 1 /\ rejected' = {}
    /\ UNCHANGED <<runs, reports, Static>>

EndRewrite ==
    /\ phase = "rewrite" /\ cursor = 0
    /\ phase' = "done" /\ output' = "layers"
    /\ UNCHANGED <<kept, cursor, rejected, cache, runs, retries, reports, Static>>

Next == Generate \/ EndGenerate \/ Rewrite \/ Retry \/ EndRewrite
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

-----------------------------------------------------------------------------
GeneratorsOnce == \A l \in Layers, k \in Kinds : runs[l][k] <= 1
ReportedOnce == \A l \in Layers : reports[l] <= 1 /\ (strict => reports[l] = 0)

DoneKeepsAccepted ==
    phase = "done" =>
        /\ kept = SelectSeq([i \in Layers |-> i], LAMBDA l : l \notin genReject \cup rewriteReject)
        /\ \A l \in Layers : reports[l] = (IF l \in genReject \cup rewriteReject THEN 1 ELSE 0)
        /\ (output = "original" <=> (Len(kept) = 0 /\ ~cflow))

Terminates == <>(phase \in {"done", "failed"})

W_RetriedTwice == ~(phase = "done" /\ cflow /\ retries = 2 /\ kept = <<3>>
                    /\ 1 \in genReject /\ 2 \in rewriteReject /\ 2 \notin genReject)

=============================================================================
