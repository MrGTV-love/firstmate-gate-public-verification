---------------------------- MODULE WakeQueue ----------------------------
(***************************************************************************)
(* The durable wake queue between the watcher and the main firstmate.      *)
(*                                                                         *)
(* Promise: a wake row leaves state/.wake-queue only after main was shown  *)
(* it, an on-receipt row only after its owner's receipt exists, and every  *)
(* row that reaches the queue is eventually consumed.                      *)
(* Harm when broken: a stale or signal wake for a stuck task disappears,   *)
(* so firstmate never reaches out about that task.                        *)
(*                                                                         *)
(* Each action is one queue-lock hold (or one unlocked step) in the code;  *)
(* the comment on each names the lines.  Paths are relative to the repo.   *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxAppends,      \* how many wakes the producer appends in one behavior
    MaxCrashes,      \* how many times the producer may die mid-append
    Variant          \* "target", or the past mistake a variants/*.cfg models

VARIABLES
    seqFile,     \* state/.wake-queue.seq
    queue,       \* rows of state/.wake-queue, as [id |-> ghost, seq |-> Nat]
    mainClaim,   \* seqs in state/.main-eligible-rows
    producer,    \* "idle" | "renamed": fm_wake_append between seq rename and row append
    pendingSeq,  \* the seq fm_wake_append wrote and is about to append
    main,        \* "idle" | "drained" | "fixed": where main is in drain then ack
    cutoff,      \* the --ack-through value the last drain printed
    ackRows,     \* ACK_ROWS_TMP: the seqs this acknowledgement consumes
    appended,    \* ghost: ids of wakes that reached the queue
    presented,   \* ghost: ids of rows main was shown
    consumed,    \* ghost: ids of rows removed from the queue
    crashes,
    receiptKind, \* ids of on-receipt rows, such as a captain inbox note
    ackKind,     \* ids of on-receipt rows whose receipt the acknowledgement writes
    receipts     \* ids whose owner wrote its receipt (fm-inbox.sh drain --ack)

vars == <<seqFile, queue, mainClaim, producer, pendingSeq, main, cutoff,
          ackRows, appended, presented, consumed, crashes, receiptKind,
          ackKind, receipts>>

Ids == 1..MaxAppends
Seqs(rows) == {r.seq : r \in rows}
Max(S) == IF S = {} THEN 0 ELSE CHOOSE m \in S : \A x \in S : x <= m
NextId == Cardinality(appended) + 1

Init ==
    /\ seqFile = 0
    /\ queue = {}
    /\ mainClaim = {}
    /\ producer = "idle"
    /\ pendingSeq = 0
    /\ main = "idle"
    /\ cutoff = 0
    /\ ackRows = {}
    /\ appended = {}
    /\ presented = {}
    /\ consumed = {}
    /\ crashes = 0
    /\ receiptKind = {}
    /\ ackKind = {}
    /\ receipts = {}

\* The queue lock (.wake-queue.lock) is free when the producer is not mid-append.
LockFree == producer = "idle"

---------------------------------------------------------------------------
(* Producer: fm_wake_append, bin/fm-wake-lib.sh under the queue lock.    *)
(* Read the counter (an unreadable or non-numeric one fails the append   *)
(* and changes nothing), raise it to the highest queued seq, write seq+1  *)
(* to a temp file and mv it over the counter, then append the row with >>.*)

\* The rename replaces the counter in one step: a crash leaves the old or
\* the new value, never an empty file.
AppendBegin ==
    /\ LockFree
    /\ NextId <= MaxAppends
    /\ pendingSeq' = Max({seqFile} \cup Seqs(queue)) + 1
    /\ seqFile' = pendingSeq'
    /\ producer' = "renamed"
    /\ UNCHANGED <<queue, mainClaim, main, cutoff, ackRows, appended,
                   presented, consumed, crashes, receiptKind, ackKind, receipts>>

\* `>>` appends the row; the lock is released.  The row is on-present
\* (signal, stale, check, deadline) or on-receipt (inbox note, Slack request,
\* procevent, inactive outcome).
AppendFinish ==
    /\ producer = "renamed"
    /\ queue' = queue \cup {[id |-> NextId, seq |-> pendingSeq]}
    /\ appended' = appended \cup {NextId}
    /\ \/ UNCHANGED <<receiptKind, ackKind>>
       \/ /\ receiptKind' = receiptKind \cup {NextId}
          /\ UNCHANGED ackKind
       \/ /\ receiptKind' = receiptKind \cup {NextId}
          /\ ackKind' = ackKind \cup {NextId}
    /\ producer' = "idle"
    /\ UNCHANGED <<seqFile, pendingSeq, mainClaim, main, cutoff, ackRows,
                   presented, consumed, crashes, receipts>>

\* The appending process dies (kill, OOM) after the rename.
\* Its lock is reclaimed as a dead owner's (fm_lock_try_acquire), the seq
\* is skipped, and this wake never reached the queue.
AppendCrash ==
    /\ producer = "renamed"
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ producer' = "idle"
    /\ UNCHANGED <<seqFile, queue, pendingSeq, mainClaim, main, cutoff, ackRows,
                   appended, presented, consumed, receiptKind, ackKind, receipts>>

\* Power is lost at any point.  The counter was never synced, so it may come
\* back older than the queued rows; main's in-flight drain or ack dies too.
PowerLoss ==
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ seqFile' \in 0..seqFile
    /\ producer' = "idle"
    /\ main' = "idle"
    /\ cutoff' = 0
    /\ ackRows' = {}
    /\ UNCHANGED <<queue, mainClaim, pendingSeq, appended, presented, consumed,
                   receiptKind, ackKind, receipts>>

\* The owner of an on-receipt row writes its receipt, at any time and
\* outside the queue lock: bin/fm-inbox.sh drain --ack <id> for a note.
\* No fairness: the owner may never read it.
Receipt ==
    /\ \E i \in ((receiptKind \ ackKind) \cap appended) \ receipts :
         receipts' = receipts \cup {i}
    /\ UNCHANGED <<seqFile, queue, mainClaim, producer, pendingSeq, main,
                   cutoff, ackRows, appended, presented, consumed, crashes,
                   receiptKind, ackKind>>

\* The receipt stops counting while its row is still queued: a restored
\* inbox makes the note pending again.  Spends the crash budget.
RevokeReceipt ==
    /\ crashes < MaxCrashes
    /\ \E r \in queue : r.id \in receipts \ ackKind /\ receipts' = receipts \ {r.id}
    /\ crashes' = crashes + 1
    /\ UNCHANGED <<seqFile, queue, mainClaim, producer, pendingSeq, main,
                   cutoff, ackRows, appended, presented, consumed,
                   receiptKind, ackKind>>

---------------------------------------------------------------------------
(* Main: bin/fm-wake-drain.sh.                                             *)

\* Drain under the lock: claim every queued seq (main_claim_candidate_locked
\* with no cutoff, :217), print the claimed rows (:1309-1333), and set the
\* cutoff to their highest seq (:1326).  Rows that fm_wake_print_deduped folds
\* into a later row of the same kind and key count as shown.
Drain ==
    /\ LockFree
    /\ main \in {"idle", "drained"}
    /\ queue # {}
    /\ mainClaim' = Seqs(queue)
    /\ presented' = presented \cup {r.id : r \in queue}
    /\ cutoff' = Max(Seqs(queue))
    /\ main' = "drained"
    /\ UNCHANGED <<seqFile, queue, producer, pendingSeq, ackRows, appended,
                   consumed, crashes, receiptKind, ackKind, receipts>>

\* A row the acknowledgement may retire: an on-present row, an on-receipt
\* row whose receipt the acknowledgement itself writes (an inactive outcome,
\* :1102-1116), or an on-receipt row whose owner's receipt exists.  ack-before-receipt retires any row.
Retirable(s) ==
    \/ Variant = "ack-before-receipt"
    \/ \A r \in queue :
           r.seq = s => r.id \notin receiptKind \/ r.id \in ackKind \/ r.id \in receipts

\* Ack, first lock hold (:1063-1092): main claims every present seq that is
\* already its own or is at or below the cutoff, and fixes ACK_ROWS as those
\* at or below the cutoff that it may retire.  Target, not yet in code: main
\* keeps an on-receipt row with no receipt queued and retires the rest; the
\* code refuses the whole acknowledgement instead (gate_unacked_inbox_notes_
\* locked), and only the away daemon's --keep-unacked-notes keeps the row.
AckFix ==
    /\ LockFree
    /\ main = "drained"
    /\ LET claim == {s \in Seqs(queue) : s \in mainClaim \/ s <= cutoff}
       IN /\ mainClaim' = claim
          /\ ackRows' = {s \in claim : s <= cutoff /\ Retirable(s)}
          /\ receipts' = receipts \cup
                 {r.id : r \in {q \in queue : q.id \in ackKind /\ q.seq <= cutoff
                                             /\ q.seq \in claim}}
    /\ main' = "fixed"
    /\ UNCHANGED <<seqFile, queue, producer, pendingSeq, cutoff, appended,
                   presented, consumed, crashes, receiptKind, ackKind>>

\* Ack, second lock hold (:1151-1187): remove every row whose seq is in
\* ACK_ROWS and at or below the cutoff and that is still retirable (the gate
\* at :1129-1133, which the code applies by refusing the acknowledgement),
\* then drop those seqs from the claim.
AckConsume ==
    /\ LockFree
    /\ main = "fixed"
    /\ LET gone == {r \in queue : r.seq <= cutoff /\ r.seq \in ackRows /\ Retirable(r.seq)}
       IN /\ queue' = queue \ gone
          /\ consumed' = consumed \cup {r.id : r \in gone}
    /\ mainClaim' = mainClaim \ ackRows
    /\ ackRows' = {}
    /\ main' = "idle"
    /\ UNCHANGED <<seqFile, producer, pendingSeq, cutoff, appended, presented,
                   crashes, receiptKind, ackKind, receipts>>

Next ==
    \/ AppendBegin \/ AppendFinish \/ AppendCrash \/ PowerLoss
    \/ Receipt \/ RevokeReceipt
    \/ Drain \/ AckFix \/ AckConsume

Fairness ==
    /\ WF_vars(AppendFinish)
    /\ WF_vars(Drain)
    /\ WF_vars(AckFix)
    /\ WF_vars(AckConsume)

Spec == Init /\ [][Next]_vars /\ Fairness

---------------------------------------------------------------------------
(* Properties.                                                             *)

\* Safety: no row is consumed before main was shown it.
NoUnseenConsumption == consumed \subseteq presented

\* Safety: no on-receipt row is consumed before its owner's receipt exists.
NoReceiptRowRetiredUnread == consumed \cap receiptKind \subseteq receipts

\* Liveness: every on-present wake that reaches the queue, and every
\* on-receipt wake whose receipt stays valid, is eventually consumed.
EveryWakeConsumed ==
    \A i \in Ids :
        /\ (i \in appended /\ (i \notin receiptKind \/ i \in ackKind))
               ~> (i \in consumed)
        /\ (<>[](i \in receipts)) => <>(i \in consumed)

TypeOK ==
    /\ seqFile \in 0..(MaxAppends + MaxCrashes)
    /\ producer \in {"idle", "renamed"}
    /\ main \in {"idle", "drained", "fixed"}
    /\ consumed \subseteq appended
    /\ receiptKind \subseteq appended
    /\ ackKind \subseteq receiptKind
    /\ receipts \subseteq receiptKind
=============================================================================
