--------------------------- MODULE TaskLifecycle ---------------------------
(***************************************************************************)
(* The target task lifecycle: one phase derived from records that already  *)
(* exist, one clock that pings every missed window and hails the captain   *)
(* when a bounded counter runs out, one grader loop with no firstmate step *)
(* in it, and one OS-scheduled keeper that runs the clock and delivers     *)
(* every hail out of band, so no promise waits on Main.  CustodySpec       *)
(* checks commit custody, and GateSpec, at the end, checks the merge gate. *)
(*                                                                         *)
(* Promise: every assigned task ends closed or in a captain hail, no task  *)
(* stays silent past its window, review converges, firstmate stays off     *)
(* the review path, and the captain gets each hail once per window.        *)
(* Harm when broken: a task the captain assigned never finishes and nobody *)
(* tells them, or it goes silent with nobody looking at it.                *)
(*                                                                         *)
(* This models the design, not code: SKILL.md maps each action to the PR   *)
(* that will implement it.  Variant is "target" for the design; each       *)
(* variants/*.cfg sets it to one real past mistake.                        *)
(*                                                                         *)
(* Time is abstract: a window is one Tick, so the model proves ordering    *)
(* (a ping comes), not latency (when it comes).                            *)
(*                                                                         *)
(* A second spec, CustodySpec, checks what keeps a task's commits: every   *)
(* discard keeps them in a custody ref first, and only a merge observation *)
(* or a captain drop closes a task.  A third spec, GateSpec, checks the    *)
(* merge gate over pr.  Each spec freezes the others' variables, so each   *)
(* runs at its own bounds.                                                 *)
(***************************************************************************)
EXTENDS Naturals, Sequences, TLC

CONSTANTS
    Tasks,      \* assigned tasks: each was spawned or refused for capacity
    K,          \* missed windows in one phase before the clock hails
    C,          \* phase entries before the clock hails
    RoundCap,   \* rejected grading rounds before the captain decides
    Commits,    \* commits a worker may make; empty for Spec
    MaxChannelFails,   \* failed deliveries of one open captain hold
    Variant     \* "target", or the past mistake a variants/*.cfg models

VARIABLES
    task,       \* task[t]: the records for t, the clock row, and two ghosts
    lock,       \* the keeper's lock: "free", or "dead" when a tick died in it
    host,       \* the process a variant runs the clock in: "up", "down",
                \* "recovering" or "recovered" (up after its one restart);
                \* the target's OS scheduler needs none
    ackCur,     \* ack-generation-livelock: the acknowledgement Main printed
                \* names the recovery generation still current; TRUE always
                \* elsewhere
    pr          \* GateSpec: pr[t], what t's merge reads

(* Custody.  A set of commits stands for a ref: the made commits it        *)
(* reaches beyond the default branch, so an empty set is a ref at the base *)
(* or no ref at all.                                                       *)
VARIABLES
    made,       \* made[c]: the task whose worker made commit c, or "none"
    copy,       \* copy[t]: t's copy: "none", "pane" (its worker's pane
                \* runs there) or "idle" (the worktree is left, no pane)
    nest,       \* nest[t]: the task whose slot's clone registers t's copy
    copyTips,   \* copyTips[t]: the commits t's copy HEAD reaches; a pool
                \* slot's HEAD is detached, so only a push names a branch
    custody,    \* the commits refs/fm/custody/* reach
    baseReach,  \* the commits the clone's default branch reaches; a forge merge
                \* alone adds none (a squash never does)
    remoteRefs, \* remoteRefs[t]: what pushing t's branch made: the forge
                \* branch, the clone's remote-tracking ref, and the local
                \* branch whose upstream that is
    mergeSeen,  \* tasks whose merge the forge reported
    merged,     \* merged[t]: the commits t's branch held when the forge merged it
    rowDone,    \* tasks whose backlog row is done
    dropped     \* tasks the captain dropped, with their commits

cvars == <<made, copy, nest, copyTips, custody, baseReach, remoteRefs,
           mergeSeen, merged, rowDone, dropped>>
supervisor == <<lock, host, ackCur>>
vars == <<task, lock, host, ackCur, made, copy, nest, copyTips, custody,
          baseReach, remoteRefs, mergeSeen, merged, rowDone, dropped, pr>>

Verdicts == {"accept", "reject", "blocked-firstmate", "blocked-captain"}
Outcomes == {"drop", "amend", "retry", "resume"}
Phases == {"closed", "waiting-captain", "waiting-firstmate", "waiting-external",
           "landing", "fixing", "grading", "running", "queued"}
\* A delivery attempt: confirmed, refused (nothing reached the captain), or
\* landed without a confirmation (a timeout, or a crash before the receipt).
Channel == {"ok", "refused", "landed"}

Min(a, b) == IF a < b THEN a ELSE b

(* One task's row.  The first group are records the code already keeps;    *)
(* the phase is derived from them and never stored.                        *)
Row(m) ==
    [meta     |-> m,        \* state/<id>.meta exists
     alive    |-> m,        \* the worker's endpoint is live
     paused   |-> FALSE,    \* last status is paused: with an until past
                            \* MaxWait (a nearer until is one more window)
     finished |-> FALSE,    \* a done: line names the current head
     verdict  |-> "none",   \* state/<id>.verdict.json at the current head
     round    |-> 0,        \* rejected grading rounds since the contract pin
     hold     |-> "none",   \* backlog hold_kind: "none" | "captain"
     closed   |-> FALSE,    \* backlog row done
     shown    |-> FALSE,    \* Main presented the open captain hold
     report   |-> "none",   \* firstmate-relay only: a reject awaiting relay
     \* The clock row inside the task's open-loops.json row.
     row      |-> IF m THEN "running" ELSE "queued",  \* stored phase
     elapsed  |-> FALSE,    \* now > due
     misses   |-> 0,
     entries  |-> 1,
     claimed  |-> FALSE,    \* notified: this window's hail was attempted
     failures |-> 0,        \* failed deliveries while this hold is open
     \* Ghost: a whole window of the phase the task is really in passed
     \* with no status line, no action on the task, and no ping.
     quiet    |-> FALSE,
     \* Ghost: deliveries of the open hold that reached the captain in this
     \* window.
     sent     |-> 0]

\* Closing is absorbing; the clock's last refresh folds into the close.
ClosedRow ==
    [Row(FALSE) EXCEPT !.closed = TRUE, !.row = "closed", !.entries = 0]

NoRefs == [forge |-> {}, track |-> {}, branch |-> {}]

CustodyStart ==
    /\ made = [c \in Commits |-> "none"]
    /\ copy = [t \in Tasks |-> "none"]
    /\ nest = [t \in Tasks |-> "none"]
    /\ copyTips = [t \in Tasks |-> {}]
    /\ custody = {}
    /\ baseReach = {}
    /\ remoteRefs = [t \in Tasks |-> NoRefs]
    /\ mergeSeen = {}
    /\ merged = [t \in Tasks |-> {}]
    /\ rowDone = {}
    /\ dropped = {}

SupervisorStart == lock = "free" /\ host = "up" /\ ackCur = TRUE

\* Spec never reads pr, so it holds an empty placeholder.
Init ==
    /\ task \in [Tasks -> {Row(TRUE), Row(FALSE)}]
    /\ SupervisorStart
    /\ CustodyStart
    /\ pr = <<>>

---------------------------------------------------------------------------
(* The phase: fm-crew-state.sh's table, first match wins.  A dead endpoint *)
(* outranks any declared wait.                                             *)

DeadEndpoint(r) == r.meta /\ ~r.alive /\ ~r.finished
\* A blocked:, needs-decision: or failed: status would add a third source
\* that firstmate alone clears, exactly like a dead endpoint; see SKILL.md.
NeedsFirstmate(r) == DeadEndpoint(r) \/ r.verdict = "blocked-firstmate"
DeclaredWait(r) == r.meta /\ r.paused

PhaseOf(r) ==
    IF r.closed THEN "closed"
    ELSE IF r.hold = "captain" THEN "waiting-captain"
    ELSE IF NeedsFirstmate(r) THEN "waiting-firstmate"
    ELSE IF r.alive /\ DeclaredWait(r) THEN "waiting-external"
    ELSE IF r.verdict = "accept" THEN "landing"
    ELSE IF r.verdict = "reject" THEN "fixing"
    ELSE IF r.finished /\ r.verdict = "none" THEN "grading"
    ELSE IF r.meta THEN "running"
    ELSE "queued"

Phase(t) == PhaseOf(task[t])

\* The phase the clock refreshes from.  pause-outranks-death matches a
\* declared wait before the dead-endpoint row.
ClockPhaseOf(r) ==
    IF /\ Variant = "pause-outranks-death"
       /\ ~r.closed /\ r.hold # "captain" /\ DeclaredWait(r)
    THEN "waiting-external"
    ELSE PhaseOf(r)

\* A live worker's declared pause is a wait it announced, not silence; the
\* clock still pings it after MaxWait, which TerminalOrHail relies on.
TrueWindowFinite(r) == PhaseOf(r) \notin {"closed", "waiting-external"}

\* The clock's current window.  The target caps a pause's first window at
\* MaxWait; pause-outranks-death trusts the unbounded until instead.
ClockWindowFinite(r) ==
    /\ r.row # "closed"
    /\ ~(Variant = "pause-outranks-death" /\ r.row = "waiting-external")

Set(t, r) == task' = [task EXCEPT ![t] = r] /\ UNCHANGED <<supervisor, cvars, pr>>

---------------------------------------------------------------------------
(* Time, weakly fair: a window passes for an open task.                    *)

Tick(t) ==
    LET r == task[t]
        clock == ClockWindowFinite(r)
        truth == TrueWindowFinite(r)
    IN /\ ~r.closed
       /\ (clock /\ ~r.elapsed) \/ (truth /\ ~r.quiet)
       /\ Set(t, [r EXCEPT !.elapsed = @ \/ clock, !.quiet = @ \/ truth])

---------------------------------------------------------------------------
(* The clock: one refresh of the task's open-loops row, run by the keeper. *)

\* hail-once: a captain answer keeps entries.
AnswerKeepsEntries == Variant = "hail-once"

\* fm-captain-hold.sh files the hold; the task derives to waiting-captain,
\* and a fresh hail window opens.  Nothing reads misses or entries while
\* the hold is open: the next refresh is to waiting-captain, which never
\* hails, and the answer resets both.  So filing zeroes them, and rows that
\* differ only there are one state.
Filed(r) == [r EXCEPT !.hold = "captain", !.quiet = FALSE,
                      !.shown = r.hold = "captain" /\ @,
                      !.claimed = r.hold = "captain" /\ @,
                      !.sent = IF r.hold = "captain" THEN @ ELSE 0,
                      !.misses = 0,
                      !.entries = IF AnswerKeepsEntries THEN @ ELSE 0]

HailsAt(n) == IF Variant = "hail-once" THEN n = C ELSE n >= C

\* dead-endpoint: silent_report returns early on a dead endpoint, and
\* recorded_stop counts a paused worker's dead endpoint as a deliberate stop.
\* secondmate-busy-unbounded: a child's live pane reads busy, which exempts
\* the task for as long as it reads so.
SweepSkips(r) ==
    \/ Variant = "dead-endpoint" /\ r.meta /\ ~r.alive /\ r.paused
    \/ Variant = "secondmate-busy-unbounded" /\ r.meta /\ r.alive

\* The phase changed: the finished phase's {task, phase, seconds, misses}
\* goes to state/fleet-ledger.jsonl and a fresh window starts.
Refresh(r, p) ==
    LET n == Min(r.entries + 1, C + 1)
        s == [r EXCEPT !.row = p, !.elapsed = FALSE, !.misses = 0,
                       !.entries = n]
    IN IF HailsAt(n) /\ p # "waiting-captain" THEN Filed(s) ELSE s

\* now > due: one check: deadline wake, re-armed for the next window.
\* In waiting-captain it re-pings the captain in a fresh hail window and
\* never escalates; presented-suppresses-ping drops that re-ping, because
\* the row is unchanged since the hold was surfaced.
Deadline(r) ==
    LET s == [r EXCEPT !.elapsed = FALSE, !.quiet = FALSE]
    IN IF r.row = "waiting-captain"
       THEN IF Variant = "presented-suppresses-ping"
            THEN [r EXCEPT !.elapsed = FALSE]
            ELSE [s EXCEPT !.claimed = FALSE, !.sent = 0]
       ELSE IF r.misses + 1 >= K THEN Filed(s)
       ELSE [s EXCEPT !.misses = @ + 1]

\* The clock never stops, kills or relaunches anything.
SweepDue(r) ==
    /\ ~r.closed
    /\ ~SweepSkips(r)
    /\ ClockPhaseOf(r) # r.row \/ r.elapsed

Swept(r) ==
    IF ~SweepDue(r) THEN r
    ELSE IF ClockPhaseOf(r) # r.row THEN Refresh(r, ClockPhaseOf(r))
    ELSE Deadline(r)

\* Delivery of an open captain hold to the configured channels.  The target
\* writes the notified receipt before the channel call and releases it only
\* on a refusal, so one window never sends twice.  notify-redelivery writes
\* the receipt only on a confirmed send.  hail-needs-drain has no delivery.
NotifyDue(r) ==
    /\ Variant # "hail-needs-drain"
    /\ r.hold = "captain" /\ ~r.claimed

Notified(r, c) ==
    CASE ~NotifyDue(r) -> r
      [] c = "refused" -> [r EXCEPT !.failures = @ + 1]
      [] OTHER ->
           [r EXCEPT !.claimed = c = "ok" \/ Variant # "notify-redelivery",
                     !.sent = Min(@ + 1, 2),
                     !.failures = IF c = "landed" THEN @ + 1 ELSE @]

\* A channel fails a delivery at most MaxChannelFails times while its hold
\* is open; the count resets when the hold clears.
CanFail(r) == NotifyDue(r) /\ r.failures < MaxChannelFails

---------------------------------------------------------------------------
(* The keeper, weakly fair: one OS-scheduled tick refreshes every task's   *)
(* row and then delivers every open hold, under one lock.                  *)

\* The target reclaims a dead tick's lock; keeper-stuck-holder never does.
LockUsable == lock = "free" \/ Variant # "keeper-stuck-holder"
\* keeper-in-session-group: the keeper lives in the session's process group.
KeeperAlive == Variant = "keeper-in-session-group" => host = "up"
\* clock-in-watcher, ack-generation-livelock: the watcher cycle runs the
\* clock, and the keeper only delivers.
ClockAlive ==
    Variant \in {"clock-in-watcher", "ack-generation-livelock"} =>
        host \in {"up", "recovered"}

\* Each delivery gets its own answer from the channel.
KeeperRun ==
    /\ LockUsable /\ KeeperAlive
    /\ LET swept == [t \in Tasks |->
                       IF ClockAlive THEN Swept(task[t]) ELSE task[t]]
       IN \E c \in [Tasks -> Channel] :
            /\ \A t \in Tasks : c[t] # "ok" => CanFail(swept[t])
            /\ task' = [t \in Tasks |-> Notified(swept[t], c[t])]
    /\ lock' = "free"
    \* ack-generation-livelock: the watcher restarts itself into recovery.
    /\ host' = IF Variant = "ack-generation-livelock" /\ host = "down"
               THEN "recovering" ELSE host
    /\ ackCur' = IF host = "down" THEN TRUE ELSE ackCur
    /\ UNCHANGED <<cvars, pr>>

\* A tick dies in its lock before it writes anything.  The target's next
\* tick reclaims a dead owner's lock (fm_lock_try_acquire), so there the
\* crash changes nothing and is a stutter step every behavior already has;
\* only keeper-stuck-holder keeps the dead lock, after one crash.
KeeperCrash ==
    /\ Variant = "keeper-stuck-holder"
    /\ lock = "free"
    /\ lock' = "dead"
    /\ UNCHANGED <<task, host, ackCur, cvars, pr>>

\* A variant's clock host dies: the watcher exits, or the harness tears down
\* the session's process group.  A recovered watcher never dies again, so in
\* ack-generation-livelock the clock stops only if its recovery never retires.
HostDie ==
    /\ Variant \in {"clock-in-watcher", "keeper-in-session-group",
                    "ack-generation-livelock"}
    /\ host = "up"
    /\ host' = "down"
    /\ UNCHANGED <<task, lock, ackCur, cvars, pr>>

\* Main re-arms the watcher or starts the next session: no fairness.
HostRestart ==
    /\ Variant \in {"clock-in-watcher", "keeper-in-session-group"}
    /\ host = "down"
    /\ host' = "up"
    /\ UNCHANGED <<task, lock, ackCur, cvars, pr>>

\* ack-generation-livelock: a restarted watcher cycle is in recovery and has
\* published a recovery generation.  A watcher cycle that opens and closes
\* while Main handles the drain republishes and mints a new generation, so
\* the acknowledgement Main printed names a stale one.  No fairness.
Republish ==
    /\ Variant = "ack-generation-livelock"
    /\ host = "recovering" /\ ackCur
    /\ ackCur' = FALSE
    /\ UNCHANGED <<task, lock, host, cvars, pr>>

\* ack-generation-livelock: Main's acknowledgement, weakly fair here only.  It
\* retires the recovery and restarts the clock only when the generation it
\* acknowledges is still current; a stale one retires nothing, and Main
\* prints the current generation again.  Without Republish the variant holds.
MainAck ==
    /\ Variant = "ack-generation-livelock"
    /\ host = "recovering"
    /\ IF ackCur THEN host' = "recovered" /\ ackCur' = ackCur
       ELSE host' = host /\ ackCur' = TRUE
    /\ UNCHANGED <<task, lock, cvars, pr>>

---------------------------------------------------------------------------
(* The worker: no fairness, may stall or die forever.                      *)

Up(r) == r.meta /\ r.alive /\ ~r.closed

\* A status line is evidence for the ping text; the target never lets it
\* re-arm the clock.  status-resets-due lets any status line re-arm due.
Said(r, s) ==
    [s EXCEPT !.quiet = FALSE,
              !.elapsed = IF Variant = "status-resets-due" THEN FALSE ELSE @]

Report(t) ==
    LET r == task[t] IN
    /\ Up(r)
    /\ Set(t, Said(r, [r EXCEPT !.paused = FALSE]))

Pause(t) ==
    LET r == task[t] IN
    /\ Up(r)
    /\ Set(t, Said(r, [r EXCEPT !.paused = TRUE]))

\* A new head with done: on it; that head has no verdict yet.
Finish(t) ==
    LET r == task[t] IN
    /\ Up(r)
    /\ Set(t, Said(r, [r EXCEPT !.finished = TRUE, !.verdict = "none",
                                !.report = "none", !.paused = FALSE]))

\* The endpoint dies.  Silence restarts only if the phase changed.
Die(t) ==
    LET r == task[t]
        s == [r EXCEPT !.alive = FALSE]
    IN /\ Up(r)
       /\ Set(t, [s EXCEPT !.quiet = @ /\ PhaseOf(s) = PhaseOf(r)])

---------------------------------------------------------------------------
(* Firstmate's decisions: no fairness.                                     *)

\* fm-spawn.sh succeeds for a task refused for capacity.
Spawn(t) ==
    LET r == task[t] IN
    /\ ~r.meta /\ ~r.closed
    /\ Set(t, [r EXCEPT !.meta = TRUE, !.alive = TRUE, !.quiet = FALSE])

Relaunch(t) ==
    LET r == task[t] IN
    /\ r.meta /\ ~r.alive /\ ~r.closed
    /\ Set(t, [r EXCEPT !.alive = TRUE, !.paused = FALSE, !.quiet = FALSE])

\* Firstmate obtains the evidence a blocked verdict named; the head is
\* graded again.
ObtainEvidence(t) ==
    LET r == task[t] IN
    /\ ~r.closed /\ r.verdict = "blocked-firstmate"
    /\ Set(t, [r EXCEPT !.verdict = "none", !.quiet = FALSE])

---------------------------------------------------------------------------
(* The grader loop: no fairness.  fm-grade.sh writes the verdict and, on a *)
(* reject, sends the report to the worker itself.                          *)

\* A reject counts a round; the round that reaches RoundCap hails the
\* captain with both reports.  no-round-cap drops the cap.
Rejected(r) ==
    LET capped == Variant # "no-round-cap"
        n == Min(r.round + 1, IF capped THEN RoundCap ELSE RoundCap + 1)
        s == [r EXCEPT !.verdict = "reject", !.round = n, !.report = "none",
                       !.quiet = FALSE]
    IN IF capped /\ n >= RoundCap THEN Filed(s) ELSE s

\* The grader waits while the round-cap hold is open, so no round runs past the
\* cap before the captain decides.
GradeReady(r) ==
    /\ ~r.closed /\ r.finished /\ r.verdict = "none" /\ r.report = "none"
    /\ ~(r.hold = "captain" /\ r.round >= RoundCap)

\* firstmate-relay: a reject reaches the worker only when firstmate relays it.
Grade(t, v) ==
    LET r == task[t] IN
    /\ GradeReady(r)
    /\ Set(t, CASE v = "accept" ->
                     [r EXCEPT !.verdict = "accept", !.quiet = FALSE]
                [] v = "reject" ->
                     IF Variant = "firstmate-relay"
                     THEN [r EXCEPT !.report = "reject", !.quiet = FALSE]
                     ELSE Rejected(r)
                [] v = "blocked-firstmate" ->
                     [r EXCEPT !.verdict = "blocked-firstmate", !.quiet = FALSE]
                [] v = "blocked-captain" ->
                     Filed([r EXCEPT !.verdict = "blocked-captain"]))

\* firstmate-relay only: firstmate relays the reject to the worker.
Relay(t) ==
    LET r == task[t] IN
    /\ ~r.closed /\ r.report = "reject"
    /\ Set(t, Rejected(r))

---------------------------------------------------------------------------
(* The forge: no fairness.  A merge observation is the ship's close.       *)

Merge(t) ==
    LET r == task[t] IN
    /\ ~r.closed /\ r.verdict = "accept"
    /\ Set(t, ClosedRow)

---------------------------------------------------------------------------
(* The captain hears of a hold out of band, or from Main.                  *)

Hailed(t) == task[t].hold = "captain" /\ (task[t].sent >= 1 \/ task[t].shown)

(* The captain: no fairness.  An answer to a hail clears the hold and      *)
(* resets both counters (fm-captain-hold.sh resolve --outcome); hail-once  *)
(* keeps entries.                                                          *)

Answer(t, o) ==
    LET r == task[t]
        keep == AnswerKeepsEntries
    IN /\ ~r.closed /\ Hailed(t)
       /\ Set(t, IF o = "drop" THEN ClosedRow
                 ELSE [r EXCEPT !.hold = "none", !.shown = FALSE,
                                !.claimed = FALSE, !.sent = 0,
                                !.failures = 0,
                                !.quiet = FALSE, !.misses = 0,
                                !.elapsed = FALSE,
                                !.entries = IF keep THEN @ ELSE 0,
                                \* amend re-pins the contract; retry allows one
                                \* more fix round; resume keeps the records.
                                !.round = CASE o = "amend" -> 0
                                            [] o = "retry" -> RoundCap - 1
                                            [] OTHER -> @,
                                !.verdict = IF o = "amend" THEN "none" ELSE @,
                                !.report = IF o = "amend" THEN "none" ELSE @])

---------------------------------------------------------------------------
(* Main: no fairness.  It may wait at a prompt or die forever; its drain   *)
(* presents every open captain hold when it does run.                      *)

Drain ==
    /\ \E t \in Tasks : task[t].hold = "captain" /\ ~task[t].shown
    /\ task' = [t \in Tasks |->
                  IF task[t].hold = "captain"
                  THEN [task[t] EXCEPT !.shown = TRUE] ELSE task[t]]
    /\ UNCHANGED <<supervisor, cvars, pr>>

---------------------------------------------------------------------------

FirstmateStep(t) ==
    Spawn(t) \/ Relaunch(t) \/ ObtainEvidence(t) \/ Relay(t)

Next ==
    \/ Drain
    \/ KeeperRun \/ KeeperCrash \/ HostDie \/ HostRestart
    \/ Republish \/ MainAck
    \/ \E t \in Tasks :
        \/ Tick(t)
        \/ Report(t) \/ Pause(t) \/ Finish(t) \/ Die(t)
        \/ FirstmateStep(t)
        \/ \E v \in Verdicts : Grade(t, v)
        \/ Merge(t)
        \/ \E o \in Outcomes : Answer(t, o)

\* Only time and the OS scheduler are fair; Main is not, except that
\* ack-generation-livelock gives Main's acknowledgement weak fairness.
Fairness ==
    /\ \A t \in Tasks : WF_vars(Tick(t))
    /\ WF_vars(KeeperRun)
    /\ (Variant = "ack-generation-livelock" => WF_vars(MainAck))

Spec == Init /\ [][Next]_vars /\ Fairness

---------------------------------------------------------------------------
(* Custody: what keeps the commits a task's worker made.  Every discard    *)
(* first writes the commits it would drop into refs/fm/custody/* (Hold),   *)
(* so it may then remove the copy whether or not the work landed; only a   *)
(* merge observation or a captain drop closes the task.  Each variant      *)
(* swaps one guard for the one a past mistake used.                        *)

\* No custody action reads the task rows or pr, so this spec leaves them empty.
CustodyInit == task = <<>> /\ SupervisorStart /\ CustodyStart /\ pr = <<>>

Open(t) == t \notin rowDone

\* The copies a removal of t's copy also removes: t's, and every copy
\* registered in its slot's clone.
Inside(t) == {t} \cup {v \in Tasks : nest[v] = t}

TipsOf(S) == UNION {copyTips[v] : v \in S}

\* Every remote-tracking ref: what "HEAD is on a remote" reads.
Tracked == UNION {remoteRefs[t].track : t \in Tasks}

\* What git fetch reads for t's branch.  origin-is-local: origin names the
\* project's own clone, so the remote branch is the local branch itself.
Origin(t) ==
    IF Variant = "origin-is-local" THEN remoteRefs[t].branch
    ELSE remoteRefs[t].forge

\* Remove the copies in S.  A teardown also deletes t's local branch; the
\* copy sweep leaves it.
Removed(S, t, by) ==
    /\ copy' = [v \in Tasks |-> IF v \in S THEN "none" ELSE copy[v]]
    /\ copyTips' = [v \in Tasks |-> IF v \in S THEN {} ELSE copyTips[v]]
    /\ nest' = [v \in Tasks |-> IF v \in S THEN "none" ELSE nest[v]]
    /\ remoteRefs' = IF by = "teardown"
                     THEN [remoteRefs EXCEPT ![t].branch = {}]
                     ELSE remoteRefs

\* The task rows, the supervisor variables and every custody variable
\* not named in changed keep their values.
CUnchanged(changed) ==
    /\ task' = task /\ pr' = pr /\ UNCHANGED supervisor
    /\ IF "made" \in changed THEN TRUE ELSE made' = made
    /\ IF "copy" \in changed THEN TRUE ELSE copy' = copy
    /\ IF "nest" \in changed THEN TRUE ELSE nest' = nest
    /\ IF "copyTips" \in changed THEN TRUE ELSE copyTips' = copyTips
    /\ IF "custody" \in changed THEN TRUE ELSE custody' = custody
    /\ IF "baseReach" \in changed THEN TRUE ELSE baseReach' = baseReach
    /\ IF "remoteRefs" \in changed THEN TRUE ELSE remoteRefs' = remoteRefs
    /\ IF "mergeSeen" \in changed THEN TRUE ELSE mergeSeen' = mergeSeen
    /\ IF "merged" \in changed THEN TRUE ELSE merged' = merged
    /\ IF "rowDone" \in changed THEN TRUE ELSE rowDone' = rowDone
    /\ IF "dropped" \in changed THEN TRUE ELSE dropped' = dropped

Reclaimers == {"sweep", "teardown"}

---------------------------------------------------------------------------
(* The worker: no fairness.                                                *)

Commit(t, c) ==
    /\ Open(t) /\ copy[t] = "pane" /\ made[c] = "none"
    /\ made' = [made EXCEPT ![c] = t]
    /\ copyTips' = [copyTips EXCEPT ![t] = @ \cup {c}]
    /\ CUnchanged({"made", "copyTips"})

\* git push -u origin <task branch>: a fast-forward only, so the forge
\* branch must be reachable from the copy's HEAD; the local branch and the
\* remote-tracking ref then equal that HEAD.  A diverged HEAD is rejected.
Push(t) ==
    LET b == copyTips[t] IN
    /\ Open(t) /\ copy[t] = "pane"
    /\ remoteRefs[t].forge \subseteq b
    /\ ~(copyTips[t] \subseteq remoteRefs[t].track)
    /\ remoteRefs' = [remoteRefs EXCEPT ![t] = [forge |-> b, track |-> b,
                                                branch |-> b]]
    /\ CUnchanged({"remoteRefs"})

\* The worker's pane exits.  pane-exit-return: the pane ran treehouse get,
\* so its exit returns the slot, resetting it to the base.
PaneExit(t) ==
    /\ copy[t] = "pane"
    /\ IF Variant = "pane-exit-return"
       THEN /\ Removed(Inside(t), t, "sweep")
            /\ CUnchanged({"copy", "copyTips", "nest", "remoteRefs"})
       ELSE /\ copy' = [copy EXCEPT ![t] = "idle"]
            /\ CUnchanged({"copy"})

---------------------------------------------------------------------------
(* Firstmate's discards and spawns: no fairness.                           *)

\* A copy may go once no pane runs in it or in a copy inside it.
Reclaimable(t) == copy[t] = "idle" /\ \A v \in Inside(t) : copy[v] # "pane"

\* The proof a past mistake used instead of holding first: HEAD reachable
\* from a remote-tracking ref.  Both refuse a copy with another inside it.
TrustsRemote(by) ==
    \/ Variant = "remote-is-custody" /\ by = "sweep"
    \/ Variant = "origin-is-local" /\ by = "teardown"

\* fm-custody.sh hold, a reclaimer's first step: create-only refs for the
\* commits it is about to remove.
Hold(t, by) ==
    CASE Variant = "return-drops-nested" -> copyTips[t]
      \* wrong-dir-proof: the landed proof reads the caller's checkout, which
      \* is at the base, so it passes and nothing is held.
      [] Variant = "wrong-dir-proof" /\ by = "teardown" -> {}
      [] OTHER -> TipsOf(Inside(t))

\* Teardown (attended, bin/fm-teardown.sh) or the copy sweep (unattended,
\* bin/fm-copy-sweep.sh): hold, then remove; the task stays open.
\* remove-before-hold reverses the order, which only Crash can tell apart.
Reclaim(t, by) ==
    /\ Reclaimable(t)
    /\ IF TrustsRemote(by)
       THEN /\ Inside(t) = {t}
            /\ copyTips[t] \subseteq baseReach \cup Tracked
            /\ custody' = custody
       ELSE custody' = custody \cup Hold(t, by)
    /\ Removed(Inside(t), t, by)
    /\ CUnchanged({"custody", "copy", "copyTips", "nest", "remoteRefs"})

\* The reclaimer dies after its first step.  A rerun is one more Reclaim.
Crash(t, by) ==
    /\ Reclaimable(t)
    /\ IF Variant = "remove-before-hold"
       THEN /\ Removed(Inside(t), t, by)
            /\ CUnchanged({"copy", "copyTips", "nest", "remoteRefs"})
       ELSE /\ custody' = custody \cup Hold(t, by)
            /\ CUnchanged({"custody"})

\* fm-spawn.sh gives t a fresh pool slot (from = "fresh"), possibly a copy
\* registered in parent's slot clone, or moves the idle slot of task from.
\* A moved slot is held, then reset to the base; spawn-hard-reset resets it
\* without the hold.
SpawnMove(t, from, parent) ==
    /\ Open(t) /\ copy[t] = "none"
    /\ IF from = "fresh"
       THEN /\ IF parent = "none" THEN TRUE
               ELSE parent # t /\ copy[parent] # "none" /\ nest[parent] = "none"
            /\ copy' = [copy EXCEPT ![t] = "pane"]
            /\ nest' = [nest EXCEPT ![t] = parent]
            /\ CUnchanged({"copy", "nest"})
       ELSE /\ parent = "none" /\ from # t
            /\ copy[from] = "idle" /\ Inside(from) = {from}
            /\ nest[from] = "none"
            /\ custody' = IF Variant = "spawn-hard-reset" THEN custody
                          ELSE custody \cup copyTips[from]
            /\ copy' = [copy EXCEPT ![from] = "none", ![t] = "pane"]
            /\ copyTips' = [copyTips EXCEPT ![from] = {}]
            /\ CUnchanged({"custody", "copy", "copyTips"})

\* fleet-sync's gone-branch prune: deletes a local branch whose upstream
\* is gone and which no worktree holds.  Trunk deleted it at 350acf574;
\* only remote-is-custody enables it.
PruneGone(t) ==
    /\ Variant = "remote-is-custody"
    /\ remoteRefs[t].branch # {} /\ remoteRefs[t].track = {}
    /\ copy[t] = "none"
    /\ remoteRefs' = [remoteRefs EXCEPT ![t].branch = {}]
    /\ CUnchanged({"remoteRefs"})

\* The backlog row is written done.  content-closes: teardown counts a
\* pushed branch or content already in the default branch as landed.
Close(t) ==
    /\ Open(t)
    /\ \/ t \in mergeSeen
       \/ /\ Variant = "content-closes"
          /\ \E c \in Commits : made[c] = t
          /\ copyTips[t] \cup remoteRefs[t].branch
                 \subseteq baseReach \cup remoteRefs[t].track
    /\ rowDone' = rowDone \cup {t}
    /\ CUnchanged({"rowDone"})

---------------------------------------------------------------------------
(* The forge: no fairness.                                                 *)

\* The forge merges t's branch (any merge method) and reports the merge;
\* the clone's base is untouched.
ForgeMerge(t) ==
    /\ Open(t) /\ t \notin mergeSeen /\ Origin(t) # {}
    /\ mergeSeen' = mergeSeen \cup {t}
    /\ merged' = [merged EXCEPT ![t] = Origin(t)]
    /\ CUnchanged({"mergeSeen", "merged"})

\* An ancestry-preserving merge reaches the clone's default branch: fetch
\* and fast-forward to what the forge merged, not to later pushes.
SyncBase(t) ==
    /\ t \in mergeSeen /\ merged[t] \ baseReach # {}
    /\ baseReach' = baseReach \cup merged[t]
    /\ CUnchanged({"baseReach"})

\* The forge deletes t's branch: after a merge, a close, or by hand.
ForgeDeleteBranch(t) ==
    /\ Variant # "origin-is-local" /\ remoteRefs[t].forge # {}
    /\ remoteRefs' = [remoteRefs EXCEPT ![t].forge = {}]
    /\ CUnchanged({"remoteRefs"})

\* git fetch --prune origin: each remote-tracking ref becomes what origin has.
FetchPrune ==
    /\ \E t \in Tasks : remoteRefs[t].track # Origin(t)
    /\ remoteRefs' = [t \in Tasks |-> [remoteRefs[t] EXCEPT !.track = Origin(t)]]
    /\ CUnchanged({"remoteRefs"})

---------------------------------------------------------------------------
(* The captain: no fairness.  A drop closes the task and gives up its      *)
(* commits.                                                                *)

CaptainDrop(t) ==
    /\ Open(t)
    /\ dropped' = dropped \cup {t}
    /\ rowDone' = rowDone \cup {t}
    /\ CUnchanged({"dropped", "rowDone"})

---------------------------------------------------------------------------

\* In lifecycle order, so a path TLC prints takes the earlier action when two
\* orders reach the same state.
CustodyNext ==
    \/ \E t \in Tasks :
        \/ \E from \in {"fresh"} \cup Tasks, parent \in {"none"} \cup Tasks :
               SpawnMove(t, from, parent)
        \/ \E c \in Commits : Commit(t, c)
        \/ Push(t)
        \/ PaneExit(t)
        \/ \E by \in Reclaimers : Reclaim(t, by) \/ Crash(t, by)
        \/ ForgeDeleteBranch(t)
        \/ ForgeMerge(t)
        \/ SyncBase(t)
        \/ Close(t)
        \/ CaptainDrop(t)
    \/ FetchPrune
    \/ \E t \in Tasks : PruneGone(t)

\* Safety only: no custody property needs an actor to move.
CustodySpec == CustodyInit /\ [][CustodyNext]_vars

\* Tasks are interchangeable, and so are commits: TLC checks one state of
\* each set that differs only in their names.  Sound for safety only.
CustodySymmetry == Permutations(Tasks) \cup Permutations(Commits)

---------------------------------------------------------------------------
(* Properties.  Each liveness property is written []<>Q, "from every       *)
(* point Q comes", which is P ~> Q when P is TRUE or ~Q.  TLC checks       *)
(* []<>Q without building a tableau, which more than halves the run.       *)

\* Liveness: every task, dispatched at Init (spawned or refused for
\* capacity), ends closed or in a hail that reached the captain, out of band
\* in its window or through Main.  The promise re-arms after every answer,
\* so a task that loops after an answer must hail again.
TerminalOrHail ==
    \A t \in Tasks : []<>(Phase(t) = "closed" \/ Hailed(t))

Overdue(t) == task[t].quiet

\* Liveness: only a ping, a status line, or an action on the task ends an
\* overdue task's silence, so no task stays silent past its window forever
\* (Overdue(t) ~> ~Overdue(t)).
EveryOverdueIsPinged == \A t \in Tasks : []<>~Overdue(t)

\* The round cap holds, and grading always ends.
ReviewConverges ==
    /\ [](\A t \in Tasks : task[t].round <= RoundCap)
    /\ \A t \in Tasks : []<>(Phase(t) # "grading")
    \* A new reject at the cap always files a captain hold; the saturated count cannot show it.
    /\ [][\A t \in Tasks :
             (task'[t].verdict = "reject" /\ task[t].verdict # "reject"
              /\ task'[t].round >= RoundCap) => task'[t].hold = "captain"]_vars

\* Safety: grading can always move on without firstmate, and no firstmate
\* step moves a task out of grading or fixing.
FirstmateOffReviewPath ==
    /\ [](\A t \in Tasks : Phase(t) = "grading" =>
                             ENABLED (\E v \in Verdicts : Grade(t, v)))
    /\ [][\A t \in Tasks :
             FirstmateStep(t) /\ Phase(t) \in {"grading", "fixing"} =>
                 (Phase(t))' = Phase(t)]_vars

\* Safety: every commit a worker made stays reachable from some ref in the
\* clone (the base, a custody ref, a live copy's HEAD, a local branch or a
\* remote-tracking ref), unless the captain dropped its task.  The forge is
\* not the clone: it deletes branches on its own.
Kept ==
    baseReach \cup custody
        \cup UNION {copyTips[t] \cup remoteRefs[t].track \cup remoteRefs[t].branch :
                     t \in Tasks}

NoLostCommit ==
    \A c \in Commits : made[c] # "none" => c \in Kept \/ made[c] \in dropped

\* The same, counting only the base, custody refs and live copy tips.  The
\* target needs no local branch or remote-tracking ref to keep a commit.
NoLostCommitStrict ==
    \A c \in Commits :
        made[c] # "none" =>
            \/ c \in baseReach \cup custody \cup UNION {copyTips[t] : t \in Tasks}
            \/ made[c] \in dropped

\* Safety: a backlog row is done only after the forge reported the task's
\* merge or the captain dropped it.
ClosedImpliesMerged == \A t \in rowDone : t \in mergeSeen \/ t \in dropped

\* Safety: no hail window delivers to the captain twice.
NotifyOncePerWindow == \A t \in Tasks : task[t].sent <= 1

TypeOK ==
    /\ lock \in {"free", "dead"}
    /\ host \in {"up", "down", "recovering", "recovered"}
    /\ ackCur \in BOOLEAN
    /\ \A t \in Tasks :
        LET r == task[t] IN
        /\ r.verdict \in {"none"} \cup Verdicts
        /\ r.round \in 0..(RoundCap + 1)
        /\ r.hold \in {"none", "captain"}
        /\ r.report \in {"none", "reject"}
        /\ r.row \in Phases
        /\ r.misses \in 0..K
        /\ r.entries \in 0..(C + 1)
        /\ r.claimed \in BOOLEAN
        /\ r.failures \in 0..MaxChannelFails
        /\ r.sent \in 0..2

CustodyTypeOK ==
    /\ made \in [Commits -> {"none"} \cup Tasks]
    /\ copy \in [Tasks -> {"none", "pane", "idle"}]
    /\ nest \in [Tasks -> {"none"} \cup Tasks]
    /\ copyTips \in [Tasks -> SUBSET Commits]
    /\ custody \subseteq Commits /\ baseReach \subseteq Commits
    /\ remoteRefs \in [Tasks -> [forge : SUBSET Commits, track : SUBSET Commits,
                                 branch : SUBSET Commits]]
    /\ merged \in [Tasks -> SUBSET Commits]
    /\ mergeSeen \subseteq Tasks /\ rowDone \subseteq Tasks
    /\ dropped \subseteq Tasks

---------------------------------------------------------------------------
(***************************************************************************)
(* The merge gate.  GateSpec is a third spec over pr; Spec, CustodySpec    *)
(* and GateSpec each keep the others' variables fixed.  The base branch    *)
(* serves every task, so GateSpec checks two tasks: one task's merge moves *)
(* the tip the other lands on.                                             *)
(*                                                                         *)
(* Promise: a pull request merges only on an accept verdict pinned to the  *)
(* contract, from a grader of another model family, naming the head that   *)
(* lands, with the required checks green on that head and run on the tree  *)
(* that lands, and with no open captain hold; a merge is reported only     *)
(* once the forge shows it; and a refusal is not asked again until its     *)
(* head, its base tip or its rule changes.                                 *)
(* Harm when broken: untested or unreviewed code lands on the base branch, *)
(* the captain hears of a merge that never happened, or one refusal is     *)
(* asked again repeatedly, on a timer, and drowns the deny log.            *)
(*                                                                         *)
(* Every actor here is unfair, and every property is safety.               *)
(***************************************************************************)

NoCall == [on |-> FALSE, head |-> TRUE, tip |-> TRUE, armed |-> FALSE]
NoDeny == [rule |-> "none", again |-> FALSE]

(* One pull request, as the merge gate and the forge see it.  Each fact is *)
(* kept relative to the live head and the live base tip, so heads and tips *)
(* need no numbers and no bound.                                           *)
PRRow ==
    [ci       |-> "none",   \* the required checks' green run on this head,
                            \* built on "tip" (the live base tip), "old" (an
                            \* older tip) or "train" (a stacked branch);
                            \* "none" while pending or red
     tree     |-> FALSE,    \* that run tested exactly the tree that lands,
                            \* the live head merged into the live tip
     verdict  |-> "none",   \* the verdict file: "none", "accept", or an
                            \* accept that is "unpinned" (graded against
                            \* another contract) or "same-family" (graded by
                            \* the builder's model family); a reject is a
                            \* grader that never accepts, so it is "none"
     vhead    |-> FALSE,    \* the verdict names this head
     hold     |-> FALSE,    \* an open captain hold
     call     |-> NoCall,   \* on: the gate passed and its forge call is out;
                            \* head, tip: still the ones the gate read;
                            \* armed: the forge took the call to merge later
     denied   |-> NoDeny,   \* the last refusal's rule while its head and
                            \* tip are live; again: a ghost, it repeated the
                            \* refusal before it
     merged   |-> FALSE,    \* the forge shows the pull request merged
     reported |-> FALSE]    \* firstmate recorded the merge

GateStart == pr = [t \in Tasks |-> PRRow]

SetPR(t, r) == pr' = [pr EXCEPT ![t] = r] /\ UNCHANGED <<task, supervisor, cvars>>

\* The live tip moved: what was built on it is now built on an older tip.  The
\* run still tests the landing tree only when eq, as for an empty base commit
\* or, for a stacked train run, when its predecessor is what landed.
Moved(r, eq) ==
    IF r.merged THEN r
    ELSE [r EXCEPT !.ci = IF @ = "tip" THEN "old" ELSE @,
                   !.tree = r.ci # "none" /\ eq /\ (r.ci = "train" \/ r.tree),
                   !.call = IF @.on THEN [@ EXCEPT !.tip = FALSE] ELSE @,
                   !.denied = NoDeny]

\* Another merge or a direct push moves the base branch.
BaseAdvance ==
    \E s \in SUBSET Tasks :
        pr' = [t \in Tasks |-> Moved(pr[t], t \in s)] /\ UNCHANGED <<task, supervisor, cvars>>

\* The worker pushes a new head, with no checks and no verdict yet.
GatePush(t) ==
    LET r == pr[t] IN
    /\ ~r.merged
    /\ SetPR(t, [r EXCEPT !.ci = "none", !.tree = FALSE, !.vhead = FALSE,
                          !.call = IF @.on THEN [@ EXCEPT !.head = FALSE]
                                   ELSE @,
                          !.denied = NoDeny])

\* The required checks finish green on the head merged into the live tip,
\* or, for a stacked pull request, into its train branch.  A run's result
\* never changes; a red run leaves "none".
CIReport(t, b, eq) ==
    LET r == pr[t] IN
    /\ ~r.merged /\ r.ci = "none"
    /\ SetPR(t, [r EXCEPT !.ci = b, !.tree = b = "tip" \/ eq])

\* fm-grade.sh writes the head's verdict, again after an amend unpins it; the
\* writer may have graded against another contract or with the builder's
\* family, so the gate checks.
GradeHead(t, v) ==
    LET r == pr[t] IN
    /\ ~r.merged /\ (~r.vhead \/ r.verdict = "unpinned")
    /\ SetPR(t, [r EXCEPT !.verdict = v, !.vhead = TRUE])

\* fm-captain-hold.sh files or clears a hold.  Hold records wait on the lock
\* the gate holds from its read through the forge call; away-toctou takes no
\* such lock, and the gate drops it once the forge only arms the merge.
Locked(r) == r.call.on /\ ~r.call.armed /\ Variant # "away-toctou"

GateHold(t, h) ==
    LET r == pr[t] IN
    /\ ~r.merged /\ ~Locked(r) /\ r.hold # h
    /\ SetPR(t, [r EXCEPT !.hold = h])

Accepted(r) == r.verdict \in {"accept", "unpinned", "same-family"}
Pinned(r) == r.verdict # "unpinned"
OtherFamily(r) == r.verdict # "same-family"

\* The captain answers a hold with amend: the hold clears and the contract
\* is re-pinned on the same head, so an accept graded before it no longer
\* matches the contract, and the grader may grade that head again without a
\* push.  The answer is a hold record, so it waits on the lock.
Amend(t) ==
    LET r == pr[t] IN
    /\ ~r.merged /\ ~Locked(r) /\ r.hold
    /\ SetPR(t, [r EXCEPT !.hold = FALSE,
                          !.verdict = IF Accepted(r) THEN "unpinned" ELSE @])

\* The checks ran on exactly the tree that lands: the live head merged into
\* the live tip.
TestedTree(r) == r.tree

\* The gate's rules, in the order it reports the first that fails.
GateRules == <<"hold", "accept", "contract", "family", "head", "ci-green",
               "landing-tree">>

\* no-base-tip takes any run on the base branch, whichever tip it was;
\* train-tree takes a stacked head's train run, because the head contains
\* the tip; verdict-other-head reads the recorded head's verdict.
Fails(r, rule) ==
    CASE rule = "hold" -> r.hold
      [] rule = "accept" -> ~Accepted(r)
      [] rule = "contract" -> ~Pinned(r)
      [] rule = "family" -> ~OtherFamily(r)
      [] rule = "head" -> ~r.vhead /\ Variant # "verdict-other-head"
      [] rule = "ci-green" -> r.ci = "none"
      [] rule = "landing-tree" ->
           CASE Variant = "no-base-tip" -> r.ci = "train"
             [] Variant = "train-tree" -> r.ci = "old"
             [] OTHER -> ~TestedTree(r)
      [] OTHER -> FALSE

RECURSIVE FirstFailing(_, _)
FirstFailing(r, rules) ==
    IF rules = <<>> THEN "none"
    ELSE IF Fails(r, Head(rules)) THEN Head(rules)
    ELSE FirstFailing(r, Tail(rules))

\* The caller asks again only when the last refusal's head or tip moved or
\* its rule no longer fails.  timer-retry asks on a timer regardless.
Asks(r) == Variant = "timer-retry" \/ ~Fails(r, r.denied.rule)

\* The gate reads every fact live and, when none fails, makes the forge
\* call; unproved-outcome records the merge when the call returns success.
\* A refusal writes one deny row keyed on head, tip and rule.
MergeGate(t) ==
    LET r == pr[t]
        rule == FirstFailing(r, GateRules)
    IN /\ ~r.merged /\ ~r.call.on /\ Asks(r)
       /\ SetPR(t, IF rule = "none"
                   THEN [r EXCEPT !.call = [on |-> TRUE, head |-> TRUE,
                                            tip |-> TRUE, armed |-> FALSE],
                                  !.denied = NoDeny,
                                  !.reported = Variant = "unproved-outcome"]
                   ELSE [r EXCEPT !.denied =
                           [rule |-> rule, again |-> r.denied.rule = rule]])

\* The final read and the forge's merge.  The forge lands only the head the
\* gate read (--match-head-commit), and the gate re-reads the tip just
\* before the call; a moved head or tip refuses the call, and the gate runs
\* again.  verdict-other-head pins no head; no-final-reread does not re-read
\* the tip; auto-armed re-reads it when the forge arms the merge, then drops
\* the lock and lands later with no read.  A merge makes a new tip and is reported once
\* the forge shows it; the merged row keeps no other fact.
Merged == [PRRow EXCEPT !.merged = TRUE, !.reported = TRUE]

ForgeApply(t) ==
    LET r == pr[t]
        headLive == r.call.head \/ Variant = "verdict-other-head"
        tipLive == r.call.tip \/ TestedTree(r) \/ Variant = "no-final-reread" \/ r.call.armed
    IN /\ ~r.merged /\ r.call.on
       /\ IF headLive /\ tipLive
          THEN IF Variant = "auto-armed" /\ ~r.call.armed
               THEN SetPR(t, [r EXCEPT !.call.armed = TRUE])
               ELSE \E s \in SUBSET Tasks :
                    /\ pr' = [u \in Tasks |->
                                 IF u = t THEN Merged ELSE Moved(pr[u], u \in s)]
                    /\ UNCHANGED <<task, supervisor, cvars>>
          ELSE SetPR(t, [r EXCEPT !.call = NoCall])

GateNext ==
    \/ BaseAdvance
    \/ \E t \in Tasks :
        \/ GatePush(t)
        \/ \E b \in {"tip", "train"}, e \in BOOLEAN : CIReport(t, b, e)
        \/ \E v \in {"accept", "unpinned", "same-family"} : GradeHead(t, v)
        \/ \E h \in BOOLEAN : GateHold(t, h)
        \/ Amend(t)
        \/ MergeGate(t) \/ ForgeApply(t)

\* The two tasks are interchangeable, so TLC checks one of each mirror pair.
TaskSymmetry == Permutations(Tasks)

\* The gate never reads task, supervisor or custody state, so they stay fixed.
GateSpec ==
    GateStart /\ task = <<>> /\ SupervisorStart /\ CustodyStart /\ [][GateNext]_vars

---------------------------------------------------------------------------
(* The merge gate's properties.                                            *)

\* What must hold of the head and tree the forge lands, read in the state
\* just before it lands them.
SafeToLand(r) ==
    /\ Accepted(r) /\ Pinned(r) /\ OtherFamily(r)
    /\ r.vhead
    /\ r.ci # "none"
    /\ TestedTree(r)
    /\ ~r.hold

\* Safety: every merge lands a head and tree that are safe to land.
MergeSafe ==
    [][\A t \in Tasks :
           ~pr[t].merged /\ pr'[t].merged => SafeToLand(pr[t])]_vars

\* Safety: firstmate reports a merge only once the forge shows it.
ReportedImpliesMerged == \A t \in Tasks : pr[t].reported => pr[t].merged

\* Safety: no refusal repeats the one before it on the same head, tip and
\* rule.
NoRepeatDeny == \A t \in Tasks : ~pr[t].denied.again

GateTypeOK ==
    \A t \in Tasks :
        LET r == pr[t] IN
        /\ r.ci \in {"none", "tip", "old", "train"}
        /\ r.verdict \in {"none", "accept", "unpinned", "same-family"}
        /\ r.denied.rule \in
               {"none"} \cup {GateRules[i] : i \in 1..Len(GateRules)}
        /\ {r.vhead, r.hold, r.tree, r.call.on, r.call.head, r.call.tip, r.call.armed,
            r.denied.again,
            r.merged, r.reported} \subseteq BOOLEAN
=============================================================================
