---
name: stuck-crewmate-recovery
description: Load on every `stale:` wake before any verdict, especially repeated escalation or `demand-deep-inspection`, even for finished, deliberately paused, or idle workers; also for dead/missing endpoints, looping or unresponsive workers, repeated confusion, brief-answered questions, failed steering, or moved-copy reconciliation.
user-invocable: false
metadata:
  internal: true
---

# stuck-crewmate-recovery

  Agent-only playbook for stuck or missing ordinary Firstmate direct reports.
  Use when the session-start digest reports an ordinary direct report's endpoint dead or its metadata has no window, or after a stale wake, looping pane, repeated confusion, an answered-by-brief question, an unresponsive crewmate, or a failed steer; `demand-deep-inspection` or repeated escalation requires loading this skill before any verdict, even for a worker previously confirmed idle by design.
  Also use when a task record still names a local copy its worker has moved the work out of.
  Reconciles recorded work before escalating from targeted inspection through safe relaunch or failure.

Use this playbook when the session-start digest reports an ordinary direct report's endpoint dead or its metadata has no window, or when a direct report is stale, looping, repeatedly confused, asking a question its brief already answers, unresponsive, or when a steer failed to land.
A stale or dead-endpoint report for a worker whose pull request has already landed is not a recovery case: the work is finished, so close the task through ordinary teardown (`AGENTS.md` section 7 for firstmate, the landed-work rule in `bin/fm-branch-prompt.sh` for the supervision branch) instead of this playbook, never with `--force`.

Follow the crew-hosted Lavish board contract in [`docs/configuration.md`](../../../docs/configuration.md#crew-hosted-lavish-review-boards) when recovering a worker that hosts a board.

Interrupt, stop, and relaunch a worker through `bin/fm-control.sh <task-id> interrupt|exit|relaunch`, which resolves the recorded runtime itself, verifies each action, and never tears down or discards anything ([`docs/agent-control.md`](../../../docs/agent-control.md)).
That plane covers workers running in this home; for a remotely placed secondmate, `stay` is delegated to its owning host, while `interrupt`, `exit`, and `relaunch` are refused by name and reconciled through `secondmate-provisioning` instead.
A Claude worker parked on its "Background work is running" picker, with steering messages queued behind it, is released with `bin/fm-control.sh <task-id> stay` even when its task is finished; let it read and acknowledge the queued steering before `exit`, never use improvised key presses ([`docs/agent-control.md`](../../../docs/agent-control.md#exit-and-the-background-task-picker)).
A relaunch admission refusal is not a failed launch; reconcile it through the [instruction-owner recovery policy](../../../docs/agent-control.md#recovering-an-exited-instruction-owner), not by stopping the preserved live owner or marking the task failed.
When a worker moved the task's work into a replacement copy and the record still names the old one, re-point the record with `bin/fm-control.sh <task-id> reassociate` ([`docs/agent-control.md`](../../../docs/agent-control.md#reassociating-a-task-with-a-replacement-copy)) instead of supervising around it by run id.
When a restored omp task's session record is stale, repair it with `bin/fm-control.sh <task-id> adopt` ([`docs/agent-control.md`](../../../docs/agent-control.md#repairing-a-restored-omp-session-record)), which sends no input and refuses with the missing proof named.
Load `harness-adapters` before a resume command or a harness-specific skill invocation, and whenever the adapter's own quirks matter.
The target window's harness is recorded as `harness=` in `state/<id>.meta`.

For a live Herdr agent restored after reboot, follow the [native-restoration inspection contract](../../../docs/agent-control.md#inspecting-a-bare-native-restore): leave an unmanaged agent untouched and report the alert rather than treating its live pane as a dead endpoint.
A legacy record reported as `legacy record; exit and relaunch are allowed` is not unmanaged: stop or replace it through `bin/fm-control.sh` like any proven worker.
An unmanaged agent, unknown composer, unreadable proof, or pending draft is a refusal requiring investigation, never permission to clear input or kill the pane.

## Session-start reconciliation for a dead ordinary direct report

This procedure covers ordinary `kind=ship` and `kind=scout` direct reports.
Load `secondmate-provisioning` instead for `kind=secondmate` recovery.

For a REMOTE secondmate, `fm-crew-state` and `fm-peek` read the actual remote endpoint over `fm-on.sh`, and `fm-send` reports a delivered-with-pending-confirmation steer as delivered (their headers own the contracts); an `unknown-remote` read or unreachable-host failure means the remote state could not be read, never that the mate is dead or the send failed.
Recover a genuinely stuck remote mate only through `bin/fm-spawn.sh <id> --secondmate`, never raw herdr pane close/kill surgery, which strands the endpoint binding.

Treat the digest's endpoint result as a presence signal, not proof that the task's work is gone.
Read the targeted current state with `bin/fm-crew-state.sh <id>` before deciding to relaunch.

Inspect only its recorded backend and worktree inventory.
Use `treehouse status` for treehouse-backed tmux, herdr, zellij, or cmux tasks, and use the recorded `orca_worktree_id=` and `terminal=` for Orca tasks.
Do not sweep another home's endpoints or infer ownership from a matching window label.

Follow the [transactional relaunch contract](../../../docs/agent-control.md#transactional-relaunch) for recovery in the recorded copy, or its [missing-worktree relocation procedure](../../../docs/agent-control.md#relocating-a-task-whose-worktree-is-gone) when that copy is gone.
For a missing endpoint, follow the [control plane's reclaim policy](../../../docs/agent-control.md#reclaiming-a-task-whose-endpoint-is-gone) rather than inferring absence from the backend classifier.
Do not work around a reclaim refusal by respawning: an endpoint whose absence is unproven may still hold a live agent in that worktree.
That reclaim is the owning home's operation only, and a secondmate is the one exception: recover it through `bin/fm-spawn.sh <id> --secondmate` as above.
Do not use a fresh generic spawn while the recorded worktree is unaccounted for, because allocating another worktree can split one task across two copies.
If the worktree or ownership cannot be reconciled safely, leave all state intact and report the task failed or blocked with the conflicting evidence.

## Live-endpoint escalation

Escalate in order:

1. Peek the pane, and check the task's steering inbox (`state/<id>.inbox/`) for unhandled `*.msg` records - a stale wake naming an unread firstmate instruction means the worker never acknowledged a durable steer, and the record itself shows exactly what was intended.
2. If the crewmate is waiting on a question its brief already answers, answer in one line via `FM_HOME=<this-firstmate-home> bin/fm-send.sh` from an active firstmate session unless `FM_HOME` is already set to the active firstmate home.
   When the question it waits on is an open keyed decision, that send answers it, so it carries `--resolve-key <key>` with that key; `--answers-none` is only for a question with no key, sent to a task whose open keyed decisions this send does not answer (rule: `bin/fm-send.sh` header, "Decision closure").
3. If the crewmate is confused or looping, interrupt with `FM_HOME=<this-firstmate-home> bin/fm-control.sh <task-id> interrupt`, then redirect with one corrective line through `fm-send`.
4. If the crewmate is genuinely wedged after redirection, relaunch it with `FM_HOME=<this-firstmate-home> bin/fm-control.sh <task-id> relaunch --note '<progress so far>'`, which checks admission before stopping the agent, carries the brief plus that note into a replacement in the same local copy, and restores the prior record if the replacement cannot start.
   Select a permitted replacement profile according to the [session launch policy](../../../docs/configuration.md#session-launch-policy-configsession-launch-policy); pass `--harness`, `--model`, or `--effort` on that same command when the worker should come back on a different runtime.
   Genuine wedging means looping, unresponsive, repeating the same obstacle, or truly dead.
   A low context reading is not wedging; modern harnesses auto-compact and keep going.
   The worktree and commits persist, so relaunch is cheap.
5. If a second admitted replacement launch fails too, write `failed` to the backlog and tell the captain the plain failure, preserved work, and consequence using `AGENTS.md` section 9; do not mention metadata, harness, window, or worktree unless the path itself is needed for action.
