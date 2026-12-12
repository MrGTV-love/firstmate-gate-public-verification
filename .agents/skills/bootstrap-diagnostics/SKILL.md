---
name: bootstrap-diagnostics
description: >-
  Agent-only handling playbook for session-start recovery and bootstrap diagnostics.
  Use whenever the session-start digest reports unfinished checks, actionable diagnostics, recovery inputs, or output requiring interpretation - including MISSING, MISSING_MANUAL, PATH_MISSING, PRESENTATION_UNAVAILABLE, BACKEND_INVALID, NEEDS_GH_AUTH, TANGLE, STARTUP_MEMORY_BUDGET, CREW_DISPATCH invalid, MODEL_FRESHNESS, REVIEW_RUNNER, FLEET_SYNC, NETWORK_CHECKS, HOME_SUMMARY, BACKLOG_RECONCILE, SECONDMATE_SYNC, SECONDMATE_LIVENESS, SECONDMATE_HANDOFF, NUDGE_SECONDMATES, or FMX - or reports that an interrupted backlog cleanup may have left an endpoint or local copy, or when a standalone bin/fm-bootstrap.sh or bin/fm-startup-network.sh run prints one of those lines, or on a `check: home-summary-refresh` wake.
  A silent bootstrap section, or any other BOOTSTRAP_INFO fact, means no skill load.
user-invocable: false
metadata:
  internal: true
---

# bootstrap-diagnostics

Handle each printed line as below, before dispatching work that depends on it.
The line formats themselves are owned by `bin/fm-bootstrap.sh`'s header; this playbook owns the response to actionable lines.
Bootstrap detects first, asks for consent, and installs only after the captain approves in the current session; do not dispatch work until the essential launch tools it needs are present and GitHub auth is good.
When any diagnostic needs captain attention, report the plain consequence and requested action using `captain-facing-wording`'s captain-facing translation contract; do not name the diagnostic label unless the captain needs to paste it into a command or issue.

- `PATH_MISSING: <tool> ...` - the executable was found outside the current PATH; this is not an installation or compatibility verdict.
  Correct PATH for the affected command environment, then rerun bootstrap detection and its ordinary version/capability checks before treating the dependency as ready.
  Do not reinstall solely because lookup failed, silently select a hidden binary, or persistently change shell configuration without authorization.
- `MISSING: <tool> (install: <command>)` - list the missing tools to the captain with a one-line purpose each plus the printed install commands, wait for consent (one approval may cover the list), then run `bin/fm-bootstrap.sh install <approved tools...>`.
  For `treehouse`, this also covers an installed version whose `treehouse get` lacks `--lease`; treat it as an upgrade request.
  For essential axi-family tools - `gh-axi`, `tasks-axi`, `quota-axi` - an installed version below its floor is a plain upgrade request; [`bin/fm-bootstrap.sh`](../../../bin/fm-bootstrap.sh) owns the floor policy while [`bin/fm-tools.tsv`](../../../bin/fm-tools.tsv) holds the floor versions, and never argue the floor down to whatever the home happens to have installed.
  For `tasks-axi`, this additionally covers an installed build that fails the separate feature probe (`bin/fm-tasks-axi-lib.sh` owns the definition); `config/backlog-backend=manual` only suppresses the verbose `BOOTSTRAP_INFO: tasks-axi available` fact, not this missing-tool report.
  For `quota-axi`, bootstrap requires it because firstmate reads its current output directly before resolving every crew-dispatch profile array; without it, report the missing requirement and do not choose around an unexamined candidate.
- `PRESENTATION_UNAVAILABLE: lavish-axi ...` - explain that visual presentation is unavailable and continue nonvisual work with plain-text decisions and reports; do not hold unrelated dispatch for installation consent.
  Do not use Lavish until it satisfies the `lavish-axi-board` compatibility floor in `bin/fm-tools.tsv` checked by `bin/fm-bootstrap.sh`; when visual work needs it, request consent for the printed install or upgrade command, then rerun bootstrap to confirm compatibility before using it.
  Scout briefs check the same floor when scaffolded and ask for a text report instead of a Lavish loop, so scaffold a visual scout only after that rerun confirms compatibility.
- `BOOTSTRAP_INFO: lavish-axi ... enables confirmed board replies` - recommend the upgrade, with captain consent before installation; the installed build remains board-compatible, but do not describe its legacy reply path as a confirmed handoff.
  `bin/fm-bootstrap.sh` owns the capability split, and `bin/fm-procevent-lavish.sh` owns version-specific reply acceptance.
- `MISSING_MANUAL: <tool> (instructions: <url>)` - tell the captain why the tool is required and give them the printed instructions URL, but do not pass the tool to `bin/fm-bootstrap.sh install`; wait for the captain to complete the manual installation, then rerun session start to confirm the dependency is present.
- `BACKEND_INVALID: <name> (known: <names>)` - the resolved runtime backend has no verified dependency or lifecycle contract, so do not dispatch work until the invalid `FM_BACKEND` or `config/backend` value is corrected to one of the listed backends.
- `NEEDS_GH_AUTH` - ask the captain to run `! gh auth login` (interactive; you cannot run it for them).
  This probe now arrives from the deferred network stage, so it is also how an unreachable network shows up: `gh` cannot validate its token offline and reports the same failure. Confirm reachability before asking the captain to re-authenticate a credential that may be fine.
- `NETWORK_CHECKS: <what did not complete>; rerun <command>` - the deferred network stage itself could not finish, so the checks it names are simply unknown, not failed.
  Rerun the printed command; it is idempotent and re-derives every finding.
  A `hit the ...s bound` line means one of those checks is slow or unreachable - most often a remote secondmate host - and the stage stopped rather than letting it wedge; a `lock was no longer held` line means the session that asked for the sweeps no longer owns them, so leave them to the session that does.
- `TANGLE: <remediation>` - the primary checkout is stranded on a feature branch instead of its default branch; `AGENTS.md` section 8 explains why this guard exists and what it protects.
  The work is safe on that branch ref; restore the primary to its default branch with the printed `git -C <root> checkout <default>`, then re-validate that branch in a proper worktree.
  This is the only sanctioned firstmate-initiated git write to the primary, and it is a non-destructive branch switch that strands nothing.
- `STARTUP_MEMORY_BUDGET: invalid config/startup-memory-budget - <reason>` - the visible startup-memory budget is not a safe one-line positive decimal file; do not infer the default or propagate it.
  Correct the local primary file, then rerun session start so the normal convergence path can deliver the validated value to secondmate homes.
- `CREW_DISPATCH: invalid config/crew-dispatch.json - <reason>` - the optional dispatch profile file exists but failed low-cost bootstrap validation; stop profile-based dispatch, report the actionable error, and require correction of the malformed schema, unverified harness name, invalid harness/effort pair, or a [model index](../../../docs/configuration.md#fleet-model-index-configmodel-indexjson) failure such as a malformed index, unconfigured role, or retired id rather than falling back around it or selecting a bad profile.
- `MODEL_FRESHNESS: <model> on <harness> is older than <newer> in the <harness> catalog` - a model named in `config/crew-dispatch.json` has been passed by a newer model of its family in that harness's own catalog; [`docs/configuration.md`](../../../docs/configuration.md#model-freshness) owns the rule.
  The check is advisory and changed nothing: the captain's standing rules are always current models and no static pins, so bring the captain the stale model, the newer one, and a recommendation instead of dispatching on the stale id as if it were current.
  When the captain rules, change the role in `config/model-index.json` or the dispatch rule in one edit and rerun `bin/fm-model-freshness.sh scan`; a line marked `(other tier: ...)` means only a different tier of the family is newer, so judge fit rather than switching automatically.
- `REVIEW_RUNNER: review runner unavailable: <why>; <n> registered ship PR(s) get no automatic review (<tasks>); ...` - a runner this home named in `FM_REVIEW_RUNNER` or `config/review-runner` is unreadable, relative, or not executable while this home has registered ship PRs, so none of them gets an automatic exact-head read (automatic review is a per-home opt-in, so an unset or `off` setting prints nothing).
  Name an absolute executable runner in `FM_REVIEW_RUNNER` or `config/review-runner` (such as this checkout's `bin/fm-review-runner.py`), or write `off` to opt out, as [Automatic review and merge](../../../docs/configuration.md#automatic-review-and-merge-configreview-runner) describes, or bring the captain the missing runner as a blocker; never treat the line as benign.
- `FLEET_SYNC: <repo>: skipped: <reason>` - a benign one-off skip (offline, no origin, local-only); bootstrap continued, investigate only if it blocks work.
  A skip can also report the bounded fleet-refresh timeout (`FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT`, or a fleet-size-aware default with a 20 second floor); a timeout never blocks startup.
  `skipped: registry entry does not resolve to a delivery posture` is the one skip that is not one-off: the clone is left alone on every bootstrap until `data/projects.md` is corrected, so run the printed `bin/fm-project-mode.sh <repo>` to read the refusal and fix the entry.
- `FLEET_SYNC: <repo>: recovered: <detail>` - the clone had drifted onto a clean detached HEAD holding no unique commits and the sync self-healed it (re-attached the default branch and fast-forwarded); no action needed, it is reported only so the self-heal is visible.
- `FLEET_SYNC: <repo>: STUCK: on <state>, N commits behind <base> - needs attention` - the clone is dirty, on a non-default branch, detached with unique commits, or diverged, so the sync left it untouched (never forcing or discarding); it will keep falling behind until you look.
  A loud STUCK, especially a growing N across bootstraps, means that clone needs hands-on attention; dispatch a crewmate or resolve it before it strands work.
- `FLEET_SYNC: <repo>: warning: could not set maintenance.pack-refs.enabled=false: <first git line>` - the sync could not write that key in the clone's own `.git/config`, so git's automatic ref packing can still delete the empty ship-branch folder a confined worker's next commit needs.
  Resolve the printed git error, then rerun `bin/fm-fleet-sync.sh <repo>` for a project clone, or whole-fleet `bin/fm-fleet-sync.sh` when `<repo>` is `firstmate` (the home repository), before dispatching work there; [`bin/fm-fleet-sync.sh`](../../../bin/fm-fleet-sync.sh)'s header owns the contract.
- `HOME_SUMMARY: this home has never published state/home-summary.json` or `... has not been republished since <stamp>` - this home's structured summary publication has failed repeatedly, and the line carries the failure count and the newest recorded reason from `state/.home-summary-refresh.log`.
  Handle a `check: home-summary-refresh` wake through this same diagnostic procedure; [`bin/fm-home-summary-refresh.sh`](../../../bin/fm-home-summary-refresh.sh)'s header owns publication, failure accounting, and escalation.
  Read the named record for the recorded reasons, then reproduce with a direct `bin/fm-home-summary-refresh.sh` (no `--best-effort`, which is what keeps the failure quiet) so the refresh error reaches you.
  A recorded deadline means initialization or the refresh did not finish inside its configured bound, so inspect state-directory access, lock acquisition, and producer completion before validation or publication, and fix the blocked phase rather than raising this load-bearing bound.

- `BOOTSTRAP_INFO: closed the backlog item for <id> after interrupted cleanup; its endpoint or local copy may remain and should be reconciled` - replay closed the item, but the durable transition says physical cleanup was interrupted.
  Verify process reaping, the local-copy return, and endpoint closure, then reconcile any surviving resource.
- `BOOTSTRAP_INFO: kept the captain call for <id> open with its deliverable recorded after interrupted cleanup; its endpoint or local copy may remain and should be reconciled` - replay retained the captain-held item, but physical cleanup was interrupted.
  Verify process reaping, the local-copy return, and endpoint closure without closing or lifting the captain's call, then reconcile any surviving resource.
- `BACKLOG_RECONCILE: <id>: recorded backlog close could not be replayed: <reason>` - this session start found a pending-close record carrying a close or retention transition but could not land it.
  A valid teardown record proves the transition was authorized and recorded, but physical cleanup may be partial: verify process reaping, the local-copy return, and endpoint closure before assuming those resources are gone.
  A validation error means the record cannot be trusted, so do not assume cleanup completed or follow any path or argument stored in it.
  Read the named reason, inspect the marker as inert data when validation failed, fix the record or backlog-file problem, and rerun session start so the valid recorded transition replays.
  Never delete `state/<id>.backlog-close` by hand - that can discard a completion link or captain-call retention the cleanup captured, and the surviving marker prevents the record sweep from starting the item meanwhile.
- `BACKLOG_RECONCILE: <id>: its teardown still owes a pool slot return; leaving the recorded close for the teardown retry` - an interrupted teardown reserved the task's pool slot and has not returned it, so session start did not replay its recorded close.
  Re-run `bin/fm-teardown.sh <id>` to finish returning the slot; the idle reaper retries an ordinary task itself, and the open-work ledger reports the same task as an `interrupted_teardown` row.
  Never delete `state/<id>.teardown-return-pending` by hand - the surviving record is what keeps the close from being replayed over a still-leased slot.
- `BACKLOG_RECONCILE: <id>: worker record exists but its backlog item could not be read: <reason>` - this home could not determine whether the item matches its worker record.
  Resolve the named backlog read problem and rerun session start; never guess by starting or closing an unreadable item.
- `BACKLOG_RECONCILE: <id>: worker record exists but its backlog item could not be moved to In flight: <reason>` - this home owns a worker whose backlog item is still queued, and the reconciliation could not correct it.
  Until it is corrected, the fleet view reads that worker as work no backlog item owns; resolve the named backlog problem and rerun session start.
- `BACKLOG_RECONCILE: code-root <file> is not this home's <file>; ...` - a tasks-axi write addressed the code root instead of this home, so the queue has already forked and either copy may hold rows the other lacks; [`docs/configuration.md`](../../../docs/configuration.md) ("Backlog backend") owns why.
  Neither copy is a safe winner: union-merge them into this home's file by task id, resolve each conflicting id to its most recent real transition, check this home's archive before treating a missing Done row as lost, and verify the merged id set equals the union of both inputs before installing it.
  Then move the code-root file aside rather than deleting it, tell the captain which rows were recovered, and run every later backlog command through `bin/fm-tasks-axi.sh`; re-linking the code-root copy is never the fix, because the next cwd-relative tasks-axi write replaces the link again.
- `SECONDMATE_SYNC: secondmate <id>: skipped: <reason>` - secondmate convergence left a live home on its existing checkout because the home was dirty, diverged, unsafe, on the wrong branch, missing its placement-specific target commit, unreachable, or otherwise not fast-forwardable, or because inherited local-material propagation failed; bootstrap continued, but inspect the reason because the secondmate's tracked instructions, inherited settings, or shared captain preferences may be stale after a primary update.
- `SECONDMATE_LIVENESS: secondmate <id>: skipped: <reason>|respawn failed after <cause>: <reason>` - the session-start liveness sweep could not guarantee that the registered secondmate is running a real agent process.
  Investigate the reason because that secondmate is not guaranteed live.
- `SECONDMATE_HANDOFF: secondmate <id>: pending delivery: <n> item(s)` - queued work has already left the main dispatchable backlog and remains safe in the named remote route's backlog-format outbox because backlog receipt or local outbox cleanup has not completed; [`bin/fm-backlog-handoff.sh`](../../../bin/fm-backlog-handoff.sh) owns the release contract.
  Preserve that outbox and rerun `bin/fm-backlog-handoff.sh --resume-pending` after the route, receipt, or cleanup problem is resolved; never re-add or dispatch the items from the main backlog.
  An unsafe-outbox variant requires path and file-type inspection before any retry.
- `NUDGE_SECONDMATES: secondmate <id>: send failed: <reason>` - secondmate convergence changed a running home's loaded instructions or inherited config, but the deterministic `fm-send.sh fm-<id>` re-read nudge failed.
  Inspect the reason, keep the pending marker under `state/.secondmate-nudge-pending/` intact, and rerun session start after the endpoint or metadata issue is fixed so bootstrap can retry the exact same marked send on the same local or remote route.
- `FMX: X mode on ...` / `FMX: X mode off ...` - bootstrap confirmed or removed the local Relay poll artifacts (`docs/configuration.md` "Relay (.env)"); the emitted line still carries Relay's former `X mode` wording.
  Only when a running watcher needs the cadence transition applied immediately, restart the home-scoped watcher through the emitted harness supervision protocol; bootstrap deliberately never restarts the watcher itself.

## Session-start digest stages and recovery

The digest makes no external-network call and never waits for one; [`bin/fm-startup-network.sh`](../../../bin/fm-startup-network.sh)'s header owns the bounded deferred stage's membership and reporting.
Use the digest's `NETWORK CHECKS` section for that stage's result and the ordinary durable wake queue for inactive-outcome findings.

1. **Lock** - acquires the per-home session lock before anything mutates shared state, then starts the deferred startup stage.
2. **Bootstrap** - detect-only checks always run and stay silent on routine confirmation; mutating sweeps and stale Herdr projection cleanup run only when locked ([`bin/fm-bootstrap.sh`](../../../bin/fm-bootstrap.sh) header).
   The secondmate liveness sweep relaunches only from recovery-grade `dead` or `missing` states and preserves ambiguous or unreachable remote targets (`bin/fm-secondmate-liveness-lib.sh`, `docs/remote-secondmates.md`).
   A once-a-day `GUARD PASS:` line names any undecided guard retirement nomination from `bin/fm-guard-metrics.sh --undecided`; judge it and record `retirement_decision` in `docs/guards/registry.json` ([field contract](../../../docs/guard-spec.md#fields)).
3. **Wake queue** - when locked, drains and presents raw wake records plus `OPEN DECISIONS`, one-shot `STATUS OUTCOME BACKSTOP`, unbounded `UNREAD STATUS`, and `RECORD DIVERGENCE` (`captain-hold-lifecycle` owns divergence reconciliation); presented records stay durable until the generation-bound acknowledgement runs.
   When lock-refused, the queue stays untouched and tangle/watcher-liveness alarms print in read-only advisory mode.
4. **Supervision operating instructions** - emits one protocol block for the detected primary harness followed by the read-once contract; the script never starts supervision itself.
5. **Fleet-state digest** - prints compact backlog listing, every `state/<id>.meta`, bounded `state/<id>.status` tails (wake-event history, not current state; use `bin/fm-crew-state.sh <id>` when current state matters), away/quiet posture, and a fast endpoint-presence verdict ([tmux liveness](../../../docs/tmux-backend.md#agent-liveness-probe), [remote reads](../../../docs/remote-secondmates.md#remote-reads)).
6. **Network checks** - prints the deferred stage's result or what remains unconfirmed; a read-only session runs no network checks.
7. **Context digest** - prints `data/projects.md`, `data/secondmates.md`, `data/captain.md`, `data/captain-shared.md`, and `data/learnings.md` with explicit `ABSENT` markers for missing files.

`secondmate-provisioning` owns startup secondmate sync, liveness, and inherited local-material convergence.
