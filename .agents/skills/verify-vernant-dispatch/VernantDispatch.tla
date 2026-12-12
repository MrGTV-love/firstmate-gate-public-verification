---- MODULE VernantDispatch ----
EXTENDS Naturals, FiniteSets

CONSTANTS
  Operators,
  MaxGen,
  Variant

VARIABLES
  linearState,    \* "Ready" | "InProgress" | "Done"
  tasksState,     \* "absent" | "queued" | "in_flight" | "done"
  claimRef,       \* [owner |-> "none", gen |-> 0] or [owner |-> op, gen |-> 1..MaxGen]
  claimExpired,   \* BOOLEAN: 45m lease TTL expired with no heartbeat
  workerState,    \* [Operators -> "idle" | "checked_free" | "active" | "dead"]
  workerGen,      \* [Operators -> 0..MaxGen]
  nextGen,        \* 1..(MaxGen + 1)
  prState,        \* "none" | "open" | "green" | "merged"
  prIsRepair,     \* BOOLEAN: main-repair or --repair-lane exemption
  mainCi,         \* "green" | "red": latest completed ci-main-full on main
  mergedOnRed     \* BOOLEAN: true iff a non-repair PR merged while mainCi = "red"

vars == <<linearState, tasksState, claimRef, claimExpired, workerState,
          workerGen, nextGen, prState, prIsRepair, mainCi, mergedOnRed>>

NoClaim == [owner |-> "none", gen |-> 0]

ActiveWorkers == {op \in Operators : workerState[op] = "active"}

TypeOK ==
  /\ linearState \in {"Ready", "InProgress", "Done"}
  /\ tasksState \in {"absent", "queued", "in_flight", "done"}
  /\ claimRef.owner \in ({"none"} \cup Operators)
  /\ claimRef.gen \in 0..MaxGen
  /\ claimExpired \in BOOLEAN
  /\ workerState \in [Operators -> {"idle", "checked_free", "active", "dead"}]
  /\ workerGen \in [Operators -> 0..MaxGen]
  /\ nextGen \in 1..(MaxGen + 1)
  /\ prState \in {"none", "open", "green", "merged"}
  /\ prIsRepair \in BOOLEAN
  /\ mainCi \in {"green", "red"}
  /\ mergedOnRed \in BOOLEAN

Init ==
  /\ linearState = "Ready"
  /\ tasksState = "absent"
  /\ claimRef = NoClaim
  /\ claimExpired = FALSE
  /\ workerState = [op \in Operators |-> "idle"]
  /\ workerGen = [op \in Operators |-> 0]
  /\ nextGen = 1
  /\ prState = "none"
  /\ prIsRepair = FALSE
  /\ mainCi = "green"
  /\ mergedOnRed = FALSE

\* Sync bridge projects Linear GRE Ready into tasks-axi queued.
SyncLinearToTasks ==
  /\ linearState = "Ready"
  /\ tasksState = "absent"
  /\ tasksState' = "queued"
  /\ UNCHANGED <<linearState, claimRef, claimExpired, workerState, workerGen,
                 nextGen, prState, prIsRepair, mainCi, mergedOnRed>>

\* Target protocol: Git server-side zero-OID atomic CAS push to refs/claims/GRE-<id>.
\* Linear projection and tasks-axi in_flight happen only after atomic ref push succeeds.
AcquireClaimCAS(op) ==
  /\ Variant /= "broken-lock"
  /\ linearState = "Ready"
  /\ tasksState \in {"absent", "queued"}
  /\ claimRef = NoClaim
  /\ workerState[op] = "idle"
  /\ nextGen <= MaxGen
  /\ claimRef' = [owner |-> op, gen |-> nextGen]
  /\ claimExpired' = FALSE
  /\ workerState' = [workerState EXCEPT ![op] = "active"]
  /\ workerGen' = [workerGen EXCEPT ![op] = nextGen]
  /\ nextGen' = nextGen + 1
  /\ linearState' = "InProgress"
  /\ tasksState' = "in_flight"
  /\ UNCHANGED <<prState, prIsRepair, mainCi, mergedOnRed>>

\* Broken-lock mutation: non-atomic read of Linear/ref before pushing without zero-OID CAS.
ObserveRefFree(op) ==
  /\ Variant = "broken-lock"
  /\ linearState = "Ready"
  /\ claimRef = NoClaim
  /\ workerState[op] = "idle"
  /\ workerState' = [workerState EXCEPT ![op] = "checked_free"]
  /\ UNCHANGED <<linearState, tasksState, claimRef, claimExpired, workerGen,
                 nextGen, prState, prIsRepair, mainCi, mergedOnRed>>

AcquireClaimNoCAS(op) ==
  /\ Variant = "broken-lock"
  /\ workerState[op] = "checked_free"
  /\ nextGen <= MaxGen
  /\ claimRef' = [owner |-> op, gen |-> nextGen]
  /\ claimExpired' = FALSE
  /\ workerState' = [workerState EXCEPT ![op] = "active"]
  /\ workerGen' = [workerGen EXCEPT ![op] = nextGen]
  /\ nextGen' = nextGen + 1
  /\ linearState' = "InProgress"
  /\ tasksState' = "in_flight"
  /\ UNCHANGED <<prState, prIsRepair, mainCi, mergedOnRed>>

\* Active worker opens a PR (ordinary or main-repair when main is red).
OpenPR(op, isRepair) ==
  /\ workerState[op] = "active"
  /\ claimRef.owner = op
  /\ prState = "none"
  /\ (isRepair => mainCi = "red")
  /\ prState' = "open"
  /\ prIsRepair' = isRepair
  /\ UNCHANGED <<linearState, tasksState, claimRef, claimExpired, workerState,
                 workerGen, nextGen, mainCi, mergedOnRed>>

\* PR passes 4-gate CI and independent review.
PRTurnsGreen ==
  /\ prState = "open"
  /\ prState' = "green"
  /\ UNCHANGED <<linearState, tasksState, claimRef, claimExpired, workerState,
                 workerGen, nextGen, prIsRepair, mainCi, mergedOnRed>>

\* Rolling-main ci-main-full turns red (tripping circuit breaker) or recovers to green.
MainCiTurnsRed ==
  /\ mainCi = "green"
  /\ mainCi' = "red"
  /\ UNCHANGED <<linearState, tasksState, claimRef, claimExpired, workerState,
                 workerGen, nextGen, prState, prIsRepair, mergedOnRed>>

MainCiRecovers ==
  /\ mainCi = "red"
  /\ mainCi' = "green"
  /\ UNCHANGED <<linearState, tasksState, claimRef, claimExpired, workerState,
                 workerGen, nextGen, prState, prIsRepair, mergedOnRed>>

\* Target autonomous merge gate (fm-landing-loop.py + fm-pr-merge.sh):
\* refuses non-repair merge while mainCi = "red".
AutonomousMerge ==
  /\ prState = "green"
  /\ (Variant = "broken-red-main" \/ mainCi = "green" \/ prIsRepair)
  /\ prState' = "merged"
  /\ mergedOnRed' = (mergedOnRed \/ (mainCi = "red" /\ ~prIsRepair))
  /\ mainCi' = IF prIsRepair THEN "green" ELSE mainCi
  /\ UNCHANGED <<linearState, tasksState, claimRef, claimExpired, workerState,
                 workerGen, nextGen, prIsRepair>>

\* Target teardown and closure: requires forge-confirmed prState = "merged",
\* releases claim ref atomically via --force-with-lease, and marks tasks-axi + Linear Done.
CloseAfterMerge(op) ==
  /\ prState = "merged"
  /\ claimRef.owner = op
  /\ claimRef' = NoClaim
  /\ claimExpired' = FALSE
  /\ workerState' = [workerState EXCEPT ![op] = "idle"]
  /\ workerGen' = [workerGen EXCEPT ![op] = 0]
  /\ tasksState' = "done"
  /\ linearState' = "Done"
  /\ UNCHANGED <<nextGen, prState, prIsRepair, mainCi, mergedOnRed>>

\* Premature-close mutation: closes tasks-axi/Linear when PR is only open/green, before merge.
PrematureClose(op) ==
  /\ Variant = "premature-close"
  /\ prState \in {"open", "green"}
  /\ claimRef.owner = op
  /\ claimRef' = NoClaim
  /\ workerState' = [workerState EXCEPT ![op] = "idle"]
  /\ tasksState' = "done"
  /\ linearState' = "Done"
  /\ UNCHANGED <<claimExpired, workerGen, nextGen, prState, prIsRepair, mainCi, mergedOnRed>>

\* Worker dies mid-task before PR merges; claim ref stays present until TTL expiry.
WorkerDies(op) ==
  /\ workerState[op] = "active"
  /\ prState /= "merged"
  /\ workerState' = [workerState EXCEPT ![op] = "dead"]
  /\ UNCHANGED <<linearState, tasksState, claimRef, claimExpired, workerGen,
                 nextGen, prState, prIsRepair, mainCi, mergedOnRed>>

\* Lease TTL expires after worker death (no active heartbeat or merged PR).
LeaseExpires ==
  /\ claimRef /= NoClaim
  /\ ~claimExpired
  /\ workerState[claimRef.owner] = "dead"
  /\ prState /= "merged"
  /\ claimExpired' = TRUE
  /\ UNCHANGED <<linearState, tasksState, claimRef, workerState, workerGen,
                 nextGen, prState, prIsRepair, mainCi, mergedOnRed>>

\* Safe lease-expiry recovery: deletes refs/claims/GRE-<id> with --force-with-lease=<expected-sha>
\* and atomically returns Linear to Ready and tasks-axi to queued so no claim is forgotten.
RecoverExpiredClaim ==
  /\ claimRef /= NoClaim
  /\ claimExpired
  /\ workerState[claimRef.owner] = "dead"
  /\ prState /= "merged"
  /\ claimRef' = NoClaim
  /\ claimExpired' = FALSE
  /\ workerState' = [workerState EXCEPT ![claimRef.owner] = "idle"]
  /\ workerGen' = [workerGen EXCEPT ![claimRef.owner] = 0]
  /\ linearState' = "Ready"
  /\ tasksState' = "queued"
  /\ prState' = "none"
  /\ prIsRepair' = FALSE
  /\ UNCHANGED <<nextGen, mainCi, mergedOnRed>>

\* Terminal stutter so TLC CheckDeadlock sees a clean end state once Done.
TerminalDone ==
  /\ linearState = "Done"
  /\ tasksState = "done"
  /\ UNCHANGED vars

Next ==
  \/ SyncLinearToTasks
  \/ \E op \in Operators : AcquireClaimCAS(op)
  \/ \E op \in Operators : ObserveRefFree(op)
  \/ \E op \in Operators : AcquireClaimNoCAS(op)
  \/ \E op \in Operators : \E rep \in BOOLEAN : OpenPR(op, rep)
  \/ PRTurnsGreen
  \/ MainCiTurnsRed
  \/ MainCiRecovers
  \/ AutonomousMerge
  \/ \E op \in Operators : CloseAfterMerge(op)
  \/ \E op \in Operators : PrematureClose(op)
  \/ \E op \in Operators : WorkerDies(op)
  \/ LeaseExpires
  \/ RecoverExpiredClaim
  \/ TerminalDone

Spec == Init /\ [][Next]_vars

\* --- Four Required Wave B Invariants ---

NoDoubleActiveWorker ==
  Cardinality(ActiveWorkers) <= 1

NoForgottenClaim ==
  (linearState = "InProgress" \/ tasksState = "in_flight")
    => (claimRef /= NoClaim \/ prState = "merged")

NoPrematureClose ==
  (linearState = "Done" \/ tasksState = "done")
    => (prState = "merged")

NoAutonomousMergeOnRedMain ==
  ~mergedOnRed

====
