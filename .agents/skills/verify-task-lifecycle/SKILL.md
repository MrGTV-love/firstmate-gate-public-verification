---
name: verify-task-lifecycle
description: Model-check the target task lifecycle, commit custody, and merge gate with TLA+. Load before changing how a task's phase is derived (bin/fm-crew-state.sh), how the open-loops clock pings or hails the captain (bin/fm_open_loops.py), where that clock runs or how a hail is delivered to the captain, how a captain answer resets a task (bin/fm-captain-hold.sh), how a grading verdict moves a task, or what bin/fm-pr-merge.sh or bin/fm-merge-local.sh check before a merge; before changing any path that removes a task copy, resets or returns a pool slot, deletes a branch or ref, or closes a backlog row; and when an assigned task went silent, never reached the captain, lost a worker's commit, or merged on evidence that did not cover what landed.
user-invocable: false
disable-model-invocation: false
metadata:
  internal: true
---

# Verify the task lifecycle

This skill checks the target design of the task lifecycle, commit custody, and the merge gate with the TLC model checker.
The lifecycle (`Spec`, `TaskLifecycle.cfg`) has one phase derived from records the code already keeps, one clock in the task's open-loops row that pings every missed window and hails the captain when a bounded counter runs out, one grader loop with no firstmate step in it, and one OS-scheduled keeper that runs the clock and delivers every hail out of band.
Main has no fairness: it may wait at a prompt or stay dead forever, and no property waits on it.
A second spec in the same module, `CustodySpec` (`TaskCustody.cfg`), checks what keeps a worker's commits: every discard holds them in a custody ref first, and only a merge observation or a captain drop closes a task.
A third spec in the same module, `GateSpec` (`MergeGate.cfg`), checks the merge gate: it checks every fact a merge needs on the live head and base tip, re-reads both just before the forge call, and reports a merge only once the forge shows it.
It is the design, not the code: an action is in code only where its coverage-table status names the commit it was confirmed at.
The same check fails on thirty variants, each a real past mistake or, in two cases, a control, so a pass means the design rules each of them out.

Each property holds over every interleaving within the bounds below.

- **`TerminalOrHail` (liveness):** every assigned task ends closed or in a captain hail that reached the captain, delivered out of band in its window or presented by Main, and after each captain answer it must reach one of those again.
  Harm when broken: a task the captain assigned never finishes and nobody tells them.
- **`EveryOverdueIsPinged` (liveness):** a task that went a whole window of its real phase with no status line, no action on it and no ping is eventually pinged or acted on.
  Harm when broken: a task goes silent with nobody looking at it.
- **`ReviewConverges`:** no task passes the review round cap, a new reject at the cap always files a captain hold, and grading always ends.
  Harm when broken: a review loops or stalls.
- **`FirstmateOffReviewPath` (safety):** grading can always move on without a firstmate step, and no firstmate step moves a task out of grading or fixing.
  Harm when broken: review waits on firstmate.
- **`NotifyOncePerWindow` (safety):** no hail window delivers to the captain twice.
  Harm when broken: the captain is paged again and again about one unchanged situation and learns to ignore the pages.
- **`NoLostCommit` (safety, `CustodySpec`):** every commit a worker made stays reachable from some ref in the clone (the base, a custody ref, a live copy's HEAD, a local branch or a remote-tracking ref), unless the captain dropped its task.
  The forge does not count, because it deletes branches on its own.
  The target also passes `NoLostCommitStrict`, which counts only the base, custody refs and live copy tips; the variants are checked against `NoLostCommit`, so each trace runs on until no ref in the clone keeps the commit.
  Harm when broken: finished work is gone and nobody chose to drop it.
- **`ClosedImpliesMerged` (safety, `CustodySpec`):** a backlog row is done only after the forge reported the task's merge or the captain dropped it.
  Harm when broken: unmerged work reads as finished and leaves the queue.

The merge gate's properties are all safety:

- **`MergeSafe`:** every merge lands with an accept verdict pinned to the contract, from a grader of another model family, naming the head that lands, with the required checks green on that head and run on the tree that lands, and with no open captain hold.
  Harm when broken: untested or unreviewed code lands on the base branch.
- **`ReportedImpliesMerged`:** firstmate records a merge only once the forge shows it merged.
  Harm when broken: the captain hears of a merge that never happened, and the task closes on it.
- **`NoRepeatDeny`:** no refusal repeats the one before it on the same head, base tip and rule.
  Harm when broken: one refusal is asked again repeatedly, on a timer, and the deny log drowns the real ones.

## The design it checks

- The phase is derived on each read, first match wins: `closed`, `waiting-captain`, `waiting-firstmate`, `waiting-external`, `landing`, `fixing`, `grading`, `running`, `queued`.
  A dead endpoint outranks a declared pause.
- The clock refreshes the task's row from the derived phase.
  A phase change starts a fresh window, resets `misses` and counts one entry.
  A missed window pings once and counts one miss.
  `K` misses or `C` entries file a captain hold, and in `waiting-captain` a missed window re-pings without escalating.
  A pause's first window is capped at MaxWait.
  Worker status lines are evidence in the ping, never a reset.
  The clock never stops, kills or relaunches anything.
- A captain answer clears the hold and resets both counters.
  `drop` closes the task, `amend` re-pins the contract and restarts the rounds, `retry` allows one more fix round, and `resume` changes no record.
  An answer starts a fresh window.
- `fm-grade.sh` writes the verdict and sends a reject's report to the worker itself.
  The reject that reaches `RoundCap` hails the captain instead.
  The grader does not grade while the round-cap hold is open.
- One OS-scheduled keeper tick per home refreshes every task's row and then delivers every open captain hold to the configured channels, under one lock.
  A tick that dies leaves its lock to the next tick, which reclaims a dead owner's lock.
  Each hail window gets at most one delivery: the tick writes the row's `notified` receipt before the channel call and releases it only when the channel refuses, so a delivery that may have landed is never sent again in its window, and a refused one is retried on the next tick.
  A `waiting-captain` re-ping opens a fresh window.
- Main's drain may present a hold sooner, but nothing waits on it.
- Custody: every discard (a teardown or copy-sweep reclaim, and spawn moving an idle pool slot) first holds the commits it would remove in `refs/fm/custody/*`, including those of copies registered in the slot's clone, then removes the copy whether or not the work landed.
  Reclaiming never closes a task.
  A pane's exit leaves its copy in place, the gone-branch prune is deleted, and only a merge observation or a captain drop writes the backlog row done.
  A reclaimer that dies after holding leaves a held copy that a rerun removes.

## The merge gate it checks

- Every fact is read live and kept relative to the live head and the live base tip: a push leaves the new head with no checks and no verdict, and a base advance turns a run on the old tip into a run on an older tip.
- The gate refuses on the first failing rule, in order: an open hold, no accept verdict, a verdict pinned to another contract, a verdict from the builder's family, a verdict naming another head, no green run of the required checks, and a run on another tree than the one that lands (the live head merged into the live tip).
- A refusal is keyed on head, base tip and rule, and the caller asks again only when the head or tip moved or the refused rule no longer fails.
- On a pass the gate holds a lock from its read through the forge call, and hold records wait on it.
  Just before the call it re-reads the base tip, and the call pins the head (`--match-head-commit`), so a moved head or tip refuses the call and the gate runs again.
  The merge is synchronous, never an armed auto-merge.
- A merge makes a new base tip for every other task, and firstmate reports it only from the forge's merged state.

## What the model covers

| Model action | Target code | Status |
| --- | --- | --- |
| `PhaseOf` | the phase table in `bin/fm-crew-state.sh` | target, not yet in code |
| `Swept`, with `Refresh`, `Deadline` and `Filed` | the clock fields of the task's `open-loops.json` row, refreshed by `bin/fm_open_loops.py`; one `check: deadline` wake per missed window; holds filed through `bin/fm-captain-hold.sh` | target, not yet in code |
| `KeeperRun` | `bin/fm-keeper.sh`: one OS-scheduled tick per home (launchd `StartInterval` or a systemd user timer) runs the refresh and then the deliveries under one lock (plan D3) | target, not yet in code |
| `KeeperCrash` | a tick that dies holding the lock; the next tick reclaims a dead owner's lock (`fm_lock_try_acquire`) | target, not yet in code |
| `Notified` | the keeper's delivery of each open captain hold and each `waiting-captain` re-ping to the Slack DM or a `command:` channel, with the row's `notified` receipt written before the call (plan D4) | target, not yet in code |
| `Tick` | time passing against the row's `due` | target, not yet in code |
| `Report`, `Pause`, `Finish`, `Die` | worker status lines and endpoint death, read by the clock as evidence only | target, not yet in code |
| `Spawn`, `Relaunch`, `ObtainEvidence` | firstmate's decisions: `bin/fm-spawn.sh` after a capacity refusal, `bin/fm-control.sh <id> relaunch`, and obtaining the evidence a blocked verdict names | target, not yet in code |
| `Grade` | `bin/fm-grade.sh` writing `state/<id>.verdict.json` and sending a reject's report | target, not yet in code |
| `Merge` | the merge observation that closes a ship: `GateSpec`'s `ForgeApply` is the merge it observes | target, not yet in code |
| `Answer` | `bin/fm-captain-hold.sh` recording an answer's outcome: drop, amend, retry or resume | target, not yet in code |
| `Drain` | `bin/fm-wake-drain.sh` presenting an open captain hold, with no fairness | target, not yet in code |
| `Hold`, inside `Reclaim`, `Crash` and `SpawnMove` | `fm-custody.sh hold` writing create-only refs under `refs/fm/custody/` | target, not yet in code |
| `Reclaim` | teardown (`bin/fm-teardown.sh`, which also deletes the task branch) and the copy sweep (`bin/fm-copy-sweep.sh`, which keeps it), each holding before removing | target, not yet in code |
| `Crash` | a reclaimer dying after its first step | target, not yet in code |
| `SpawnMove` | `bin/fm-spawn.sh` taking a fresh pool slot, a copy registered in another slot's clone, or an idle slot it holds and resets | target, not yet in code |
| `PaneExit` | a worker's pane exiting, which leaves the copy once spawn acquires it outside the pane | target, not yet in code |
| `Commit`, `Push` | a worker committing on the copy's HEAD and pushing its task branch | target, not yet in code |
| `ForgeMerge`, `ForgeDeleteBranch` | the forge merging a task branch and reporting it, and deleting a branch | target, not yet in code |
| `SyncBase` | the clone fetching and fast-forwarding its default branch to the commits the forge merged; a squash merge never takes this step | target, not yet in code |
| `FetchPrune` | `git fetch --prune origin` in the clone | target, not yet in code |
| `PruneGone` | none: fleet-sync's gone-branch prune is deleted, and only `remote-is-custody` enables the action | in code: `bin/fm-fleet-sync.sh` has no gone-branch prune since 350acf574 |
| `Close` | the backlog row written done on a merge observation | target, not yet in code |
| `CaptainDrop` | the captain's drop, which closes the task and gives up its commits | target, not yet in code |
| `MergeGate`, with `FirstFailing` and `Asks` | one merge gate for `bin/fm-pr-merge.sh` and `bin/fm-merge-local.sh`, its deny rows keyed on head, base tip and rule, and a caller that retries by key | target, not yet in code |
| `ForgeApply` | the final re-read of head and base tip, the synchronous `gh pr merge --match-head-commit`, and the read-back of the forge's merged state | target, not yet in code |
| `GradeHead` | `bin/fm-grade.sh` writing a head's verdict, again after an amend unpins it, with its contract pin and grader family | target, not yet in code |
| `CIReport` | the required checks finishing green, on the head merged into the base tip or into a train branch | target, not yet in code |
| `GatePush`, `BaseAdvance`, `GateHold`, `Amend` | a new head, a new base tip from any merge or push, and `bin/fm-captain-hold.sh` filing or clearing a hold, or recording an amend answer that re-pins the contract, under the merge lock | target, not yet in code |

A status that names a commit was last confirmed against the code at that commit.
When a change implements an action, replace that row's status with the code lines and the commit they were last confirmed at.

## Past mistakes it fails on

Each variant sets `Variant` to one mistake, and `check.sh --all` confirms that each violates exactly the properties on its `Violates:` line.

| Config | Mistake | Violates |
| --- | --- | --- |
| `variants/dead-endpoint.cfg` | The clock skips a dead endpoint whose worker paused, as `silent_report` and `recorded_stop` in `bin/fm_open_loops.py` do today. | `EveryOverdueIsPinged`, `TerminalOrHail`, `ReviewConverges` |
| `variants/pause-outranks-death.cfg` | A declared wait matches before the dead-endpoint row, and the clock trusts the pause's unbounded until. | `EveryOverdueIsPinged`, `TerminalOrHail`, `ReviewConverges` |
| `variants/no-round-cap.cfg` | No review round cap, as `bin/fm-pr-auto-review.py` has by the owner's 2026-12-06 ruling: past its failed-head count it keeps reading and only informs Main. | `ReviewConverges` |
| `variants/hail-once.cfg` | The clock hails only when entries equals `C`, and an answer keeps entries. | `TerminalOrHail` |
| `variants/status-resets-due.cfg` | Any worker status line re-arms due, so chatter keeps a looping worker looking alive. | `TerminalOrHail`, `ReviewConverges` |
| `variants/firstmate-relay.cfg` | A reject reaches the worker only through a firstmate relay, as a post-PR review FAIL does today. | `FirstmateOffReviewPath` |
| `variants/hail-needs-drain.cfg` | Main waits at a prompt, hail filed, never delivered: a hold reaches the captain only through Main's drain, as today (upstream #8992). | `TerminalOrHail` |
| `variants/clock-in-watcher.cfg` | The clock sweeps only while the watcher lives, as `open_loops_refresh_detached` in `bin/fm-watch.sh` does today, and only Main re-arms a dead watcher. | `EveryOverdueIsPinged`, `TerminalOrHail`, `ReviewConverges` |
| `variants/keeper-stuck-holder.cfg` | A tick dies holding the lock and no later tick reclaims it, as orphaned arms and claims blocked supervision before `f05b62848`, `8690c4117` and `b575497a9`. | `EveryOverdueIsPinged`, `TerminalOrHail`, `ReviewConverges` |
| `variants/keeper-in-session-group.cfg` | The keeper dies with the session's process group, as the supervision host's successor watcher did before `3c58ec8e0`. | `EveryOverdueIsPinged`, `TerminalOrHail`, `ReviewConverges` |
| `variants/presented-suppresses-ping.cfg` | An unchanged overdue row is not pinged again once surfaced, as the `.open-loops-surfaced` digest did before the periodic resurface; a `waiting-captain` row never changes. | `EveryOverdueIsPinged` |
| `variants/ack-generation-livelock.cfg` | A watcher cycle that dies once restarts into recovery and publishes a recovery generation; Main's acknowledgement, weakly fair here only, retires it only if the generation it printed is still current, and a cycle that opens and closes meanwhile mints a new one, so the clock never returns, as before `c42cfe0f5`; with acknowledgements that stay current it holds. | `EveryOverdueIsPinged`, `TerminalOrHail`, `ReviewConverges` |
| `variants/notify-redelivery.cfg` | A delivery's receipt is written only after a confirmed send, so an unconfirmed delivery is sent again, as before `f5e89b9aa` and `c33b3f631`. | `NotifyOncePerWindow` |
| `variants/secondmate-busy-unbounded.cfg` | A control without the bound: a child task's busy pane exempts it from the parent's clock forever, where `secondmate_in_active_turn` bounds it by `busy_turn_over_age` (`ffd2c8992`, `a8dd08d29`). | `EveryOverdueIsPinged`, `TerminalOrHail`, `ReviewConverges` |
| `variants/remote-is-custody.cfg` | The copy sweep reclaims a copy whose HEAD is on a remote branch, and fleet-sync's gone-branch prune deletes a local branch whose upstream is gone. | `NoLostCommit` |
| `variants/spawn-hard-reset.cfg` | Spawn hard-resets an idle pool slot without holding its HEAD's commits, as before `5c91a7f38`. | `NoLostCommit` |
| `variants/pane-exit-return.cfg` | The pane runs `treehouse get`, so its exit returns and resets the slot. | `NoLostCommit` |
| `variants/return-drops-nested.cfg` | A reclaim holds the returned copy but not the copies registered in its slot's clone, as before `7897a7cda` and `94eecff3d`. | `NoLostCommit` |
| `variants/wrong-dir-proof.cfg` | Teardown's landed proof reads the caller's directory instead of the copy's, as before `46815da04`. | `NoLostCommit` |
| `variants/origin-is-local.cfg` | `origin` names the project's own clone, so a fetch mirrors the task branch and the "on a remote" proof passes. | `NoLostCommit` |
| `variants/content-closes.cfg` | Teardown closes the row when the branch is on a remote or its content is in the default branch, with no merge observation. | `ClosedImpliesMerged` |
| `variants/remove-before-hold.cfg` | A control, not a past mistake: a reclaimer removes before it holds, so a crash between the two loses the commits. | `NoLostCommit` |
| `variants/no-base-tip.cfg` | The gate takes green checks at the head whichever base tip they ran on, as before `28bb500b2` (#295). | `MergeSafe` |
| `variants/no-final-reread.cfg` | The gate does not re-read the base tip just before the forge call, the final read #295 added. | `MergeSafe` |
| `variants/train-tree.cfg` | The gate takes a stacked head's checks as tested because the head contains the tip, though they ran on its train branch, as before `6d8b823a3`. | `MergeSafe` |
| `variants/auto-armed.cfg` | The forge call arms auto-merge, which `6f3f86290` refuses: the gate drops its lock and the forge lands later with no final read. | `MergeSafe` |
| `variants/verdict-other-head.cfg` | The merge reads the recorded head's verdict and pins no head, as before `31f062d43` bound merges to the live head. | `MergeSafe` |
| `variants/away-toctou.cfg` | The gate reads merge authority without the lock hold records wait on, as before `76d44055d`. | `MergeSafe` |
| `variants/unproved-outcome.cfg` | Firstmate records the merge when the forge call returns success, as before `7ee0c192e` read back the real outcome. | `ReportedImpliesMerged` |
| `variants/timer-retry.cfg` | The caller asks the gate again whether or not anything changed, so past tasks were refused for the same head, base tip and rule repeatedly, on a timer. | `NoRepeatDeny` |

The `dead-endpoint.cfg` path for `EveryOverdueIsPinged` ends in its mistake: the worker pauses, its endpoint dies, and time passes with no ping.
A variant that strands a task in a phase also breaks `ReviewConverges` when that phase is `grading`, because a stalled grader's phase ends only through the clock; that is why every variant that stops the clock lists it.
`hail-needs-drain.cfg`'s `TerminalOrHail` path ends with the hold filed, `Drain` never taken, and the clock re-pinging in `waiting-captain` with no delivery.
In `presented-suppresses-ping.cfg` the first delivery still reaches the captain, so `TerminalOrHail` holds; only the re-ping is lost.
The secondmate variant has no target counterpart: in the design a child's task runs on the child home's own clock and keeper, exactly as the target task does.
The pause-before-death order alone only delays the ping, because the MaxWait cap still fires; it costs the ping only with an uncapped until.
A worker that dies after its `done:` derives to its review phase rather than `waiting-firstmate`, so a dead worker in `fixing` is pinged on the fixing budget.
The `remote-is-custody.cfg` path is the mistake end to end: a worker commits and pushes, its pane exits, the sweep reclaims the copy and keeps the branch, the forge deletes the branch, `git fetch --prune` drops the remote-tracking ref, the gone-branch prune deletes the local branch, and the commit is unreachable.
TLC labels a step with its action, so both reclaimers print as `Reclaim`; the sweep is the one that leaves the local branch.
The `wrong-dir-proof.cfg` fix was a false refusal, because the proof found nothing in the wrong directory; the model keeps the other outcome of the same mistake, a caller's checkout at the base proving unlanded work landed.
`content-closes.cfg`'s guard takes both closing proofs, a branch on a remote and content already in the default branch; its path uses the first, because the model's commits are distinct, so no sibling merge lands another task's content.
The `no-base-tip.cfg` path reads: CI is green at the head on the live tip, the base advances, the head is graded accept, and the gate passes and the forge merges a landing tree no check ran.
Read a gate path's verdict in the state before `ForgeApply`: the merged row keeps no other fact.
`no-final-reread.cfg` and `auto-armed.cfg` share their shortest path, a base advance between the gate and the forge; `auto-armed.cfg` also lets a hold land in that gap.

## Scope and bounds

`Spec`, checked by `TaskLifecycle.cfg`, has these bounds:

- Bounds: one task, `K=2`, `C=6`, `RoundCap=2` and `MaxChannelFails=1`, which is 21,645 distinct states.
- One task, not two, although the keeper and the channel serve every task: each step that touches more than one task treats every task alike.
  One keeper tick refreshes and delivers every row, so a tick with nothing to do for a task is a stutter step for it, and a dead lock or a dead host stops every task at once.
  Each delivery gets its own answer from the channel, and each task's failures are bounded while its own hold is open, so another task's deliveries change nothing for this one.
  `Drain` presents every open hold at once.
  So a two-task behavior seen from one task is a one-task behavior with the same weak fairness, and every property is per task.
  Add a second task when a step treats tasks differently, such as a tick that delivers only some holds or a channel that rate-limits.
  Two tasks are near the product of two copies, about 440 million states, so the check and its time budget are for one task; see Run it for a measured two-task run.
- Time is abstract: every window is one `Tick`, so the model proves that a ping comes, not when.
  The ping-time bound belongs to behaviour tests at production constants.
- Fairness: only `Tick` and `KeeperRun` are weakly fair, standing for time and the OS scheduler.
  Main, workers, graders, firstmate, the captain and the forge may stall forever, and a worker may die at any step.
  A variant's watcher or session may die and wait forever for Main to start it again.
- `Hailed` means a filed captain hold whose current window had a delivery that reached the captain, or that Main presented.
  A delivery that landed without a confirmation reached the captain, which is why the target never sends it again in its window.
- Channel failures are finite: at most `MaxChannelFails` refused or unconfirmed deliveries while one hold is open, counted again from zero once the hold clears.
  A channel that fails forever is out of scope, and the plan relies on session start warning when no channel is configured.
- Nothing reads `misses` or `entries` while a hold is open: the next refresh is to `waiting-captain`, which never hails, and the answer resets both.
  So filing a hold zeroes them, which merges rows that differ only there and changes no property; `hail-once`, whose answer keeps entries, keeps them.
- A keeper tick that dies before writing changes nothing, and the next tick reclaims its lock, so in the target `KeeperCrash` is a stutter step; only `keeper-stuck-holder` keeps the dead lock.
- A live worker's declared pause is announced, not silent, so `EveryOverdueIsPinged` never counts it overdue; the MaxWait ping that ends such a pause is checked through `TerminalOrHail`.
- Left out, because the model would treat each exactly like something it has: a `blocked:`, `needs-decision:` or `failed:` status (a `waiting-firstmate` source that only firstmate clears, like a dead endpoint), a pause whose until falls inside MaxWait (one more finite window), dated and `blocked-by` holds (the same `waiting-external` row), the fleet-ledger rows, and the budget numbers.

The merge gate:

- Bounds: two tasks, with any number of pushes and base advances, which is 54,946 distinct states once `MergeGate.cfg` folds each mirror pair of tasks into one (`SYMMETRY`, sound because every gate property is safety; without it, 109,561).
  Every fact is relative to the live head and tip, so neither needs a number or a bound.
- Three specs, one module: each holds empty or constant placeholders for the others' variables, so none grows another's state space.
  The placeholder still costs the lifecycle run some time: on a 12-core Linux VM it took a few percent more wall time and CPU than without the gate.
  The gate's environment over-approximates the lifecycle: heads are pushed and base tips advance at any time, holds are filed and cleared, an amend answer clears a hold and re-pins the contract on the same head, a head's checks report once, and the grader may grade an unmerged head once and again whenever its verdict is unpinned, as after an amend.
  So the gate's safety properties hold for every order of these events that the lifecycle allows.
- Every actor is unfair; the gate's properties are safety, so none needs fairness.
- Assumed, not checked: the final re-read and the forge's merge are one step.
  The window between them is the residual `28bb500b2` records; `--match-head-commit` closes it for the head, not the base tip.
- Assumed: a head's check run never changes; its verdict changes only when an amend unpins it and the grader grades that head again; and the contract changes only through a captain's amend answer (`Amend`), which needs an open hold and waits on the merge lock.
- Left out: a red run (the same as a pending one to the gate), a reject verdict (a grader that never accepts), local-only fast-forward landing, and waivers.

A pass covers this model at these bounds, not the shell scripts.

`CustodySpec` has its own bounds:

- Two tasks and three commits (`TaskCustody.cfg`), with the task rows left empty, because no custody action reads them.
  Two tasks are needed here: a slot moves between tasks, and one task's copy can be registered in another's slot.
  `SYMMETRY CustodySymmetry` checks one state per renaming of tasks and commits, which is sound for these safety properties; the target is 581,134 distinct states.
- A set of commits stands for a ref, so only an ancestry-preserving merge synced into the clone (`SyncBase`, from the commits the forge merged, not later pushes) reaches the base, and an empty set is a ref at the base or no ref at all.
- A worker commits on the copy's detached HEAD, as on a pool slot; its local branch moves only when it pushes.
  A push is a fast-forward: a HEAD that does not reach the forge branch cannot push, so no push joins two histories.
- Only safety is checked: no actor is fair, because nothing has to happen for a commit to stay kept.
- Left out: uncommitted changes and ignored files (a discard still refuses those), releasing custody refs, and removing a project.

## Run it

```sh
.agents/skills/verify-task-lifecycle/check.sh                             # all three targets: TaskLifecycle.cfg, TaskCustody.cfg and MergeGate.cfg
.agents/skills/verify-task-lifecycle/check.sh MergeGate.cfg               # one target: the merge gate
.agents/skills/verify-task-lifecycle/check.sh variants/dead-endpoint.cfg  # one past mistake
.agents/skills/verify-task-lifecycle/check.sh --all                       # all three targets and every variant
```

A config path is relative to this folder.
Exit 0 means every property holds.
On a violation, `check.sh` reruns TLC once per property, because TLC names a violated invariant but not a violated temporal property; it prints each violated property with TLC's path to it and exits 12 for a violated invariant or 13 for a violated temporal or action property.
TLC reports an action property with its temporal status, so a `MergeSafe` violation exits 13 though `MergeSafe` is safety.
TLC checks the `[]P` part of a `PROPERTY` as an invariant, so a property whose `[]P` part fails, as `firstmate-relay`'s does, exits 12.
`--all` exits 0 only when all three targets pass and every variant violates exactly its `Violates:` properties.
TLC stops at the first violated invariant, so a custody variant reports one property.
On 2026-12-06, with TLC 2.19 and OpenJDK 21 in a 12-core Linux VM at load 9 to 12, the lifecycle target took a median 3.5 seconds (3.2 to 4.0) against 8.1 seconds (7.6 to 9.1) for the six-variant model before it, three runs each, run alternately; `--all` took about 5 minutes before the custody configs existed.
The liveness bookkeeping TLC does while it generates states costs more than generating them: without its `PROPERTY` lines the target takes 1.8 of its 3.5 seconds and the six-variant model 1.7 of its 8.1, and TLC's final liveness check reports at most one second.
Writing each liveness property as `[]<>Q` instead of a leads-to lets TLC skip the tableau, which more than halved the run, and zeroing the counters while a hold is open cut the states from 90,213 to 21,645.
A two-task run checking only the invariants had found 3.9 million distinct states after 63 seconds, with 2.3 million still queued.
On 2026-12-06 in the same VM at load 1 to 3, the custody target took a median 2.9 seconds (2.8 to 3.0) against 2.0 seconds (2.0 to 2.1) for the lifecycle target, three runs each, run alternately; `--all`, with both targets and all twenty-two variants, took about 5 minutes.
On 2026-12-06, with TLC 2.19 and OpenJDK 21 on a 12-core Linux VM at load average 3 to 5, the merge-gate target took about 1.3 seconds of wall time and 5.5 seconds of CPU.
A safety violation's path is the shortest one; a liveness violation's path is a lasso whose prefix may wander and differ between runs, so read the cycle at its end.
It needs a Java runtime (`brew install openjdk`) and TLC 2.19 from the TLA+ Toolbox (`brew install --cask tla+-toolbox`); `FM_TLA_JAVA` and `FM_TLA2TOOLS_JAR` override the paths.

## Using it on a change

1. If your diff changes the phase derivation, the clock's refresh, ping or hail, where the clock runs, how a hail is delivered, how a captain answer resets a task, how a verdict moves a task, or what a merge checks, re-reads or reports, this skill applies.
   So does a diff that changes how a copy is removed, reset or returned, how a branch or ref is deleted, or what writes a backlog row done.
2. Mirror the change in the matching action of `TaskLifecycle.tla`.
3. Run `check.sh --all`: all three targets pass and every variant fails as recorded, so any difference is new.
4. Tell a real bug from a modelling error by replaying the counterexample against the code, step by step.
   If every step is something the code can do, it is a bug; report it with the path in the code's words and do not weaken the property.
   If a step is something the code cannot do, the model is wrong; fix the action and name the code that rules the step out.
5. When an action matches its code, replace its status in the coverage table with the code lines and the commit.
