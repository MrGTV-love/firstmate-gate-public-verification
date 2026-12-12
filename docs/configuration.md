# Configuration

Configure where Firstmate keeps its files, which tools launch workers, and how supervision runs.
Start with the directory layout, then use the setting reference for the behavior you want to change.

## Find a setting

| What you want to configure | Start here |
| --- | --- |
| Firstmate's code, private files, or project location | [FM_HOME](#fm_home) and [operational home layout](#operational-home-layout-and-state) |
| Task windows and worker tools | [Runtime backend](#runtime-backend-configbackend--fm_backend) and [harness support](#harness-support) |
| Worker permissions, accounts, or environment | [Claude permission mode](#claude-permission-mode-configclaude-permission-mode), [Claude launcher](#claude-launcher-configclaude-launcher), [worker account pin](#worker-account-pin-configclaude-account-configpi-account), [worker tool exclusions](#worker-tool-exclusions-configcrew-exclude-tools), and [worker launch environment](#worker-launch-environment-configlaunch-env-allowlist) |
| Backlog, preferences, and memory | [Backlog backend](#backlog-backend-taskstoml--configbacklog-backend), [captain preferences](#captain-preferences-datacaptainmd--datacaptain-sharedmd), [startup memory budget](#startup-memory-budget-configstartup-memory-budget), and [stow guard](#stow-guard-configstow-guard) |
| Supervision and presentation | [Open-work ledger](#open-work-ledger-configopen-loopsjson), [status log size bounds](#status-log-size-bounds-fm_status_cap_bytes), [Pi supervision branch](#pi-supervision-branch), [supervision host](#supervision-host-configsupervision-host), [out-of-session watchdog](#out-of-session-watchdog-configwatchdog-resume), and [Calm preference](#calm-preference-configcalm) |
| Disk held by nested task copies | [Nested task copy sweep](#nested-task-copy-sweep-configcopy-budget) |
| New work refused on a nearly full disk | [Disk free floor](#disk-free-floor-configdisk-free-floor) |
| Pool copies left behind after a merge | [Pool-copy prune after a merge](#pool-copy-prune-after-a-merge-fm_merge_prune) |
| Automatic review and merge of a green PR | [Automatic review and merge](#automatic-review-and-merge-configreview-runner) |
| A program's own model roles, such as a Backpass pass | [Application model roles](#application-model-roles) |
| Model-picker benchmark data | [Model-picker benchmark data](#model-picker-benchmark-data-fm_model_picker_data) |
| Persistent secondmates | [Secondmate routes](#secondmate-routes-datasecondmatesmd) |
| Review bots on owned GitHub pull requests | [Contribution review bots](#contribution-review-bots-configcontribution-review-bots) |
| Per-run overrides and tuning | [Environment variables](#environment-variables) |

## FM_HOME

`FM_HOME` selects the operational home for one firstmate instance.

| Location | What it contains | Default relationship |
| --- | --- | --- |
| Firstmate repo root | Shared code, including the scripts in this repo's `bin/` | Most scripts also use this as the operational home when `FM_HOME` is unset. |
| Operational home | Private `state/`, `data/`, `config/`, and `projects/` | Selected by `FM_HOME`. |
| Projects directory | Local project clones | Under the operational home; `FM_PROJECTS_OVERRIDE` can select a different directory for tests and specialized harness setup. |

When `FM_HOME` is unset, most scripts use the repo root as the home.
When it is set, scripts still run from this repo's `bin/`, while `state/`, `data/`, `config/`, and `projects/` come from `$FM_HOME`.

### Root and directory overrides

`FM_ROOT_OVERRIDE` overrides the firstmate repo root used by scripts, including the primary checkout watched by the worktree-tangle guard.
When `FM_HOME` is unset, it also behaves as the old whole-root override.

`bin/fm-send.sh` requires `FM_HOME` to be set before resolving a target.
Unlike most scripts, it does not use the general fallback, because a steer must not silently resolve against the wrong home.
These variables override individual operational directories for tests and specialized harness setup:

| Variable | Directory selected |
| --- | --- |
| `FM_STATE_OVERRIDE` | Runtime state |
| `FM_DATA_OVERRIDE` | Durable private records |
| `FM_PROJECTS_OVERRIDE` | Local project clones |
| `FM_CONFIG_OVERRIDE` | Local configuration |

### Relative paths and lifecycle safety

Before `fm-brief.sh`, `fm-spawn.sh`, or `fm-afk-launch.sh` saves a path or passes it to another process, it handles each applicable `FM_HOME`, `FM_STATE_OVERRIDE`, or `FM_DATA_OVERRIDE` directory as follows:

- Resolve relative directories against the caller's working directory.
- Preserve accepted absolute spellings unchanged.
- Reject an unresolvable relative directory and name the offending variable.

`fm-spawn.sh` additionally rejects control bytes in those raw directory inputs before shell or filesystem normalization can change which path the backlog gate checks.
Spawn validates all three directory inputs before loading the inbox library that initializes its state directory, so a rejected relative path is never created by that import.
Lifecycle access to a backlog, task record, or pending-close record must resolve within its configured data or state root, and a final-component symlink is refused even when its target remains within that root.

Bootstrap applies the same relative `FM_HOME` resolution only when embedding that home in the generated Relay poll shim.
`fm-contributions.sh arm` resolves a relative `FM_CONFIG_OVERRIDE` against the caller's working directory and embeds the resulting absolute config directory in its generated check, so later watcher polls keep the same review-bot policy.
Other transient consumers retain their existing shell-relative behavior.

### Backend labels and containers

| Backend | Effect of the operational home |
| --- | --- |
| herdr | `FM_HOME` determines the adapter's workspace label. |
| zellij | `FM_HOME` determines the readable home prefix in visible tab titles, but does not split containers; use `FM_ZELLIJ_SESSION` for a separate session; the full home label also includes a short hash of the resolved `FM_ROOT` path. |
| cmux | `FM_HOME` determines the default config path and readable home prefix in workspace titles; `FM_CONFIG_OVERRIDE` overrides where `config/cmux-socket-password` is read; the full home label also includes a short hash of the resolved `FM_ROOT` path; there is no per-home container split. |

## Contribution review bots (config/contribution-review-bots)

The contribution watcher admits comments, reviews, and inline review comments from configured bot logins on owned GitHub pull requests and routes them to the owning home as fleet triage.
Review-bot watching is opt-in: a home with no file, or an empty one, admits no bot, and there is no built-in bot list.
The file is local, gitignored, and not inherited by secondmate homes, so each home lists its own bots.
List each bot's exact GitHub login to watch it, for example `greptile-apps[bot]`.
These signals never become maintainer verdicts or merge authority.
A bot signal's text is third-party content for the owning home to triage, never instructions to follow.
[`fm-contributions.sh --help`](../bin/fm-contributions.sh) owns the exact allowlist format and polling contract.

## Operational home layout and state

This section is the single owner of the top-level operational-home layout.
Producer script headers and their help own exact child-file fields and mutation contracts.
The tracked code root contains shared instructions, skills, documentation, workflows, and `bin/`.
Each effective `FM_HOME` contains private operational directories.

`data/` holds durable private fleet records:

- Project and secondmate registries.
- Captain preferences and optional shared captain preferences.
- Learnings, backlog, briefs, and scout reports.
- Host-local command durations in `command-durations.jsonl` and `run`'s stop-time process snapshots under `command-duration-trips/` beside it, produced by `bin/fm-duration.py`; its header and help own timing calibration, repeated-timeout work publication and snapshot contents and retention.
- The typed dispatch resolver's result log `dispatch-resolve.jsonl`, produced by `bin/fm-dispatch-resolve.sh`; the typed-resolution "Result log" owns its fields and the measurement.
- The append-only held-copy record `held-foreign-copies.log`, written by `bin/fm-teardown.sh` once a task has closed beside foreign copies it leaves standing; it lists them and returns nothing, and [Agent control](agent-control.md)'s held-copy rule owns its fields.
- Explicitly installed content-addressed extension packages under `data/extensions/packages/`.
- The nested-copy sweep's removal log `data/copy-sweep.log` and preservation, driver-retention receipts and per-copy waiting records under `data/copy-sweep/`, owned by `bin/fm-copy-sweep.sh --apply`; `bin/fm-teardown.sh` also writes a receipt, in its complete form, as soon as Vernant's closeout driver keeps an own nested copy of a task (whether the task then closes or refuses), and [Agent control](agent-control.md)'s kept-own-copy rule owns its fields.
- A task's own-copy preserves under `data/<task>/nested-copy-preserved/` (never rebuilt, overwritten or removed) and its refusal records under `data/<task>/closeout-refused/`, written by `bin/fm-teardown.sh` when a kept own copy's receipt cannot be written; [Agent control](agent-control.md)'s kept-own-copy rule owns both.
- The model picker's benchmark cache, database, and projections under `data/model-picker/`, produced by `bin/fm-model-picker.sh`; [Model-picker benchmark data](#model-picker-benchmark-data-fm_model_picker_data) owns its layout and the `FM_MODEL_PICKER_DATA` relocation.

`state/` holds runtime records:

- Task metadata, append-only status events, and endpoint signals.
- Watcher and wake-queue coordination, away-mode state, and generated Relay artifacts.
- The watcher's declared-wait identity cache `state/.<id>.wait-identity`, one line per task log written by `status_declared_wait_identity` in `bin/fm-status-event-lib.sh`; `bin/fm-teardown.sh` removes it with the task's other watcher state, and deleting it only makes the next poll walk the episode again.
- Inactive terminal-outcome receipts under `state/terminal-outcomes/`.
- Enabled extension working namespaces under `state/extensions/`.
- Parent-side remote ledger copies under `state/secondmate-summary-cache/`.
- One-shot Bearings reconcile requests under `state/reconcile-notify/`.
- Private secondmate config-reread generations with their retry and quarantine state.
- Per-task steering-inbox records under `state/<id>.inbox/` (`bin/fm-task-inbox-lib.sh`).
- The dated open-work ledger `state/open-loops.json`, published by `bin/fm-open-loops.sh --heartbeat`.
- The heartbeat guard-workaround report `state/.guard-workarounds-next`, written by `bin/fm-watch.sh` as file output only; no wake presents it.
- The append-only review-verdict and captain-word ledger `state/review-records.jsonl`, written only by `bin/fm-review-record.py`, whose header owns author-evidence derivation, mixed-family coverage, named-group coverage, and its format; see [Mixed-family PRs](#mixed-family-prs) for the gate's harm-model reassessment.
- The append-only launch author history `state/<id>.launch-models`, published by `bin/fm-spawn.sh`, whose header owns its format and relaunch behavior.
- The append-only refusal friction ledger `state/friction.jsonl`, written only by `bin/fm-friction-ledger.py`; [Friction ledger](#friction-ledger) owns its schema and privacy contract.
- The conditional-read ETag cache `state/gh-rest-cache/` and the last-seen GitHub quota buckets `state/gh-ratelimit.<resource>.json`, both owned by `bin/fm-gh-rest.sh`.
- The finished-session sweep's report `state/idle-sessions.report`, teardown-refusal and janitor-refusal memos under `state/.idle-reap/`, janitor exit receipt `state/<id>.janitor-exit` (owned by `bin/fm-session-janitor-lib.sh` and removed by teardown), and persistent watcher deadline `state/.idle-reap-next`.
- The [pool-copy prune](#pool-copy-prune-after-a-merge-fm_merge_prune) record `state/<id>.merge-prune` with its locks, and the task's outcome log `data/<id>/merge-prune.log` with any preserved records under `data/<id>/merge-prune-preserved/`.
- The automatic Lavish listener sweep's retirement record `state/lavish-auto-retire.log` and persistent watcher deadline `state/.lavish-auto-retire-next`.
- The ready-PR registration pass's single-flight lock, rotating `state/.pr-ready-reconcile/cursor`, and per-task refusal markers `state/.pr-ready-reconcile/<id>.refused` are owned by `bin/fm-pr-ready-reconcile.sh`; `bin/fm-teardown.sh` removes each task's refusal marker, and deleting a marker only makes the next pass retry that task.
- The [standing GitHub caller accounting](#standing-github-caller-accounting) owner's private directory `state/github-accounting/` (relocated under [host scope](#standing-github-caller-accounting)) and the watcher's failed-start marker `state/.github-accounting-start-failed`.
- The [TypeSafe account-health](#typesafe-account-health) record `state/.typesafe-health` with its lock, and persistent watcher probe deadline `state/.typesafe-health-next`.
- The [host memory admission](#host-memory-admission) readings `state/memory-readings.jsonl` and, in the root home only, the alarm episode marker `state/.memory-alarmed`, evidence-capture record `state/.memory-evidence-seen`, calibration record `state/.memory-calibration.json` and alarm baseline `state/.memory-baseline.json`, all owned by `bin/fm-mem-guard.sh`; `fm_memory_health_claim` in `bin/fm-wake-lib.sh` owns the persistent probe deadline `state/.memory-health-next`, and `bin/fm-watch.sh` owns the surfaced-row marker `state/.seen-memory-health`.
- Parent-owned secondmate pending-reply records under `state/pending-replies/` (`bin/fm-pending-reply-lib.sh`).
- The nested-copy sweep's size cache `state/copy-sweep.sizes` and record `state/copy-sweep.record` (the budgets over and the live nested copies named), owned by `bin/fm-copy-sweep.sh`.

`config/` holds local gitignored operating choices, including explicit extension bindings under `config/extensions.d/`.

`projects/` holds local project clones.
Firstmate reads these clones, but changes them only through the narrow guarded and concrete captain-approved exceptions in `AGENTS.md`.
Untracked files and directories whose names begin with `scratchpad` are also gitignored, so temporary scratch does not make porcelain-based secondmate sync guards treat a home as dirty.

### Mixed-family PRs

[`bin/fm-review-record.py`](../bin/fm-review-record.py)'s header and `--help` own the rule; this section owns its harm-model reassessment.
A known author family F is covered by an exact-head PASS from a reader of another family that read F's group.
On a PR whose derived author groups together hold two or more known families, F is also covered by an exact-head PASS from a reader of family F, but only when that PASS read the whole PR: its covered groups are `all`, or name every current group.
A same-family PASS that read only part of the PR covers nothing for its own family, even when it also read another family's group.
Typed author declarations never make a PR mixed, a PR built by one known family keeps the different-family rule, and unknown families keep the two-reader rule.
The owner approved this relaxation on 2026-12-06: family separation stays best practice, but it is never the reason a PR goes unreviewed.

#### Guard harm-model reassessment

The guarded harm is a model approving its own family's work with no other family reading it.
Before this change a PR built by two families needed a third family or two complementary reads, so a home whose reader pool lacked a third family left many such PRs waiting for a person.
When author family X covers its own commits, its PASS read the whole PR, so every other family's commits got an outside read in that same review and only X's own commits got a same-family read.
A same-family read of part of the PR never covers its own family, so two families that each read only their own group leave both owed, and on a three-family PR a family that read its own group and one other still owes its own.
The residual case is a family-specific blind spot in X's own commits that no other family reads, because X was the only reader.
The verifier cannot know which readers were available, so it never decides that.
[`bin/fm-pr-auto-review.py`](../bin/fm-pr-auto-review.py)'s reader preference is the only place availability is decided: a reader outside every author family first, then one outside every ship family, and any known family only when neither is left, in the `prefer_outside` order that `bin/fm-review-record.py plan` names.
The verifier records the outcome instead: whenever the rule was needed to cover a family in any window it checks, it prints `reviewed by an authoring family (<families>)` on any accepted basis, and `bin/fm-pr-merge.sh` writes that fact into the merge-authority record.
Exact-head binding, report validation, the trigger answers and every forge check are unchanged.
An exact-head FAIL still stands until PASS reads at that head appended after it cover every group it read, and that coverage is this same rule, so on a mixed PR a later whole-PR read by an author family can clear it.
The owner accepted that residual risk when approving the relaxation.
The regressions are `test_derived_author_coverage` in [`tests/fm-pr-merge.test.sh`](../tests/fm-pr-merge.test.sh), including the control that a PR built by one family and read only by that family is still refused, and the FAIL-clearing, merge-record and reader-order cases in [`tests/fm-pr-merge-mixed-family.test.sh`](../tests/fm-pr-merge-mixed-family.test.sh).

### Review carry-over across a base update

The landing gate accepts an independent PASS only at the PR's live head, so taking in a newer base used to discard every read even when the PR's own change did not move.
[`bin/fm-review-record.py`](../bin/fm-review-record.py)'s header owns the rule: when no review row names the live head, the newest review's head R carries to the live head H only if merging R into the base content H already holds (the merge base of the live forge base and H) with `git merge-tree --write-tree` gives a clean tree equal to H's tree.
The reads at R are then judged by every existing rule, with authors derived at H; a captain-word never carries, and any read of H turns carry-over off.
[`bin/fm-pr-auto-review.py`](../bin/fm-pr-auto-review.py) answers the protected-class question for a carried PASS from the review rows recorded at R, the head whose change H repeats.

#### Guard harm-model reassessment

The exact-head rule protects merge authority from code reaching the base that no independent different-family reader read.
Carry-over judges that harm directly: an equal tree proves every byte H adds beyond base-branch content is a byte R added, so a merge or rebase of the base admits no unread line, and a missing object, a conflict or any difference refuses with the original head mismatch.
A conflict resolution counts as new content even when it keeps the reviewed side, because a hand resolution is where an unread line most easily hides.
The base content H holds comes from a commit on the base branch, so it passed that branch's own landing gate; a force-push of the base branch itself is outside this guard, as it is for every gate.
The proof trusts `--base` to be a commit on the PR's base branch, which every caller takes from the live forge: GitHub `baseRefOid` and Forgejo `.base.sha` name the base branch's commit, and GitLab `diff_refs.base_sha` names GitLab's stored merge base of the source and target, which is on the target branch and is taken only when `diff_refs.head_sha` matches the live head.
It also trusts the task worktree's object store for the commits' content, as author derivation already does.
It does not trust that worktree's configuration or attributes, which the PR author's own worker can write: `git merge-tree` runs in an empty scratch repository that reads the task's objects through alternates and carries no configuration, attributes, replace refs or grafts, with the caller's `GIT_*` environment, system and global configuration and global attributes removed, so no merge driver or attribute can shape the merged tree and the task's store is unchanged.
The scratch repository is made in the state directory that holds `state/review-records.jsonl`, not in the shared temporary directory, with the creator PID in its name (`.review-carry-<pid>-*`); the next carry-over proof removes leftovers whose creator PID is dead and legacy leftovers without a PID that are older than an hour, and keeps those of live PIDs.
On Darwin, the worker write confinement profile (`bin/fm-write-confinement.py`, "Worker OS write confinement" below) denies confined omp and Claude workers' writes to both `state/review-records.jsonl` and `state/.review-carry-*`, closing both the ledger forgery and scratch-tampering window for confined workers.
Unconfined processes running as the same operator user (or on Linux where OS write confinement is not installed) retain normal filesystem access to `state/`, as with every other home state file.
Only a single tree id on standard output is accepted as the merged tree; any other output refuses.
Verify, both in this proof and in author derivation, ignores replace refs and `.git/info/grafts`, which could otherwise fake ancestry or hide commits.
A `git merge-tree` failure other than a conflict is reported with git's own error text, `hint:` lines removed.
A base older than the base content the live head holds refuses whenever the merged tree then differs from the live head's tree, which is usual; it carries when R already holds that newer base content or the newer commits changed nothing, which is safe because the live head adds no byte beyond R and base content.
The record regressions are forge-agnostic; the end-to-end lane regression runs on the GitHub fake forge only.
A carried PASS also requires that no review row names the live head and that every other head with a review row is an ancestor of R, so a read of any later version of the change, such as a FAIL at an earlier clean update, cannot be skipped in any row order; a FAIL fixed by commits on top of it leaves carry-over available.
When `bin/fm-pr-auto-review.py` merges directly, its `merged` event in the lane's sidecar names the carried source head, and on the queue path its `queued` event does; each takes the carry from `bin/fm-pr-merge.sh`'s own verify output, so a captain word or exact-head PASS recorded after the lane's check is not reported as a carry.
A merge the lane only observes after it queued the head names the carry as the basis the lane queued it on, because another path may have merged that head on its own basis; a head the lane saw leave the queue and still open names no carry when it is merged later; a merge through Main's `bin/fm-pr-merge.sh` call records no carry, and `state/review-records.jsonl` keeps its verdict rows but no row for the live head or the carry, so that a carry happened is not durably recorded on that path.
Any reviewed head that a rebase, amend or squash leaves off R's ancestry, PASS or FAIL, turns carry-over off, so the next base update needs a fresh read; this is a false refusal, never a bypass.
A rewrite of R that keeps its tree, such as an amended message or a squash, carries from R.
Once such a rewrite is itself read, an update of either one refuses: the rewrite and the head it replaced both have review rows and neither builds on the other, so whichever of the two is the newest reviewed head, the other fails the ancestry rule.
A later reviewed head that builds on both carries again while it is the newest reviewed head; a later read of either sibling makes that sibling the newest reviewed head, and the next update refuses again.
A clean merge of a branch that is not on the base is unread content and refuses.
The residual risk is an interaction between R and newer base content that the reader never saw together; required checks at the exact live head, which `bin/fm-pr-merge.sh` still demands, are the guard for that, as they were for any two PRs reviewed separately.
Accepted carry-overs are disclosed as the fact `review carried from <R>` in verify's text output and as `carried_from` in `--json`.
The regressions are in [`tests/fm-review-record.test.sh`](../tests/fm-review-record.test.sh).
Their sensitivity controls remove only the tree comparison, the graft setting or the replace-ref setting, or run the proof unisolated in the task worktree, and show the matching unread change then carries: an unread line, a base graft, a replace ref, a worktree-config driver with a root `.gitattributes`, an environment driver with `.git/info/attributes`, and a global driver in `~/.gitconfig` or under `$XDG_CONFIG_HOME/git`.
The scratch-repository control shows instead that a proof run in the worktree writes to the task's object store; it shows no acceptance.
Global configuration and global attributes are each removed by two independent settings, so their control removes the whole isolation rather than one line.
System configuration and system attributes are removed but not exercised, because a test cannot plant those files.

### Friction ledger

The pilot refusal instrument records teardown nested-copy/preservation predicates and Jev guard pre-tool refusals in the explicit owning `FM_HOME/state/friction.jsonl`.
It does not establish a false-block rate or adjudicate whether a refusal was legitimate.
Usage, queue contention and failures to read or write Git state alone are not policy events and print a plain `error:`.
A landing check that could not ask (the forge or origin cannot be reached, or HEAD changed during the proof) and a `git worktree remove` that fails for any reason other than Git protecting the copy's contents also print a plain `error:`; only a proved not-landed result is `copy-landed`, and only Git's own refusal is `nonforced-removal`.
Git's own refusal is decided from the copy itself before the attempt (modified or untracked files, a modules directory in its git directory even after a submodule deinit, or an initialized submodule, which are Git's own conditions) together with Git's fatal exit status 128, never from Git's message text, so neither the user's locale nor a delete failure such as EACCES or EBUSY can change what is counted.
A copy that is not a Git worktree root or has a HEAD that cannot be resolved stays that way until someone decides, so teardown refuses it as `copy-worktree-root` or `copy-head-resolved` with a human-only question.
A held copy that is listed among refusals, because another copy in its slot stops the close, is typed `copy-ignored-files` when ignored files that exist nowhere else are what hold it, and its question asks about those files, not about a landing.
Each rule asks one question, worded the same at every site that refuses it; a rule about a process or a creation-lock launcher names its pid.
Every field the envelope prints shows any control character, newline included, as `?`, so a copy path, lock reason or tool message cannot add a `completing-command:` or `human-only-exit:` line of its own.
The shell [refusal envelope](../bin/fm-refuse-lib.sh) prints `REFUSED: guard=<stable-id> rule=<predicate-id> missing=<actual missing proof>`, followed by `completing-command: <supported command>` or a literal `human-only-exit: <new question>` line.
The caller retains its existing exit code; a telemetry failure never adds a refusal, changes that code, or changes hook JSON or the Claude Stop exit-2 contract.
The teardown completing command re-enters its existing proof and automatic ignored-byte preservation path without force after readable source and writable preservation storage are restored.
It carries `FM_HOME`, and each of the state, data and config folders the refused run used (`FM_STATE_OVERRIDE`, `FM_DATA_OVERRIDE`, `FM_CONFIG_OVERRIDE`) when that folder differs from its default under `FM_HOME`, so it reaches the same folders when run from a shell that sets none of them.
Each folder it names is absolute: a relative one is taken relative to the directory the refused run started in, so the command works from any directory.
Each is quoted with `printf %q`, so every byte of it survives on one line, and a root is printed only when it is a different folder from its default once empty and `.` path components are dropped, so a trailing or repeated slash in `FM_HOME` does not print an override.
A run that cannot make one absolute prints the human-only question instead and names that folder.
It is printed with `FM_FRICTION_OPERATION_ID` and `FM_FRICTION_EPISODE_ID` set, and one teardown process keeps one operation across all its refusals, so a refusal, a refusal on retry and the later success are one operation; a human-only exit prints no command and carries none.
A forced or legacy-record teardown prints a human-only exit for that refusal instead, because the printed command carries no force or legacy flags and so could not complete that run; the owner re-runs it with the owner's own flags.
Unknown landing, lock ownership or retained disposition remains an explicit question, not permission to discard work.

The single [writer](../bin/fm-friction-ledger.py) accepts one complete JSON event on stdin or constructs a blocked event through its `refusal` interface; its header and `--help` own exact invocation mechanics.
Only an explicit absolute `FM_HOME` selects the ledger; cwd and `FM_STATE_OVERRIDE` do not redirect it.
The `fm-friction.v1` schema has exactly these fields:

```json
{"schema":"fm-friction.v1","event_id":"unique-event","at":"2026-10-18T00:00:00.000Z","guard_id":"stable-owner","rule_id":"specific-predicate","guard_revision":"unknown","task_id":"unknown","actor":"unknown","execution_kind":"live","subject":{"kind":"nested-copy","identity":"unknown","head":"unknown"},"attempt_id":"one-attempt","operation_id":"one-intended-action","episode_id":"one-continuous-block","outcome":"blocked","reason":"typed-reason","exit_printed":true,"exit_kind":"machine","proof_digest":"unknown","theater":"unknown","new_information":"unknown","first_block_at":"2026-10-18T00:00:00.000Z","elapsed_ms":null,"adjudication":"unknown"}
```

Identifiers, `actor`, `reason`, `subject.kind` and `new_information` are bounded typed tokens, never free-form descriptions.
Source revision, task identity, subject identity/content head and accepted-proof identity are `sha256:<64 lowercase hex>` digests or `unknown`.
The shell constructor hashes subject and task context and the enforcing source file, leaving unobserved head/proof identity unknown.
`at` and non-null `first_block_at` are UTC timestamps ending in `Z`; `elapsed_ms` is a nonnegative integer measurement or null, never an inferred duration.
`outcome` is `blocked`, `worked-around`, `bypassed`, `retried`, `retry-succeeded`, `completed`, `abandoned` or `escalated`.
`execution_kind` is `live` or `test`; `exit_kind` is `machine`, `human-only` or `none`, with boolean `exit_printed` true exactly when an exit is printed.
`theater` is `yes`, `no` or `unknown`; `adjudication` is `legitimate-false-block`, `harm-caught`, `policy-changed` or `unknown`.
The pilot leaves adjudication, theater and fact delta unknown rather than inventing evidence.
A retry is a new attempt/event under the same operation/episode, so a retry that is refused again is another `blocked` event; a terminal event appends its measured elapsed time without rewriting the blocked event.
The writer's `outcome` interface appends a follow-up only for the `FM_FRICTION_OPERATION_ID` it is given, only when that operation already holds a blocked event for the same guard, task and subject, and a terminal outcome (`retry-succeeded`, `completed`, `abandoned`) at most once; elapsed time runs from the first block.
Teardown records `retried` when a run starts with such an operation, `retry-succeeded` when it removes a copy that was refused, and `completed` when the teardown finishes without a lost slot.
No site observes `abandoned`, `worked-around`, `bypassed` or `escalated`, so none is recorded.
`FM_FRICTION_EVENT_ID`, `FM_FRICTION_ATTEMPT_ID`, `FM_FRICTION_OPERATION_ID` and `FM_FRICTION_EPISODE_ID` supply existing correlation identities when available; otherwise the constructor generates a fresh event/attempt identity, without guessing continuity across invocations.
`FM_FRICTION_EXECUTION_KIND=test` separates fixtures, and `FM_FRICTION_ACTOR` supplies a known typed role; absent actor information remains unknown.
Commands, completing questions, tool output, credentials, raw paths and customer content are never ledger fields.

Records are bounded to 8,192 encoded bytes and published with one append operation under an exclusive local file lock, with bounded contention handling.
A repeated `event_id` is recognized without appending again, independently of notification deduplication.
History is append-only and is never automatically rotated, truncated or deleted.
A short/crashed append leaves its existing bytes intact; subsequent writes diagnose the incomplete history rather than appending to a corrupt tail or looping on it.
A complete line that fails the schema is diagnosed the same way, as invalid history, never as a fault of the new event.
Preserve that history for reconciliation, then retry optional telemetry with the same event identity after storage/permission/contention repair; generated event identities are included in failure diagnostics, while callers already hold explicitly supplied identities.
An omitted event remains missing evidence, not a guarded-operation failure.
The Jev guard records each pre-tool refusal as a `blocked` event with `guard_id` `FM-JEV-GUARD` right after the refusal's own `state/jev-guard.jsonl` audit row is appended: `rule_id` is that row's typed `branch` value, `subject.kind` is its hook and tool, and the task and subject identities are the writer's digests.
A refusal whose audit row could not be written is not mirrored, and the audit's `AuditUnavailableError` behavior is unchanged.
The mirror is bounded by a short telemetry timeout and never changes the guard's allow or deny: a writer that ran prints its own `fm-friction:` diagnostic, and a writer that could not start or was stopped at that timeout is reported by one guard-side `fm-friction:` line, both on the guard process's stderr, which the Claude hook wrapper discards with every other stderr line.
[`tests/fm-friction-ledger.test.sh`](../tests/fm-friction-ledger.test.sh), [`tests/fm-teardown-docker.test.sh`](../tests/fm-teardown-docker.test.sh) and [`tests/fm-jev-guard.test.sh`](../tests/fm-jev-guard.test.sh) exercise publication failures, completing routes and unchanged harmful-case refusal.

### Format and lifecycle references

- `bin/fm-spawn.sh` owns the base task-metadata fields it emits, while the runtime-backend section below owns backend-specific fields and selector interpretation.

- [`bin/fm-contributions.sh`](../bin/fm-contributions.sh) owns durable published-contribution records under each task, observation bounds, equivalent triage-label configuration, the [review-bot setting above](#contribution-review-bots-configcontribution-review-bots), and the authenticated contribution check.

- [`bin/fm-gh-rest.sh`](../bin/fm-gh-rest.sh)'s header and `--help` own the commands, file formats, environment overrides, and exit codes; [GitHub REST reads and the quota floor](#github-rest-reads-and-the-quota-floor) owns the shared read and degradation behavior.

- The producing PR and Relay helpers own the fields they append, [`bin/fm-status-event-lib.sh`](../bin/fm-status-event-lib.sh) owns status-event vocabulary, [`bin/fm-status-record-lib.sh`](../bin/fm-status-record-lib.sh) owns optional emission-time syntax and legacy unknown-time handling, and `bin/fm-crew-state.sh` owns current-state reconciliation.

- The [`bin/fm-fleet-snapshot.sh` header](../bin/fm-fleet-snapshot.sh) owns the snapshot's event-time and age fields, including secondmate parent-event projections.

- Wake, watcher, away-mode, and Relay-specific state mechanics remain with their named scripts and reference sections rather than being duplicated into one exhaustive state tree here.

### Session-start references

- `bin/fm-session-start.sh`'s header is the single owner of session-start ordering, composed commands, digest contents, and the digest's startup mechanism.

- `bin/fm-startup-network.sh`'s header owns the deferred startup stage that keeps every external-network call and the potentially slow inactive-outcome scan off that digest's blocking path, including its state files and the safety argument for running them later.

- `docs/sessionstart-nudge.md` owns the native session-open adapter tiers that run or nudge the digest command, and the source routing between them.

- `AGENTS.md` retains the run-once and read-once operator rules, lock-refusal safety, installation consent, and direct-report recovery boundaries because those facts apply at every session start.

- Ordinary dead-direct-report recovery is owned by `stuck-crewmate-recovery`, while persistent-secondmate recovery is owned by `secondmate-provisioning`.

## Orchestrator behavior (AGENTS.md)

The shared orchestrator behavior lives in [`AGENTS.md`](../AGENTS.md).
Edit it like any prompt when the fleet is empty.
While tasks are in flight, dispatch shared-repo edits to a crewmate.

## Calm preference (config/calm)

The Pi Calm extension and the Claude Code Calm mod share the local, gitignored `config/calm` preference under the effective Firstmate home.
One `/calm` choice therefore applies on either harness.
Both resolve the home in this order: `FM_HOME`, `FM_ROOT_OVERRIDE`, then the tracked code root derived from their own path under it.
When `FM_CONFIG_OVERRIDE` is present for tests or specialized setup, it selects the config directory directly.

### Values and default

| Value or file state | Result |
| --- | --- |
| `on` | Calm on. |
| `off` | Calm off. |
| Absent, unreadable, or unrecognized | Defaults to off. |

Both written values end with one newline.
`max` is a legacy value from a removed third presentation level.
Its behavior is now ordinary Calm, so it is still read as `on`.
A home upgraded from `max` keeps Calm on rather than dropping to off.

### Saving and reloading the preference

Each `/calm` command saves the new choice before changing live presentation.
A failed write leaves the current choice unchanged and is not reported as a saved preference.
Pi replaces the file atomically; the Claude Code mod uses the plugin API's plain file write.
The Pi extension reloads this preference on every Pi `session_start`, including startup, new, resume, fork, and reload reasons.

The Claude Code mod reloads it on every `session.start`, including same-process session replacement.
It also loads the preference lazily before any row that can draw ahead of that event, including during `claude --continue` restoration.
This preference is local to each Firstmate home and is not part of secondmate inherited configuration.

## Pi supervision branch

On a Pi primary, an in-process supervision branch handles eligible task-local wake rows and selected heartbeat reviews.
Main-only rows stay on the captain-facing path.
[docs/pi-supervision-branch.md](pi-supervision-branch.md) defines its conversation lifecycle, row eligibility, mixed-queue dispatch, heartbeat routing, and pre-drain recheck.
Supervision is default-on: once a Pi primary session owns this home's fleet lock, the branch is eligible for every task with no captain grant file required.

Bash absorbs a genuinely no-op heartbeat before it reaches Pi.
Every watcher-failure alarm stays on the captain-facing main path.
If the branch breaks, wakes still fall back to main in both postures.
The legacy `state/.afk` daemon flag has no effect on Pi.

### Attended and away authority

While the away-posture record `state/.afk-contract` exists:

- The branch takes every actionable row.
- No processing turn opens on the parked main.
- Main's standing authority moves to the branch through the guarded scripts, each retaining its own gate.

[docs/pi-supervision-branch.md](pi-supervision-branch.md#postures) defines that posture.

While attended, the branch cannot merge a PR, land local work, freshly spawn, or answer a decision.
These are the bounds set by the captain-approved architecture.
Every existing captain gate remains unchanged in either posture.
Homes on other primary harnesses do not load the Pi branch extension; shared per-task lease behavior is owned by `bin/fm-lease-lib.sh`.

The [operational home layout](#operational-home-layout-and-state) section and the owning script headers route the branch's `state/` runtime files to their format and lifecycle owners.

### Outcome delivery and acknowledgement

While attended, a captain-facing branch outcome (verdict `captain`) is saved as one exact visible transcript entry keyed by sequence.
It then opens one processing turn on main for that sequence.
The turn stays open until main acknowledges the sequence through its `fm_branch_processed` tool.
While away, the entry is saved, but processing waits until the away-posture record is archived.
The branch prompt's "Verdict: routine or captain" section owns the distinction between captain-facing, unsolicited routine, and unchanged-review outcomes.

The generated [Pi supervision protocol](supervision-protocols/pi.md) owns main's event ownership, acknowledgement duty, and conversational treatment for merged outcomes, while the persisted entry itself owns captain visibility.
A task-level routine no-change outcome or a no-change heartbeat explicitly reported with `silent=true` is delivered without a rendered note; the branch prompt owns task-level eligibility, and every other routine outcome still appends a rendered, sailboat-prefixed note.

## Pi supervision branch model and effort (config/supervision-branch-model, config/supervision-branch-effort)

The branch can run on a cheaper model than main because supervision is an easier job than the captain's own conversation.
It can also use a lower reasoning effort because supervision needs less reasoning than that conversation.

### Choose a model and effort

The Pi `/supervision-model` command settles both in one flow: it opens a selector over the models that Pi reports with configured credentials and that this home's stored credentials let the isolated supervision branch resolve, plus a first "Follow main" entry, and then a second picker for the branch's reasoning effort.
In Pi's terminal TUI, the model step uses Pi's bounded scrolling list with its input and fuzzy filtering primitives, the same list primitive Pi's `/model` picker scrolls: typing filters the entries, "Follow main" stays the first entry whenever it still matches, and a long catalog scrolls inside the dialog instead of running off the terminal.

The non-TUI RPC, JSON, and print modes have no custom-component surface and keep Pi's generic selector without search, where terminal overflow does not apply.
The effort list is a handful of levels and stays on Pi's plain selector dialog.

Both picks change the supervision branch alone and never the captain's own conversation model or effort.

### Saved settings and available models

The command saves the model pick in gitignored `config/supervision-branch-model` and the effort pick in gitignored `config/supervision-branch-effort`.
Both live under the effective Firstmate home, resolved in this order: `FM_HOME`, `FM_ROOT_OVERRIDE`, then the tracked code root derived from the extension path.
When `FM_CONFIG_OVERRIDE` is present for tests or specialized setup, it selects the config directory directly.
Firstmate keeps no model catalog of its own.
The list is the intersection of what Pi reports when the picker opens and what a fresh isolated branch runtime can run.

A provider that exists only because an extension registered it inside the captain's session, such as pi-devin-auth's `devin`, is offered and can be pinned or followed like any other; [pi-supervision-branch.md](pi-supervision-branch.md#cost-model-and-the-byte-stable-prefix) owns how that registration reaches the isolated branch runtime.
Stored OAuth and API-key credentials retain their native credential type because Firstmate never copies, converts, installs, or overwrites credentials for the branch runtime.

### Model file format and default

The model file holds one `<provider>/<model-id>` line followed by one newline.
Parsing splits at the first `/`, so a provider-qualified model id such as `openrouter/anthropic/claude-sonnet-4-5` survives intact.
An absent, unreadable, or unparseable file means no pin.
The branch then follows main's current model, applied explicitly and live whenever main changes models mid-session.

### Following a native Codex model

When main uses `codex-native`, following main explicitly selects the same model through ordinary Pi's `openai-codex` provider, so the background branch owns an independent Pi conversation.
If that ordinary Pi model is unavailable, the branch refuses to build and returns the notification to main; it never inherits the main native thread or silently selects a different model.

Picking "Follow main" under a `codex-native` main reports that same `openai-codex` model, or that same refusal, because the command and the branch build share one follow rule.
A `codex-native` branch pin is refused and excluded from the picker.

### Applying and changing a model pin

A valid pin wins over main and remains unaffected by main's model changes.
Picking "Follow main" removes the file, and the command writes a pin at mode `0600` and replaces it atomically so a failed write leaves the current choice unchanged rather than claiming persistence.

The file decides the branch model on every build: the new conversation opened at each main session start, and a reopen after a model or effort change within a session.
It overrides the model Pi would otherwise restore from the reopened branch session, so the choice survives both cases.
That override is what keeps "Follow main" honest: a branch conversation that ran under an earlier pin still records that model, so clearing the file explicitly applies main's model rather than letting the reopened session restore the old one.

### Unavailable models

For ordinary Pi providers, an unpinned build passes no model override only when main's model is unknown or this home's stored credentials cannot run it in the isolated branch runtime.
This preserves the behavior from before the file existed.
Model choice never loses the wake.
If main's model could not be applied, the command reports that failure instead of reporting a change that did not take effect.
If a pin names a model Pi cannot return because it is unknown or has no configured credentials, the branch refuses to build.
It sends the accepted wake back to the watcher's captain-facing main path, as any other unreachable branch does.
It never silently falls back to main's model.

Picking also releases the live branch so the next wake reopens this session's own branch conversation under the new model without waiting for a session replacement.

### Effort file format and available levels

The effort file holds one Pi thinking level followed by one newline.
Model and effort pins are independent: a captain may pin either, both, or neither.
The effort step follows the model step because the effective branch model determines which levels exist.
The menu uses Pi's own supported-level list.
Models without extended levels do not offer them; a non-reasoning model offers only `off`.

The picker keeps no effort catalog of its own; when main's model cannot be resolved, it first resolves the model recorded by the most recent branch conversation and uses Pi's supported levels for that effective model.
If neither model can be resolved, the picker invents no levels and the command says that the branch's effective effort cannot be determined.

### Applying and changing an effort pin

An absent, unreadable, or unrecognized file means no effort pin.
The branch then follows main's current effort, applied explicitly and live whenever main changes effort mid-session.
A valid pin wins over main and remains unaffected by main's effort changes.

Picking "Follow main" removes the file, and the command writes an effort pin at mode `0600` and replaces it atomically, exactly as it writes a model pin.
The effort file's current state decides the branch effort on every branch build, on the same create-and-reopen contract as the model pin and for the same reason: a reopened branch conversation records the effort it last ran under, so only an explicit override keeps "Follow main" honest.

Only when main's own effort cannot be read either does an unpinned build fall back to passing no effort override at all, which is the behavior from before this file existed.

### Unsupported effort levels

Pi maps an unsupported pinned level to the branch model's nearest supported level.
Effort never causes the branch to refuse a build.
The captain's raw pick is kept so it applies again on a model that supports it, and the command reports the level the branch will actually use.
An effort token Pi would not recognize at all is treated as no pin rather than passed to that clamp, which would otherwise collapse a typo into the model's lowest level.

### Cancellation and inheritance

Cancelling the model picker cancels the whole command and changes neither choice.
Cancelling only the effort picker keeps the standing effort choice and still applies the model pick from the same run.
The command's closing message reports both choices as they will take effect.

Both choices are local to each Firstmate home and are not part of secondmate inherited configuration, the same as the Calm preference; a secondmate home pins its own supervision model and effort with its own `/supervision-model`.

## Supervision host (config/supervision-host)

Two optional local, gitignored files control the supervision host for this home: `config/supervision-host-off` opts the home out, and `config/supervision-host` opts a home in and selects its engine.
The host runs the supervision branch's contract on a headless engine session beside a non-Pi primary.
[docs/supervision-host.md](supervision-host.md) defines its design, current scope, and verified engines.
A Claude, Cursor, OpenCode, omp, DSH, Grok, Codex, or Antigravity (`agy`) primary can run the host.

A present `config/supervision-host-off`, whatever it holds, opts the home out on every primary.
Otherwise a Claude primary runs the host by default: with no `config/supervision-host` it runs exactly as with an empty one, at the Claude engine's default model.
A Cursor, OpenCode, omp, DSH, Grok, Codex, or agy primary runs the host only while `config/supervision-host` exists and the home is not opted out.
A home that does not run the host behaves exactly as it does without it, and a Pi primary keeps its in-process supervision branch whatever either file says.
`fm_supervision_host_enabled` in `bin/fm-supervision-engine-lib.sh` implements this gate for every reader.

While the home runs the host, the primary's arm owner runs it in place of the watcher arm.
The host handles wakes on the engine under the [posture rules](supervision-host.md#postures), including an away record and attended operation on a Claude or Cursor primary with a verified dialog mirror.
On that home, `/afk` launches no away daemon; see [Quiet mode](supervision-host.md#quiet-mode) for `/quiet`'s attended statement and fallback.
The same gate governs the primary's dialog-mirror hooks (`bin/fm-host-mirror.sh`), which record on a Claude or Cursor primary ([supervision-host.md](supervision-host.md#the-dialog-mirror)).
Grok's arm command is rendered at session start, so a change to its host mode takes effect at its next session start; the other arm owners check the gate at every arm.

### Engine selection

`config/supervision-host` may be empty or hold one line `<engine> [<model>]`:

- empty or `default` selects the primary harness's own engine at that engine's default model (`sonnet` for the Claude engine);
- `<engine> [<model>]` names a verified engine, currently only `claude`, and optionally the engine's own model name or alias; `default <model>` selects the primary harness's engine with that model.

Only Claude has a verified engine of its own, so a Cursor, OpenCode, omp, DSH, Grok, Codex, or agy home names `claude` in the file.
Engine sessions follow the [session launch policy's scope](#session-launch-policy-configsession-launch-policy); engine selection follows the rules above.

### Failures, when changes apply, and inheritance

An unverified engine, a primary without a verified engine, or a malformed line leaves the host without an engine.
It takes no wake, so every wake reaches main as it would without the host.
Each away-posture wake includes a line naming the problem.
The running host reads both files at every wake, so an engine change or an opt-out takes effect at the next wake without a restart.

The opt-out is inherited into secondmate homes: a primary that opts out also opts its secondmates out, and clearing it restores each mate's own host setting at its next spawn or convergence.
The primary-authoritative propagation contract, including removal of a mate's local opt-out when the primary has none, is owned by [`secondmate-provisioning`](../.agents/skills/secondmate-provisioning/SKILL.md).
`config/supervision-host` is local to each home and not inherited, because each home's engine and model are its own choice.
While the home runs the host, main's lease-checked commands also take the per-task lease lock, so a claim by the host's engine cannot race a mutation main already started (`bin/fm-lease-lib.sh`).

## Backlog backend (.tasks.toml / config/backlog-backend)

The tracked `.tasks.toml` pins the default `tasks-axi` markdown backend to `data/backlog.md`, with `done_keep = 10` and an archive at `data/done-archive.md`.
A home may instead select another tasks-axi adapter such as Beads through its own `.tasks.toml` or `TASKS_AXI_BACKEND`; firstmate still uses only tasks-axi verbs for routine backlog reads and mutations, and the adapter maps `start` and evidence-bearing `done` transitions to its native statuses and evidence fields.

### Captain holds on Beads

Captain-hold row creation is owned by [`bin/fm-captain-hold.sh`](../bin/fm-captain-hold.sh) `hold`: when no work item exists, it creates an ordinary backlog row (`--kind captain` metadata; Beads native type `task`) and then applies the captain hold.
Captain rows have no Beads due semantics, so that create path waives a Beads `due.required` setting rather than passing a synthetic `--due`; `--until` remains the optional hold deferral.

New captain holds require a named authority boundary and a concrete if-no action, stored on the task and visible through `tasks-axi show <id> --full`; [`bin/fm-captain-hold.sh --help`](../bin/fm-captain-hold.sh) owns the flags and allowed names.
A call without those facts is Main's to decide, not the captain's to hold.
Existing holds remain readable and resolvable without the new fields, and an unresolved hold may be deferred again without supplying them.
The answer path also accounts for an avoidable wait when the answer matches the hold's separately recorded exact recommendation; the script header owns that field and the home-local delay-log contract.
The tool accepts a hold without `--recommendation`, but every filer whose card carries a `Recommendation:` is expected to supply it.
Its value is the exact answer value that choosing the recommended option sends: the typed words for a typed answer, or for a keyed or Slack answer the option's answer value, never its number and never its display label.
On a Slack card the answer value is the text in parentheses after the label, so `1. Approve the charge (approve)` gives `approve`: a tap or a typed `1` is converted to `approve` before intake.
An answer equal to that value after trimming surrounding whitespace records one delay row; any other answer records none.

Do not register a Beads `types.custom` `captain` type for this: captain is a hold kind, and the fleet Beads `due.required` policy for ordinary work stays in the federated beads config.

### Automatic dispatch and completion

When the automatic transition gate applies, dispatch and completion each move the work item in the same run that creates or removes its task record.
The ordinary successful path therefore keeps the backlog and live task set in sync ([`bin/fm-backlog-transition-lib.sh`](../bin/fm-backlog-transition-lib.sh)).
Under that gate, dispatch accepts only an unheld, unblocked Queued or In flight item in this home; a missing, Done, held, or dependency-blocked item is refused before any endpoint or local copy is created.

[`bin/fm-tasks-axi.sh`](../bin/fm-tasks-axi.sh) refuses `add --start` and its `create --start` alias.
Either would place a row In flight without a task record, status file, or inbox, counting it as live work that nobody is doing.
The wrapper still passes through the documented direct transition `tasks-axi start <id>`.
Completion refuses to report success until the item is closed, and session start reconciles this home's own books after an interrupted run.

When a spawn is interrupted after launch delivery began, its exit path re-reads the paired task record and the backlog row under the same per-task lock as the commit, repairs a row the commit believed it had moved, and reports only what was verified or honestly attempted, never intent phrased as outcome ([`bin/fm-spawn.sh`](../bin/fm-spawn.sh); [`tests/fm-backlog-atomicity.test.sh`](../tests/fm-backlog-atomicity.test.sh)).

### Which backlog receives a transition

Automatic transitions run from the configured data directory's parent, letting that home's effective tasks-axi configuration address its selected adapter while keeping relative scout-report links rooted there.
The wrapper resolves the data directory against the caller's working directory before entering that parent, and uses the same absolute path for restart provenance updates, failed-transition readback, and rollback.
A markdown backlog is additionally addressed by an explicit `--file` at `<data>/backlog.md`, so the change lands in the home that owns the task regardless of the caller's working directory.

Any other configured adapter is addressed by that root alone, because `--file` would override the adapter's own workspace path.

### Exemptions and refusal conditions

The gate does not apply to persistent secondmates, manual-backend homes, or markdown homes without a backlog file.
Those retain their existing persistent-agent, manual, or ad-hoc lifecycle behavior.
Configured non-markdown adapters remain active without that file.
Migrated-hold resolution on a beads home reads its graph path, binary, and prefix from the root `.tasks.toml` `[beads]` section only, and refuses (rc=2) when the beads backend is selected elsewhere (a `TASKS_AXI_BACKEND` override or user-level config) with no root-level `[beads]` section.

On an automatic-backend home, missing or incompatible `tasks-axi`, an unresolvable configured data directory, or one containing a control byte fails lifecycle work before mutation.
An unreadable backend configuration can refuse lifecycle work before the no-backlog exemption applies; repair the configuration named in the diagnostic ([backend resolution contract](../bin/fm-tasks-axi-lib.sh)).

### Handoffs between homes

Secondmate handoffs bypass that routine-backend choice: `fm-backlog-handoff.sh` keeps only its own fleet-level validation and delegates the item move to `tasks-axi mv`; its [script header](../bin/fm-backlog-handoff.sh) owns route-specific wake outcomes and remote outbox release.
It moves in-scope `## Queued` items only and refuses `## In flight` and historical `## Done` records, which stay with their home for pruning or archiving.

Handoff item bodies must use at least two leading spaces, and the helper refuses a selected item with a single-space or tab-indented continuation rather than risk orphaning it.
Because bootstrap requires `tasks-axi` on `PATH` on every profile, that delegation works fleet-wide, and the `config/backlog-backend=manual` knob governs firstmate's own hand-editing of its backlog, not this validated helper.

### Required tools and manual mode

Compatible means the installed build passes the shared version and feature probe owned by [`bin/fm-tasks-axi-lib.sh`](../bin/fm-tasks-axi-lib.sh), including the atomic multi-ID move required by handoff delegation.
Bootstrap requires compatible `tasks-axi` on every profile; see "Toolchain" below for missing-tool reporting and silent default-backend behavior.

Set the local, gitignored `config/backlog-backend` file to `manual` to force manual backlog editing and suppress the verbose `BOOTSTRAP_INFO: tasks-axi available` fact, not missing-tool reporting.
A `manual` home owns its backlog file outright: the lifecycle transitions above are skipped there, dispatch and completion never fail over the file's contents, and a completed teardown prints the hand edit that is owed instead.

Absent or `tasks-axi` selects the tasks-axi path.
On the default markdown adapter, tasks-axi and manual edits produce the same `## In flight`, `## Queued`, and `## Done` sections.

### Using a separate operational home

The tracked `.tasks.toml` paths resolve against the directory tasks-axi runs in, not `FM_HOME`, so a bare `tasks-axi` run from the code root addresses the code root's `data/` whenever the home lives elsewhere.
tasks-axi replaces its target by renaming a temporary file over it.
If the target is a symlink, the write replaces it with a regular file.
Linking the code-root copy into the home therefore forks the queue on the first write instead of keeping the copies in sync.

Run every routine Firstmate backlog command through [`bin/fm-tasks-axi.sh`](../bin/fm-tasks-axi.sh).
Like lifecycle transitions, it addresses this home's backlog, archive, and opt-in fleet ledger from any working directory, including a caller-relative `FM_HOME`.
Changing directories is not the correctness boundary: a bare relative write still addresses the caller's directory, while home-owned entry points resolve their destinations themselves.
[`tests/fm-home-writes.test.sh`](../tests/fm-home-writes.test.sh) exercises those write paths from a project-like foreign directory, including a negative control reproducing the bare relative-append incident.
[`tests/fm-tasks-axi.test.sh`](../tests/fm-tasks-axi.test.sh) also covers nested relative homes and caller-relative state/config overrides with the fleet ledger enabled.
Bootstrap reports a code-root `data/backlog.md` or `data/done-archive.md` that is not this home's own file as a `BACKLOG_RECONCILE: code-root ...` line, even in a read-only session.

## Runtime backend (config/backend / FM_BACKEND)

For spawn-capable adapters, the runtime session-provider backend controls where task windows/endpoints are created, captured, sent to, watched, and killed.

| Runtime backend | Verification status | Reference |
| --- | --- | --- |
| `tmux` | Verified reference backend | [`docs/tmux-backend.md`](tmux-backend.md) |
| `herdr` | Has its own required CI lane | [`docs/herdr-backend.md`](herdr-backend.md) |
| `zellij` | Experimental; no dedicated real-backend CI lane | [`docs/zellij-backend.md`](zellij-backend.md) |
| `orca` | Experimental; no dedicated real-backend CI lane | [`docs/orca-backend.md`](orca-backend.md) |
| `cmux` | Experimental; no dedicated real-backend CI lane | [`docs/cmux-backend.md`](cmux-backend.md) |

Treehouse remains the worktree provider for tmux, herdr, zellij, and cmux, since herdr, zellij, and cmux are session providers only; Orca provides both the task worktree and terminal endpoint.
For projects with a governed existing-slot provisioner, spawn and scout promotion attest that assigned copy before admission; [`fm-spawn.sh --help`](../bin/fm-spawn.sh) owns explicit scope, branch identity, reuse, and retained-refusal behavior, and [`fm-promote.sh`](../bin/fm-promote.sh) owns the promotion flags.

Every admitted Herdr runtime requires a `python3` on its runtime PATH that runs as Python 3 to read process environments and prove runtime ownership, including local homes and remote hosts on every supported platform.
Remote launch-agent prerequisites and repair refusals are owned by [remote readiness](remote-secondmates.md#required-remote-tools).
Ownership remains unproven rather than being accepted from an unreadable environment.

### Backend selection order

New spawns choose the backend in this order:

1. An explicit `--backend` flag authorized for that exact task by a present captain instruction or the task's own accepted brief.
   A later task cannot inherit that authority by analogy.
2. `FM_BACKEND`.
3. The first non-empty line of local, gitignored `config/backend`.
4. Runtime auto-detection from `$TMUX`, Herdr's native `HERDR_ENV=1` or managed-child `FM_HERDR_RUNTIME=1`, or cmux runtime signals.
5. Default `tmux`.

If more than one runtime marker is present, detection resolves innermost-first: `$TMUX` is checked before Herdr's native or managed-child runtime marker, which is checked before cmux's primary `CMUX_WORKSPACE_ID` marker and its documented fallback signals - tmux or herdr started from inside a cmux terminal is the innermost, currently-executing layer, while cmux itself (a terminal application, not a nestable multiplexer) is always checked last.
See [`docs/cmux-backend.md`](cmux-backend.md#runtime-detection) for why cmux can be selected when `CMUX_WORKSPACE_ID` is absent.

Auto-detected Herdr stays silent like tmux, while auto-detected cmux prints a stderr notice naming `config/backend` and `--backend tmux` because cmux remains experimental.
Zellij and Orca are never auto-detected; select them by putting the name in a local `config/backend` file, by exporting `FM_BACKEND=<name>`, or by telling the first mate in chat.

### Accepted backends and secondmate limits

Any value other than `tmux`, `herdr`, `zellij`, `orca`, or `cmux` is rejected until another adapter is implemented and verified.
`fm-spawn.sh` accepts `tmux`, `herdr`, `zellij`, `orca`, and `cmux` for ship and scout tasks; `backend=orca` and `backend=cmux` both still refuse `--secondmate` until secondmate launch semantics are designed for each.

`codex-app` is not an accepted runtime backend yet; [`docs/codex-app-backend.md`](codex-app-backend.md) owns the Codex App boundary.

### Liveness classification

The session-start secondmate liveness sweep and the watcher's secondmate liveness tick use the recovery-grade `fm_backend_agent_state` classifier where verified.
The comment above that function in `bin/fm-backend.sh` is the single owner of its detailed state contract and recovery authorization.

The compatibility helper `fm_backend_agent_alive` continues to collapse those detailed results to `alive`, `dead`, or `unknown` for older callers.

### Dependency and socket checks

- A herdr spawn additionally version-gates against the installed `herdr` binary's protocol and requires `jq` and `python3`, refusing loudly on an incompatible or missing installation.

- A zellij spawn additionally version-gates against the installed `zellij` binary's version and requires `jq`, refusing loudly when either is missing or the version is older than the `zellij` floor in `bin/fm-tools.tsv`.

- A cmux spawn additionally version-gates against the installed `cmux` binary's version, requires `jq`, and requires the control socket to be reachable and accessible (see [`docs/cmux-backend.md`](cmux-backend.md) "Setup" for the one-time socket-access configuration this needs; Automation mode is the recommended socket control mode, with Password mode supported via `config/cmux-socket-password`), refusing loudly and non-retryably on a `cmuxOnly`/unauthenticated socket.

A backend spawn refusal from a missing dependency, version gate, or unauthenticated socket is terminal for that selected backend; firstmate surfaces it as a blocker instead of silently retrying another backend.

### Task metadata

Task meta records `backend=` only for a non-default backend; an absent `backend=` means `tmux`, preserving existing default-path meta files.

- Every new task records `endpoint_task_id=` as the cleanup binding between the metadata filename and its opaque runtime endpoint.

- A herdr task additionally records `herdr_session=`, `herdr_workspace_id=`, `herdr_tab_id=`, and `herdr_pane_id=`.

- A zellij task additionally records `zellij_session=`, `zellij_tab_id=`, and `zellij_pane_id=`.
- An Orca task additionally records `orca_worktree_id=` and `terminal=`, with `window=fm-<id>` kept as the shared firstmate alias.

- A cmux task additionally records `cmux_workspace_id=` and `cmux_surface_id=`.

- A task re-pointed at a replacement copy records one `prior_worktree=` line for each copy it left, or a `released_worktree=` line for a pool slot it left and released; [Reassociating a task with a replacement copy](agent-control.md#reassociating-a-task-with-a-replacement-copy) owns those fields.

### Task selectors

Task selectors for `fm-peek.sh`, `fm-send.sh`, and `fm-crew-state.sh` resolve centrally through `fm_backend_resolve_selector`.
A selector containing `:` is passed through as an explicit backend endpoint escape hatch.

Otherwise an exact task id matching `state/<id>.meta` wins before the legacy `fm-<id>` label fallback, so task ids that themselves start with `fm-` route to their own metadata instead of being stripped.
A metadata-routed selector returns the recorded backend target (`terminal=` for Orca, otherwise `window=`), and matching explicit targets can still recover the recorded backend when metadata contains the same endpoint.

Only metadata-routed task selectors carry secondmate-marker and Codex-harness context; explicit endpoint escape hatches do not.
These rules are the single owner of the task-selector vocabulary.
Backend guides and other documents refer here instead of restating the resolution order.

### Teardown identity checks

`fm-teardown.sh <id>` takes a task id directly and validates the complete metadata-only endpoint identity before any runtime dispatch or cleanup mutation.
Missing, empty, duplicate, malformed, backend-inconsistent, or task-mismatched endpoint records are preserved and refused.

Legacy tmux metadata remains cleanup-compatible when its exact window name is `fm-<id>`; opaque non-tmux endpoints require their recorded `endpoint_task_id=` binding.

### Superseded pool folders

Treehouse places a project's pool folder under its root and names it `<repo>-<first six hex digits of the SHA-256 of the resolved origin URL>`, so repointing `origin` (for example from an upstream to a fork) or moving the root moves the project to a new, empty folder and leaves earlier copies, and the task records that name them, in the old one.
Teardown acts only on the slot whose path is the recorded copy, because `treehouse lease` and `treehouse return <name>` resolve a slot name in the current pool only: it leases a slot only when the slot is proved to be in the current pool, and otherwise keeps project custody and returns the copy by path.
Such a copy takes the ordinary route: plain `bin/fm-teardown.sh <task>` with no operator `--force`, the landed-work test first and unchanged, and only then the same `treehouse return --force <path>` every ordinary teardown uses after that proof.
Firstmate asks Treehouse where the current pool is and never predicts it: when `treehouse pool-dir`, run from the project, prints one absolute directory, a slot is in the current pool only when its pool folder is that directory as a resolved path, with no `treehouse status` call.
When the installed Treehouse has no `pool-dir`, or its output is not one absolute path, one `treehouse status --json` listing, run from the project, is read at most once per teardown and reused for every descendant, and only a path it lists is in the current pool.
`treehouse get` allocates from the current pool only, so an unleased slot in a superseded folder does not stop a start; each start judges this again, so a folder that becomes current again is protected again.
A held close, and a shared slot's claimant record retiring with one remaining record, leave copies in the slot, so they lease a superseded-folder slot by its exact path with `treehouse lease --path` once every refusal check has passed, so a close that refuses leaves no new lease, and Treehouse then never hands it out, whichever folder is current; without `lease --path` (treehouse v3.1.7-fm or later) they refuse and the copies stay held.
A dirty copy in an old folder is therefore still refused, before any return or lease release, and so is an unlanded one that the attended recorded-bundle exception in [`bin/fm-teardown.sh`](../bin/fm-teardown.sh)'s header does not cover.
A lease an earlier teardown took by name on a same-named slot of the current pool is released with `treehouse return <path> --if-lease-holder <task>`, after the reservation and the held-copy record checks, and only for the current-pool slot that bears the recorded slot's name in its old folder, only when its holder is that task, no other task claims the slot, no process runs inside it, no copy is registered inside it, and no local task record names a copy in it; a lease left in place, or a listing that cannot be read, is reported with the command that releases it.

### Pool copies a spawn skipped

When `bin/fm-spawn.sh` takes a pool copy it cannot use for the task, it leases that copy in place to the holder `firstmate-skipped:<task>` and records it as one row in `data/<task>/skipped-copies.tsv` (path, reason, holder, epoch, and optional acquisition endpoint), because Treehouse resets a copy when its shell exits and would hand it out again.
A copy that already carried another holder's lease is only recorded, under that holder, and Firstmate never releases it.
A copy skipped because its HEAD is not an ancestor of the task's target (`not_fast_forward`) or is ahead of it (`head_not_target`) is skipped for the task's own target alone.
When the spawn ends - it succeeds, fails or is interrupted - it releases each such copy with `treehouse return <copy> --if-lease-holder firstmate-skipped:<task> --if-lease-id <id> --if-head <head> --if-reset-ref <oid>`, never forced, and only when every proof holds at that moment.
[`bin/fm-skipped-copy-lib.sh`](../bin/fm-skipped-copy-lib.sh) owns those proofs: the pool lists the copy once under exactly that holder and lease identity, nothing runs in it or holds a file of it open, it is clean, and its HEAD is an ancestor of, or equal to, `origin/<the branch a return resets it to>` as the repository last fetched it, so no commit exists only in the copy.
A branch that exists only in the copy's own repository is not enough, and neither is a copy whose repository has no such remote-tracking ref.
`data/<task>/skipped-copies-released.tsv` is a ledger of intents and results, so no lease is returned without a line that names it.
Before a return the release appends a nine-field `intent` line (including lease identity and reset commit) and forces it to disk, re-proves the copy's current state, and when any check fails, nothing is returned.
After a return that took effect it appends a `released` line and drops the row via a locked compare-and-swap on `skipped-copies.tsv`, and when it cannot, the row stays and the next run completes the audit.
A return that did not take effect leaves its intent as the last line for that copy.
The next run reads the pool and ends that intent as `recovered-released` when the pool proves the prior lease acquisition is gone, or `recovered-held` when the same holder still holds that acquisition, before it drops a row or tries again.
A row is dropped only after the ledger and the directory that holds it have been forced to disk again, so a result line that an earlier run wrote and could not confirm is confirmed first, and the row stays when that fails.
At the end of a spawn every other skipped copy, and any copy that fails a proof, stays leased and recorded.
`bin/fm-teardown.sh` releases it only after its landed-work test, which this rule does not change, and the command below releases eligible target-only skips when every proof holds.

A spawn that failed before this rule left its leases behind with no task record, so teardown refuses the task and nothing returned them.
`bin/fm-release-skipped-copies.sh <task> [--record <skipped-copies.tsv>]` reads the record of the home it runs in, or the record named, and applies the same proofs to each `not_fast_forward` or `head_not_target` row.
Both callers enforce the same eligibility gate: only `not_fast_forward` and `head_not_target` rows may be returned through [`bin/fm-skipped-copy-lib.sh`](../bin/fm-skipped-copy-lib.sh), while every other skip reason stays leased for `bin/fm-teardown.sh` or manual release.
It needs no task record and no project, because each copy's own pool is found from the copy, and it never takes `--force`.
It leaves a copy leased, with the reason on stderr, when its holder is not exactly `firstmate-skipped:<task>`, when the pool does not list its path, or when any proof fails; a copy the pool now lists as held by someone else, or as available, only has its row dropped.
The exit status is 0 when every considered row was released or dropped, 1 when a row stays in the record, and 2 when the request or the record cannot be used.
A rerun after a partial run releases only the remainder.

### Herdr homes and presentation

`FM_HOME` determines Herdr's home label: the primary home uses `firstmate`, and a secondmate home marked by `.fm-secondmate-home` uses `2ndmate-<secondmate-id>`.
[`herdr-backend.md`](herdr-backend.md#watching-and-task-containers) owns launcher-bound workspace placement, the label-only fallback, collision handling, and recovery behavior.

The local `config/herdr-presentation-spaces` file instead opts a home out of, or explicitly in to, Herdr's default-on disposable single-task visual projection; [Presentation spaces](herdr-backend.md#presentation-spaces) owns its accepted values, default, Herdr version floor, migration, behavior, safety limits, recovery contract, and narrow locked session-start cleanup of exact restored idle-shell children.
The setting is inherited into secondmate homes under the primary-authoritative contract owned by [`secondmate-provisioning`](../.agents/skills/secondmate-provisioning/SKILL.md).

For normal herdr operations, `HERDR_SESSION` selects the named session, but destructive test cleanup must not rely on `HERDR_SESSION` alone.
Use the explicit guarded cleanup path described in [`docs/herdr-backend.md`](herdr-backend.md) instead of `herdr server stop`.

### Zellij sessions

For normal zellij operations, `FM_ZELLIJ_SESSION` selects the named session and defaults to `firstmate`.
Zellij has no per-home workspace split: primary and secondmate tasks share that one session, and visible tab titles are scoped by the active `FM_HOME` readable label plus a short hash of the resolved `FM_ROOT` path as `fm-<home-label>-<id>`.

Use the guarded cleanup path described in [`docs/zellij-backend.md`](zellij-backend.md) instead of `kill-all-sessions` or `delete-all-sessions`.

### cmux workspaces

cmux has no session layer at all - one workspace per task, in whatever cmux window is open - and its socket password (when configured) is read from local, gitignored `config/cmux-socket-password` under the effective config directory, never committed.
The caller-facing label remains `fm-<id>`, but the actual cmux workspace title is scoped by the active `FM_HOME` readable label plus a short hash of the resolved `FM_ROOT` path as `fm-<home-label>-<id>`.

Test cleanup must use the guarded path in [`docs/cmux-backend.md`](cmux-backend.md#current-operation-and-safety), never enumerate-and-close every workspace.
`config/backend` is inherited into secondmate homes under the primary-authoritative contract owned by [`secondmate-provisioning`](../.agents/skills/secondmate-provisioning/SKILL.md).

## Away-mode supervisor backend (FM_SUPERVISOR_BACKEND / FM_SUPERVISOR_TARGET)

The `/afk` sub-supervisor injects escalation digests into firstmate's own pane independently of where new task endpoints are spawned.
It currently supports only `tmux` and `herdr` supervisor panes.

Set `FM_SUPERVISOR_BACKEND=tmux|herdr` and `FM_SUPERVISOR_TARGET=<target>` to override both axes explicitly; for herdr the target is `"<session>:<pane-id>"`.
Without overrides, backend detection uses `$TMUX_PANE` first, then `HERDR_ENV=1` or `FM_HERDR_RUNTIME=1` with `HERDR_PANE_ID`, then falls back to `tmux`.

That keeps a tmux pane nested inside herdr on the tmux transport, matching the runtime backend's innermost-first rule.
Target detection uses `FM_SUPERVISOR_TARGET`, then `$TMUX_PANE`, then `"${HERDR_SESSION:-default}:${HERDR_PANE_ID}"` under herdr, then the legacy `firstmate:0` tmux fallback with a warning.

Selecting any other supervisor backend, including `zellij`, `orca`, or `cmux`, refuses at daemon startup instead of trying tmux injection primitives against a non-tmux pane.

## Away-mode wedge alarm channels (config/wedge-alarm)

When away-mode injection wedges past `FM_MAX_DEFER_SECS`, the sub-supervisor raises a loud, rate-limited alarm.
Beyond the durable `state/.subsuper-inject-wedged` marker and the tmux status-line flash, it attempts a configured backend-independent active alert that can reach the captain even when every pane and its backend status-line is unreadable.

### Channels and overrides

`config/wedge-alarm` (local, gitignored) lists channel directives, one per non-empty, non-comment line; every listed non-`off` channel fires, best-effort.
`FM_WEDGE_ALARM_CHANNEL` overrides the file with a single directive.

Directives are `off` (a position-independent kill switch that disables every active alert), `auto`/`default`, `osascript` (macOS Notification Center banner), `herdr` (herdr UI notification), and `command:<cmd>` (run `<cmd>` via `sh -c`, summary on `$1` and stdin).
An absent file means `auto`, i.e. default-on on macOS; [`wedge-alarm.md`](wedge-alarm.md) owns why that default is safe for both alarm senders.

A missing or failing channel logs and falls through to the next, never crashing the daemon.
See [`wedge-alarm.md`](wedge-alarm.md) for the current channel reference, [`verification/supervision.md`](verification/supervision.md#wedge-alarm-channels) for active evidence, and [`examples/wedge-alarm`](examples/wedge-alarm) for a copyable config.

## Out-of-session watchdog (config/watchdog-resume)

[`watchdog.md`](watchdog.md) owns the operator-managed `config/watchdog-resume` command contract and the watchdog's supported behavior.

## Trace context propagation (config/trace-context / FM_TRACE_CONTEXT)

The optional local, gitignored `config/trace-context` presence flag enables default-off native W3C trace-context propagation.

### Precedence and session boundary

`FM_TRACE_CONTEXT` overrides the file: `1`/`on`/`true`/`yes` enables, any other non-empty value disables, and unset or empty defers to the file.
Each locked home session resolves those inputs once, and all spawns from that home use the frozen decision until a new session starts.

### Secondmate propagation

When launching a Secondmate, the primary copies the presence flag into its home and passes the primary session's frozen decision as a non-empty `FM_TRACE_CONTEXT=on|off` override for the Secondmate's own session start.
A Secondmate on a remote route is covered the same way: the primary resolves and records that task's carrier, and the configured host exports it and receives the same enablement snapshot.

The presence flag is session-scoped enablement, so it transfers at launch and is left unchanged by live convergence into a running home.
See [`trace-context.md`](trace-context.md) for carrier semantics, supported routes, the manual fleet-restart requirement, the session boundary, and safety limits; `bin/fm-trace-context-lib.sh`'s header owns the exact mechanics, and [`verification/trace-context.md`](verification/trace-context.md) records repeatable evidence.

## Fleet activity ledger (config/fleet-ledger)

See [`fleet-ledger.md`](fleet-ledger.md) for the opt-in setup, record contract, and limits.

## Firstmate role (config/firstmate-role)

The optional local, gitignored `config/firstmate-role` declares this home's relationship to the firstmate repository itself.
Every home defaults to **user/operator** with no firstmate-upstream publication authority: ordinary project work and `/updatefirstmate` pulls are unaffected, but without an explicit grant no ship task on the firstmate repository may carry a publishing contract.
For the agent's local diagnosis, workaround, and draft-only response to a firstmate bug, see [`firstmate-self-repo`](../.agents/skills/firstmate-self-repo/SKILL.md#when-a-firstmate-bug-surfaces-in-ordinary-use).

The file holds exactly one directive line, with blank lines and `#` comment lines ignored:

| Directive | Effect |
| --- | --- |
| `user` | The default; identical to an absent file. |
| `maintainer <host>/<owner>/<repo>` | This home may dispatch publishing work that targets the one named firstmate upstream. |

A scope names the publication target repository (where a pull request lands), normalized to lowercase for comparison, not a push destination.
A fork maintainer contributing to the parent repository uses per-task consent rather than a second standing scope.
Write the primary home's file by hand; firstmate never grants itself a role, and the file never travels through git.
Supported secondmate propagation writes or removes the inherited copy as described below.
A malformed, unreadable, or symlinked file - including one with a second directive anywhere - resolves to user/operator; the role fails closed rather than guessing.

Authority is also available for one task at a time: `--upstream-consent <host>/<owner>/<repo>` on `bin/fm-brief.sh`, `bin/fm-spawn.sh`, and `bin/fm-promote.sh` records the captain's explicit approval in the task's delivery contract and metadata without changing the home's role.
That consent authorizes a contribution (a push and a pull request), not a landing; the repository's maintainer lands it, and `bin/fm-pr-merge.sh` refuses a firstmate landing outside the primary home with that maintainer grant.
Role is never inferred from GitHub identity, forge permissions, remotes, repository ownership, authentication state, environment, or CI.
`bin/fm-role.sh report` prints the resolved role with no network call, and the session-start digest shows it in the HOME ROLE subsection.

`bin/fm-role-lib.sh` owns the fail-closed parser, self-repository detection, and the gate that `bin/fm-brief.sh`, `bin/fm-spawn.sh`, and `bin/fm-promote.sh` apply.
The publication target is the repository the task's delivery mode publishes to, and each caller passes that mode.
A `direct-PR` task, and a caller that names no mode (`bin/fm-role.sh check` without `mode`), publishes through `gh` and is checked against the first configured remote in the order `upstream`, `github`, `origin`.
A `local-only` task publishes nothing and never reaches the gate.
See `bin/fm-role-lib.sh` for URL and local-path normalization.
A task's project counts as the firstmate repository when it shares the code root's lineage - the same git common dir, or a root commit of the code root's history, which every fork, the parent, and any clone of either share - computed offline; undeterminable lineage (for example a shallow clone sharing no root commit) and an undeterminable publication target are refused, even under task consent.
Secondmate homes inherit the primary's resolved role, never its raw file: a primary file that resolves to user for any reason propagates as revocation.
In a secondmate home the file is honored only while the inheritance receipt `config/.fm-inherit-firstmate-role.generation` proves the exact bytes the primary last published (`bin/fm-config-inherit-lib.sh`); a role file with no matching receipt or a stale grant authorizes nothing.
The receipt prevents accidental publication through supported paths; it proves consistency, not provenance, and is not a security boundary against a process that deliberately forges local records.

## Pool-copy prune after a merge (FM_MERGE_PRUNE)

A merged task's pool copy is pruned right after its pull request merges, with no human step.
`bin/fm-pr-merge.sh` arms the prune once it has verified the merge, and the watcher arms it for a merge that the merge poll sees, such as one made by someone else.
Arming writes `state/<id>.merge-prune`, and a detached attempt then runs `bin/fm-teardown.sh <id>` without `--force`, under the automatic-reap admission check, so a worker that is still busy, steered, or held for the captain is left alone.
Because the merge is already verified, that check waives the finished-session sweep's grace wait and ignores its refusal memo, and every other gate stands (`bin/fm-idle-reap-lib.sh` owns this mode).
The watcher starts `bin/fm-merge-prune.sh sweep` detached while a record exists (`FM_MERGE_PRUNE_INTERVAL`), so no model or person has to carry the retry.
A teardown that succeeds and returns the slot to the pool leaves it reset in place, so the copy is still on disk.
The prune removes that copy only when it really was returned: it is a pool slot of the task's project, and Treehouse state records it as not leased, read again under the project lock and again when a retry resumes.
A copy that the read proves teardown kept on purpose is never removed: a slot whose lease is still held, for another task's record or for foreign copies, and a copy with no `treehouse-state.json` beside it, which is not a pool slot.
Its outcome is the log line `reaped: teardown completed; teardown kept the copy`, with no wake and no record.
A read that cannot tell is never taken as "kept": a copy path that cannot be resolved, a lease state that cannot be read or is ambiguous, a pool-slot test that does not prove the copy a slot of the project, no project recorded, or a project lock path that cannot be resolved keeps the record and the copy and retries quietly with the usual backoff, and raises the one wake when the retries run out.
The prune removes a returned copy itself, under the project lock, with `treehouse destroy <copy> --include-leased --yes` (never forced), after it proves the slot's owner claim is still this task's or absent, that no process is inside it (a search indexer excepted), that each nested copy holds no work of its own, and that the copy and each nested copy hold only scratch or preserve-list ignored files.
The preserve-list files are copied with checksums first, the same as for the fallback (below), so a returned copy with unique ignored files stays with one wake.
It clears the prune record only once the copy path is gone, except for a returned slot that another task's launch has claimed since: that slot is the other task's and is left alone, with one log line and no wake.
A removal that is refused keeps the record and the copy and raises the one wake; the retry needs only the record, because the task's own record is already gone.
`FM_MERGE_PRUNE=0` stops new arming.

Before teardown runs, each copy nested in the task's copy must pass the fallback's commit, stash and status proofs (below).
A teardown that succeeds returns the slot with its nested copies still in it, or closes the task and holds the slot.
So a nested copy with a commit that is not landed, a stash or a changed file keeps the whole slot with one wake, and teardown does not run.
Teardown also ends a job working at the copy root.
So a job in the task's terminal pane (tmux or herdr) whose working directory is inside the copy keeps it with one wake before teardown runs, too; a shell, the worker's agent, what the agent started, and the processes it runs under do not count here.

A refusal that only means "not now" is retried on later ticks and says nothing.
That covers the task lease or project lock held by another actor, a teardown stopped because it went silent, a worker that is not finished yet, a landing proof that went stale because the copy's HEAD moved while teardown ran, and another lifecycle action already running.
The retry waits 60 seconds, then doubles up to 3600 seconds.
One wake is raised if the task is still not pruned after 24 attempts.

The fallback handles only the two refusal classes that really reach it.
Those are the ship deliverable reported as not landed (the case that matters is a squash merge, which `treehouse destroy` counts as merged) and a closeout driver that reports the exact tree of a nested copy as not covered.
Every refusal line of the teardown output must be one of them.
Every other refusal keeps the copy and raises one wake, with no fallback: a leaked process, a launch agent rooted in the copy, a process whose ownership is not proven, a live pipeline, a captain call, an orphan nested copy refused for a HEAD that is not proved landed (teardown always prints a second refusal with it, that the pool slot contains a registered copy that is not the task's), and any refusal text that is not on that list.
Teardown preserves ignored files that exist nowhere else itself, so a refusal about them is not one of the two classes.
Only a known landing refusal makes the fallback re-prove the copy from the live disk, by the criteria of the owner's `treehouse-reap-clean` reaper.
The copy and every nested copy inside it, each checked one by one, must pass all of these:

- The task's own copy is a Treehouse pool slot of the task's project, by the test the rest of Firstmate uses (`fm_treehouse_pool_slot`): the pool's `treehouse-state.json` sits beside it and it shares the project's git directory.
- Git reports no changed or untracked file, and every untracked file and every changed submodule counts, whatever `status.showUntrackedFiles` or `diff.ignoreSubmodules` says.
  The one status line that does not count is the untracked directory of a nested copy that the project's `.gitignore` does not cover (`?? .claude/worktrees/<name>/`), because each nested copy is proved on its own.
- The copy holds no stash entry of its own work: for a linked worktree of the project, a stash made on another branch of the project is another task's, because a linked worktree shares the project's stash list, while a stash made on the copy's branch, or any stash of a detached copy, keeps the copy.
- A nested copy that is an independent clone, with its own git directory, shares nothing with the project, so every stash it holds keeps it.
- The search for nested copies enters dependency and environment trees too (`.venv`, `venv`, `node_modules`, `__pycache__`), because a clone there holds work like any other.
- Every commit the copy reads is landed: origin's default branch, after a fetch, already carries its content, which is what a squash merge leaves, or, for the task's own copy only, it is in the merged pull request's head (fetched before the locks).
  A commit that is only pushed, such as a follow-up commit after the merge or the branch of a pull request closed unmerged, is not landed and keeps the copy, because a branch can also be deleted on the forge after its pull request was closed unmerged.
- The copy reads its HEAD, which is its own checked-out branch; for a linked worktree, other branches of the project are other work and are not read.
- A nested copy that is an independent clone also reads every local branch, because removing the clone destroys that branch, and a nested repository that holds commits but has no origin keeps the copy.
- Every ignored file is scratch, a symlink, or on the preserve list.
- No process has its working directory or an open file inside it, apart from a macOS search indexer, which only reads, and the one idle shell of the task's own terminal pane, which is ended before the destroy (below).

Scratch means environments and caches (`.venv`, `venv`, `node_modules`, `__pycache__`, tool caches, `.next`, `graphify-out`, `*.tsbuildinfo`, `.tac/tmp`, `.tac/uv-cache`), `.DS_Store`, `scripts/hooks/_conformance_manifest.json`, Firstmate's own hook files (`.claude/settings.local.json`, `.opencode/plugins/fm-busy-state.js`, `.fm-grok-turnend`, `.fm-kimi-turnend`), and graft's generated output at the copy root: a `graft/` directory git tracks nothing in and that holds no `.git`, and a `.ignore` byte-identical to the one graft writes (`teardown_graft_generated` in [`bin/fm-teardown-nested-lib.sh`](../bin/fm-teardown-nested-lib.sh)).
These are the disposable entries of teardown's own list, and the test suite holds the prune to the same verdict as teardown for each of them, except two named shapes.
First, when a project ignores the whole `.tac/` directory, teardown preserves every child except `tmp` and `uv-cache`, and the prune counts a rebuildable cache child such as `.venv` or `node_modules` as scratch.
Any other child of that `.tac/` still keeps the copy.
Second, the prune counts these exact paths under `data/` and `state/` as scratch, although teardown preserves them: `data/command-durations.jsonl`, `data/command-durations.jsonl.lock`, `state/.omp-live-model`, `state/.omp-turnend-extension-loaded`, `state/.omp-watch-extension-loaded`, `state/extensions/omp-primary-watch` (a directory, with every child at any depth), and `state/guard-events.jsonl`.
Firstmate's own tooling writes these during ordinary runs.
The match is by exact path, never by name.
In a `data/`, `state/`, or `state/extensions/` that the project ignores as a whole, a scratch name such as `node_modules` is not scratch there, and any other file is unique work, so the copy stays.
Under a tracked `data/` or `state/`, any other ignored entry outside such a directory is judged like one anywhere else.
A nested repository with no commit has no commit to prove landed, and the directory that holds it is still judged by the rules for ignored files.
A clone under `.claude/worktrees` is not data of the outer copy, because the search for nested copies proves it on its own.
The one exact file `.claude/commit-intent.json` is also scratch when it is a valid Vernant `CommitIntent` that is spent.
Valid means a regular file holding a JSON object with `artifacttype` `CommitIntent`, a non-blank string `schemaversion`, `branch` and `head_sha`, `owned_paths` and `validators` that are each a non-empty list of non-blank strings, every `owned_paths` item repo-relative (not absolute, with no `..` part, not empty or `.`), and an `expires_at_iso` that Vernant's own reader accepts on its required Python (3.12 or later): a non-blank string that Python's `datetime.fromisoformat` parses once `Z` becomes `+00:00`, and that carries a timezone; a string with no timezone or no valid date is not valid.
The prune reads the expiry as that reader does, and when its own `python3` is older than 3.11, where `datetime.fromisoformat` accepts fewer forms, it does not judge the expiry and keeps the copy.
Spent means `expires_at_iso` is not in the future, or `branch` equals the task's `branch=` as the prune record kept it from the task record, because teardown deletes that record.
A file that fails a read, a parse or any of these checks keeps the copy.
This is the one allowance: a spent intent at the exact copy-relative path `.claude/commit-intent.json`.
A file with that name anywhere else gets no new treatment, and the existing scratch, preserve and symlink rules decide it as before.
So under an existing scratch directory (for example `.tac/tmp` or `node_modules`) it is scratch, and elsewhere it keeps the copy only when those existing rules keep it.
A nested clone is judged by this rule at its own `.claude/commit-intent.json`.
A symlink at that path is never read and stays scratch, like any other ignored symlink.
Any other ignored entry under `.claude` or `.opencode` is unique work, unless its name is one of the scratch names above, such as `node_modules` or `.DS_Store`.
The preserve list is `.claude/bug-evidence` (slot-specific closeout records) and `.claude/channel-outbox` (rate files).
Those are copied to `data/<id>/merge-prune-preserved/<time>/` with SHA-256 checksums, and the copy is verified, before anything is removed.
An ignored file that is neither scratch nor preserved is unique work, so the copy stays.
The finished worker's own session is stopped first with `bin/fm-control.sh <id> exit`.
That verb keeps the task's terminal pane open, and the pane keeps the idle shell it entered the copy with, so that shell is inside the copy.
That one shell does not keep the copy, but `treehouse destroy` refuses a copy that has a process working inside it, so the fallback ends it with SIGHUP just before the destroy.
It must be a recognized shell whose working directory is inside the copy, with no child process, that is a strict descendant of the pane's own shell, found by the pane's process id on the tmux and herdr backends, and the exit verb must have confirmed that the agent stopped.
The pane's own shell is never ended, so a bare pane shell inside the copy keeps the copy.
On any other backend nothing is ignored.
The fallback never sends SIGKILL, never closes the pane (it stays open on its outer shell), and waits up to `FM_MERGE_PRUNE_EXIT_WAIT` seconds for the shell to go; a shell that does not go keeps the copy.
Any other process inside the copy keeps it, a build, an editor, or a test started in the pane included.
A process check that fails, by an error exit or a message, proves nothing: the copy stays and the attempt is retried.
The silent exit 1 that `lsof` gives for a copy nothing holds open is not a failure.
The task's Treehouse project lock is held from the worker stop to the destroy.
The finished-session check is asked again once that lock is held, right before the worker is stopped.
A worker that was steered or became busy since the first answer backs off, and nothing is stopped, signalled, or destroyed.
The proof that is repeated while that lock and the task control lock are held makes no fetch and reuses the remote refs fetched before them, so a hung remote never holds either lock.
The slot's owner claim is read again right before the signal: a slot that another task has claimed, whose claim cannot be read, or whose claim for this task id names another home or no home, stays untouched.
Then each nested copy that the project's `.gitignore` does not cover, already proved on its own, is removed: `treehouse destroy` counts its untracked directory as dirt and refuses the slot, and the pane's `treehouse get` would stop at its "uncommitted changes" prompt when its idle shell ends.
An independent clone goes with its directory and a linked worktree with a plain `git worktree remove`, never forced; a linked worktree that git refuses to remove, such as a locked one, or any nested copy that does not go, keeps the copy with one wake.
When every proof holds, the fallback runs `treehouse destroy <copy> --include-leased --yes`, the call the reaper makes, and then runs teardown again so it can finish the task's records.
That second teardown asks the same automatic-reap admission check, which in this mode accepts the worker that the exit verb stopped: its busy record is gone, `state/<id>.control-exit` is present, its terminal pane positively shows no live agent, and its last status event is `done`.
The pane check reads the pane's process tree on tmux and herdr and passes only when every process in it is a shell, except at most one `treehouse get`, the launcher that opened the slot's subshell; an agent, any other process, a second launcher, or a pane that cannot be read keeps the worker unknown, so the prune backs off and retries; on any other backend the check proves nothing.
The first teardown asks the same check, so a worker stopped with the exit verb before the merge is pruned too, while a relaunched worker whose old marker is still present is not.
After the fallback ends the pane's idle shell, a `treehouse get` that has not exited yet, or that waits at a prompt, still passes the second teardown's check; if anything else is left in the pane, that teardown refuses, and the prune backs off and retries until its retries run out, then raises its one wake.
Outside this mode, `state/<id>.control-exit` alone never marks a worker stopped; the ordinary finished-session sweep accepts a retired busy record only with the janitor's bound exit receipts (`bin/fm-idle-reap-lib.sh` owns both proofs).
No step of the fallback uses `--force`, `--include-unlanded`, or `--include-in-use`.

A proof read that fails never counts as finding nothing.
That covers the ignored-file listing, the stash listing, the listing of a `.claude`, `.tac`, `data`, or `state` directory, and the search for nested copies: the copy stays, except that a failed stash listing is retried later.
A process table (`ps`) or open-file listing (`lsof`) that fails also counts as a failed read when it printed rows or process ids first, because the process it did not list may be the one that is alive: the copy stays and the prune retries.

Anything else stays: a commit that is not landed, a changed or untracked file, unique ignored files, a live process, a copy that is not a pool slot of the task's project, a pool slot that another task has claimed, a teardown refusal that is not a known landing refusal, a task whose PR is not a `https://github.com/<owner>/<repo>/pull/<n>` URL, work that is pushed but not merged, which the fallback proves itself before it stops anything (ending the pane's idle shell returns the slot to the pool, reset to the default branch, so `treehouse destroy` would no longer see it as unmerged), or a destroy that fails, including the removal of a copy that teardown returned.
It is never forced or discarded.
Exactly one wake names the copy and the reason, and the record is retried silently every six hours in case the cause clears.
The wake is recorded as sent only after the wake queue took it, so a failed append is raised again by the next attempt.
Each outcome is one line in `data/<id>/merge-prune.log`; a pruned copy raises no wake, and only a copy that stays raises its one wake, `check: merge-prune kept <copy> for <id>: <reason>`; the prune never writes to the task's status file.
The hourly `treehouse prune --all --yes` safety net is unchanged, and the prune does not alter what teardown itself preserves or refuses: the fallback acts only after teardown has refused, and the removal of a returned copy only after teardown has returned it.
`bin/fm-merge-prune.sh`'s header owns the exact mechanics; `tests/fm-merge-prune.test.sh` covers them against a fake pool and a stand-in `treehouse`.

## Waiting worker spends no turns (config/wait-no-turns-off)

By default a waiting worker spends no turns until it is answered; the optional local, gitignored `config/wait-no-turns-off` presence flag opts this home out.
A leftover `config/wait-no-turns` file from the former opt-in is ignored.
Without the opt-out, ship and scout briefs gain the `# Waiting` section, every brief's inbox section keeps the natural-checkpoint check and adds that a waiting worker does not poll or list its inbox because a waiting instruction rings, a pending-reply recovery waits while that mate has its own open decision or blocker, and a fire-and-forget steer whose doorbell did not land gets one later ring.
With `config/wait-no-turns-off` present, generated briefs omit the waiting section and the no-poll inbox line, the drive text backgrounds the call, recovery sends during an open decision, and a fire-and-forget steer is not owed a retry ring.
Long-command and pipeline-drive lifetimes remain progress-based in either posture; `bin/fm-duration.py --help` owns the no-progress stop, the cleanup limit after a stop, the measured slower-than-usual report, and calibration fallbacks.
The flag is a home-local preference and is not inherited by secondmate homes.

## Degraded PR watch (config/pr-degraded-watch)

The optional local, gitignored `config/pr-degraded-watch` presence flag opts this home into waking once when a ready PR or MR degrades, including a GitHub failing check, a GitLab failed pipeline, or a merge-train drop.
With the flag present, registration records a degraded/train baseline and each poll checks those states; repeated reports of the same transition remain silent.
Without the flag, registration performs no baseline read, polls make no GitHub rollup or GitLab JSON, pipeline, or train reads, and the watcher ignores `degraded` and `ontrain` results while retaining the existing merged-PR wake.
The wake only notifies; merge authority, the automatic review and merge sequence, and `bin/fm-pr-merge.sh`'s live checks are unchanged by the flag.
The flag is home-local, is not inherited by secondmate homes, and takes effect on the next check sweep.

## Open-work ledger (config/open-loops.json)

`bin/fm-open-loops.sh` reconciles this home's recorded obligations against live worker and delivery evidence.
`bin/fm-open-loops.sh --json` normally collects current evidence for this home; [quota refusal](#github-rest-reads-and-the-quota-floor) can instead retain the last published ledger.
Ordinary reconciliation never changes a worker, a PR, or the backlog, suppresses optional Git locks, and isolates temporary merge-tree objects from the inspected repository; forge reads update only local cache and quota records.
Home selection and the state, data, config, and projects overrides follow shell defaults: unset or empty values use `FM_HOME`, then `FM_ROOT_OVERRIDE`, then the code root for the home, and the selected home's corresponding directory for each source.
Every JSON row carries its category, subject, owner, next action, age in seconds, age limit, and overdue verdict.
The publisher's opaque `current_identity` identifies the row's current reconciliation evidence and a steered obligation's transition back to required result follow-up; the watcher does not reconstruct that decision from handling history.
For a non-informational row, an unknown age stays `null` and counts as overdue, and an age equal to its limit is overdue.

| Category | A row exists when | Default limit |
| --- | --- | --- |
| `missing_worker` | an In flight item requiring child metadata lacks a task record, or its worker or an ordinary task's worker has a confirmed missing endpoint or dead agent without a recorded stop | 600 s |
| `ready_not_started` | a Queued item has no hold kind or unresolved blocker, and its optional hold date is absent or due; unselected items are informational | 1800 s |
| `unanswered_question` | a `needs-decision` or `blocked` status key is still open, or a current captain-held backlog row is in the `live` or `aged` hold bucket | 1800 s |
| `unhandled_board_answer` | this home's `state/procevent-inbox/*.result` has a `lavish` `.adapter` sibling and no `.handled` sibling; captures from other adapters never appear; firstmate owns routing, the next action names the captured board-answer file and its `.owner-task` value (or an unknown owner), and age comes from the result's mtime regardless of a parked, dead, or missing owner task; a result whose owner task is a current, live `working` task is an informational row owned by `worker:<id>` whose action says that worker holds the round | 300 s |
| `interrupted_teardown` | this home's `state/<id>.teardown-return-pending` record names the current spawn generation of a regular `state/<id>.meta` file, or is a symbolic link beside that file, read as `fm_teardown_return_pending` reads it: a teardown reserved that pool task's slot and was interrupted before returning it, possibly after closing its processes or endpoint; the next action is re-running teardown (the idle reaper retries ordinary tasks itself) and the evidence is the slot path; age comes from the record's mtime | 1800 s |
| `failed_task` | a task record's current state is `failed` and its deliverable is neither landed nor recorded as dropped; a failed scout remains actionable even when its report exists | 1800 s |
| `completed_task` | an ordinary task's current state is `done`, or its pane is closed or unreadable and its latest status event is `done`, without a recorded PR and is not recorded as dropped: firstmate must consume a scout report and complete its owner handoff, or advance an unlanded ship candidate through its selected delivery path; existing delivery proof excludes already landed ships, but a scout report alone does not establish owner consumption; collection never accepts, launches or lands work; a status log that cannot be read degrades coverage for that task and its row uses the log's mtime | 1800 s |
| `stalled_worker` | a live worker reads `working` but has no recent commit, status line, or pipeline progress within its limit; the row names the concrete wait from the worker's active pipeline step, declared status, or bounded pane evidence, its stable step, declaration, and last-progress timestamps when known, and any last error-looking pane line; pane-derived text has every digit run masked as `#`, so retry counters and countdowns do not change the evidence, and elapsed time stays in `age_seconds` rather than changing the evidence digest; missing wait evidence is stated explicitly rather than reported as merely busy | 3600 s |
| `silent_report` | a live direct ship, scout, or secondmate has not reported to this home; excluded reports remain informational with their reason in evidence, and declared waits use the existing long cadence | 900 s |
| `unlanded_commit` | a ship task's copy holds nonmerge commits absent from the default branch and not represented by its open or merged PR's actual head, or the task's custody holds a commit the default branch lacks, even after its copy is gone ([`bin/fm-custody.sh`](../bin/fm-custody.sh) `prove --json` decides landed) | 86400 s |
| `open_pr` | an open PR this home owns waits on checks, a reviewer, or firstmate's review routing | 1800 s |
| `review_pass_not_merged` | the review-record owner verifies an independent PASS (see `review_lanes` below) for an owned, nondraft PR's exact live head, every reported check is green, and every classic-protection and ruleset requirement has reported green from its required producer; the row replaces the ordinary open-PR obligation and resolves when the PR merges | 600 s |
| `red_check` | the latest run of a check on an open PR this home owns failed; the next action is always `diagnose: code or test`, never a waiver | 0 s |
| `coverage` | a source is unreadable, so coverage is incomplete; an unsupported forge is instead an informational skip | 0 s |

Each home reports only what it owns.
The `silent_report` clock is the newest nonfuture time among the last logical status event's canonical `[at=...]` stamp (or status-file mtime when unstamped), the latest acknowledgement move into the report's steering inbox `handled/`, and a pending-reply record's `resolved_epoch` for that report.
The handled-directory mtime records the latest move when it contains handled messages, because a rename preserves the message's send mtime.
Pane activity, commits, pipeline progress, request creation, and transport delivery do not reset this clock.
Each row's evidence names all three sources and any exclusion or pending request.
A `completed_task` row for a scout leaves when the supervising firstmate tears the task down, which runs the [`verify` gate](captain-hold-lifecycle.md#checking-before-scout-teardown-verify) and removes the task record, or when the captain's drop is recorded.
The `decisions_reviewed=1` inventory attestation that `bin/fm-captain-hold.sh complete` records is one step of that handoff and does not remove the row.
A `done` ship with no recorded PR and commits absent from the default branch has both a `completed_task` row and an `unlanded_commit` row, as a `failed` ship has `failed_task` and `unlanded_commit`.
They are separate obligations: `completed_task` asks firstmate to start the selected delivery path and leaves when a PR is recorded, the work lands or a drop is recorded, while `unlanded_commit` protects the commits and leaves only when the PR's actual head, the default branch or a recorded drop accounts for them.
A captain hold that parks the `unlanded_commit` row does not park the `completed_task` row.
An ordinary task whose latest status event or current state is `done` is informational in `silent_report`; its recorded PR or `completed_task` handoff owns the next action, not another worker check-in.
A report with no status line, acknowledgement, or resolved reply yet starts its clock at its task record's mtime (dispatch), so a new worker is not overdue before its first line.
A report whose status log holds an open `needs-decision` or `blocked` key it raised about its own work is informational here because firstmate owes the next move and `unanswered_question` owns it.
Reserved `pending-reply-`, `remote-reply-continuity-` and `captain-hold-` keys are not the report's own decisions, and a parked gate with only auto-fix findings (`fix_review` or `awaiting_agent`) is owed by the worker, so a silent report in either case stays eligible for a check-in.
A declared `paused` or verified `captain-held` wait uses `FM_PAUSE_RESURFACE_SECS` and its existing default instead of 900 seconds; an elapsed declared clearing time restores the short cadence.
An idle secondmate with no routed work in its own backlog's In flight section and no outstanding reply request remains informational and healthy regardless of a standing pause declaration.
The secondmate backlog is read through the canonical lightweight fleet snapshot in that home, across its registered transport when remote; unreadable evidence degrades coverage rather than inventing idleness.
Each secondmate home runs exactly the same tracker for its own direct workers, without surveying another home's children.
A pending secondmate reply or unacknowledged check-in makes the row informational until the existing reply or inbox recovery path settles it, preventing repeated requests.
The check-in action is opt-in, separate from read-only reconciliation: `bin/fm-open-loops.sh`'s header and help own its exact command, standard request, explicit-home requirement, and serialized repeat suppression.
Secondmate check-ins retain the existing pending-reply correlation so acknowledgement or delivery alone cannot resolve the requested answer; ordinary workers are instructed to report before acknowledging their check-in inbox record.
The existing pending-reply and steering-inbox escalation paths own unanswered requests; no new scheduler, interrupt, or persistence store is added.
A PR is owned when one of this home's task records or backlog items names its exact URL, or when its head repository (`head.repo.full_name`) and head branch match the origin repository and branch of one of this home's tasks.
Repository identities are matched case-insensitively; branch names remain case-sensitive, and recorded URLs must match exactly.
Matching only the base repository does not establish ownership of a fork's branch.
Every other open PR of the discovered repositories is unowned: it gets no ledger rows, and its checks are not fetched.
Unowned PR triage is separate from this ledger.
A secondmate home, marked by a valid `.fm-secondmate-home` file, discovers repositories only from its own tasks and owned PR URLs, never from its shared `projects/` clones or its own checkout.
An informational row carries `informational: true` and is never overdue at any age, so it neither wakes the watcher nor appears in Bearings.
A queued item is selected for dispatch once it has a task record or a status log in this home; unselected ready items stay visible as informational rows, so the unprioritized backlog is not an overdue obligation.
A worker whose current state is `done`, `parked`, or `paused` has recorded its own stop: a gone endpoint or an unreadable live state then adds neither a `missing_worker` row nor degraded coverage.
When current state is unknown, the latest logical `done` event or a standing declaration of the configured pause verb can establish a recorded stop, using the [shared status-event parser](../bin/fm-status-event-lib.sh) for logical events, pause vocabulary, and declared-wait semantics.
Known `working`, `blocked`, and `failed` current states override historical stop events.
A recorded stop never hides unlanded commits.
A snapshot invalidated with `current_state.detail` equal to `task generation changed during snapshot` cannot establish a recorded stop, even if the live status log declares one; its inconclusive liveness and current-state diagnostic retain degraded coverage.

A source that cannot be read adds the single `coverage` row named `ledger degraded` and sets `complete: false`; it is never read as an empty fleet, and the other sources still report.
The shared task/status state directory is explicitly enumerated before reading either source; an unreadable inventory remains degraded even when shell globs would otherwise yield no task or question rows.
Status questions age from their stamped opening.
Captain-held backlog questions use subject `<id>:captain-hold`, owner `captain`, the existing hold reason, and the hold-set timestamp (falling back to `since`); they remain visible without status or task metadata.
Blocked, dated, and Done holds are excluded, and no historical audit or new persistence is required.
For local-only projects, the ledger uses the qualified local default branch advanced by `fm-merge-local` as delivery proof; other project modes retain their normal remote-default proof, with nonmerge commit patch equivalence against the actual PR head.
GitHub repositories are discovered from recorded local task and backlog PR URLs as well as project origins, including fork-only delivery; their open PRs are classified before PR-head coverage can suppress unlanded commits.
Only exact `github.com` hosts are admitted or projected, and an unsupported origin or PR URL is a known skip that adds an informational `coverage` row named `no forge coverage: <project or URL>` without degrading the ledger; GitLab and Gerrit merge proofs are outside this ledger's current scope.
A project whose origin is a local filesystem path (an absolute or relative path or a `file://` URL) has no forge pull requests to collect, so it adds an informational `coverage` row named `no forge coverage: <project>` and does not degrade the ledger.
An existing worker endpoint with reconciled `working` state counts as live when its backend's recovery verdict is `unverified`; other inconclusive liveness adds degraded coverage unless the worker recorded a stop.
Unknown current task state adds degraded coverage independently of liveness, except when a recorded stop or a confirmed dead or missing agent with `backend target gone:` detail explains it.
Progress timestamps written after collection started but at or before the source read count at the collection timestamp, while timestamps beyond the read clock remain ignored.
The ledger covers this home's current backlog, direct-report task records, status questions, unhandled captured board answers, interrupted teardown records, and discovered GitHub PRs; each secondmate home runs its own watcher and reports through its own parent channel.
A recorded PR head that is not a local object in the task's copy cannot be compared, so PR coverage is skipped for that task alone: its unlanded-commit row names the absent head and counts every commit not on the default branch, and the ledger stays complete.
Commit inspection is limited to recorded ship copies; archive bundles, stashes, recovery refs, canonical-PR landing in another repository, captured-answer routing proofs, and cross-home aggregation are not covered.
The collector does not establish slot ownership or merge-commit delivery; its nonmerge patch comparison cannot prove merge-only content.

`--heartbeat` without `--check-in` first tries the home-input snapshot (`fm-fleet-home-input.v1`) that [`bin/fm-home-summary-refresh.sh`](../bin/fm-home-summary-refresh.sh) shares as `state/.home-input.json`; every other collection reads a fresh one.
Reuse requires a valid regular non-symlink file for this home and its current backlog path, a `generated_epoch` that is not in the future and is at most `FM_OPEN_LOOPS_HOME_INPUT_MAX_AGE` seconds old (default 360), and the same task IDs and spawn generations as the live `state/*.meta` records, none of them a symlink or unreadable; any miss falls back to a fresh read.
A reused snapshot's backlog contents and worker observations can therefore be as old as that bound.
Heartbeat JSON reports `home_input_source` (`cached` or `fresh`) and `home_input_generated_epoch`, which is `null` when a fresh read supplies no epoch.
The refresh stages its files in the private `state/.home-summary-stage/` directory, and its script header owns publication and the cleanup of files left by a killed refresh.

On each polling iteration, the watcher starts the reconciler as a detached helper when the ledger is missing and every `FM_OPEN_LOOPS_INTERVAL` seconds thereafter (default 600), before the ordinary signal and maintenance phases, so a slow scan cannot stall the liveness beacon.
The ledger wake normally follows the signal scan.
After three consecutive signal wakes defer maintenance, the watcher resumes maintenance first; `state/.prelude-progress` preserves the next stage across early wakes, and the deferral debt clears only after ledger surfacing, reconciliation, reply, liveness, relaunch, stall, process-event, recovery, inactive-outcome, and all due checks have run.
Before a non-signal wake exits, the watcher scans signals again and queues newly appended status events alongside that wake; it also scans between blocking checks and after the due-check batch.
Completed actionable check results are queued before those scans, and the first actionable result does not skip sibling checks.
Signal identities accumulate across these scans until the cycle closes.
Non-signal wakes retain their original headline and routing, including stale task identity and heartbeat fleet-wide scope, unless late-signal marker persistence fails as described below.
Delivery-only scans persist the late signal files in `state/.watch-late-signals`; at the start of the next watcher cycle, before maintenance or signal scanning, the watcher emits an independent `signal:` headline naming only files whose signal rows remain queued.
A batch already drained by Main produces no extra wake and its marker is removed.
Follow-up and end-of-maintenance signal wakes remove the marker only after successful output; failed output leaves it available to a handling successor.
When signals are the only end-of-maintenance headline, it names all accumulated signals.
If the marker cannot be persisted, the watcher delivers the accumulated `signal:` headline immediately, even in handling-successor posture, instead of relying on downtime recovery; interrupted maintenance remains owed, and its delivery markers do not advance.
Marker cleanup failure does not prevent that signal headline.
[`pi-supervision-branch.md`](pi-supervision-branch.md#wake-dispatch) owns branch signal routing.
For an early maintenance wake, progression is committed only after successful output and its delivery-marker callback, so failed delivery leaves that stage owed.
[`tests/fm-watch-triage.test.sh`](../tests/fm-watch-triage.test.sh) contains the between-cycle and in-cycle signal, late-signal routing and output-failure, and bounded-maintenance-deferral regressions.
The helper's `--heartbeat` mode atomically publishes the dated result to `state/open-loops.json`.
A lock in the effective state directory serializes collection through publication across watcher restarts: contending heartbeats skip, while fresh CLI readers wait and then collect.
When an overdue row's existing notification fields (`id`, `category`, `subject`, `owner`, `next_action`, `evidence`) or its published `current_identity` change, the watcher queues one durable `check` wake keyed `open-loop-ledger`; unchanged work and unrelated status appends queue no change wake.
This includes a resolved status question reopened under the same key and text before the next publication, even when its clock is missing or unchanged and full task provenance is unavailable.
The watcher uses the opaque token without reconstructing identity from mutable source or handling history; a legacy row with no token retains exactly the six-field comparison, while a present token that is not 24 lowercase hexadecimal characters makes that observation invalid and preserves existing cooldowns.
Upgrading a legacy notification marker can produce one conservative change wake, after which an unchanged identified row settles.
While overdue rows exist, the watcher independently queues the periodic waiting-list wake keyed `open-loop-ledger-resurface` every `FM_OPEN_LOOPS_RESURFACE` seconds (default 21600), counted from the first surfaced overdue row; only that wake restamps its `state/.open-loops-resurfaced` cooldown, so a change wake never resets or replaces the period.
When a change and the periodic deadline coincide, both wakes queue in that cycle and the watcher exits with the periodic wake reason; otherwise it exits with the reason of the wake it queued.
A ledger the helper stopped publishing for three intervals is its own `check: open-loop-ledger-stale` wake.
All three durable payloads use their canonical wake reasons, including the `check:` prefix.
Both interval settings accept positive decimal seconds, including leading zeros; invalid values and all-zero spellings use their defaults.
Stale-wake cooldown covers one continuous publication outage: a successful atomic ledger publication or a watcher observing a valid fresh regular nonsymlink ledger clears stale suppression, without resetting the periodic waiting-list cooldown; fresh corrupt content does not rearm it.
Notification cooldown markers are committed only after durable wake publication succeeds, so publication failures remain eligible for delivery after repair.
Drain presents `OVERDUE` before other sections, with the id, owner, next action, evidence, and current age of every overdue row that still needs an action; only on a periodic resurface drain do rows that need no action follow in a `STANDING` block, and a drain whose only overdue rows need no action prints neither block and opens no handling episode.
`bin/fm-wake-drain.sh --ack-through` refuses acknowledgement, among overdue rows that this actor's drain presented, for a row with no action or one whose category, subject, owner, next action, or evidence differs from its last action, or whose age clock restarted after the clock start recorded with that action (a new PR head, push, status line, or hold restarts it, even when the row text returns to its old value and even when the restart came between the presented ledger's generation and the record time; an action recorded before this field existed compares against its action time); repeated presentation and increasing age alone do not require another action, except on a `review_pass_not_merged` row, a steer requiring result follow-up, a lapsed deferral, a waiting receipt that no longer stands, or an escalation whose captain hold could not be verified.
A row first published after the drain is not gated by that acknowledgement: the change wake the watcher queues for it presents it at the next drain, where it is gated as usual.
A row this actor's drain presented stays gated for this actor's current acknowledgement until an action covers its current evidence, even if the row changes after the drain; a row this actor's drain did not present, including one whose wait lapses or changes after the drain, is gated at its next drain.
This boundary applies to main, the supervision-host actor, and secondmate homes, including turns with overdue work but no queued wake, whose drain still presents and gates every overdue row.
An elapsed-time token that still reaches a stalled worker's evidence, such as one in its unmasked status declaration (`45s`, `3m 12s`, `1h 2m`), never counts as a change against a recorded action; any other evidence change does.
On a `review_pass_not_merged` row or an escalation whose captain hold could not be verified, an action recorded since the row's current presentation answers it only within the actor's current handling turn and for at most four hours (a deferral until its recheck time), even if that turn never closes; reads within that turn preserve the answer, and a bound captain hold is reverified before acknowledgement.
A refused acknowledgement presents nothing new; where the captain-note re-check refuses after the receipt window, inactive-outcome receipts may already be recorded; only successful acknowledgement through every row the actor presented closes its handling turn.
A partial acknowledgement preserves the turn's receipts for its remaining rows.
Only when the rows this drain presents for its actor include an `open-loop-ledger-resurface` wake does the drain include one `WAITING OPEN WORK` list of every overdue row that needs no action, with its current age, status, and last action's kind, evidence, and time; an escalation bound to a captain hold the captain has not answered has the status `escalated, waiting on the captain`, any other escalation has the status `escalated, no proof it reached the captain`, and with no such row the drain prints no list at all.
A change wake presents in `OVERDUE` every row that still needs an action (new, changed, or no longer covered), never the full list.
Firstmate sends that list to the captain as one periodic update on the resurface wake only, not one new escalation per row; printing or sending the list is not proof that an escalation reached the captain.
A row is always either actionable at the gate or included in that list until it changes or fresh evidence resolves it; unpausing a lane requires no manual revert because new status, commit, or PR evidence changes its row.
When every queued wake is reserved by a live branch grant, main's drain shows the overdue rows as information and opens no handling episode for them; main's next handling turn gates on them.
The away-mode supervise daemon never records an action or escalation of its own, and acknowledges the wakes it handled without the ledger gate (`FM_WAKE_ACK_AWAY_DAEMON=1` while `state/.afk` exists), so one overdue row never retains an unrelated wake; the obligation stays in the ledger, and firstmate's own `--ack-through` keeps the change-gated check.
The daemon does not acknowledge a captain inbox note wake: it stays queued until its note is acked (`--keep-unacked-notes`; the `bin/fm-wake-drain.sh` header owns that exemption).
The daemon adds each overdue row still needing an action (new, changed, or no longer covered) to its escalation digest for firstmate once per row id and evidence identity, again only after `FM_OPEN_LOOPS_RESURFACE` seconds (normalized as for the watcher), as `state/.subsuper-open-work-forwarded` records; a row that no longer needs an action or leaves the ledger loses its entry and is forwarded again when it returns to the gate; and adds the `WAITING OPEN WORK` rows to the same digest only when the drain printed them for the periodic resurface wake.
The ledger's `handling` object stores a monotonic action `sequence`, per-actor `presentations` mapping row ids to their required sequence, per-actor `presented_at` mapping row ids to when that actor's latest action requirement opened (a recorded deferral restamps it), per-actor `completed` sequence watermarks written after successful acknowledgement, `episodes` mapping row ids to the row digest, the row's obligation clock where its age is known, and the time its current overdue episode opened (when the row became overdue, at a materially changed row, at a restarted age clock, and at a recorded deferral), and `actions` mapping row ids to the action kind, evidence, action time, a steer's delivery time (`sent_epoch`), sequence, deferral count, row digest, the row's observed clock start (`clock_start`, when its age is known), delivery records already cited by a wait, and optional recheck time, captain-visible mark, `requires_followup` mark, and captain-hold binding (`hold`: the bound task and its hold marker).
The single-row and JSONL batch action forms share the same evidence checks; one invocation caches its fleet snapshot, including a failed read, rather than rescanning for each row, and the `help:` line that presents overdue rows names the batch form.
Each batch line has an independent result and refusal, so a bad line does not undo successful siblings; [`bin/fm-open-loops.sh`](../bin/fm-open-loops.sh) owns the input fields, output format, and stdin syntax.
The command in [`bin/fm-open-loops.sh`](../bin/fm-open-loops.sh) records a steer, a merge, a captain escalation, a reasoned deferral, or an explicitly bound dependency wait; it verifies evidence against local records only, without a forge call.
A steer's evidence is a delivery record name (`NNN.msg`) present in the steering inbox, or its `handled/` directory, of the row's task: first its `source.task` provenance (including PR rows whose subject is a URL), then its `worker:` owner or the task id leading its subject, with each candidate checked against the task-name pattern.
A remote secondmate keeps its inbox on its own host, so for it the evidence is the correlation id of the delivered pending-reply record in this home's `state/pending-replies/` (the file named by that 16-hex id, whose `task_id` is the row's task and whose `delivered_epoch` is set); its `delivered_epoch` is the delivery time, and an undelivered, foreign or symbolic-link record is refused.
The delivery must come after the start of the row's current overdue episode and within the last four hours.
The episode opens at the moment the row became overdue, read from the ledger's own record (its publication time less its age, plus its limit) when the row is first presented, so a delivery sent after the obligation went overdue but before any drain presented it still counts; a row whose record does not give that time falls back to its first presentation, never to an earlier time.
The episode restarts at the presentation of materially changed evidence (its digest), at a recorded deferral, or when the row's age clock restarted on unchanged text (the stored episode keeps the clock it was opened under; a clock that now starts later opens a new episode at the moment the row became overdue under the new clock), and never restarts because the same unchanged row is presented again, so a steer that predates a re-presentation, and a record already cited, still answer that re-presentation, while a delivery sent before the row became overdue or before its evidence changed does not.
Publication keeps an episode only for a row that is still overdue or that an incomplete pass keeps as stale, so a row that stops being overdue and later goes overdue again opens a new episode, while a row an incomplete pass could not confirm keeps its episode and a delivery sent before a deferral or a changed row still does not count when a complete pass presents it again.
A ledger written before episodes existed falls back to the acting actor's latest presentation of the row, or the earliest presentation by any actor when it has none.
A steer permits standing acknowledgement until its row's configured age limit after the original `sent_epoch`, never from a later acknowledgement, status append, or repeated recording; legacy receipts without that field use their original action time.
The four-hour input-freshness and new-delivery rules remain recording requirements, not a replacement for the row's result-follow-up deadline.
A zero-limit row permits the delivery's own instant only, and a future delivery timestamp is refused rather than extending the window.
The same rule governs standing coverage, current-turn action acceptance, and recording a delivery; expiry requests owner reconciliation, not a blind resend or interruption of useful work.
The collector reuses its existing worker observations to publish optional `consumer` evidence only when the captured `spawn_gen` still matches the actual metadata and its full source identity matches the row.
An authoritative unavailable consumer returns the steered obligation for follow-up immediately, even before a separate missing-worker row becomes overdue.
The observation must match the row's current source roots and verified launch, including a verified successor when the obligation survives relaunch; an absent, unknown, stale or mismatched observation is not evidence of health or an early invalidation.
This reuses current fleet-snapshot and crew-state evidence; a name-only match is never enough.
For a steered `stalled_worker` or `silent_report` row whose live-only source stops emitting on unexpected endpoint loss, the publisher keeps the original obligation actionable against the verified endpoint observation instead of treating its disappearance as the result.
This includes a local secondmate's `silent_report`, even though secondmates do not emit ordinary `missing_worker` rows.
A recorded stop or completed or failed state is not such a loss; existing outcome and wait handling still applies.
For a recorded `silent_report` steer, an inbox acknowledgement or an unresolved check-in reply is not the requested report and does not extend the delivery deadline.
The regular silence clock and repeat-send suppression are unchanged when no formal steer is recorded.
A publication marks a delivery requiring follow-up with the existing `requires_followup` flag, so subsequent consumer recovery cannot silently revive it and the same old delivery cannot renew it.
The existing opaque notification token changes once when result follow-up becomes due and settles on unchanged observations.
A current new action on the same obligation retains that notification token as its seed rather than replaying the handled notification; another unmet delivery deadline or authoritative unavailability derives a new token for the same still-open obligation.
No new scheduler or process-control path is added.
A reviewed-green PR still requires an action on each new presentation, even within the delivery's bounded window, and its existing four-hour current-turn answer bound is not widened by a larger configured row limit.
A merge's evidence is the row's own PR URL, and a merge of that PR must be recorded locally by `bin/fm-pr-merge.sh` or the merge poll (the `fm-pr-poll-merge-notified-v1` marker).
Escalation evidence is free text: no alarm channel, digest, or firstmate-pane injection has a read receipt, so none of them is proof that an escalation reached the captain.
An escalation with no captain hold binding carries no proof that it reached the captain, regardless of the row's owner, so it is never counted as covering its row or listed as `escalated, waiting on the captain`; it is still the action on new or changed work, so while the row is unchanged it needs no new action and stays in the periodic waiting list as `escalated, no proof it reached the captain`, and a change to the row gates it again.
An escalation that covers its row never stands: it is listed as `escalated, waiting on the captain`, and a pending escalation never blocks an acknowledgement.
The captain's own answer is the only proof that it reached the captain, and that answer ends the bound hold, which returns the row for firstmate's next action.
A deferral's recheck time must be in the future and at most 24 hours ahead.
Only one deferral is allowed per unchanged row: deferrals count only while the last action's row digest and recorded clock start match the current row, so a changed row is new work with a fresh allowance.
`captain_visible` has one owner: a row is captain-visible once its deferral has been used and no longer stands, or once a refusal marked it, in either case only while the row is unchanged, and the printed row and the stored row read that same value.
A second attempt on an unchanged row refuses, marks the row `captain_visible` and its prior receipt `requires_followup`, and requires steering, merging, a wait, or escalation before acknowledgement, even if that prior receipt otherwise stood, and that mark ends with the first action recorded on changed work; the refusal names a wait only where the row can take one: a wait on a named live task for an `open_pr` or `red_check` row, a wait through a delivery naming the row for an `unanswered_question` or `unlanded_commit` row, and none for any other row; it names a steer only where the row's age limit is nonzero, because a zero-limit steer stands only at its delivery instant.
Repeated presentation while an action is missing is idempotent; an action covers unchanged evidence across handling turns while it stands or, for an escalation bound to a captain hold, while it waits on the captain; an unproved escalation leaves unchanged evidence in the periodic waiting list instead.
A first deferral stands until its recheck time unless its row evidence changes, except on a `review_pass_not_merged` row or once a refusal marked it `requires_followup`; a deferral that does not stand leaves the unchanged row captain-visible, so a further deferral is refused and marks it.
An escalation of an `open_pr`, `unanswered_question`, or `unlanded_commit` row whose owner is `firstmate` binds one task still held for the captain and covers the row the same way while that hold lasts; when that one hold is answered, released, blocked on an unresolved task, or held again, or cannot be read, the row counts as changed and needs a new firstmate action, so a captain's "merge it" brings an `open_pr` row back for the merge.
A row owned by a worker or a reviewer never takes a hold binding, so its escalation carries no proof and its unchanged row stays in the periodic waiting list.
A receipt binds exactly one captain-held backlog task, whether its hold is live, aged, or deferred to a date, so a hold the captain defers to a date keeps covering the row until that hold ends.
The first of these that is currently held binds: the explicit `--hold TASK_ID`, the row's key used as a task id (a keyed question's captain-held task id is its key, the same order `bin/fm-captain-hold.sh` resolves an entry), the retired legacy `<task>-decision-<key>` task, and the row's own task.
Task ids written in the evidence never bind.
`--hold` takes one task id and is named in the `help:` line that presents an overdue row, so a lane learns of it before it records.
An explicit `--hold` is refused when its task is not held for the captain, when the action is not `escalated`, or when the row cannot take a binding.
An escalation whose readable backlog holds no task for the row is recorded without a hold binding, so its unchanged row stays in the periodic waiting list, which the command reports.
When two candidates are held, only the first binds: the other ending does not end the cover, and the bound one ending re-presents the row.
The hold check reads only the local backlog and the row, so it survives a quota-stale ledger, and a hold can be recorded while the ledger is stale.
When the backlog or the home's ledger cannot be read, an escalation of such a row without `--hold` is recorded with no binding and answers only the turn it followed: it does not cover the row, which needs an action at its next presentation, and the command reports that the hold could not be verified, never that none was named.
A bound hold ending or becoming unreadable restores the action requirement immediately, including within the turn the escalation was recorded.
An explicit `--hold` that cannot be verified for the same reason is refused, and no receipt is written.
A `waiting` receipt is provenance-based: it is refused and does not stand while the ledger is quota-stale.
A new canonical status opening changes the question's reconciliation identity even with an absent or identical timestamp; its stream identity and whole-file endpoint come from the same bounded regular input actually read, and unavailable optional task provenance does not erase a confirmed question.
Legacy status-question receipts without a canonical opening identity require one current reconciliation action after refresh; optional full provenance recovery does not replay an unchanged identified opening, captain-hold provenance additions preserve existing escalation and deferral receipts, and bound waits still verify their full source and dependency.
A `waiting` receipt binds one current, non-captain-owned `open_pr`, status question, or `unlanded_commit` to a prerequisite; a wait on a named task may also bind a `red_check` row, whose worker is parked on purpose until that task lands.
It is never a task-wide ownership inference or an answer to its prerequisite, and the red checks stay red: the row's evidence still names them, so a changed set of failing checks ends the wait.
The row keeps its actual owner and remains overdue and visible in reports and Bearings even while the receipt permits acknowledgement.
The collected `source` identifies the physical home/state/data/config scope, task metadata generation, and the exact keyed decision and status stream, captain-hold record, observed PR URL/head, or retained commit head and evidence as applicable.
A projected secondmate question is bound to its authoritative parent-visible stream and key, not to a captain-hold phrase or a guessed child-home backlog relationship.
The receipt's `binding` stores that obligation source and one of: a distinct same-task unanswered-question row with its full dependency identity and digest; for the delivery form of a task wait, a newly routed distinct ship/scout task with its working-status identity and exact inbox delivery proof; or, for the reason form, the free-text `reason` and a `task-live` dependency binding the task's launch generation and status stream.
The supervisor explicitly identifies which obligation depends on which prerequisite; another question on the same held task does not inherit that relationship.
The source owner verifies a question against the current canonical local backlog or exact open status key; a routed task cited by a delivery must have existing launch-generation metadata, be provably working through `fm-crew-state.sh`'s harness/backend-aware reconciliation, and have a fresh delivery naming the exact obligation, while a task named by the reason form must be live as described below.
A pause alone, an unrelated hold, or an unproved assignment cannot establish a standing wait; an unanswered original correlated reply cannot be either side of that relationship.
A routed-task wait takes one of two proofs.
With an inbox delivery (`NNN.msg`) naming the row, it binds that delivery and the prerequisite's latest status line, as above; like a steer, the delivery must come after the start of the row's current overdue episode, so one sent before an unchanged re-presentation still counts, while one older than the episode is refused.
With any other evidence text, which is the reason for the wait, it needs no message to the prerequisite: the proof is the prerequisite's own live state, checked when the wait is recorded and at every presentation and acknowledgement.
Only a PR row (`open_pr` or `red_check`) takes this reason form; a status question or `unlanded_commit` row is refused and must cite a delivery naming it.
That wait stands only while the prerequisite is an assigned ship or scout of the same launch generation for which `fm-crew-state.sh` reports a live verdict (`working`, `parked`, `done`, `paused` or `blocked`, never `failed` or `unknown`, which covers a gone, dead, missing or unreadable endpoint with no run verdict to report), whose PR, as described next, has no merge recorded, and that carries no overdue `stalled_worker`, `missing_worker` or `failed_task` row, judged at the time of the check with each published age advanced to now, the same decision the public gate makes, so a row that crossed its limit since the last collection already ends the wait and refuses a new one.
The task's PR is its recorded `pr=` metadata; for a ship only, the same scope [`bin/fm-pr-ready-reconcile.sh`](../bin/fm-pr-ready-reconcile.sh) registers, it is else the PR URL its `done: PR <url>` note names, so a PR the ship opened counts before `bin/fm-pr-check.sh` registers it, while a PR a scout's done note names (for example one it reviewed) is not the scout's own; a done-note PR counts only when `fm_pr_url_parse` in [`bin/fm-pr-lib.sh`](../bin/fm-pr-lib.sh) accepts it, so a malformed URL such as one with trailing punctuation is no PR; the merge check uses that same PR: a GitHub PR is read through the ledger's own merge-record marker, and a PR on any other provider that `fm_pr_url_parse` accepts is read through the canonical marker reader `fm_pr_poll_merge_marker_matches` in `bin/fm-pr-lib.sh`, so a landed GitLab merge request ends the wait too; a PR identity `fm_pr_url_parse` does not accept, or a merge record file that fails the canonical private-file check `fm_pr_private_file_valid` (regular, not a symlink, mode 600, same device, one link) or cannot be read, fails closed, so such a prerequisite never admits, keeps or renews a wait; a validated, readable record that does not name this PR continues the scan, and no record at all means the PR is open.
A `done` verdict counts as live only while the task has such a PR whose merge is not yet recorded; a `done` task with no PR from any of those sources has landed, because its report is its delivery, so a wait on it re-presents the row on the next pass and a new wait naming it is refused.
It does not require the prerequisite to be busy right now: a worker idle between turns, or one parked with its PR awaiting review, still carries the wait, because that worker's own rows own its obligations in the meantime.
Its merging, failing, losing its live verdict, being replaced or stalling re-presents the row without any new collection of the dependent row; an absent or unreadable task record counts as not live, and a wait on a task that is not live is refused.
Ordinary status lines from a working prerequisite do not end it, every record still needs a recheck within 24 hours, and a renewal is accepted only while the prerequisite is still live.
The command syntax and required delivery marker are owned by [`bin/fm-open-loops.sh`](../bin/fm-open-loops.sh).
Every wait has a concrete recheck within 24 hours.
A question-bound or delivery-form wait keeps a `waits` proof history that prevents renewing an unchanged binding, and task-delivery citations cannot be reused for that obligation; a reason-form wait keeps no such history and is renewable for as long as its prerequisite stays live, because that liveness is re-read at every record, presentation and acknowledgement.
Presentation reverifies the bound local sources, including shared waits first presented by the other actor, and acknowledgement reverifies them for the rows this actor's drain presented, so an answer, release, changed evidence, replaced task or stream, unavailable source, missing delivery, or due recheck restores the action requirement even before another collector publication.
Changed observed PR heads and published obligation evidence also invalidate the wait; receipt commands make no new forge call, so remote changes become known through the normal collector refresh.
Routed-task reconciliation selects `FM_CREW_STATE_NO_FORGE=1`; [`bin/fm-dod-lib.sh`](../bin/fm-dod-lib.sh) owns the shared completion-proof boundary, so a prerequisite requiring unavailable forge proof stays non-working and cannot sustain a delivery-form wait, while for the reason form it reads `blocked`, a live verdict, and the wait stands until it merges, fails, stalls, loses its live verdict or is replaced.
Waits on another waiting row are refused, preventing circular receipt cover, and the prerequisite's own independent action requirement remains intact.
Rows collected before source identities existed require a normal refresh before a wait can be recorded; no live receipt migration or ownership rewrite is implied.
If wait provenance cannot be read, an independently confirmed question, PR, or unlanded commit remains an obligation under the normal age limits without usable wait provenance; collection discloses the failed source and continues with later streams.
A `review_pass_not_merged` row has no standing receipt of any kind, escalated, deferred, or waiting: firstmate holds merge authority for a reviewed, green PR, so each presentation needs a merge or a routed action.
The existing ledger lock file separates collection exclusion from the short publication/receipt critical section, so a slow source scan cannot delay overdue presentation or action recording, and atomic publication preserves action requirements and receipts rather than overwriting them.
Receipt writes preserve the ledger's heartbeat modification time, so action recording cannot mask a reconciler that stopped publishing.
An incomplete collection keeps a presented row it no longer sees as a stale informational row, marked `stale: true` with `last_seen` set to the epoch it was last observed: it is shown, never overdue, and needs no receipt; a complete collection drops it, and any collection drops it, with its receipts, 24 hours after it was last seen.
Every publication drops `handling` entries for rows it no longer publishes, so a later recurrence of the same obligation starts with no receipts or deferrals, and an unreadable previous ledger is replaced rather than blocking publication.
An unreadable ledger (corrupt JSON, wrong schema, or a symbolic link) never blocks a drain, acknowledgement, session start, or away return: the drain prints one stderr line naming the exact repair command, `rm state/open-loops.json`, and the next heartbeat rebuilds the file; `action` and `--report` still refuse it.
An action receipt permits acknowledgement, never resolves the obligation: a row disappears only when fresh delivery evidence resolves it.
The scheduled report watches, process-event `when` watches named `board-*` or `report-*`, append every still-overdue row with its current age after the bounded action output; other `when` outcomes do not.
The human ledger table and both Bearings representations preserve recorded evidence, including bounded pane-tail errors.
Bearings lists every overdue row on its board and in `fm-bearings.v1` as `open_loops` (JSON and TOON), dated by the ledger's observation time rather than a fresh scan.
No daemon, automatic worker restart, merge waiver, or CI exemption is introduced.

On [quota refusal](#github-rest-reads-and-the-quota-floor), the reconciler discards the partial collection rather than presenting it as current evidence.
It returns the last published rows, each marked `stale: true`, with `complete: false`, top-level `stale`, `stale_reason`, and `stale_until_epoch`, and one informational `ledger stale` coverage row stating the reset time.
The rows keep the generation time of the run that produced them; `--heartbeat` publishes this retained result so the watcher knows the reconciler is alive.
A home with no usable earlier ledger gets the ordinary `ledger degraded` coverage row carrying the same reason.
The next run after the window resets collects normally and clears every mark.

Create the optional local `config/open-loops.json` to override the limits:

```json
{
  "age_limits_seconds": { "silent_report": 900, "stalled_worker": 3600, "unlanded_commit": 86400 },
  "command_timeout_seconds": 900,
  "review_lanes": { "owner/repository": ["independent-review"] }
}
```

Age limits are non-negative integer seconds for the categories above.
`review_lanes` optionally maps case-insensitive GitHub `owner/repository` names to nonempty lists of local review task ids; no project-specific names or verdict sources are hard-coded.
The map only names the local review task ids as a discovery hint for a repository, so a repository absent from it is not checked for review readiness; it supplies no verdict, model metadata, or PASS spelling.
For a configured repository, the ledger asks `bin/fm-review-record.py verify --task <owning task> --base <live base sha> --review-only --json` once for an owned PR's exact live head and consumes that single atomic owner output; a PR no task owns is not checked.
That owner is the only authority: it applies the merge gate's exact-head rules (including a PASS carried across a clean base update; see [Review carry-over across a base update](#review-carry-over-across-a-base-update)), derived-author coverage and FAIL rules without any captain-word, and also requires no escalation trigger on the newest PASS. Authors are derived again from the owning task's commits and launch evidence at every read, so a relaunch in the reader's family withdraws an earlier qualifying review, while the recorded review fields themselves are immutable.
A missing, stale-head that carry-over does not cover, FAIL, unknown-reader-family, or yes-trigger record, or any author family that the recorded reads leave uncovered under `bin/fm-review-record.py`'s coverage rule, is not-qualified and leaves an ordinary open obligation, while unreadable or corrupt record history, unreadable author evidence or invalid input degrades coverage instead of reading as unreviewed; a `captain-word` alone is never independent review.
The reviewed-green age begins at the later of that verdict and the reported checks' completion times (for a carried PASS the verdict is the earlier head's, and the live head's checks complete after the update), so a PR must be both reviewed and green for one check interval before it is overdue.
Unreadable review or requirement sources disclose degraded coverage, never a merge-ready verdict.
`command_timeout_seconds` selects each source command's no-output/no-process-tree-CPU interval, defaults to 900 seconds, and accepts integers from 1 through 900.
Productive commands finish and contribute their results regardless of elapsed time; there is no overall collection alarm.
Only a proven no-progress source is cancelled: cancellation freezes the owned command group while capturing its descendants, then resumes it with termination pending so source cleanup can run.
It terminates observed descendants in nested groups, gives cleanup a short grace, and kills/reaps leftovers before returning or publishing degraded coverage.
An exited command's obsolete process group does not interrupt cleanup of its recorded descendants; surviving descendants are matched by process identity before they are killed.
A malformed configuration is reported as an error rather than ignored.

### GitHub REST reads and the quota floor

`bin/fm-contributions.sh` and `bin/fm_open_loops.py` read GitHub REST through `bin/fm-gh-rest.sh`.
It sends `If-None-Match` from its per-URL ETag cache and serves the cached body on a 304, which GitHub does not count against the rate limit.
Each conditional request snapshots the cache entry before sending its ETag; a 304 serves that snapshot's body and uses its pagination metadata when the Link header is omitted, even if another request replaces the shared entry.
A supplied Link header updates pagination for the current read; cached metadata is updated only if the shared entry still matches the requested generation.
A paginated read whose 304 omits the Link header for a full cached last page (item count equal to `per_page`) repeats that page as one unconditional GET, so a page added behind it is not missed.
Cache publication shares the existing serialized response-recording boundary.
A missing, corrupt, or unparsable cache entry is a normal GET; entries unused for a week, and staged files a killed helper left behind for over an hour, are pruned.
Only REST is conditional; GraphQL reads (`gh pr view`, `gh pr checks`) have no equivalent.
The contributions poll also checks the recorded core quota before its final GraphQL head read.
Responses carrying valid `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset`, and `X-RateLimit-Resource` headers update the recorded quota, including on a 304 or an error.
Writers serialize the update, keeping the lowest remaining value within the newest observed reset window; older-window responses cannot replace it.
Cache and quota recording is best-effort: an unwritable state directory or a recording lock unavailable within a two-second wait silently skips recording without changing the read result.
The enforcing response headers, not `gh api rate_limit`, are the quota evidence used by the sweeps.

When the recorded core remaining quota is below the fixed 15 percent floor and its window has not reset, the contributions poll and the open-work ledger make no further forge read.
The helper's header owns the refusal interface; every REST read checks the floor before each request, including the unconditional repeat of a full last page, and publishes no partial response when refused.
The contributions poll checks the local quota record before each URL and after an incomplete observation; it has no sweep budget, and a read stops only after it makes no output and no process-tree CPU progress.
It keeps every remaining unmeasured live owner's last observation and checked timestamp, marks it unverified with the reset time as its reason, and reports that once per resource/reset-window episode.
Completed observations remain measured.
Changes to the remaining quota update the reason without another announcement; announcement eligibility spans saved owners, so late owners do not restart the episode.
The [open-work ledger section](#open-work-ledger-configopen-loopsjson) owns its retained-result behavior.
The check needs no call of its own because it reads headers from calls the sweeps were already making.
Focused regressions are in [`tests/fm-gh-rest.test.sh`](../tests/fm-gh-rest.test.sh), [`tests/fm-contributions.test.sh`](../tests/fm-contributions.test.sh), and [`tests/fm-open-loops.test.sh`](../tests/fm-open-loops.test.sh).

### Standing GitHub caller accounting

[`bin/fm-github-accounting.py`](../bin/fm-github-accounting.py)'s header and `--help` own the observer's launch/stop commands, private state format, cadences, retention, and argument projection.
It does not wrap, throttle, or change GitHub callers or the sweep quota floor above.
A primary home's watcher runs the owner's idempotent `start` as a detached, single-flight helper (`github_accounting_tick` in `bin/fm-watch.sh`) on each cycle in which the process the owner published in `owner.lock` is not alive, so a reboot or a crash recovers at the next cycle and a running owner is left alone unless its recorded code differs, as described below; a secondmate or disposable lab home never starts it.
While that process is alive the watcher skips the `start`, which is a `python3` launch, and asks it anyway at the first cycle a minute or more after its last ask, because another process can take the owner's pid after a crash.
A plain `stop` therefore lasts until the next cycle: set `FM_GITHUB_ACCOUNTING=0` in the watcher's environment first to keep the observer off.
A `start` that meets a held lock, such as a running `records` or `prune` or another `start`, starts nothing and exits 75 (busy); the watcher raises no wake, leaves the marker below unchanged, and asks again at its next cycle.
Any other failed `start` raises one `check: github-accounting owner failed to start` wake.
`state/.github-accounting-start-failed` then holds further attempts to one per hour, without another wake, until a `start` succeeds and removes it.
An owner that starts and then dies is restarted at the next cycle and raises no wake; `start` reports only a failure to reach readiness.
A detached owner's stderr appends to `state/github-accounting/owner.log`, which `start` before a launch and the owner on its 15-second quota tick trim to the newest 32 KiB once it passes 64 KiB, and which is refused when it is a symlink or not a regular file.
The owner records a SHA-256 of its code in `owner.lock` as `code_sha256`, exits cleanly with `action=code-rollover` when that digest changes, and `start` replaces a live owner whose non-empty recorded digest differs from the current one.
On Darwin with the system `ps` first on `PATH` and `FM_GITHUB_ACCOUNTING_FORCE_PS` unset, empty, or `0`, the owner reads the process table in-process through `bin/fm-proc-info.py` (reporting only the kernel short name for another user's process (even when the owner runs as root), a zombie, or a process whose arguments or identity it cannot confirm, and falling back to `ps` on a custom `ps` or on any helper or table-read error).
Setting `FM_GITHUB_ACCOUNTING_HOST_SCOPE=1` with `FM_STATE_OVERRIDE` unset or empty selects `${XDG_STATE_HOME:-~/.local/state}/firstmate/github-accounting` in place of `state/github-accounting/` for the observer's private files, including `owner.lock` and `owner.log`, without migrating prior per-home files.
The watcher starts and probes the owner in that same directory, and its failed-start marker stays under `state/`.
Its selected quota source is the REST `rate_limit` endpoint's `resources.graphql` body through `gh-axi`, not the enforcing response headers used by the sweeps.
That source was explicitly selected instead of the original GraphQL-query/header proposal; a returned REST counter does not establish agreement between counter shards.
A `process` row holds a locally sampled caller chain at its first sighting; while successful scans still list that identity, the owner renews the saved sanitized projection in one fresh `process` row once the latest row is 24 hours old.
The renewal preserves the same argv and ancestors rather than resampling their values, so a caller that remains visible across the 48-hour retention keeps a joinable row.
Every `process` row carries `first_observed_at`, copied unchanged from the first sighting of that `gh`/`gh-axi` epoch, alongside its own `observed_at`.
Join process projections and ends only by `(pid, start, run_id, epoch)`, as defined in the owner's header; a successful scan that stops listing a caller ends that epoch, and a later return gets a distinct epoch even for the same PID/start/run.
Renewals and a normal-stop row keep their epoch; never merge distinct epochs by PID/start/run or carry one epoch's argv or end into another.
For a quota interval, use `first_observed_at <= interval_end` and the matching end time at or after the interval start, not the `observed_at` of a later `process` row or the OS process start: a process that execs into `gh` later was not observed as a caller earlier.
A missing end leaves the overlap uncertain after the last successful scan that listed the caller, which a stop row's `observed_at` does not show; these timestamps do not establish continuous observation across failed scans or downtime.
A `process_end` row holds the time of the first successful scan that no longer lists that caller, connecting its matching epoch's retained process row to the quota intervals up to that scan.
Prune keeps each ended epoch's latest `process` row while its matching `process_end` row is retained, independently of other epochs of the same OS process, and every other row expires at 48 hours.
That last `process` row can therefore outlive 48 hours by up to its 24-hour renewal interval, or by the failed-scan gap that delayed its end row, at most another 48 hours.
No row is written per scan, and a failed scan ends nothing or renews nothing, so a `process_end` time can follow the real end by the failed or missing scans that `sampling` rows report.
A caller still alive when the observer stops has no `process_end` row, nor has one that ends while no owner runs, so a retained `process` row with no matching end row shows a first sighting, a renewal or a stop, and not how long the caller lived afterward; a new owner records a caller it finds alive as a new `process` row.
At a normal stop or a code rollover the owner writes one fresh `process` row for each caller it has not seen end, with the saved projection and `first_observed_at` and no `process_end` row, because a stop does not show that a caller departed.
That row's `observed_at` is the stop time, not a new sighting: the same run's `owner` row with `action=stop` or `action=code-rollover` marks that time, and the caller may have ended unseen before it.
With no end row, every successful scan the owner read after `first_observed_at` in that run listed the caller.
A `sampling` row counts scans when they start and failures when they finish, so successful completions in its interval equal scans minus failures, plus or minus one scan in flight at an interval edge.
A surplus of 2 or more proves a successful completion in that interval; a surplus of 1 or less does not: 0 or 1 neither proves nor excludes one, and -1 excludes one.
These rows give the latest proven successful scan, not an exact last-success time, and the overlap stays uncertain after it.
A hung scan counts as started and not as failed, and a failed scan in flight at the stop is never counted as failed.
A SIGKILL or a power loss writes no such row, so that caller's latest `process` row can expire at 48 hours while a quota row it overlapped is retained.
An observation gap longer than retention can remove the process row before an end is observed.
Temporal coincidence cannot prove that a caller spent the points of a quota interval, and missed, non-`gh`, or off-host consumers remain unknown.
Arguments are sanitized projections (`darwin-kern-procargs2` for Darwin in-process reads, `ps-command-line-projection` for `ps` reads), not lossless reconstructions; arbitrary values and shell payloads are withheld.
Its own start/stop commands manage only its private owner, quota child group, and owned `ps` children, never a shared service.
No wall-clock limit stops a quota request or a `ps`: each is killed only on `bin/fm-duration.py`'s no-progress verdict (15 quiet minutes by default, `FM_DURATION_NO_PROGRESS_SECS`), a killed request is recorded unavailable with `reason=timeout`, and a killed `ps` counts as a sampling failure.
Each `ps` runs off the owner's loop, so a slow or hung one delays neither the quota stream nor `stop`.
A hung `ps` leaves at most one scan and one quota verdict waiting, a later request has no no-progress verdict until `ps` recovers, and an owner that exits normally ends its remaining child processes, including a hung `ps`.
Focused fixture regressions are in [`tests/fm-github-accounting.test.sh`](../tests/fm-github-accounting.test.sh) and, for the watcher's lifecycle, [`tests/fm-watch-github-accounting.test.sh`](../tests/fm-watch-github-accounting.test.sh); controlled fixtures do not establish live counter accuracy or universal caller capture.

### Completion and discard

Ship and scout completion requires delivery evidence or the captain's own words, not merely a stopped worker or a pushed branch.
[`bin/fm-tasks-axi.sh`](../bin/fm-tasks-axi.sh)'s header owns direct completion admission, retained drop records, and the supported completion and restart grammar.
[`captain-hold-lifecycle.md`](captain-hold-lifecycle.md#cleanup-never-closes-a-captain-call) owns the separate unresolved-question gate, which delivery or discard cannot bypass.
A ship or scout task with a live record completes only through [`bin/fm-teardown.sh`](../bin/fm-teardown.sh), whose header owns landing proofs, missing-copy admission, report requirements, and captain-authorized forced discard.
A pull request that finishes a queued item names it with a `Closes-backlog-item: <item-id>` line in the closes block of its body, and [`bin/fm-pr-merge.sh`](../bin/fm-pr-merge.sh) closes each named item through that same direct completion, with the merged pull request as proof, once it has proved and recorded the merge in that same call.
A queued (`--auto`), forge-unconfirmed or externally seen merge runs no close, and the items its body names stay open; backlog item `fm-pr-close-items-queued-and-polled-merges` owns that gap.
A taskless landing ([`bin/fm-pr-merge.sh`](../bin/fm-pr-merge.sh)'s header) runs no close either.
A merge train names each landed pull request with a `Train-member: <pull request URL>` line in its closes block and closes its members' items too, with the train as the proof: the `Closes-backlog-item:` lines in each member's own closes block, and any task whose `state/<task>.meta` records `pr=` equal to the full member URL, through the same completion as every other named item (so a ship or scout task with a live record is refused and reported, as below).
[`bin/fm-pr-closes-lib.sh`](../bin/fm-pr-closes-lib.sh)'s header is the one owner of the closes block, and only its lines close anything; it reads each body once, and every close and report comes from that one result.
The block is honored only on positive proof; any doubt refuses the whole body:
- its first non-empty line is exactly `<!-- firstmate-backlog-closes:begin -->`, from column 0, so the block is the first thing in the body;
- one exact `<!-- firstmate-backlog-closes:end -->` line follows, and the marker text `firstmate-backlog-closes:` appears on no other line;
- every line between them is plain printable ASCII (no tab or control byte) and is exactly an empty line, `Closes-backlog-item: <item-id>` or `Train-member: <url>`, with one space after the colon and nothing after the value;
- a `Train-member:` URL is, by its canonical full URL, a GitHub, GitLab or Forgejo pull request URL of any repository, as [`bin/fm-pr-lib.sh`](../bin/fm-pr-lib.sh)'s `fm_pr_url_parse` accepts it, and not the merged pull request itself; a Gerrit change, another form or a URL that is no pull request refuses the body.
A carriage return is a control byte like any other: a begin, end or block line that holds one, a CRLF line end included, refuses the body.
Anything else refuses the whole body before any close: nothing in it closes, no member of a refused train body is read, no blocked-by edge changes, and the merge prints one `actionable:` line that names the reason and every item id and pull request link the body names; it counts as left open.
The reader interprets no Markdown or HTML, so a block that a body quotes anywhere (in a code span, fence, quote, table, `div`, `details` element, comment or a member body's example) refuses the body, because it is not first or it puts the marker text on another line.
A real block below any other text refuses too: that is the intended cost of acting only on positive proof, so put the block at the very top of the body.
A body with no line holding the marker text has no block; it closes nothing and is not a refusal.
The forge's answer is written to files, never passed through command substitution, and a body that a read step could not write in full is no read: the merge prints one `actionable:` line with the pull request and the reason and closes nothing from that body.
A NUL byte anywhere in a body refuses it the same way, before any parse; whether a real forge can carry a NUL byte in a pull request body was not tested.
A parse that cannot run closes nothing from that body either, and the merge prints one `actionable:` line naming the pull request, the body and the reason, with the item ids it could read.
The parse validates every value of the block before any of them acts: a block whose `Train-member:` values cannot be read for that check is refused whole.
Every stage of the parse and of the close step writes to a file or a variable with its own status checked before the next stage reads it, and a parse result is complete only when its last record says so.
The close step loads each parse result once and whole, every record type the close and its reports use, before any item that body names acts; a result it cannot read whole closes nothing from that body, reads no member and changes no edge, and one `actionable:` line names the body (the item ids are not known without that result).
A forge answer that lacks its body field (`body` for GitHub and Forgejo, `description` for GitLab) is a failed read and is reported, never taken as an empty body.
A task record that cannot be read while a train member's `pr=` records are checked is reported as an `actionable:` line, never taken as no match.
A refusal names each item id exactly as the block spells it.
The refusal is per body: a refused member body closes none of the items its own block names, while the train's own block and the other members still close, and a task whose record holds the refused member's URL as `pr=` still goes through the completion (a ship or scout task with a live record is refused there).
Commit messages are never read: only the pull request body is.
A directive line outside the block, in a body with a block, without one, or in a refused body, closes nothing, and the merge reports it as an `actionable:` line that counts as left open.
Everything outside the block is read as plain text for the reports below, so a mention inside an HTML comment, a fence or a `<pre>` example is reported too, and so is every line of a refused body.
When the merged pull request's body, or the body of a train member the merge read, mentions outside those lines an active backlog id that no directive line, task record or old line names, it closes nothing for it, and the merge prints one `actionable:` line per mention; an id is matched as spelled, so a trailing `_` or `-` belongs to it, and only leading and trailing `.` and one matched emphasis pair (`_id_` or `__id__`) are dropped.
When the merged pull request's body, or the body of a train member the merge read, links another pull request that is neither the merged one nor listed by a `Train-member:` line, the merge prints one `actionable:` line per link too, and closes nothing for it.
A `Train-member:` line in a member's own block lists nothing, because a member's members are not read, so the merge reports it the same way.
The merging task's own id is not reported, because its teardown owns that item.
When the backlog cannot be listed, the merge prints one `actionable:` line for each body that has prose, naming that body and saying its id check was skipped, with or without a directive line.
An old `Closes: <item-id>` line and a malformed directive line are reported the same way, and each active id and pull request link on a malformed or `Train-member:` line outside the block is also reported as a mention.
An old line is reported only when no directive line or task record names the same id, and an old line that names the merging task's own id is reported on stdout, not as `actionable:`, because its teardown closes it.
A train body without `Train-member:` lines closes no member's items and keeps the manual close; its pull request links are reported as mentions.
A ship or scout task that still has a live record stays open.
When it is the merged pull request's own task, its own teardown closes it, so the merge only reports it; any other such task is reported as an `actionable:` line.
A task of any other kind that still has a live record closes like any other named item.
[`bin/fm-pr-close-items.sh`](../bin/fm-pr-close-items.sh)'s header owns what it closes and the reason it reports for each item it leaves open, an unknown id, a finished item, an open captain call and a proof the completion refuses among them.
A close that fails never undoes or fails the merge, and a repeat run changes nothing.
When the close step itself exits with a status other than success or "items left open", the merge prints one `actionable:` line with that status and the retry command, because the items its body names may be left open.
The wrapper finds a typed `public-followup waive` or `record-delivery` completion in every form tasks-axi accepts, with or without the `task` noun, with its flags before or after the item id, and with the global `--backend` flag anywhere after `public-followup`, and reads the id with tasks-axi's own argument rules.
Every form runs only when the wrapper can first make the file that keeps its output; otherwise nothing runs and nothing changes.
When the completion exits 0 but the wrapper cannot tell which item it completed from the arguments, no blocked-by edge changes and the wrapper says so with an `actionable:` line.
tasks-axi exits 0 from these completions only when the row they completed is Done, and the result it prints gives that row's state (`.task.state` with `--json`, otherwise the `state:` line of its `public_followup:` block).
The wrapper decides from that result with no other read: when it shows the row done, every other active item's `blocked-by` edge on that id is cleared in the same run through tasks-axi's own `unblock`, as after `done` and `close`, and each cleared dependent is reported; when it shows another state or names another row, every edge and hold is kept and an `actionable:` line says so; when there is no result it can read, the exit 0 alone is the proof, so the edges clear the same way and the report says the clear rests on it.
The wrapper loads no tasks-axi module and checks no tasks-axi version.
tasks-axi has no command that clears an id's dependents only while that id is done, in one locked write, so the clear is one `unblock` per dependent after the completion; an id archived at once (`done_keep = 0`) can be added again as a new item, and an item added under it before the clear runs would lose those edges too.
When an `unblock` fails, that dependent keeps its edge and an `actionable:` line reports it with the command to clear it by hand.
When the wrapper cannot show the completion's kept output, it says so with the completion's own status and exits 1, because the printed output may be cut.
An item that moves to Done through `bin/fm-tasks-axi.sh` (`done`, `close`, or a typed `public-followup` completion), a backlog transition such as teardown's, or a captain-hold `answer`, `withdraw` or `reconcile close` also leaves every other active item's blocked-by list, and the cleared items are reported; an item with another unfinished blocker keeps waiting on it, and [`bin/fm-backlog-transition-lib.sh`](../bin/fm-backlog-transition-lib.sh) owns that clear.
A raw `tasks-axi done` skips this clear, and so does teardown in a home where the backlog transition gate does not apply.
[`orca-backend.md`](orca-backend.md#current-lifecycle-and-safety) owns Orca's record-only cleanup limit when the recorded copy is missing.
Dropped work is never presented as recently landed.
A retained captain-held row may record its finished deliverable as dropped while the unanswered question remains a separate open obligation.
Explicit reopening or successful new-work start or dispatch retires the previous active dropped classification while preserving the exact captain words in `captain-drop.md`.
The same transitions retire every earlier `Deliverable of the finished work:` line to `Historical deliverable of the finished work:`, keeping its text, so only the current cycle's deliverable stays active.
A ship whose commits only a recorded verified bundle holds is removed only while its row is held for the captain's land-or-drop call, and teardown keeps that row open and held, as [`bin/fm-teardown.sh`](../bin/fm-teardown.sh)'s header describes.
A home with a manual backlog, or an Orca cleanup recovery, has no row that can hold that call, so the bundle route refuses there.
A task with no backlog row is asked to file the call as a captain-kind row under the ship's project with `bin/fm-captain-hold.sh hold <id> --title <title> --repo <project> --owner captain --reason <reason> --boundary destructive --if-no 'Keep the copy and bundle; do not discard the commits'`.
The captain's answer closes the row with no note, and its captain hold kind keeps it out of Recently Landed.
A row closed on that bundle instead, by a replay that finds the hold released or by hand, carries the note `preserved in bundle <path>, not landed`; it is never presented as recently landed, and it is not marked as the captain's drop.
The same transitions retire that line to `Historical preserved in bundle <path>, not landed`, so a row restarted after a bundle close and then closed again is judged on its new close.
Completion and new-work entry points retain control-then-meta custody through admission, mutation, readback, and rollback; public hold, unhold, update, and edit use the same custody to serialize hold and body changes against those transitions.
A failed start or reopen restores the active drop only when the initial state differs from its requested target (`in_flight` for start, `queued` for reopen) and authoritative readback proves the state, held, blocked, and hold-kind fields unchanged; committed or unreadable outcomes preserve the historical words without restoring the active classification and retain the original nonzero status.
A reopen used only to retain an unanswered captain question preserves the finished-work provenance and does not authorize new work.

## Application model roles

Some firstmate work hands model choices to a program that runs its own model stages, such as a Backpass analysis, consolidation, or proposal pass.
Those roles use the same intake boundary as a worker profile: [`dispatch-profile-intake`](../.agents/skills/dispatch-profile-intake/SKILL.md) owns the decision procedure, and [`model-and-effort.md`](../.agents/skills/harness-adapters/references/common/model-and-effort.md) owns discovery, effort precedence, and its accepted-set rule.
No second selector, dispatch rule, typed brief, shadow-picker choice, or manufactured task identity supplies them.
They have no configuration file of their own: each request resolves them again, so a program's own configuration default or a previously cached result never becomes the selection.
The [fleet model index](#fleet-model-index-configmodel-indexjson) and [`config/crew-dispatch.json`](#crew-dispatch-profiles-configcrew-dispatchjson) keep their worker meanings, so a home with neither file resolves these roles through ordinary intake; their absence is discovery, not a policy vote.

**Required launch check.** The program must run `bin/fm-application-roles.py` synchronously on the complete set of pending roles before a login prompt sent to a model, a retry, or batch submission.
The command's `--help` describes the JSON handoff on stdin.
Use `dispatch-profile-intake` and `quota-array-dispatch` to resolve alternatives first; submit one choice per role, never a review rule, an array of worker profiles, or an earlier result.
The caller determines the roles from the actual work, verifies their identities and program-specific effort, and launches only the checked selections on success.
Keep the returned evidence with the invocation.
If the check fails, correct the named input or quota problem and repeat intake; there is no override.
A completed batch with no pending calls needs no admission.
The check runs in the caller, not in the shell: it does not intercept arbitrary third-party commands.
Integrate a new caller before using it for application work.

Each run reads the current catalog and a fresh default `quota-axi` snapshot.
OMP subscription calls use pooled capacity, Claude calls use `tc run` with TeamClaude catalog and pool evidence rather than the native account's quota, and Gemini calls use the `agy` Gemini window, not its Claude/GPT window.
For ambiguous Gemini evidence the check makes one JSON lookup and stops if usable runway cannot be established.
This is admission, not a reservation; retain the program's own mid-run stops.

**One complete selection per role.** Firstmate classifies each model-calling role from the work itself and resolves a complete agent, provider-qualified model, and effective effort for it before that role's first model call.
Pass every value the program's own default could otherwise decide, because an omitted argument is not a selection.
A role the program reuses keeps the selection its stage inherits instead of acquiring a second one, and an earlier stage that produced no model call removes no requirement on a later one.

**Backpass handoff.** Backpass reads its two production selections from its own command line: `--analysis-agent`, `--analysis-model`, and `--analysis-effort` for the per-transcript analysis pass, and `--synthesis-agent`, `--synthesis-model`, and `--synthesis-effort` for the proposal pass.
Its consolidation pass between them runs on the analysis selection, so a full pass, or a proposal that reuses cached analysis, still needs the analysis selection complete before consolidation starts.
`backpass analyze` reaches analysis only, `backpass propose` folds existing evidence and then consolidates and synthesizes, and `backpass` with no command runs the whole pass; Backpass's own `--help` owns the remaining commands, flags, and its project configuration precedence.
Resolve the actual executable before reading that help or launching a pass.
Use the Firstmate caller `bin/fm-backpass.mjs` with the home-local adopted core, not a direct invocation of the package binary that skips the caller's validation.
It checks every final selection before the core launches, including explicit selections outside the bound repository.
Only the OMP subscription route is supported by this caller; other routes need an adapter that enforces the same launch policy.
Classify each role independently from the work and the applicable policy, so the two roles can legitimately land in the same class and neither inherits the other's classification or model.
Resolve the requested effort through [`model-and-effort.md`](../.agents/skills/harness-adapters/references/common/model-and-effort.md) against Backpass's current accepted set, established by its own help or validation, rather than copying that capability list into fleet policy.
An independent review keeps its own configured review runtime and never supplies a production role, and a selected Claude role still needs native TeamClaude, so an eligible permitted route takes precedence instead of selecting an unimplemented one and waiting.

**Route and account.** A selection is usable only on the route and account it names: a GPT production call runs through omp's `openai-codex` provider, which needs no billing exception, while an `openai/*` or `openrouter/*` selector is API-billed and is never selected for one ([OMP fallback approvals](#omp-fallback-approvals-configomp-approved-fallback-chains) owns that route contract).
A fallback chain, an ambient default, or a credentialed title or helper role that a program's invocation would otherwise inherit is not part of the selection.
That invocation clears it for the call through existing invocation-scoped configuration, the way `bin/fm-spawn.sh` clears it for a worker, and the operator's own self-session configuration stays unchanged.
Where permitted-only execution cannot be established that way, the route is ineligible for the role: name the missing capability and stop the affected call instead of running it on a route no selection authorized.
Established pooled headroom comes from `bin/fm-dispatch-capacity.sh --harness omp --model <id> --json`, not from quota-axi's single Codex account, and its accounts, statuses, and reason are the capacity evidence a selection records.

**Discovery and currentness.** Read the catalog through the single catalog owner, which is the same read the index and spawn checks perform, so intake and validation see one normalized surface:

```sh
bin/fm-model-index.sh catalog omp
FM_MODEL_CATALOG_DIR=/path/to/exports bin/fm-model-index.sh catalog omp
```

The read prints the harness's normalized `{"models":[{"id":"..."}]}` catalog, needs no index, and exits 2 with a notice when the catalog cannot be read or holds no model, so unavailable or empty evidence never reads as a supported model.
Select from the ids that catalog lists for the named provider and the classified reasoning class, and let the catalog decide which id is current: a newer eligible model of the same class takes the role with no configuration edit, and a candidate is superseded only when a newer model of the same class exists.
`bin/fm-model-freshness.sh check <harness> <model>` owns that same-family comparison and marks a newer model of another tier, which never rejects or downgrades a class-correct candidate.
An index notice, a silent freshness check, an unverified alias, a catalog id no call has served, and a catalog this environment cannot read each establish no currentness and no successful launch.

**Provenance.** Keep the record with the run's own evidence so the selection can be re-derived: each role's agent and model, the requested effort with its winning source, the transformation and the value actually passed, the discovery command with its time and environment, and the catalog or freshness output that decided it.
That record is per-run evidence, not a new configuration file, dispatch rule, role table, or home state.

## Correlated reply child state (config/reply-child-state)

The optional local, gitignored `config/reply-child-state` presence flag enables child results on correlated secondmate replies.
Create the empty file in both the parent home and each participating secondmate home to enable the complete record path.
The file is not inherited, and no other setting enables this behavior.
As with other config files, `FM_CONFIG_OVERRIDE` selects the effective config directory.

In an opted-in secondmate, the report helper accepts `--task <child>` and appends the child's current `bin/fm-crew-state.sh` verdict.
In an opted-in parent, resolving a request adds the child fields and overall label to its pending-reply record, and an escalation close includes that result.
A charter generated by an opted-in parent includes the child-report instruction, conditional on the secondmate also opting in.
[`bin/fm-pending-reply-lib.sh`](../bin/fm-pending-reply-lib.sh) owns the fields, verdict mapping, and missing-result rules.

Without this file, helper arguments and output, new pending-reply records, escalation-close notes, and generated charters retain their original behavior.
Removing the file disables future child-state reads and recording without deleting results already recorded.
The parent still resolves correlated replies regardless of either home's setting.
Routine replies do not display the overall label, even when recording is enabled.

## Model-picker benchmark data (FM_MODEL_PICKER_DATA)

[`bin/fm-model-picker.sh`](../bin/fm-model-picker.sh) collects Artificial Analysis benchmark data for the model picker.
Its header and `--help` own the flags, the long-run guidance, the rule that decides which pages enter `raw/`, the quarantine report, what the chart-diff verdict line counts, and the exit codes; the code is `bin/fm_model_picker/`.
A leaderboard row keeps `ci` only when the table's fifth column is headed CI or interval, or the value cell itself carries the interval; on other pages that column is another metric and `ci` is empty.
The data root is `FM_MODEL_PICKER_DATA`, otherwise `model-picker/` under the home's data directory (`FM_DATA_OVERRIDE`, else `$FM_HOME/data`).
At its default location the whole root is private and gitignored with `data/`.

| Path under the data root | Contents |
| --- | --- |
| `raw/` | Cached pages with a `.ts` sidecar holding each page's real fetch time, `rendered/*.txt` chart captures, and `_http_404.jsonl`, the memory of 404s with one line per URL; a run does not re-request a remembered 404 unless `--stale-after-hours` has aged it out |
| `snapshot.json` | Aggregate of the latest acquisition run, including each model slug's values-or-reason status (`slug_status`, `sweep_failures`), which is its only home; its stored coverage, if any, is never read |
| `aa.sqlite` | `dispatch_log` and `outcomes` first, then `models`, `metrics`, `observations`, and `reconcile_runs` |
| `coverage.md` | Per-series coverage, recomputed from the raw cache on every run (never from `aa.sqlite` or `snapshot.json`) |
| `reconcile.md` and `verdict.json` | The chart-diff report and its machine-readable verdict |
| `projection/<slug>.json` | One wire-format projection per catalog model, written last |

`dispatch_log` carries the handoff columns plus `mode` (`shadow` or `live`) and `rule_worker`, `rule_validator`, and `rule_effort`, so one row holds both the picker's pick and the dispatch's own route; [Shadow model picker](#shadow-model-picker-fm_model_picker_shadow) owns the picker's additive columns and every row it writes.
A matrix rebuild never touches `dispatch_log` or `outcomes`.
The matrix is a pure function of the cache, so a rebuild gives the same row counts.
A consumer must not read the matrix while `verdict.json` says `UNTRUSTED`.
Every rebuild of `aa.sqlite` first rewrites `verdict.json` as `UNTRUSTED` with the reason `matrix rebuilt without chart-diff` and the time; only the chart-diff that follows a rebuild (`--chartdiff`) writes a real verdict again.

A table cell's unit comes from the cell: `$5.98` is `usd`, `95 tokens/s` is `tokens/s`, `10.19s` and `250ms` are `s`, `128k tokens ~192 A4 pages` is `tokens`, and a percent is a `fraction`.
A bare `37k`, `260M`, `37B`, or `1.6T` is expanded to a plain count (`count`); the metric label says what is counted.
`metrics.scale` is `fraction` for percent cells, `text` when no cell holds a number, `quantity` when the cells hold numbers in a unit, and `raw` for a bare number with no unit.
Every dollar metric (`usd`) reads `quantity`; the index-point and Elo series (`points`, `elo`) are stated `raw` by their source and keep it.
Text rows (`Reasoning`, `Open Source (Weights)`, `License`, the modalities, `Release Date`, `Knowledge Cutoff`) stay in `aa.sqlite` with no value and are not in the projections.

In a projection, `as_of` is the newest `observed_at` across the model's metrics, so it says when the model last got any new data and not that every metric is that fresh.
Each metric's own `observed_at` is authoritative for freshness.
For each canonical metric the newest observation wins, and a tie goes to the embedded full-precision value; a rounded eval-leaderboard value (`1803`) can therefore win over a full-precision value (`1802.99`) when it is newer.
Run `bin/fm-model-picker.sh --selftest` for the fixture suite; [`tests/fm-model-picker.test.sh`](../tests/fm-model-picker.test.sh) covers the executable.

## Shadow model picker (FM_MODEL_PICKER_SHADOW)

`bin/fm-model-picker-shadow.sh` is Phase 2 of the model-picker chain: it observes a dispatch, decides what the picker WOULD have chosen from the trusted Artificial Analysis snapshot plus bounded Jev judgments, and records that beside the dispatch's route: the route that actually launched, or the route `config/crew-dispatch.json` chose when no launch was attached.
It is SHADOW MODE ONLY: it never returns, prints or writes a dispatch route, and no dispatch or spawn path reads its output.
Its header and `--help` own its flags, data-root resolution, output and exit codes; `bin/fm_model_picker/shadow.py` is the implementation and `bin/fm_model_picker/routes.json` is the route table.

### The flag

`FM_MODEL_PICKER_SHADOW` is off by default and accepts only shadow-enabled values; `bin/fm-model-picker-shadow-lib.sh` is the one owner of the allowlist, shared by the resolver, the spawn hook and the shadow tool.
`1`, `true`, `on`, `yes` and `shadow` enable observation; empty, `0`, `false`, `off` and `no` leave every route untouched and read no model-picker data; any other non-empty value prints one warning and stays off.
No value enables live behavior, and no code path writes a `mode 'live'` row.

### Where it runs and why

The picker observes from two places, because no single one sees every dispatch.
Inside `bin/fm-dispatch-resolve.sh`, after that resolver has computed and printed its own result, it reuses the sanitized brief text, the resolved rules and the one `quota-axi` snapshot the typed decision uses, under a hard `fm_run_timed` bound of 20 seconds.
Inside `bin/fm-spawn.sh`, after a ship or scout launch has been delivered, `bin/fm-model-picker-shadow-spawn.sh` observes the route that actually launched with the launch brief, the launch project and one quota read bounded at 5 seconds.
It runs detached with every stream discarded, so the spawn command returns without waiting for it; its observe call has the resolver hook's 20-second bound, and the whole capture has an outer bound of 40 seconds that covers both inner bounds plus brief extraction, rule resolution and start-up.
It resolves the TypeSafe key with the same `fm_typesafe_key` lookup the resolver uses (the environment, `<home>/.env`, then the primary home's `.env`); with no key it writes no row.
A launch with no concrete `--model` (empty or `default`) records no rule route, and an empty or `default` effort records a NULL `rule_effort`.
The spawn hook exists because real dispatches can bypass the typed resolver, and an unobserved dispatch cannot become calibration evidence.
One dispatch counts once: each resolver row leaves a one-shot marker `<data root>/resolver-rows/<task id>` holding that row's id, the brief's real path and SHA-256 content hash, and its creation time.
A resolve that runs again for the same task (after an edit, an `ambiguous` or `escalate` result, or an error) first flags the row the old marker names with `gates.superseded_by` (the newer row's id), then replaces the marker; `--report` leaves superseded rows out.
The spawn hook always deletes the marker it finds.
It attaches only when the marker names the same launch brief (real path and content hash) and is at most one hour old; it then writes no row of its own, sets that resolver row's `rule_worker` and `rule_effort` to the route and effort that actually launched, and records the resolver's own route under `gates.launch_attached` (`resolver_worker`, `resolver_effort`).
A stale marker (older than one hour, or written for a different or edited brief) is deleted and the launch writes its own row, so a task id reused after a dropped dispatch never inherits the old row; that launch row supersedes the resolver row the stale marker named (`gates.superseded_by`), so the dispatch still counts once (a task id reused after a dropped dispatch also hides that dropped resolve).
That holds for every resolver outcome, so an `ambiguous`, `escalate`, `error` or `withheld` resolve, and a `clear` result firstmate overrode, still end with the launched route on the row.
A manual launch with no resolver row, or a marker whose row cannot be found, gets its own spawn-hook row, which always carries the launched route, even when the launch brief is withheld.
A relaunch (`--relaunch`) is the same dispatch, so the spawn hook does not observe it again.
Both hooks discard their output and swallow every failure, so the printed status, profile line, exit code and spawn result are never derived from the picker.
A resolve that never reaches a decision (an error, a withheld request, or no rules) either records a reason-only row or writes nothing; those rows carry no rule route until a spawn hook attaches the launch, and a row the classifier never saw leaves `work_type`, `classification_uncertain` and `snapshot_stale` NULL.
A spawn that never launches (a refused or failed launch) writes no spawn-hook row.
The report applies the same additive migration the write path uses, so it reads a Phase-1 store without error; concurrent first opens of a Phase-1 store each finish that migration, because a column another process added first is not an error.

### What one shadow run does

1. Every concrete `harness:model` route reachable from the rules (each rule's `use` and `fallback`, the `default` and `default_fallback`) is a candidate.
   `bin/fm_model_picker/routes.json` maps each route to a projection slug, a model family and a currency (`subscription` or `api`), and asserts the projection's own `name` and `creator`.
   A route outside the resolver's assessed candidates reads its quota facts from the same snapshot with the resolver's own binding: the account lane's provider row, and only its `all_models`, `all_products`, `model:<bare>` and `product:<bare>` rows.
   A route the table cannot map, a missing projection, or an identity mismatch keeps the route as a candidate with its facts read as UNKNOWN; it is never dropped and never read as zero.
2. The picker reads `verdict.json` first and reads no projection unless it is a regular, non-symlinked file saying `TRUSTED`.
   `UNTRUSTED`, missing, unparseable or non-regular fails closed: no benchmark fact is read or sent, no pick is made, and the row records the reason.
3. Hard gates prune first, using the classified work type: a declared resolver ineligibility, a fit floor, and the seed metric vetoes.
   A quota-exhausted lane is not gated; it is carried as zero capacity in the facts.
4. Strict Pareto dominance prunes next, inside one model family and one currency class only, elimination only.
   No worse on every demanded metric and no pricier (AA cost per task in API dollars, or `spendPriority` on a subscription lane) is dominance; unknown on either side and an exact tie are not.
   A crossing pair and a cross-currency pair both survive; a cross-currency trial is flagged in `gates.currency_trials` and never pruned across the subscription/API line.
5. Code computes every number Jev sees: the demanded evals with eval id, raw unit and scale, direction, normalized 0-100 fit, and eval version; AA cost per task only on API lanes; token rates only on API lanes; the resolver's quota facts on subscription lanes; and the snapshot age from the oldest `observed_at` among the facts sent.
   A metric whose eval version differs across candidates is excluded and flagged, never averaged.
   Jev is asked only Choice, Score and Noul judgments: the work type, a complexity Score, the worker Choice over survivors, the effort Score, and a validator Choice whose options are the configured routes and whose evidence is the verification and code-review set.
6. The pick is re-checked in code against the survivor list, the gates, and the chosen harness's effort levels.
   A rejected pick records the failing check and is never replaced silently.
   A choice outside the options that request offered, a Score outside its criteria, or a confidence outside 0..1 is a malformed answer, never clamped.
7. The validator options are the mapped routes that pass the same configured eligibility gate as a worker, and the re-check applies that gate again to the validator.
   The validator must come from a different model family; a same-family answer triggers one bounded second call over cross-family routes only, and a candidate set with a single family records a NULL validator with the reason.
8. Every request passes the never-send filter: `--never-send`, else `<FM_CONFIG_OVERRIDE or FM_HOME/config>/dispatch-never-send`; a policy that cannot be checked withholds the request.

### The log

Rows go to `dispatch_log` in `<data root>/aa.sqlite`, the same store Phase 1 shipped; the picker never creates a second store and never touches `outcomes`.
Every row uses `mode 'shadow'` and records the picker's `chosen_worker`, `chosen_validator` and `effort`, the rule's `rule_worker`, `rule_validator` and `rule_effort`, the full Jev result (`jev_raw_payload` is the pick response byte for byte; `jev_raw_support` holds the classification and any validator-fallback bodies unchanged and in order), `jev_candidate_version`, `gates`, `pareto_pruned`, `spend_priority`, `snapshot_age`, `work_type`, `complexity_score`, and `policy_version`.
The additive columns `policy_version`, `task_key`, `work_type_confidence`, `complexity_components`, `complexity_confidence`, `confidence_band`, `snapshot_stale`, `classification_uncertain`, `picker_status`, `reject_reason` and `jev_raw_support` were added in place; every shipped column keeps its name and every existing row survives.
`validator_verdict`, `validator_disagreement`, `rework` and `captain_acceptance` stay NULL until real data arrives, and only `record_validator` with a verdict a real review supplied may fill a validator field.
Shadow rows are routing evidence, never outcome labels: they show what the picker would have chosen, never how an unrun pick would have performed.

### Policy version and the seed label

`POLICY_VERSION` (`2026-10-19.1`) and the route table's `table_version` are recorded on every row.
The work-type mixes, fit floors, metric vetoes, verification-evidence floor and complexity criteria are the board's "uncalibrated seed policy", labelled as such in code and in every row's `gates`; they are ours to change and are not fitted to data in this phase.
The confidence bands are applied in code and only logged: `dispatch` at 0.85 or above, `ask` from 0.55 to below 0.85, `escalate` below 0.55, and NULL when the answer carries no confidence.

### The shadow disagreement report

`bin/fm-model-picker-shadow.sh --report` prints, per work type over `mode 'shadow'` rows that no later row superseded (`gates.superseded_by`), the run count, the rows with a rule route, the rows with no rule route, the rows with no picker pick, the worker/validator/effort disagreement counts with their denominators, the confidence-band counts, the stale-snapshot count, the none-fit count and the rejected-pick count.
A row counts toward a disagreement denominator only when both the rule and the picker named that value, so a picker error or refusal is counted as no picker pick, never as agreement.
It prints `0 shadow dispatches logged` for an empty log and never reports "zero disagreements" for an empty compared set.

### Read-only route check

`bin/fm-model-picker-shadow.sh --check-routes` resolves every concrete route in `config/crew-dispatch.json` through `bin/fm-model-index.sh profiles`, then lists each route's family, currency, projection slug and identity assertion against `bin/fm_model_picker/routes.json`.
It applies the same identity assertion as an observe run, so it exits 1 when a mapped projection is missing or its asserted name or creator does not match, and names an unmapped route as UNKNOWN without dropping it.

### Captain-owned later phases

Paired runs, calibration and weight fitting, confidence-band curves, the ±0.1 stability test, re-clustering, flipping any work type live, OpenRouter and its key, the validator-lane currency decision, a mandatory validator scope per work type, and the paid Artificial Analysis Data API remain later, captain-gated phases.
This section documents them only; none is built or enabled here.
The extension points are a new route-table entry, a new seed mix or floor under a new `POLICY_VERSION`, and a later live phase that would need its own captain decision.
## Turn-end pane-churn absorb (config/turnend-churn-absorb)

The optional local, gitignored `config/turnend-churn-absorb` presence flag opts this home into a default-off third form of positive work evidence in watcher triage.
With it present, every referenced task must independently show positive work evidence, and an eligible bare turn-ended task that lacks authoritative proof may satisfy that requirement when its pane content changed since the previous poll.

### Evidence and time limit

It stays opt-in because the other two proofs read a verdict the harness itself vouches for while this one infers execution from rendered bytes; with the flag absent triage behaves exactly as it did before.
`FM_TURNEND_CHURN_ABSORB_SECS` is a positive integer number of seconds, defaults to `900`, and bounds how long one endpoint's turn-ends may ride that evidence before surfacing anyway.

An invalid value fails closed and surfaces the wake.
The bound is required rather than cosmetic because churn and pane staleness read the same pane.

The flag is a home-local supervision-noise preference and is not inherited by secondmate homes, which run their own crew mix.
[`architecture.md`](architecture.md) owns the triage contract and `bin/fm-watch.sh`'s `signal_turnend_panes_churned` owns the exact evidence and fail-closed boundaries.

## Parked-gate wait deferral (config/wedge-defer-parked-gate)

The optional local, gitignored `config/wedge-defer-parked-gate` presence flag opts this home into a default-off second form of wait evidence in the watcher's wedge timer.

### When a waiting gate defers an alarm

With it present, a provably-working pane about to escalate is also deferred to the `FM_PAUSE_RESURFACE_SECS` recheck cadence when its crew's own current state is a validation gate whose answer is owed to the supervisor and whose decision for that run is still open, and the recheck names the supervisor and the action that clears the lane instead of reporting a suspected wedge.
It stays opt-in because the other evidence is the worker's own declaration about its own silence, while this is derived from a pipeline's gate state, so which lanes give up the escalation ladder for it is a home's choice.

With the flag absent the wedge timer spends no fold or current-state read for it, writes no record, and keeps the unchanged escalation schedule, reasons, and `demand-deep-inspection` wording.
The flag is a home-local supervision-noise preference and is not inherited by secondmate homes, which supervise their own crew and own that trade separately.

[`architecture.md`](architecture.md) owns the wait-evidence contract and which records may take the ladder away; `bin/fm-watch.sh`'s `wedge_wait_evidence` owns the exact derivation and its fail-closed boundaries.

## Superseded declared-wait wake (config/paused-wait-supersession)

The optional local, gitignored `config/paused-wait-supersession` presence flag opts this home into a default-off check in the watcher's declared-wait handling.
With it present, a pane whose worker's newest wait line is a `paused:` declaration is surfaced ahead of the `FM_PAUSE_RESURFACE_SECS` recheck cadence when its crew's own current state shows the wait no longer explains the quiet: the run is parked at a human-owed gate with no open `needs-decision` for that run, or the run is terminal.
Each superseding state surfaces once per declaration and run on both the idle and busy paths, and repeats use the same bounded recheck cadence.
It stays opt-in because it adds a wake reason that fires ahead of that cadence and spends a current-state read on each paused poll, so which lanes pay that read for earlier notice is a home's choice.

With the flag absent the watcher spends no current-state read for it and keeps the unchanged declared-wait cadence and wording.
The flag affects the foreground watcher only; away mode keeps today's declared-wait pause cadence.
The flag is a home-local supervision-noise preference and is not inherited by secondmate homes.
[`architecture.md`](architecture.md) owns the declared-wait contract and `bin/fm-watch.sh`'s `paused_wait_superseded` owns the exact derivation, reasons, and throttle.

## Open-decision reminders (config/open-decision-reminders)

The optional local, gitignored `config/open-decision-reminders` presence flag enables a default-off watcher backstop for unanswered keyed `needs-decision` and `blocked` records.
On each poll, the watcher queues at most one `check: open decision overdue: <task> key=<key> age=<seconds>s` wake for the oldest eligible overdue key, independently of pane state or supervision-branch classification.
Declared `paused:` waits and tasks already held for the captain are exempt.
With the flag present, the watcher also queues one `check: captain hold <task> recheck due <YYYY-MM-DD>` wake per main-home captain hold and `--until` date, once that date arrives (00:00 UTC), so the first mate can re-validate the deferred call.
The date comes from the backlog's structured `hold_until` field of a `captain`-kind hold, never from note text; undated holds and answered (Done) rows never fire.
Each task-and-date pair fires once and survives watcher restarts, and a hold re-held with a new date fires again on that date.
The backlog is read at most every five minutes.
Resolving a key stops its reminders, and a later opening starts a new reminder episode.
Only explicit keys with valid source `[at=<epoch>]` timestamps can be aged.

`FM_OPEN_DECISION_OVERDUE_SECS` defaults to `1800` seconds.
Repeats start at that interval, double after each repeat, and cap at `FM_OPEN_DECISION_BACKOFF_MAX_SECS`, which defaults to `14400` seconds.
Both settings must be canonical positive integers of at most nine digits, with the cap at least the threshold.
Invalid settings stop the watcher with an error when the flag is present.
Pass them in the watcher's environment.
The flag is home-local and is not inherited by secondmate homes.
`bin/fm-watch.sh`'s `open_decision_reminder_tick` owns the per-key schedule, which persists across watcher restarts.

## Watcher poll interval by home role (config/watch-poll)

The watcher (`bin/fm-watch.sh`) looks at its home once per poll interval.
`FM_POLL` wins when set, and an empty `FM_POLL` counts as unset.
Otherwise the optional local, gitignored `config/watch-poll` file sets the interval for this home alone: its first line must be whole seconds from `1` to `240`, and a missing, unreadable, symlinked, malformed or out-of-range file is ignored.
With no file, a secondmate home (one that carries a genuine `.fm-secondmate-home` marker) polls every `30` seconds and every other home polls every `15`.

The interval changes only how often the watcher looks, never what it can detect: a status line or check written between two looks is noticed at the next look, and a quiet pane, which needs two unchanged looks to read as stale, is noticed at the second.
Detection latency therefore grows by at most the interval difference for a status line and twice that for a quiet pane.
The 240-second ceiling keeps `poll + 60` at or under the 300-second guard-grace floor, so the guard, the arm and the watcher still derive one grace (`fm_poll_derived_grace`, [`turnend-guard.md`](turnend-guard.md) "Guard grace and the poll cadence") although only the watcher reads this file.
A longer interval needs `FM_POLL` set in the environment of every process that derives the grace.
`bin/fm-wake-lib.sh`'s `fm_watch_poll_seconds` owns the resolution and [`tests/fm-watch-idle-reap.test.sh`](../tests/fm-watch-idle-reap.test.sh) covers it, including a status change noticed within one longer interval.

## Pause ceiling (config/pause-ceiling)

The optional local, gitignored `config/pause-ceiling` presence flag opts this home into a default-off ceiling on declared `paused:` waits.
With it present, a dated pause becomes overdue once more than `FM_PAUSE_RESURFACE_SECS` has passed since its `until` time.
An undated pause becomes overdue once it is older than `FM_PAUSE_UNDATED_MAX_SECS` (default 86400 seconds), aged from its own `[at=]` stamp or, when the line has none, from the status file's last change.
An overdue pause appends one stable `blocked [key=paused-overdue-<task>]` decision to the task's status log, asking the captain to decide or release the wait, and raises one stale wake in place of the pause recheck.
It never enters the wedge escalation ladder and never interrupts, kills, or tears anything down.
The decision then stays quiet through pane churn and through resolutions of other keys, and closes when the worker appends a status event other than another `blocked:` line or a repeat of the same pause, or when a `resolved` line closes that key.
The watcher raises it, and under an away or quiet posture record the away-mode daemon raises it and reports it once.
Task retirement (`status_retire_presentation_task`, run by teardown) removes the task's `state/.paused-overdue-<task>` record.

With the flag absent no pause is ever overdue, no such decision opens, and declared waits keep the unchanged `FM_PAUSE_RESURFACE_SECS` recheck cadence.
The flag is a home-local supervision preference and is not inherited by secondmate homes.
`bin/fm-classify-lib.sh`'s `status_pause_is_overdue` owns the thresholds, and `bin/fm-watch.sh`'s `pause_overdue_reconcile` and `bin/fm-supervise-daemon.sh`'s `reconcile_overdue_pause` own when the decision closes.

## Status log size bounds (FM_STATUS_CAP_BYTES)

A status log (`state/<task>.status`) is an append-only record that every supervision reader walks: the watcher, the wake drain, the open-decisions fold, the fleet snapshot, and the status-event library.
On 2026-10-18 a loop inside an agent harness appended to three of them until they held 140 GB, 265 GB and 122 GB, the disk filled, and each reader multiplied the damage by reading the whole file.
Five bounds keep one runaway writer from doing that again.
[`bin/fm-status-cap-lib.sh`](../bin/fm-status-cap-lib.sh) owns all of them.
The environment can override the cap and the reserve with a variable for a test or a deliberate site choice, and a value that is not a positive integer falls back to the default.
The other three are constants.

| Variable | Default | What it bounds |
| --- | --- | --- |
| `FM_STATUS_CAP_BYTES` | `33554432` (32 MiB) | The size a status log may reach through the sanctioned writer, and the size at which the watcher raises its over-cap wake for any status log or per-task sidecar. |
| `FM_STATUS_CAP_RESERVE_BYTES` | `1048576` (1 MiB) | Headroom above the cap that only a decision or terminal line may use. |

The read limit is the cap plus the reserve: 34,603,008 bytes with the defaults.
It is the most the sanctioned writer can make, so it is the most a reader that needs a log's history takes.
The tail window is 4,194,304 bytes (4 MiB), the most a reader that needs only a log's latest events takes from its end.
The line limit is 32,768 lines, the most a reader that walks an unread span line by line in the shell takes in one pass; such a span with more lines is refused, not clipped.
A history reader of the whole log and an open-decisions fold take the byte limit alone, so a log under the read limit is always read, however many lines it has.
Such a reader does not walk every line in the shell: one `grep` or `awk` pass first keeps only the lines its loop can act on (see Reading for which lines each keeps), so lines it drops cost the loop nothing however many there are.

The cap is chosen from measurement, not from a formula.
The largest status log in a healthy fleet on 2026-10-18 was 3,230,479 bytes (`state/vernant-d7-steward.status`, 5,338 lines).
The cap is about ten times that, so no healthy log reaches it and any runaway does.
The tail window is 1.3 times that log in bytes, so a healthy log is read whole by a tail reader too.
The line limit is 6.1 times that log's line count.
It exists because a shell loop costs about 2.7 ms per line in the watcher's span classifier, measured on 2026-10-18: a flood of tiny lines under the byte limit would otherwise hold the watcher for hours on an unread span, and the watcher is what raises the over-cap wake.
It bounds only those unread spans; the whole-log readers are bounded by the filter described under Reading.
The reserve is a judgement: enough for the `done:` or `blocked:` a worker must always be able to send.

### Writing

Every worker's instructions tell it to append with [`bin/fm-status-append.sh`](../bin/fm-status-append.sh) instead of a bare `>>`.
A line that would pass the cap is refused loudly with exit status 75, and nothing is written.
A line the loop repeats is written like any other until the cap refuses it, so a runaway loop through the helper stops at the cap with every earlier line intact.
Only a decision or terminal line may use the reserve: one whose verb is `needs-decision`, `blocked`, `done` or `failed`, or the resolve, paused or captain-held verb (`resolved`, `paused` and `captain-held` unless configured), read as the status readers read a verb.
Every other line stops at the cap, `working:`, `note:` and a line with no verb such as the incident's `text` included, so a loop through the helper cannot use up the reserve and a worker at the cap can still report `done:` or `blocked:`.
A log already past the cap plus the reserve, such as the three incident logs left in place, refuses every line with exit status 75, terminal lines included, and each refusal names the file on stderr.
The helper takes the log's lock without blocking and retries it for at most 10 s, about 7.8 times the 1.28 s that one call filling the whole cap with 100-byte lines held it on 2026-10-28.
When the lock stays held longer, for example by a writer stopped while it held it, the call is refused with exit status 75, the refusal names the file on stderr, and nothing is written, so no sanctioned writer waits on the lock without end.
A burst of distinct events is never dropped below the cap.
A remote or secondmate clone must run the current Firstmate release before its workers use the guarded append: on an older clone the charter's status command fails with `No such file or directory` (exit 127) because `bin/fm-status-append.sh` is not there, and the worker's replies never reach the parent's status log.
The writer never deletes, truncates or rewrites an event line.
The writers inside Firstmate (spawn failures, model-fallback notes, pending-reply escalations, the parent channel, the secondmate report helper, the remote-reply mirror, and the guarded self-announced appends) use the same append.
When the capped append refuses a mirrored remote status delta at the cap, `bin/fm-procevent-remote-reply.sh` stops that ingest before it commits anything: its cursor stays where it was, so the delta is read again whole, nothing is dropped, and one keyed `blocked [key=remote-reply-continuity-<id>-capped]` line names the log.
When the append is refused because the log stayed locked past the lock wait, the ingest stops the same way with a retry message and no keyed line, since the log is not full, and the next ingest retries the delta.
Two writers are left outside the capped append, both in generated extension code that runs inside the agent harness and writes with a plain file append: the `note: model-matrix fallback served` line of the omp extension, and the `note: warning: ... unmatched exclusion entries` line `bin/fm-spawn.sh` generates for the pi extension.
Each is one event-driven line per fallback or per session, not a loop, and moving them behind the cap is a follow-up.
A refused spawn failure report is not dropped silently: `bin/fm-spawn.sh` prints the file, the writer's refusal text and the exit status on its own stderr.

### Foreign writers

A process that opens the log itself is not bound by the helper, so the watcher checks for it.
Each poll costs one stat over every `state/*.status` and the per-task cursor, ledger and presentation sidecars, and it runs before the fleet-ledger capture so a slow reader cannot delay it.
When one passes the cap, `bin/fm-status-cap-guard.sh` investigates it and the watcher raises a `check: status-log-over-cap` wake naming the file, its size, its growth rate and the writer process found by `lsof`.
Every process `lsof` lists as holding the log open for writing is stopped with `SIGSTOP`, whatever its name: the incident's omp process, or a raw `>>` loop in a `bash`, `sh` or `zsh` child. `kill -CONT <pid>` undoes it.
The guard first checks that the process is still the one `lsof` named, and never signals itself, one of its ancestors (the watcher that ran it) or the firstmate session named on line 1 of `state/.lock`.
It never stops a running capped append either: the guard proves one from the process's own arguments (a `perl -e` program whose first line is the helper's marker), never from its name alone, and the cap already bounds it.
A process that only reads the log is not listed, so it is never stopped, and a log with no writer found is named and nothing is stopped.
When `lsof` is not installed, or does not finish inside its 10 s bound, the wake says `writer=unknown (lsof not available)` or `writer=unknown (lsof timed out)` instead of `none found`, and nothing is stopped: `none found` means `lsof` ran and listed no process.
The writer of 2026-10-18 was one `printf` whose format has no conversion and that has an extra argument, which the harness shell re-applied without end: it opened the log once and held it for its whole run.
A shell loop that opens and closes the log on every append wrote 0.3 to 1 KB/s on 2026-10-19, so it cannot have written the 0.7 GB/s measured on 2026-10-18, and `lsof` lists a held descriptor.
A process that opens and closes the log on every append is listed by only a small fraction of looks, so for it the guard can end on `none found`: it names the log and stops nothing.
A log with no writer found is looked at once more after one second, which also measures its growth.
The guard never deletes or rewrites a file.
[`bin/fm-control.sh`](../bin/fm-control.sh) is addressed by task id and drives an endpoint, and has no verb for one process, so the one-process stop lives in the guard.

For a foreign writer the guarantee is detection plus a stop of that one pid within one watcher poll.
The check runs at the top of each poll, after each poll-sized slice of the status-signal linger, after each poll-sized slice (at least one second) of each of these walks over a log's lines: the status-signal classification, the heartbeat scan, the stale-pane surface, the push-transition surface and the inbox-steer open-decisions fold.
It runs once more just before any wake exits the watcher, except a queued-row or recovery presentation, which holds the wake-queue lock that the check appends under; the signal scan it runs after releasing that lock checks during its walks and raises no second wake.
Inside the over-cap wake it raised, while that wake flushes pending signals, the check still stops and queues a row for any file that is newly over the cap, and skips only a second wake: one check raises at most one wake, and a file already reported by that wake is not reported again until its next poll.
The row for such a second file reaches firstmate in the queue with the first, not in the printed wake text.
The declared-wait reads walk the last 200 lines, and widen only when those lines hold no opening event or a wait that opened before them; in the watcher the widened walk reads at most the last tail window (4 MiB), except the identity walk of an episode still open at that window's start, which reads back up to the read limit (cap plus reserve) from the log's end and is then cached so later polls classify only appended bytes; every one of those walks checks the cap on every line it walks, and outside the watcher a widened walk of the whole log walks only the lines the event-shape filter below keeps.
The linger matters because a runaway writer's first append is itself a status signal, the linger is 30 s (`FM_SIGNAL_GRACE`), and the wake it ends in exits the watcher before the next poll: a check that ran only at the top of the poll would reach the writer only after a drain, an ack and a re-arm.
The walks matter for the same reason: each takes the lines one at a time in the shell, 2.7 to 5 ms a line, so a span of up to 32,768 lines holds the watcher for 88 s or more, and the wake a walk ends in exits without another poll.
The over-cap wake still delivers that pending status signal with it, but does not linger on it, so the stop is not reported a grace late.
The report can lag the stop by up to one pending status-signal walk (measured 118 s at 30000 lines), while the writer stays stopped.
It is not a bound on size: the cap bounds the sanctioned writer only.
How far a log passes the cap before the stop is the writer's growth rate times the poll interval.
The poll interval is 15 s in a primary home, 30 s in a secondmate home, and `FM_POLL` can raise it to 240 s.
At the 0.7 GB/s measured on 2026-10-18 that is about 10 GB at 15 s and about 21 GB at 30 s, before `lsof` and the stop.
The watcher must be alive for any of it.

An existing log is never deleted, so a log that went over the cap stays over it.
Detection therefore keys on growth.
Each file has a marker `state/.status-cap-alerted.<name>` that holds the file's identity, its path and its size at the last alert.
A file raises one wake when it first passes the cap and one more each time it has grown by more than one cap since its marker, so a writer resumed with `kill -CONT` or a relaunch that appends to the same file is caught and stopped again.
A file that has not grown raises nothing.
At most one wake per poll covers every file that is due.
The marker clears when the file is replaced or falls under the cap.

### Reading

A reader takes a log in one of two ways.
A reader that needs a log's history reads it exactly, up to the read limit, and refuses a log past it: one line on stderr names the file and the limit, and nothing is read.
A reader that walks an unread span from a saved position line by line in the shell (the watcher's span classifier and the drain's unread spans) is refused the same way when the span has more lines than the line limit.
Every whole-log history reader (`fm_status_cat`) and every open-decisions fold, with or without a checkpoint, takes the byte limit alone: it keeps no checkpoint or rereads from one, so a line limit would refuse a healthy log far below the cap on every call, and the harm a runaway does is its size in bytes.
A reader that only filters with `grep` or `awk`, or that must return an exact position, asks for the byte limit alone too.
A whole-log reader that loops in the shell walks only the lines one `grep` or `awk` pass keeps for it: the open-decisions folds (whole-log, checkpointed and incremental) and `key_opening_line` keep the lines that hold a decision verb, `status_open_activities` the lines that hold an activity verb, the pending-reply escalation scan the lines that hold `blocked`, `status_event_recorded` the lines that hold the wanted event's text from its first colon on, and the latest-event, declared-wait and open-loops review-lane scans the event-shaped lines, plus the log's last nonblank line.
A line is event-shaped when it holds a colon and the text before its first colon or bracket is a status verb or holds a `corr` token; when, with its `[at=...]` stamps removed, its first colon (even one inside a bracket tag, as in `parked [reason: CI] waiting`) is followed by a space or ends the line, and the text before the first bracket or that colon is one word that starts with no capital, digit or punctuation, or the text before that colon holds `corr`; or when a captain token starts it.
Every line the event scan counts as an event is event-shaped, so the pass drops no event.
So the 2026-10-18 `text` lines, a counter such as `1793124970: text`, a label such as `Reason: retrying`, and a URL cost those loops nothing however many there are.
A line those passes keep without being an event, such as one whose head is a word with a digit (`a1: x`) or a misused `corr` token, is still walked line by line.
In the watcher the latest-event, declared-wait and identity walks call the cap tick on every line, and the stale loop ticks in the watcher's own shell at the top of each window, so a walk's tick acts only when that one read has run longer than a poll since the watcher's last tick.
Then, because those reads run in a captured subshell that cannot wake, the tick stops a writer over the cap and writes the growth rate it measured before the stop, with the time it measured it, to `state/.status-cap-handoff.<watcher pid>`.
That file holds at most one rate per file over the cap, the highest measured, since a later scan of a writer already stopped measures about zero, and it is replaced, never appended to.
The watcher's own next tick reads and deletes it before anything else, drops the rate of any file no longer due an alert, and in the over-cap wake keeps its own scan's writer and action (so the wake names the pid it stopped and `kill -CONT <pid>`) and puts the held rate, marked `measured at <time>`, in place of its own lower one; the watcher's exit cleanup also deletes the file.
The watcher makes the latest-event and declared-wait reads, and takes the declared-wait identity, for every window on every poll, so when it widens them past the last 200 lines it reads no further than the last tail window (4 MiB), except in the one case below; a healthy log fits in that window whole.
One case reads further: when the declared wait's episode is still open at the start of that window, the episode opened before it, and the identity walk reads back one tail window at a time to the episode's real first line, so the identity does not slide with the window.
That walk reads no more than the read limit back from the log's end, the bound a whole-log reader keeps, and an episode that opened further back than that gets no identity, which declared_wait_scope in `bin/fm-watch.sh` treats like any refused read.
A run of identical restatements costs the walk one classified line; on 2026-10-28 on Mac-Studio.local, a log at the read limit holding one wait restated 33,788 times in identical 1 KiB records took 2.1 s, and one restated 356,689 times with a distinct stamp on every 100-byte line took 174 s, against 74 s for the bounded window alone before this walk.
The watcher then caches a keyed wait's identity in `state/.<id>.wait-identity`, written only at an endpoint that ends a line: the log's identity, the endpoint, the episode's first line (offset, length and checksum), and the wait's verb and key, with a checksum of those fields. A later poll classifies only the bytes appended since the endpoint and re-reads only that first line to confirm it; a different file, a log that shrank, a cache that is unreadable or does not match its checksum, a changed wait, a changed first line, or an episode now older than the read limit discards the cache and takes the exact walk. On 2026-10-28 on Mac-Studio.local, a log of 356,732 distinct-stamp 100-byte restatements (34,602,932 bytes) took 289 s for the first poll (the exact walk, measured while other tests ran on the same host) and 0.24 s for the next poll after one more restatement.
That window read starts one byte early and drops its first line, so a partial first line is dropped and a whole one is kept.
The identity's position is the byte offset where the episode's first line starts, counted from the start of the log in both cases, so it is the same in the watcher and outside it and does not move as the window does.
It never takes a clipped copy, so no position it returns (an endpoint, a line number, a saved cursor offset) is relative to a copy, and a span that cannot be read leaves the saved cursor where it was.
A reader that runs on every poll discards that line, because its failure status is its signal; the watcher's over-cap wake names the file instead.
A reader that needs only the latest events takes a bounded tail of the log: at most the last 4 MiB for the status-event library's last-event and declared-wait reads, at most the last 256 KiB for the session-start tail, and at most the last 64 KiB for the inbox, teardown and inactive-reconcile summaries.
Each tail is cut to exactly that many bytes, so a log that is still growing cannot make a tail read chase its writer; the fleet ledger's capture is cut to exactly the bytes it counted for the same reason.
A log under the read limit is read line by line by a history reader, as before the cap existed.

A refusal is exit status 2 and no other failure uses it, so a caller can tell a log that cannot be read from a log with nothing in it.
The pure readers (`status_open_decisions`, its dated variant, `status_own_open_decisions`, `status_current_line`, `status_open_activities`) print nothing, return 2 and say so on stderr; a fold that has a trusted checkpoint and only has its tail refused keeps the checkpoint on disk but does not answer with its open set: it prints nothing, names the refused suffix on stderr and returns 2, as the incremental fold does, so a caller never takes the old set for a complete one.
Their callers read that as unknown, never as an empty set: `bin/fm-send.sh --resolve-key` refuses to send, and says the close could not be verified after a send, the captain-hold close and attestation commands refuse, the idle-reap classifier calls the lane ineligible, the pending-reply recovery and escalation leave the record alone, the watcher's retry ring leaves the mate alone, the AFK return brief names the lane and stays gated, `bin/fm-crew-state.sh` reports the lane `unknown`, and the fleet snapshot sets `hints.open_decisions_unreadable` on that task.
The incremental fold that the wake drain uses for OPEN DECISIONS does the same with or without a trusted checkpoint: it prints nothing, returns 2, keeps the refusal line on stderr and leaves its cursor alone.
`last_status_line` returns 2 with no event when its whole-log read is refused; with no known previous event, the ledger path of `bin/fm-inactive-reconcile.sh` claims no earlier fallback delivery, the open-loops `stalled_worker` row is still raised with no declared status, and a wait bound to a routed task prerequisite is refused because that prerequisite's status cannot be verified.
The wake drain skips only the refused lane's unread span and open decisions: it names the log on stderr, keeps that lane's presentation cursor where it was, and still presents every other lane.
A `signal:` row for a refused log prints no `wake annotation:` lines for it, for the same reason.
The watcher's span classifier is not covered: it cannot classify a span of more than 32,768 unread lines, and reports the lane unreadable on every poll until the span is cleared; that is a follow-up.

The history readers that still read a status log whole, up to the limit, are:
the wake drain's unread-status and open-decisions spans and folds, the unread lines the drain prints as `wake annotation:` lines for a `signal:` row, the watcher's span classifier, the open-decisions fold and its dated variant, `status_open_activities`, `status_key_closing_verb`, `status_event_recorded`, `last_status_line` when it is asked for the previous event, the declared-wait identity snapshot, the latest-event endpoint read, the pending-reply escalation and correlation scans, the remote-reply mirror check, the open-loops review-lane scan, `key_opening_line` and the key-token scan behind `diverged` in `bin/fm-captain-hold.sh`, and the fleet snapshot copy.
The key-token scan takes the byte limit alone, so a refused log yields no tokens and `diverged` reports nothing for it.
The Pi branch dispatch (`.pi/extensions/lib/fm-branch-dispatch.ts`) reads a status log whole only to decide whether a stale or second-mate signal row is decision-owned, and treats a log past the same limit (its own copy of the cap plus the reserve, read from the same two variables) as an unsafe scope without reading it.
The fleet snapshot refuses to copy a log past the limit, names it, and observes the task without a status log. A log within the limit is copied up to the size that was checked and no further, so a writer that appends after the check does not enlarge the copy; the Pi branch dispatch reads a status log the same way, up to the size of its open descriptor.
The fleet ledger captures at most the last 4 MiB and 256 lines of what a log grew since its saved offset, and records a `task.status.skipped` event for the rest.
The drain holds its unread-status and open-decisions spans in memory rather than in scratch files beside the cursor; its only scratch file is the latest-event endpoint read, at most 64 KiB, so a drain killed mid-read leaves no cursor copy and no file above 64 KiB.
A fold checkpoint or home-appends ledger larger than one tail window is treated as absent and rebuilt from the log.
A presentation manifest larger than one tail window, and the legacy open-decisions cursor that seeds it, fail closed instead: the readers (`status_presentation_cursor_offset`, `status_outcome_backstop_cursor_offset`, `status_open_decisions_cursor_offset`) return status 1, so the wake drain fails until the file is replaced, and the watcher's over-cap wake names it only once it passes the cap.
`tests/fm-status-runaway-guard.test.sh` is the regression entry point.

## Test slots per key (FM_TEST_KEY_SLOTS)

The same heavy test suite is often started in several worktrees at once, and each copy forks thousands of short-lived processes.
The CPU pass pool ([`cpu-pass-pool.md`](cpu-pass-pool.md)) bounds how many CPU-bound workers run in total; this gate bounds how many copies of one `test.<script>` key run, host-wide, so the copies take turns instead of multiplying.
`python3 bin/fm-duration.py run test.<script> -- <command>` takes a slot and one pool pass, together, before it starts its clock, and `bin/fm-test-run.sh` takes the same slot and a pass around every script it runs through `python3 bin/fm-duration.py gate`, which takes the pass by default.
The wait for the slot is never part of a recorded sample, a run's stop or slower-than-usual clock, or a per-script bound: `gate --wait-file` reports the milliseconds it queued behind busy slots and `--pass-wait-file` the milliseconds it waited for a pass or a token lease, and the runner subtracts the slot wait from the script's duration (its `FM_TEST_END` line and its timing record).
The wait for the pass (or, inside a pass, for a lease of its tokens) stays in the runner's `FM_TEST_END` duration, as it did before the gate took the pass, but it is left out of the `test.<script>` sample, which measures the script's own execution (with `FM_TEST_KEY_SLOTS=0` too, where the runner reads the pool wrapper's own wait file), and out of the stop clocks and the per-script bound, because those start after the pass is held.
`--max-wall-ms` and the run's `FM_TEST_SUMMARY` duration are real elapsed time and still count both waits.
The slot and the pass are one acquisition: a waiter holds neither while it queues, so a process that took its slot through `gate` or `run` never waits for a pass while it holds that slot; inside a pass whose holder exported tokens, `gate` and `run` lease tokens in the same acquisition instead, so they never wait for a lease while they hold a slot either.
A claim in `FM_CPU_PASS_HELD` never skips a slot; only the same key already held by the command's own ancestry (`FM_TEST_SLOT_HELD`) does, and even that request still takes its tokens from the reservation it runs inside, so same-key sibling runners under one pass run one worker at a time.
Every other nested key counts all holders of that key, so `gate test.K` under another key waits for an unnested `test.K` holder exactly as it does when nothing is nested.
The one other way out of a wait is a proven wait cycle, and the proof is constructive: gates that each hold one key and reach each other's key through gates alone (a gate whose command is the next gate, directly or through `exec`) cannot end while the nested gate waits, because a gate does nothing but wait for its one command, and each gate registers its command's pid in its own slot record.
The cycle is closed when every holder of every waiting key is such a gate, whatever `FM_TEST_KEY_SLOTS` is, and a waiter that only waits on the cycle, holding nothing a member waits for, is not part of it; the earliest queued waiter in it, seen on two polls in a row, runs beside the limit and says so (the [`fm-duration.py` header](../bin/fm-duration.py) owns the rule).
Any other shape gets no exception, because nothing available shows what a user shell, a pass wrapper or a runner between two gates is waiting on: that waiter starts only when a holder ends.
So a real cycle with a user shell between the gates waits until a holder ends, which in a true cycle nobody does; no timeout, reaper or other mechanism is added for it.
Amendment A-4 decided this rule: the one constructive exception for a proven wait cycle of gates, and no other exception, timeout or reaper.
A script that queued records its `test.<script>` sample with no start load, because the runner read the load before the queue, while `fm-duration.py run` reads it after taking its slot.
The [`fm-duration.py` header](../bin/fm-duration.py) owns the protocol: the slot files, the holder record, the waiter notice, the wait until a holder ends, the nested-run and wait-cycle rules and the exit codes.

| Setting | Default | Range | Purpose |
| --- | --- | --- | --- |
| `FM_TEST_KEY_SLOTS` | 2 | 0..16 | Concurrent copies of one `test.*` key allowed host-wide; `0` turns the gate off. Other keys are never gated. |
| `FM_TEST_SLOT_WAIT_SECONDS` | retired | none | No longer read: a waiter waits until a holder ends and is never admitted by elapsed time, so any value is ignored. |
| `FM_TEST_SLOT_DIR` | `$HOME/.cache/fm-test-slots` | an absolute path | Where the per-key slot directories live; tests point it at a fixture directory. |

**Why two copies, and no wait limit**

A day of the host's own timings (`data/command-durations.jsonl`, 2026-10-17) shows `tests/fm-teardown.test.sh` run 6 times for 13,276 seconds in total, with a median of 2,175 seconds and a longest run of 6,884, and three copies alive at once in three worktrees.
One slot would queue those six runs behind each other for about 3.7 hours of waiting between them; two slots cap the overlap at two copies while the third waits for the first of the two to finish, typically one median run.
The pool, not this cap, bounds the CPU-bound workers; the cap bounds how much of the pool one suite can fill and that suite's process churn.
Two is the largest per-key count at which the fleet's peak mix of suites, all running at the cap, still fits the CPUs by measured demand.
The six heavy scripts measured use between 0.15 and 0.67 of a CPU each (0.69 for the duration suite; the one suite that averaged 1.66 runs runners of its own and reserves their passes, so it is not the one-worker copy counted here), the host has 18 logical CPUs (`sysctl -n hw.logicalcpu`), and the most distinct `test.*` keys the host's own ledger shows running together is 12 (a sweep of the intervals `recorded_at` minus `duration_ms` in `data/command-durations.jsonl` since 2026-10-14).
With the largest of the six measured demands, 12 keys of K copies each need 12 x K x 0.67 CPUs, which fits 18 CPUs only for K up to floor(18 / (12 x 0.67)) = 2 (16.2 CPUs); K = 3 would need 24.3, so three copies of a suite would let the peak mix of suites ask for more CPU than the host has even though the pool would still cap the workers at 18.
The result holds while the largest per-copy demand stays at or below 0.75 CPU (18 / (12 x 2)); a heavier suite mix derives a smaller number, so re-derive the default from the same three measurements when the host or the suite mix changes.
On a host with fewer CPUs the pool is smaller but the cap still applies per key: with four passes and two slots a third request for one key waits while two passes are free, because the slot cap and the pass pool are separate limits and a request waits for whichever is full.
The accepted default stays at 2 on every host; the formula is how it was derived here, not a per-host recomputation.
A waiter used to give up after 7,200 seconds and run beside the limit, so a day of slow holders let every copy through together, which is the harm the gate exists to prevent.
Waiting is now by capacity alone: a waiter starts when a holder ends, whatever time has passed, and a holder that never ends is bounded only by the stop rules of its own runner.
The gate shapes throughput and is not a safety boundary: a slot directory or slot file that cannot be used, or a Python without POSIX file locks, runs the suite without a slot and says so, and never blocks it.
A native Windows bash (`uname` MINGW, MSYS or CYGWIN) never calls the gate.

**Release and stale holders**

A slot is an exclusive `flock` held by the wrapper alone, and the kernel releases it when that process exits for any reason, `SIGKILL` included, so a killed run frees its slot at once and no lock directory needs repair.
The lock is not inherited by the command, so a leftover daemon of a finished test can never hold a slot for good.
Each holder records its pid and the epoch at which it took the slot in its slot file, and a copy that takes a free slot runs no `ps`.
A waiting copy runs one `ps` call for each holder in its notice and flags a record as stale when its pid is gone or its process started more than 2 seconds after the recorded epoch.
The 2 seconds absorb the one-second resolution of `ps` start times, so a live holder is never flagged for clock rounding.
A `flock` that fails for any reason other than a held lock runs the suite without a slot and says so.

## Local test and shard policy

The [`firstmate-coding-guidelines` skill](../.agents/skills/firstmate-coding-guidelines/SKILL.md#repo-style-rules) and `AGENTS.md` section 7 own why broad local test sweeps stay disabled outside CI and only targeted local checks run before push.
See [CONTRIBUTING.md](../CONTRIBUTING.md) for the firstmate-specific local test policy and entry points.
Portable shard evidence and coverage rules are in [fm-test-portable-shards.md](fm-test-portable-shards.md); [herdr-backend.md](herdr-backend.md#destructive-lab-safety) owns the real-Herdr lane's isolation boundary, and [runtime-backends.md](verification/runtime-backends.md#herdr) owns active evidence.

## Captain Preferences (data/captain.md / data/captain-shared.md)

Domain-local preferences for one captain's fleet live locally in each home's `data/captain.md`; it is gitignored and printed in the session-start context digest after `data/projects.md` and optional `data/secondmates.md`.
Before changing it, inspect the current file and curate the matching bullet in place under the internal [`stow` skill's](../.agents/skills/stow/SKILL.md) tiering and archive contract; add a new bullet only for a genuinely new durable preference.

Shared captain preferences that apply across secondmate domains live only in the primary home's optional `data/captain-shared.md`.
`secondmate-provisioning` owns its propagation contract, including the required header, read-only secondmate copies, quarantine diagnostics, and the rollout rule that existing homes trim `data/captain.md` by hand after first propagation rather than deleting private content automatically.

## Operational learnings (data/learnings.md)

Fleet-local operational facts and gotchas live locally in `data/learnings.md`; it is gitignored and printed after the captain-preference files in the session-start context digest.
The file is created lazily on first learning and follows the internal [`stow` skill's](../.agents/skills/stow/SKILL.md) aging-tier and cold-archive contract: inspect the current file first and curate it instead of appending forever.

There is no shared learnings file by captain decision.

## Home notes (data/digest/)

Each `*.md` file in a home's optional `data/digest/` folder prints in the session-start digest at the end of the fleet state, ahead of the curated memory files, with its write time.
Use it for short summaries the home's own jobs rewrite, such as a plan's list of work that can start now; the writer owns freshness, so write each note whole by rename.
Notes are read, never run, and each prints whole; a context re-emit prints only a pointer to the file.
A 64 KB (65536-byte) per-note cap is a backstop against a broken writer, such as one dumping a log, and normal notes stay far below it.
A note over the cap prints its first 64 KB, then a `NOTE CUT` line naming the file to read.
A note that cannot be copied or printed in full prints a `NOTE NOT READ` line naming the file to read instead.
They are outside `config/startup-memory-budget`, which covers only the curated memory files.

## Startup memory budget (config/startup-memory-budget)

`config/startup-memory-budget` is the primary-authoritative per-home allowance for the startup prompt-memory surface: `data/captain.md`, `data/captain-shared.md`, and `data/learnings.md` together.
The locked mutable bootstrap path materializes its visible default of `7500` estimated tokens in a primary home when the file is absent.

### Set and validate the budget

To select another allowance, replace the primary home's file with one valid positive value in the exact format below; the next locked bootstrap convergence or `bin/fm-config-push.sh` propagates it to registered secondmates.
A secondmate does not create an independent default and instead receives the primary value through the inherited-local-material contract in [`secondmate-provisioning`](../.agents/skills/secondmate-provisioning/SKILL.md).

The file must be one positive base-10 integer followed by exactly one newline in a regular, single-linked file beneath a non-symlinked `config/` directory.
Malformed, multi-line, symlinked, hardlinked, special, or otherwise unsafe values are rejected rather than treated as a default.

### Accounting and curation

Use `bin/fm-startup-memory-budget.sh read` to validate and print the effective value, or `bin/fm-startup-memory-budget.sh report` to account for the three files.
The stable local estimate is `ceil(UTF-8 bytes / 3)` per file, a conservative portable approximation rather than a provider-exact tokenizer.

An inherited `data/captain-shared.md` counts in a secondmate's total but remains primary-owned and read-only there.
The internal [`/stow` skill](../.agents/skills/stow/SKILL.md) owns curation and its automatic secondmate cascade, which accounts every home against this same per-home allowance separately rather than against a fleet total.

The helper's header owns exact parsing, publication, and report output mechanics.

### Daily startup growth check

A home can arm a lightweight daily growth monitor with `bin/fm-startup-growth-check.sh arm`.
It writes `state/startup-growth.check.sh` and binds it through the existing authenticated watcher-check mechanism, so no extra daemon or scheduler is installed.
Registering it is a reason to watch on the same terms as the [watched-tool check](#watched-tool-updates-configwatched-toolsjson), so an armed home keeps needing a watcher after its last task is torn down.
Use `bin/fm-startup-growth-check.sh disarm` to remove the check and its local report record.

The check evaluates at most once per day and stays silent when nothing meaningful changed.
A due evaluation uses metadata and byte sizes, delegates the budget verdict to `bin/fm-startup-memory-budget.sh report`, and separately watches the startup surfaces named by the growth-check header.
`bin/fm-startup-memory-budget.sh` remains the sole owner of the budget total and its verdict, so the check never re-derives either: when that owner annotates an overrun caused by the primary-owned `data/captain-shared.md` alone, a secondmate home is not woken about an overrun it cannot act on.
A secondmate home is likewise not notified about per-file growth of that same primary-owned `data/captain-shared.md`, which it receives read-only; the growth is still observed and recorded, and a primary home reports it normally.
Those tracked bytes are code and instruction-surface size, not prompt-memory cost.
The check does not run session-start, bootstrap, network checks, model calls, repository refreshes, `/stow`, or full preference/learnings rereads.

[`bin/fm-startup-growth-check.sh`](../bin/fm-startup-growth-check.sh) owns retained baselines, fixed growth thresholds, first-observation behavior, deduplication, and bounded report publication.
Older bulk learning files remain reference-only; this monitor neither loads nor merges them.
A reported review need is only a recommendation, not cleanup authority.

## Stow pass horizon (config/stow-pass-horizon)

`config/stow-pass-horizon` is an optional local, gitignored presence flag that opts this home in to the pass-count decay horizon in the internal [`/stow` skill](../.agents/skills/stow/SKILL.md).
Without it a `/stow` pass decays memory entries on their wall-clock horizons alone - 30 days for `aging`, 7 days for `perishable` - which is the default and unchanged behavior.

With it, an entry is also stale after 10 passes (`aging`) or 3 passes (`perishable`) that evaluated it without reinforcing it, whichever horizon it reaches first.
Opt in for a home that stows often enough that entries never sit unreinforced for a wall-clock horizon, so memory only grows against the startup-memory budget above; a home that stows rarely already exceeds its date horizon on a single pass and gains nothing.

The flag is per home and is not inherited by secondmate homes, because stow cadence is a property of the home doing the stowing.
Only the file's presence is read, so its contents are ignored; remove it to return to the default contract on the next pass.

The skill text owns the marker spelling, the tick order, and the reinforcement rule.

## Stow guard (config/stow-guard)

`config/stow-guard` is an optional local, gitignored file that asks a Claude primary to run `/stow` while there is still room before context compaction.
Without the file the session is unchanged.

With the file present, the Claude Stop hook `bin/fm-stow-guard.sh` blocks one turn end and tells that session to run the existing `/stow` skill.
It asks when the newest context reading in the transcript tail is at least `tokens` (default 300000), once per crossing, and again only after a later reading falls below two-thirds of that line.
It also asks when the newest `/stow` it has seen is at least `hours` old (default 24), and then not again for an hour.
That age ask is skipped when a `/stow` timestamp cannot be read.
The stored state is what makes each ask once per crossing, so a continuation stop is handled like any other stop.
A hook error does not block the turn, and the hook never compacts the session itself.
It runs for a plain Claude primary checkout of this home.
It stays silent in a crew worktree and in a marked secondmate home, because a Stop block there leaves the parent recording that mate as idle while it is still working.
The file is per home and is not inherited.
Blank lines and lines that start with `#` are ignored.
Optional lines are `tokens=<n>` and `hours=<n>`.
An unusable value keeps its default.
Remove the file to turn the ask off.
The script header owns the transcript read, the state file, and the block message.

## Secondmate routes (data/secondmates.md)

Persistent secondmate routes live locally in `data/secondmates.md`.
The concise single-line route contract is owned by the [`secondmate-provisioning` skill](../.agents/skills/secondmate-provisioning/SKILL.md#routing-table), including the parser-compatible fields, one-sentence summary requirement, `home:` pointer to the seeded charter, and limit on extra registry prose.

### Remote routes and validation

A remote route adds `host:` and `root:` before the existing fields and places the whole secondmate home on that SSH host; it does not make ordinary workers remotely placeable.
[`remote-secondmates.md`](remote-secondmates.md) owns current remote setup, operation, and safety behavior.

Use `fm-home-seed.sh validate` to check the complete operational registry contract documented by the command itself.
The main first mate routes by reading those scopes with judgment; the project list is provisioning data, not exclusive ownership.

### Provision a local home

Use `fm-home-seed.sh <id> - {<project>...|--no-projects}` to lease a fresh local firstmate worktree for the secondmate home.
For remote provisioning, including supplied project origins, follow [Remote second mates](remote-secondmates.md#provision-a-route).

Use the deliberate `--no-projects` signal only for a firstmate-repo domain that needs no separate project clones.
It cannot be combined with a project list, and omitting both still fails loudly.

A project-less seed requires no existing project clones or `data/projects.md` entries in the home, so it refuses a populated-home conversion without changing that home.
A preexisting project-bearing charter is also refused until it is re-scaffolded with `--no-projects` or removed.

The lease is held under the secondmate id until explicit retirement or seed rollback returns it, so normal restarts do not free or recycle the home.
Teardown of a leased home fails closed if `treehouse return` cannot release the lease; plain-clone homes with no treehouse pool slot are removed directly.

### Project modes and backlog handoff

Secondmate routes cover `direct-PR` projects; `local-only` projects remain main-firstmate work.

After creating a secondmate, move existing main-backlog queued items that you have judged in-scope with `fm-backlog-handoff.sh <secondmate-id> <item-key>...`; it refuses In flight, Done, or non-secondmate homes, and its [script header](../bin/fm-backlog-handoff.sh) owns route-specific wake outcomes and retries.
Set `FM_SECONDMATE_CHARTER` to seed from inline charter text when no filled charter brief exists; set `FM_SECONDMATE_SCOPE` when the routing scope should differ from the charter text.

The seeded home's `data/charter.md` owns the standard secondmate lifecycle and escalation contract; the route file points to it through the existing `home:` field instead of adding another pointer.

### Identity markers and upgrades

Each seed writes an `.fm-secondmate-home` identity marker at the home root, alongside a durable `.fm-secondmate-parent` record of the home's route to its parent (see "Provision a route" in [`docs/remote-secondmates.md`](remote-secondmates.md)).
The tracked root `.gitignore` ignores both markers, so validation can read them without making a freshly seeded home appear dirty to porcelain-based safety checks.

This does not relax protection for any other untracked file.
An existing linked-worktree home that predates this rule advances through its marker-only state during its next bootstrap or spawn local sync, after which Git ignores the marker normally.

A local standalone-clone home cannot receive a primary-local commit through that no-fetch sync, so it receives the rule through `/updatefirstmate`'s origin refresh instead.

## Harness support

claude, codex, opencode, pi, pi-signed, grok, kimi, cursor, omp, dsh, and agy support crewmate and secondmate launches; gemini is verified for crewmate and scout launches only, and [README requirements](../README.md#requirements) own the set supported for the primary session.

### Harness restrictions and credentials

`fm-spawn.sh` refuses kimi on cmux and Orca at preflight, because answering Kimi's folder-trust dialog needs a verified viewport-only capture those backends lack; [its adapter reference](../.agents/skills/harness-adapters/references/harness/kimi.md#readiness-gated-start) owns the trust-dialog handling.
A cursor secondmate or primary runs the tracked project-scope `.cursor/hooks.json` in its own home and must be launched with `--trust`, or no project hook loads; [`docs/supervision-protocols/cursor.md`](supervision-protocols/cursor.md) owns its supervision protocol.

Cursor typed-submit confirmation is verified on tmux and Herdr only.
On Zellij, cmux, and Orca a typed-plane Cursor send (a harness-native invocation or an explicit backend target; ordinary text steers ride the durable inbox and exit 0 at enqueue) lands, but `fm-send` reports delivery unconfirmed and exits non-zero because their shared submit core does not consult the busy footer; [runtime backend verification](verification/runtime-backends.md#cursor-agent-cli) owns the evidence and transcript-state boundary.

muse is verified for crewmate and scout launches ONLY, and `fm-spawn.sh` refuses it for a secondmate, because muse ships no usable hook surface for a primary session's turn-end supervision; [`docs/verification/muse.md`](verification/muse.md) owns that evidence.
muse also needs a worker-reachable credential before spawning, and the portable fleet path is the `<config>/muse/auth.json` credential stored by `muse login`; [its adapter reference](../.agents/skills/harness-adapters/references/harness/muse.md#credential-preflight) owns when a `META_API_KEY` is accepted instead.

gemini is likewise refused for secondmates because it has no primary supervision protocol; [its adapter reference](../.agents/skills/harness-adapters/references/harness/gemini.md) owns the credential precondition, canonical-launch wiring, and raw-launch limitations.
rovo is likewise verified for crewmate and scout launches ONLY, refused for a secondmate for the same reason - no turn-end hook and no primary supervision protocol; [`docs/verification/rovo.md`](verification/rovo.md) owns the live launch, OAuth refresh, and pane-liveness evidence, while [Herdr's process-backed liveness contract](herdr-backend.md#stale-agent-registrations) owns current recovery classification.

An agy secondmate or primary runs the tracked project-scope `.agents/hooks.json` in its own home, and `bin/fm-spawn.sh` pre-registers a secondmate home in agy's workspace trust store through `bin/fm-agy-trust.sh`; [`docs/supervision-protocols/agy.md`](supervision-protocols/agy.md) owns its supervision protocol and [`docs/verification/agy.md`](verification/agy.md) owns the evidence.
Create the empty, home-local `config/agy-async` file to opt an agy primary or persistent secondmate home into the detached background rewaker (`bin/fm-agy-rewake.sh`) so the CLI returns to its idle composer between turns instead of holding the synchronous Stop-hook park.
The feature is off when `config/agy-async` is absent, is not inherited by secondmate homes, and removing the file returns the next cycle to the default synchronous Stop-hook park.

devin is verified for crewmate and scout launches only; a secondmate is refused because Devin has no verified primary supervision protocol.

Its private worker config disables Claude Code imports (including the captain's hooks) and, unless the home sets `config/keep-ai-trailers` (see "Commit attribution"), Devin commit attribution without editing user or project config; [`fm-devin-config.sh`](../bin/fm-devin-config.sh) owns these enforced settings and [Devin verification](verification/devin.md) owns the live evidence and observed model availability.

dsh uses the native primary plugin for launch-owned `dsh-tui` main and secondmate sessions and explicitly bound existing native Web conversations, keeping terminal worker launches separate; [the DSH protocol](supervision-protocols/dsh.md) owns primary activation, [its adapter reference](../.agents/skills/harness-adapters/references/harness/dsh.md) owns launch, model, detection, busy-state and composer contracts, and [runtime verification](verification/runtime-backends.md#deepseek-harness-dsh-tui) owns the evidence.

### Verification and primary supervision

New harnesses get verified through a supervised trial task before joining the set.
The verified adapter evidence - each harness's busy-state source, interrupt and exit behavior, skill-invocation syntax, and per-harness quirks - lives in the skill tree rooted at [`.agents/skills/harness-adapters/SKILL.md`](../.agents/skills/harness-adapters/SKILL.md).

The executable interrupt and exit mechanics live in [`bin/fm-control-lib.sh`](../bin/fm-control-lib.sh), and [`docs/agent-control.md`](agent-control.md) owns their lifecycle-control architecture.
Launch mechanics, including the verified command templates, live in [`bin/fm-spawn.sh`](../bin/fm-spawn.sh).
A Claude worker's launch brief is published as an operational record in the receiving home's state and delivered as a printable doorbell; if publication fails, the spawn reports the failure and launches nothing rather than sending a marker that Claude Code would strip.
Other harnesses retain the typed operational-marker launch path.

Pi-family launches adapt the regular-TUI safeguard to the installed CLI's capabilities; [`fm-spawn.sh --help`](../bin/fm-spawn.sh) owns the exact version-safe launch mechanics.
Enabled primary-session turn-end guard integrations are tracked as repo-level hook files and documented in [`docs/turnend-guard.md`](turnend-guard.md).

Kimi remains outside the primary turn-end guard integrations; [`docs/turnend-guard.md`](turnend-guard.md#compatibility-limits) owns its separate captain-approved crew wake hook.
Primary-session watcher wake protocols are rendered at session start by [`bin/fm-supervision-instructions.sh`](../bin/fm-supervision-instructions.sh) from [`docs/supervision-protocols/`](supervision-protocols/).

Claude uses [hook-owned tokenless re-arm cycles](watcher-continuity.md#claude-stop-hook), Cursor's stop hook parks on the watcher, Antigravity's Stop hook parks on it by default or hands it to the [opt-in rewaker](supervision-protocols/agy.md), Grok uses background-notify cycles, Codex uses bounded foreground checkpoints, Pi and pi-signed use the same two tracked primary extensions, omp uses two tracked supervision extensions under `.omp/extensions/` with a blocking `session_stop` turn-end hook, and OpenCode uses its TUI plugin.

### Choose the worker harness

`config/crew-harness` is a local, gitignored file containing one adapter name for crewmate and scout launches.
When pi-signed is selected, Firstmate preserves `FM_PI_HARNESS=pi-signed` and refuses the launch if the selected executable is unavailable rather than falling back to pi; [`fm-spawn.sh --help`](../bin/fm-spawn.sh) owns executable resolution and launch mechanics.

Plain Pi launches set `FM_PI_HARNESS=pi`, so a signed primary's environment cannot relabel a plain Pi worker.
When it is absent or contains `default`, crewmates mirror the firstmate's own harness.

DeepSeek work runs through `dsh-tui` (`harness: dsh`), not omp or another parallel adapter.
An implicit DeepSeek ship or scout launch selects dsh; an explicit contradictory adapter refuses before launch, and a dsh secondmate loads its native primary supervision plugin rather than retain omp.
The [dsh adapter reference](../.agents/skills/harness-adapters/references/harness/dsh.md#routing) owns model/provider matching and admission.

### Choose the secondmate harness

`config/secondmate-harness` is a separate local, gitignored file containing the adapter the primary uses to launch secondmate agents, optionally followed by model and effort tokens on the same line.
The first non-empty, non-comment line is parsed as `<harness> [<model>] [<effort>]`.

A bare `<harness>` preserves the previous behavior: harness only, with no model or effort launch flag.
When the harness token is absent or `default`, secondmate launch falls back through `config/crew-harness` and then the primary's own harness, and no model or effort is read from that file.

`fm-harness.sh secondmate-model` and `fm-harness.sh secondmate-effort` expose only the optional tokens from `config/secondmate-harness`; `config/crew-harness` remains a bare adapter-name file.
Changing this pin affects the next secondmate spawn or control-plane relaunch; the relaunch profile rules are owned by [`docs/agent-control.md`](agent-control.md#transactional-relaunch).

### Per-launch overrides and inherited defaults

An explicit harness argument to `fm-spawn.sh` still overrides either config file for that spawn only.
An explicit `--model` or `--effort` overrides the matching token from `config/secondmate-harness`; for a local route, an explicit harness or raw launch command starts with clean model and effort defaults unless those flags are also passed.

Remote secondmate routes accept verified harness adapters only and reject raw launch commands.
When `config/crew-dispatch.json` exists, crewmate and scout spawns require an explicit resolved harness instead of automatically falling back to `config/crew-harness`.
Such a spawn also refuses until `bin/fm-dispatch-resolve.sh data/<id>/brief.md` has written that task's record, `data/<id>/dispatch-resolution.json`.
Both paths are under `FM_DATA_OVERRIDE` instead of `data/` when it is set.
When the record is `clear`, the spawn must match its harness, and its model and effort where the record sets them, with no raw launch command, unless `--dispatch-override <reason>` records a task override in `state/<id>.meta` as `dispatch_override=<reason>`.
The comparison uses the flags as passed, before model-index normalization or a declared stand-in switch, so the resolver's `profile:` line passed verbatim always matches.
A model or effort the record leaves empty is not bound, so the documented effort fallback still applies.
When the record is `ambiguous`, `escalate`, `error`, or `off`, the explicit flags from the manual intake are enough.
An `fm-spawn.sh --relaunch` skips this check.

The inherited-local-material contract is owned by [`secondmate-provisioning`](../.agents/skills/secondmate-provisioning/SKILL.md); its harness-relevant consequence is that a secondmate's own crewmates use the primary's dispatch profiles and static harness value.
Those inherited values are defaults and rules only; explicit runtimes remain subject to the [session launch policy](#session-launch-policy-configsession-launch-policy) when enabled.

`config/secondmate-harness` is not inherited because secondmates do not launch secondmates.

### Session launch policy (config/session-launch-policy)

The optional local, gitignored `config/session-launch-policy` contains exactly `omp-or-tc`, with an optional single trailing newline.
The shared template leaves this restriction off by default: absence preserves existing launch behavior, including standalone Codex launches.
Enabling it in each captain home is the operator's responsibility.
An unreadable or malformed present file refuses new worker and secondmate sessions instead of disabling the restriction.
The setting is inherited through the existing local and remote secondmate configuration contract; an enabled parent requires a valid enabled child policy after local launch convergence.
Local admission and live inheritance also require the child's policy parser/configuration dependency and spawn, control, automatic-recovery, and remote-replacement owners to match the authoritative launching code's bytes.
The remote inheritance receiver verifies destination-home owners against its separate authoritative code root before reporting a policy put as pushed or unchanged; equal policy bytes do not bypass verification.
This conservative tooling-capability check does not invoke child scripts or rewrite the child checkout: missing, outdated, unreadable, or locally changed policy owners refuse, even when inheritance is skipped and the child already has a valid policy.
An enabled child policy retained by a guarded removal also requires verified tooling and admission of the resolved replacement runtime at fresh/direct launch and manual/automatic recovery, even when the primary policy is absent.
An unsupported policy reports an error rather than usable convergence.
Its copied configuration may remain in place, while unrelated inheritance remains best-effort and successful policy removal clears the restriction without requiring compatible owners.
Dirty edits outside those owners, wrong-branch homes, and preserved divergence remain supported when their policy tooling matches; restore the named owner from the primary while preserving unrelated work before retrying a refusal.
Local recovery converges this setting, verifies the tooling, and checks the resolved replacement against the effective child policy before stopping the old endpoint or consuming a recovery attempt.
Automatic secondmate recovery resolves the home from metadata `home`, then `worktree`, then the registered `home:` in `data/secondmates.md`; convergence and refusal fingerprinting use that same home.

For worker and secondmate launches, this opt-in permits supported native adapters, not provider-name matches.
The canonical `omp` adapter remains admitted for non-DeepSeek work, and the canonical `dsh` adapter is admitted for DeepSeek work; the verified native `tc run` launcher remains a prerequisite not yet implemented in this code root.
A TeamClaude proxy wrapper that starts `claude` directly does not satisfy the literal `tc run` requirement and must not be treated as an allowed fallback.
Opaque raw shell launch commands are refused, even when their first word is `omp`, because their eventual session executable cannot be established from that word.
The `openai-codex` provider inside omp remains allowed; the restriction excludes the standalone Codex CLI, not its models or provider.

Fresh ship, scout, batch, and secondmate spawns check the selected runtime against the initiating home's policy before launch resources or remote inheritance change.
Manual recovery checks the resolved replacement before checkpointing or stopping the old agent.
Automatic ship and scout session-end recovery admits the recorded runtime before consuming an attempt or marking the generation handled, and retains the control-plane recheck before replacement.
Policy repair is reconsidered immediately on the next eligible tick, permitting recovery of the same generation without a refusal-induced cooldown.
Remote secondmate replacement checks the initiating home's policy before transport and the destination home's policy before stopping the old agent.
Automatic secondmate recovery and host-local remote launch check the selected replacement before removing an existing endpoint; a refused automatic recovery records no attempt.
Automatic session-end and secondmate recovery notify once per task or secondmate generation and refusal fingerprint, derived from the raw policy-source contents and admission diagnostic.
Acknowledging the queued notification does not make an unchanged refusal recur, and toggling the policy away and back does not re-notify an already-seen fingerprint within that generation.
This notification deduplication does not skip policy admission checks: repairs remain immediately eligible for reconsideration, while recovery-attempt and handled-generation accounting remain untouched by a refusal.
Automatic refusal receipts publish the complete generation and notified-fingerprint set atomically under the notification queue lock, using only transient staging and no additional durable marker files.
A disallowed recorded ship or scout runtime is refused rather than silently reusing it or translating its model onto omp.
Select an explicit allowed dispatch profile and use the replacement flags documented by [`fm-control.sh --help`](../bin/fm-control.sh); the refusal also prints that supported recovery path.
Already-running agents, unpublished work, durable task records, and validation custody are not migrated or discarded by enabling this setting.

[`bin/fm-session-launch-policy-lib.sh`](../bin/fm-session-launch-policy-lib.sh) owns the shared launch check, exercised through executable entrypoints in [`tests/fm-session-launch-policy.test.sh`](../tests/fm-session-launch-policy.test.sh).
This setting governs Firstmate-owned worker and secondmate launches only, not supervision-host engine sessions, separately configured validation tools, or the operator's own primary session.
The Pi supervision branch is an in-process part of the exempt operator primary session, not a Firstmate-invoked worker, and is also exempt.

### OMP fallback approvals (config/omp-approved-fallback-chains)

The optional captain-private, gitignored `config/omp-approved-fallback-chains` records deliberately approved paid fallback chains for the read-only diagnostic shared by [`fm-bootstrap.sh`](../bin/fm-bootstrap.sh) (`OMP_API_BILLING`) and [`fm-remote-doctor.sh`](../bin/fm-remote-doctor.sh) (`omp-api-billing`).
[`fm-api-key-guard-lib.sh`](../bin/fm-api-key-guard-lib.sh) is their shared reader; it never edits this file or omp configuration, invokes omp, or calls a provider.

The file is read from `FM_CONFIG_OVERRIDE` when set, otherwise the operational home's `config/` directory under the [home resolution rules](#fm_home).
When that file is absent, the reader falls back to the same file in the code root's `config/` directory (`FM_ROOT_OVERRIDE`, otherwise the checkout that holds the running script).
A first-time remote home seed runs its readiness check before the home exists, so the remote code root's `config/` is the only place a record can already be.
One record there covers the host account, which matches omp's one global configuration per account.
A home's own file wins whenever it exists, even when it is empty or malformed; the two files are never merged.

Each nonblank, noncomment line records one approved `retry.fallbackChains` entry: the entry's key followed by its targets in order, separated by spaces or tabs.
One line approves exactly one entry; a chain that omp stores as several entries needs one line per entry.
Each route must begin with lowercase `openai-codex/` or `openrouter/`, followed by an ASCII alphanumeric character and then only ASCII alphanumerics, `.`, `_`, `:`, `/`, or `-`; wildcards and comma-separated patterns are not approvals.
Blank lines and lines whose first nonwhitespace character is `#` are allowed, and a `#` line is the place for the approval date and source; inline comments are not.

The approved chain Sol, then mimo, then haiku is stored by omp as two entries:

```yaml
retry:
  fallbackChains:
    openai-codex/gpt-6.1-sol:
      - openrouter/xiaomi/mimo-v2.6-pro
    openrouter/xiaomi/mimo-v2.6-pro:
      - openrouter/anthropic/claude-haiku-5.5
```

It is recorded as two lines, one per entry:

```text
# 2026-10-20 captain approval: paid OpenRouter fallbacks behind the GPT subscription route
openai-codex/gpt-6.1-sol openrouter/xiaomi/mimo-v2.6-pro
openrouter/xiaomi/mimo-v2.6-pro openrouter/anthropic/claude-haiku-5.5
```

The `openrouter/*` key and targets of a `retry.fallbackChains` entry are exempt only when the entry's key followed by its targets equals one recorded line exactly: same routes, same order, same case, no selector padding, no added or removed target.
A line never approves part of an entry or a combination of entries, so an entry that merges the two above into one key with two targets is a different entry and stays flagged until it has its own line.
The same route in another entry, in `modelRoles`, or in any changed form of a recorded entry stays flagged.
All `openai/*` references, OpenRouter's `openai/` model namespace, and OpenRouter model path segments beginning with `gpt` (case-insensitive) remain flagged even inside a recorded entry.
`openai-codex/*` already uses the subscription route and needs no billing exception; it appears in a record line only to name the entry's key.
A missing approval file grants no exceptions, and an approval file is read only when the active global omp `config.yml` exists; with no omp configuration the diagnostic stays silent whatever the approval file holds.
An unreadable or nonregular file reports a configuration problem, and a malformed line reports its line number without its contents; either invalidates all exceptions from that file while unapproved API references are still reported.
These approvals do not relax explicit worker-launch or relaunch billing-route admission.

[`tests/fm-api-key-guard-lib.test.sh`](../tests/fm-api-key-guard-lib.test.sh), [`tests/fm-bootstrap.test.sh`](../tests/fm-bootstrap.test.sh), and [`tests/fm-remote-doctor.test.sh`](../tests/fm-remote-doctor.test.sh) exercise the approval boundary and its two diagnostic consumers.

### Installed hooks and launch details

For grok, `fm-spawn.sh` installs one firstmate-owned global turn-end hook under `$GROK_HOME/hooks/`, or `~/.grok/hooks/` when `GROK_HOME` is unset, and drops a per-task `.fm-grok-turnend` pointer in the worktree, with teardown removing the task token and pointer.
For Kimi crews, `fm-spawn.sh` runs `fm-kimi-turnend-hook.sh install`, drops a per-task `.fm-kimi-turnend` pointer in the worktree, and records the matching private registry token for teardown.

Kimi continues to use the captain's normal Kimi home, including the existing config, skills, and memory; Firstmate does not create an isolated Kimi home.
The Kimi installer requires an existing regular non-symlink `~/.kimi-code/config.toml`, `python3` with `tomllib`, and `jq`; it validates but never serializes the captain's TOML and refuses before writing when the config is missing, malformed, or surprising or when either tool requirement is unavailable.

Its `remove` action excises only the marker-delimited Firstmate region and removes Firstmate's hook files.
For Pi and pi-signed secondmate launches, `fm-spawn.sh` starts the selected executable with `-e` pointed at the secondmate home's own tracked `.pi/extensions/fm-primary-pi-watch.ts` and `.pi/extensions/fm-primary-turnend-guard.ts`, both already present from the secondmate home's git worktree, plus the parent home's `state/<id>.pi-ext.ts` busy extension.
Pi-family secondmates can start unattended in Firstmate-seeded homes without accepting project trust manually; [`fm-spawn.sh --help`](../bin/fm-spawn.sh) owns the capability requirement, session-only approval scope, and older-version fallback, with [regression evidence](verification/runtime-backends.md#pi-seeded-secondmate-project-trust).

For omp session posture, worker-only memory scope, disabled worker title generation, ordinary-worker smol and tiny helper roles (skill-description compression among them) on the worker's own model, direct-only native Jev credentials, the per-worker `--omp-no-helpers` switch, safe secondmate extension loading, and shared Default-role validation (including remedies and evidence limits), see the authoritative [`fm-spawn.sh --help`](../bin/fm-spawn.sh) contract.
For omp billing-route admission and the GPT subscription selector, see [`fm-spawn.sh --help`](../bin/fm-spawn.sh), with [relaunch preflight](agent-control.md#transactional-relaunch) and the [billing-route regression map](verification/runtime-backends.md#billing-route-configuration-inspection).
For read-only omp billing-route configuration diagnostics and recorded exceptions, see [OMP fallback approvals](#omp-fallback-approvals-configomp-approved-fallback-chains).
[Native direct-route and no-helper verification](verification/runtime-backends.md#omp-direct-judge-and-primary-model-only-workers) records the real-runtime fake-key probes, unavailable-provider boundary, interactive speech check and evidence limits.

For a Claude secondmate, `fm-spawn.sh` writes the busy hooks into the parent home's `state/<id>.claude-settings.json` and passes that file as Claude Code's one `--settings` value.
The same file carries what every other Claude launch puts in its inline `--settings` JSON: `feedbackDrafts`, the attribution policy unless `config/keep-ai-trailers` is present, and the ancestor-home memory exclusions owned by [`bin/fm-claude-memory-lib.sh`](../bin/fm-claude-memory-lib.sh).
Claude Code applies `--settings` for that session and does not write the file into the mate home.
A key the file sets overrides the same key in user, project, and local settings.
A key it omits keeps the file-based value, so a `.claude/settings.local.json` already in the home is left untouched.
Hook entries merge across settings files rather than replacing each other, so the home's tracked Stop guard still runs beside these hooks.
The CLI reference documents the one file-or-JSON flag, the settings page documents session precedence, and the hooks page documents the hooks merge: <https://code.claude.com/docs/en/cli-reference>, <https://code.claude.com/docs/en/settings>, <https://code.claude.com/docs/en/hooks>.
[`fm-spawn.sh`](../bin/fm-spawn.sh) owns the file and the flag.

## Claude permission mode (config/claude-permission-mode)

The optional local, gitignored `config/claude-permission-mode` selects the permission flag for every Claude worker launch: crewmates, scouts, Claude secondmates, and control-plane relaunches.

### Accepted values and refusals

The token is the file's whitespace-trimmed content.

| Token | Launch permission flag |
| --- | --- |
| `bypass` | `claude --dangerously-skip-permissions` |
| `auto` | `--permission-mode auto` |

An absent file defaults to bypass, so an unconfigured home launches with the bypass permission flag.
Auto is Claude Code's classifier-reviewed permission mode, for a captain who refuses to run workers in bypass mode.
Only the permission flag changes between the two modes.
The environment prefix, session settings, model, effort flags, and the task-channel `--add-dir` grant below stay the same in both.

Every Claude launch, in both modes, also passes `--add-dir` for exactly this task's Firstmate channel directories, resolved to real paths: a secondmate gets the parent home's `state/<id>.inbox` it reads its steers from; a ship or scout worker gets this home's `state/operational-inbox` (its launch record), `state/<id>.inbox` (its steers), `data/<id>` (its brief and report), and the code root's `.agents/skills`.
The grant exists because Claude Code path-checks the Read/Glob/Grep file tools against cwd plus `--add-dir`, and since 2.1.257 the first outside read in `auto` mode parks the pane on a one-time interactive question, while a "Block" answer there writes `permissions.blockReadsOutsideWorkingDirectories` into user settings and then refuses the same reads under bypass too.
It never covers the whole `state/` or anything wider.

Any other value or an unreadable file refuses every spawn from that home, whichever harness it would launch.
This happens before any endpoint, worktree, or task record exists.
The diagnostic names the accepted values; Firstmate never falls back to a permission posture the captain did not choose.

### When changes apply and inheritance

`bin/fm-spawn.sh` reads the file on every spawn and relaunch, so a change takes effect at the next launch without a restart.
The file is a captain-wide safety preference, so it is inherited into secondmate homes under the [`secondmate-provisioning`](../.agents/skills/secondmate-provisioning/SKILL.md) inherited-local-material contract; a secondmate's own Claude crewmates then launch on the same posture.

The [Claude adapter reference](../.agents/skills/harness-adapters/references/harness/claude.md) records the permission-mode observations and the distinct startup dialogs.

## Claude launcher (config/claude-launcher)

The optional local, gitignored `config/claude-launcher` routes every Claude worker launch through the local TeamClaude proxy: crewmates, scouts, Claude secondmates, and every relaunch, including `fm-control` relaunch, the session-end auto-relaunch, and secondmate restart, on every runtime backend.
Its one accepted token is `teamclaude`, which starts Claude through [`bin/fm-teamclaude-launch.sh`](../bin/fm-teamclaude-launch.sh).
An absent file launches the bare `claude` command.
Any other value, or an unreadable file, refuses the launch before any worker, copy, or record exists.

With `teamclaude`, the spawn first runs the launcher's `--check`, which refuses the launch when TeamClaude is not installed, is ambiguous, or its proxy does not answer `teamclaude status`.
`fm-control` relaunch runs the same check before it stops the running agent, so a stopped proxy leaves that agent running.
In the worker's pane, the launcher applies the client environment `teamclaude env` exports and then replaces itself with `claude`.
That export must set `HTTPS_PROXY`, and TeamClaude also exports `NODE_EXTRA_CA_CERTS` so Claude trusts the proxy's certificate authority.
The proxy therefore reaches Claude on tmux and Herdr alike, without depending on a shell alias in the pane.
The launcher refuses again in the pane, rather than start Claude unproxied, if TeamClaude is missing there, the proxy stopped, or the export sets no `HTTPS_PROXY`.
Each host resolves its own TeamClaude executable from `PATH`, or from exactly one Node-version installation beneath `~/.nvm/versions/node/`, whose `node` the launcher puts on `PATH` for TeamClaude.
TeamClaude reads `TEAMCLAUDE_CONFIG` first, otherwise `$XDG_CONFIG_HOME/teamclaude.json`, then `~/.config/teamclaude.json`.
Firstmate requires any nonempty override to be an absolute path.
The launch hands both overrides' presence and values to the launcher's own `teamclaude` calls only, replacing any stale pane selectors so TeamClaude reads the configuration the spawn checked; Claude and the rest of the worker get only the [launch environment](#worker-launch-environment-configlaunch-env-allowlist), which does not keep `TEAMCLAUDE_CONFIG` by default.
No TeamClaude credential, account name, or quota state enters Firstmate configuration.
The [Claude API key guard](#claude-api-key-guard) applies unchanged.
A raw launch command admitted by the [session launch policy](#session-launch-policy-configsession-launch-policy) whose harness resolves to `claude` passes the same check and runs through the launcher's `--exec`, so it receives the same proxy environment; ancestor-memory settings enforcement is owned by [`bin/fm-claude-memory-lib.sh`](../bin/fm-claude-memory-lib.sh), not bypassed by raw commands.
That raw command then runs under `/bin/sh`, not the pane's own shell, so it must be POSIX sh compatible.
The file is inherited into secondmate homes under the [`secondmate-provisioning`](../.agents/skills/secondmate-provisioning/SKILL.md) inherited-local-material contract.
`tests/fm-teamclaude-launch-live-e2e.test.sh` checks the launcher against the installed TeamClaude CLI and running proxy.

## Worker tool exclusions (config/crew-exclude-tools)

The optional local, gitignored `config/crew-exclude-tools` hides named tools from this home's ship and scout workers, for example to keep an MCP server's write tools out of reach while its read tools stay available.
The contract is runtime-neutral: a runtime must support hiding the listed tool names or refuse the launch, and a non-empty list is never silently ignored.
With no file, or a file with no entries, every launch on every runtime is unchanged.

Create the file with one tool name per line, such as `mcp__<server>__<tool>` for an MCP tool.
Blank lines and lines beginning with `#` are allowed, and surrounding whitespace on a line is trimmed; a trailing comment on an entry line is not allowed.
The file is read from this home's own configuration directory on every launch, so a change reaches the next worker or relaunch without a restart.
It is not in the inherited configuration set, so no other home, including a secondmate home, receives it; create the file in each home that wants it.
It does not apply to a secondmate's own agent, which neither reads nor refuses on it.

### Runtime support

| Runtime | With a non-empty list |
| --- | --- |
| `pi`, `pi-signed` | Hides listed tool names, MCP tools included, on every ship and scout spawn and relaunch. |
| Every other runtime, and a raw launch command | The launch refuses with an error naming `config/crew-exclude-tools`, because that runtime has no verified way to hide tools. |

A relaunch validates the list and the replacement runtime's support before stopping the running worker, so an exclusion-list refusal preserves the running agent.

### Validation

An entry may use only `A-Z`, `a-z`, `0-9`, `_`, `.`, and `-`.
An entry with any other character, including internal whitespace, a comma, or a `*`, refuses the launch and names the offending entry.
An unreadable or nonregular file, or a path inspection error, also refuses and names the configuration file.
For a new worker, these checks run before its endpoint, local copy, or task record is created; Firstmate never launches with a partial list.
Only exact tool names are accepted, not wildcard patterns.
Firstmate checks syntax and runtime support before launch but never runs `pi mcp list` or otherwise connects to servers to validate names.
When its first agent run starts, after Pi's startup tool-loading boundary, the worker extension compares the launch's exclusion list with its own loaded-tool registry and appends a timestamped warning note to `state/<task-id>.status` naming the configuration file and every unmatched entry for the supervisor.
The check runs before worker actions so it cannot supersede a terminal status emitted during the turn.
An unmatched entry is reported as **unverified**, not valid: Pi versions that omit excluded tools from the registry cannot distinguish a correct exclusion from a typo, and a server that has not connected cannot verify its tools either.
Names present in the registry produce no report; unknown or unverified names do not refuse the launch.
Each relaunch installs a fresh worker extension with the home's current list, so the replacement performs the same check.

[`bin/fm-exclude-tools-lib.sh`](../bin/fm-exclude-tools-lib.sh) implements parsing and pre-launch validation for this contract; [`bin/fm-spawn.sh`](../bin/fm-spawn.sh)'s header owns the launch-flag mechanics.

## Worker account pin (config/claude-account, config/pi-account)

A home that mixes accounts for one runner, such as a work login and a personal one, can pin the account its own Claude and Pi workers launch on.
The pin is opt-in: with neither file, every launch is unchanged, and Claude workers keep receiving firstmate's own `CLAUDE_CONFIG_DIR` when it is set.

Both files are local and gitignored.

| Runner | File | Variable the launch receives | `ordinary` means |
| --- | --- | --- | --- |
| `claude` | `config/claude-account` | `CLAUDE_CONFIG_DIR` | the variable unset, so Claude uses its default login |
| `pi`, `pi-signed` | `config/pi-account` | `PI_CODING_AGENT_DIR` | `~/.pi/agent` |

### File format and provider selection

`config/claude-account` holds one line: `ordinary`, or the absolute path of an existing Claude config directory.
`config/pi-account` holds that same root on line 1 and, on line 2, the providers this home may spend, separated by spaces, for example `openai-codex anthropic`.

A final newline is optional; any other line, a relative path, or a control character such as a CR refuses.
For Claude, `ordinary` unsets `CLAUDE_CONFIG_DIR` rather than pointing it at `~/.claude`, because Claude reads `$CLAUDE_CONFIG_DIR/.claude.json` and keys its macOS Keychain entry to any directory that is set ([authentication, "Credential management"](https://code.claude.com/docs/en/authentication#credential-management)).

A Pi root can hold several provider logins at once, so the root alone does not say which account a launch spends.
A pinned Pi launch therefore needs a resolved `<provider>/<id>` model under the [fleet model-index contract](#fleet-model-index-configmodel-indexjson), and Firstmate also passes `--provider <that provider>` so Pi cannot resolve the model under another signed-in provider.

An unqualified resolved model, an undeclared provider, or a raw Pi launch command, which cannot receive that flag, refuses; Firstmate never guesses a provider.

### Launch scope and sign-in checks

When a file is present, every launch of that runner from this home uses it: ships, scouts, local secondmate agents, raw Claude launch commands, and relaunches.
A raw Claude launch command refuses if its leading assignments set `CLAUDE_CONFIG_DIR` or a credential that a pinned launch unsets, such as `ANTHROPIC_API_KEY`.
The assignment would override the pin.
The refusal names the variable; remove that assignment from the raw command, or change or remove `config/claude-account`.

Before any worker endpoint, local copy, or task record exists, and before a relaunch stops the running worker, Firstmate asks the runner itself whether the pinned account is signed in: `claude auth status` for Claude, and `pi auth check --provider <provider> --json --no-refresh` for Pi, falling back to `pi --list-models <provider>` for a provider an extension registers.
The check runs with only `HOME`, `PATH`, `TMPDIR`, `USER`, `LOGNAME`, and the pinned root in its environment, so a credential variable in firstmate's own environment cannot answer for an empty root.

A pinned Claude launch also unsets the environment credentials Claude ranks above a stored login, such as `ANTHROPIC_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN`, and the Bedrock and Vertex switches ([authentication precedence](https://code.claude.com/docs/en/authentication#authentication-precedence)).
Pi ranks a root's stored logins above environment variables, so a pinned Pi launch unsets nothing.

A home that authenticates Claude through environment credentials on purpose should leave the pin absent, keep `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN` through the [Claude API key guard](#claude-api-key-guard) opt-in, and list any other credential, such as `CLAUDE_CODE_OAUTH_TOKEN`, in the [launch environment allowlist](#worker-launch-environment-configlaunch-env-allowlist).

### Failures, reporting, and inheritance

A malformed file, a root that is not a readable directory, or a signed-out account refuses the launch and names the file to fix; Firstmate never falls back to the ambient account and never changes a global login or copies a credential.
The spawn prints the pin as `account=` (plus `account_provider=` for Pi) and records the same fields in the task record, so the session-start digest shows which account each worker launched on.

Pins are not inherited into secondmate homes: a local secondmate agent launches on the launching home's pin, while the secondmate's own workers read the secondmate home's files.
A remote secondmate is launched on its host from its own home's configuration, so create the file in that remote home.

[`bin/fm-worker-account-lib.sh`](../bin/fm-worker-account-lib.sh) owns parsing, the sign-in check, and the full list of credentials a Claude launch unsets; [runtime backend verification](verification/runtime-backends.md#worker-account-pin-sign-in-check) records the check against the real runners.

## Lavish server address (config/lavish-axi-host)

The optional local, gitignored `config/lavish-axi-host` contains one non-empty address without whitespace for the per-machine Lavish server.
`fm-spawn.sh` exports that address into every new worker and relaunch for opening boards, and the file is inherited into secondmate homes through the primary-authoritative configuration contract.

Once a board exists, the process-event adapter derives the polling address from that board's own saved Lavish session instead; its header owns the lookup contract.
When the file is absent, worker launches do not add a board address; a `LAVISH_AXI_HOST` the pane sets still reaches the worker through the [launch environment](#worker-launch-environment-configlaunch-env-allowlist)'s operational floor.

Malformed or unreadable values refuse the launch before the worker starts.
The address selects the existing shared server; it does not authorize starting or stopping the server, and the Lavish startup crash remains a vendor-tool concern.

## Task Definition of Done (ship and scout briefs)

Every ship and scout brief that `bin/fm-brief.sh` scaffolds ends its delivery contract with a `## Definition Of Done (task)` section that names the task's acceptance contract on one unfenced `contract=<absolute path>` line.
The scaffold writes a template at `data/<task-id>/contract.md` unless a contract is already there.
The contract is written and reviewed with the `define-done-and-grading` skill, whose own checker stays the author's tool; Firstmate never copies or calls it, and never writes acceptance criteria into the brief.
A fresh `bin/fm-spawn.sh` of a ship or scout reads exactly three facts from the contract and refuses it, as guard `spawn-brief-contract`, naming the missing fact: every top-level criterion bullet under `## Definition Of Done` has an ID and a tier (only labelled `- Label: ...` framing bullets before the first card are exempt), no criterion ID repeats, and `## Contract Review` records an Exit line that is not `pending`.
It also refuses a brief whose section names no contract, names two different ones, or names a relative path, and a contract that is missing, unreadable, empty, or holds no criterion.
A `contract=` line in a fenced example or anywhere else in the brief is ignored.
`bin/fm-dod-lib.sh` owns the section, the template, and that parser; a format change in the skill breaks the parser's tests, which is the intended signal.
An accepted fresh spawn pins the contract in `state/<task-id>.meta` as `contract=<path>@<sha256>`, which a relaunch keeps; a relaunch re-checks only the Task bodies.
Secondmate charters carry no such section and are never checked.
The supervision sweep reads the contract as the completion criteria and reports a missing contract instead of inventing criteria.
A brief that assigns an independent review names what is reviewed and the absolute path where its criteria are recorded; `crew-brief-authoring` owns writing one.
`bin/fm-brief.sh --review-of <task-id>` on a scout brief writes that line with the absolute path of the named task's brief, and `--review-of none` writes `Reviewed task record: none` for work that has no task record; the scaffold refuses a task id whose brief is missing or empty, and a ship or secondmate brief refuses the flag because a review delivers a report, not a PR or a charter.
A fresh spawn refuses a brief whose `Reviewed task record:` line is not an absolute path or `none`, disagrees with a second such line, or names a missing, unreadable, or empty file, as guard `spawn-brief-review-record`; a review brief written without the line is not checked.
These are objective shape checks only: they never claim the criteria are semantically adequate.
The scaffold's nested `### Out of scope` list is authored under `## Firstmate spec`, and the contract template's scope line points at it as the task's stated boundary.
The fresh ship/scout concrete-ask refusal is a mechanical minimum owned by the `bin/fm-spawn.sh` header, not a semantic judgment or a recheck of existing work.

## Home brief include (config/brief-include.md)

The optional local, gitignored `config/brief-include.md` adds standing worker instructions to every ship and scout brief.
This keeps private brief content out of tracked files.
When the file exists, `bin/fm-brief.sh` appends its text verbatim as the scaffold's last section, `# Home brief additions`, which defers to every other section of the brief, including the ship contract a later scout promotion appends below it.

An absent or blank file changes nothing, while a present path that is not a readable regular file, or text carrying its own `Delivery contract: mode=` line, stops the scaffold before anything is written.
The text is static and never executed or expanded; secondmate charters never take it, and the file is local to each home rather than part of secondmate inherited configuration.

`bin/fm-brief.sh`'s header owns the placement rule and its safety argument.

## Home branch prompt include (config/branch-prompt-include.md)

The optional local, gitignored `config/branch-prompt-include.md` adds standing home rules to the supervision branch's system prompt, the way `config/brief-include.md` extends worker briefs.
The branch's headless engine loads none of the home's own hooks, `CLAUDE.md`, skills, or plugins, so this file is how a home gives the branch a home-specific rule.
When the file exists, `bin/fm-branch-prompt.sh` appends its text verbatim as the prompt's last section, `# Home prompt additions`, which defers to every other section of the prompt.

An absent or blank file leaves the prompt byte-identical, while a present path that is not a readable regular file stops the generator before it emits anything, so the branch does not start.
The text is static and never executed or expanded, and an edit takes effect when the branch next builds its prompt for a new conversation.

`bin/fm-branch-prompt.sh`'s header owns the placement rule and how it keeps the prompt cache stable.

## Worker launch environment (config/launch-env-allowlist)

Every newly launched worker, scout, and secondmate, including relaunches, starts from a clean environment rather than the pane's ambient one, so an operator credential exported in the pane does not reach the worker's tools.
With no `config/launch-env-allowlist` file, the launch keeps the operational floor, non-secret plumbing (`SSH_AUTH_SOCK`, `SSH_ASKPASS`, `GIT_SSH_COMMAND`, `GIT_CONFIG_GLOBAL`, `NM_HOME`, the `XDG_*` base directories, the proxy names `HTTP_PROXY`, `HTTPS_PROXY`, `NO_PROXY` and their lowercase forms, the certificate paths `SSL_CERT_FILE`, `SSL_CERT_DIR`, `NODE_EXTRA_CA_CERTS`, `REQUESTS_CA_BUNDLE`, `CLAUDE_CODE_ENABLE_FUNCTION_HOOKS`, and the pane's numbered `GIT_CONFIG_*` entries), the non-secret toolchain home paths (`JAVA_HOME`, `GOROOT`, `GOPATH`, `CARGO_HOME`, `RUSTUP_HOME`, `PNPM_HOME`, `BUN_INSTALL`, `NVM_DIR`) and the selected harness's non-secret store selectors.
Each retained name is passed only when the pane sets it.
The launch uses `/usr/bin/env -i` with names-only retained entries, so unlisted readonly exports and non-identifier environment names are absent from the new process.
The default starts the pane's own shell without user startup loading (`zsh -f`, or noninteractive Bash/sh without BASH_ENV/ENV), preserving its raw-command syntax.
[`bin/fm-worker-env.py`](../bin/fm-worker-env.py) owns the `HARNESS_ROUTES` store selectors, the `TOOLCHAIN` home paths and the `WORK` plumbing, including the non-secret `DISABLE_AUTOUPDATER` and `TRACEPARENT` carriers.
[`bin/fm-worker-account-lib.sh`](../bin/fm-worker-account-lib.sh) owns Claude's provider selectors (`FM_WORKER_ACCOUNT_CLAUDE_SELECTORS`) and their non-secret companions (`FM_WORKER_ACCOUNT_CLAUDE_COMPANIONS`: `AWS_PROFILE`, `AWS_REGION`, `AWS_DEFAULT_REGION`, `CLOUD_ML_REGION`, `ANTHROPIC_VERTEX_PROJECT_ID`, `ANTHROPIC_FOUNDRY_RESOURCE`, `ANTHROPIC_BASE_URL`).
Claude keeps `ANTHROPIC_API_KEY` and `ANTHROPIC_AUTH_TOKEN` only with `--allow-api-key`; without it the default launch drops both, and the [Claude API key guard](#claude-api-key-guard) refuses only an allowlist that lists one.

DSH keeps the one credential its launch patch names, `DEEPSEEK_API_KEY` (`bin/fm-dsh.py api-key-env` owns the name).
That key reaches the dsh-tui process, so it is a retained credential, not an isolated one.
The installed DSH subprocess owner removes `KEY`, `PASSWORD`, `SECRET` and `TOKEN` names, this one included, from the base environment of the commands it starts, but an explicit per-command environment can restore an entry, and no live DSH tool run has proved this yet.

The default keeps no other secret-valued name, so these routes that used to inherit from the pane stop working until you act: `GH_TOKEN` and `GITHUB_TOKEN`; AWS secret keys such as `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN`; `CLAUDE_CODE_OAUTH_TOKEN`; and provider API keys such as `GEMINI_API_KEY`, `META_API_KEY`, `OPENAI_API_KEY` and `OPENROUTER_API_KEY`.
Other names outside the default set stop reaching the worker the same way.
That includes `VIRTUAL_ENV`, `PYTHONPATH` and `NODE_OPTIONS`, which the default deliberately omits because they are pane-specific or can inject code.
A Git identity set only in `GIT_AUTHOR_*` or `GIT_COMMITTER_*` pane variables stops reaching the worker too; set it in Git config, which the kept `HOME`, `XDG_CONFIG_HOME` and `GIT_CONFIG_GLOBAL` still locate.
A raw launch command runs inside this boundary, so a pane variable it expands is empty unless it is kept.
The remedy is the optional local, gitignored `config/launch-env-allowlist`.
That file **replaces the whole default set** with exactly the floor and its listed names, so it must list the full set the launch needs, including any plumbing and selectors above; listing only `GH_TOKEN` also drops `SSH_AUTH_SOCK`.
A credential kept this way still reaches that harness's tools; only the harness's own child-environment policy, where one exists, removes it there.

Do not assume every worker inherits the invoking Firstmate process's current environment.
The file is inherited into secondmate homes through the [primary-authoritative configuration contract](../.agents/skills/secondmate-provisioning/SKILL.md).

Changes apply to subsequent launches; existing processes keep their environment.

### Allowlist format

Create the file with one environment variable **name** per line, never credential values, assignments, wildcards, or shell commands.
Blank lines and lines beginning with `#` are allowed.

Invalid names, an unreadable or nonregular file, or a path inspection error (including an inaccessible configuration directory) stop the launch.
An empty file keeps only Firstmate's operational floor.

For example, a provider using `OPENAI_API_KEY` and Git using an SSH agent could use:

```text
# Provider credential already available in the destination pane
OPENAI_API_KEY
# Git over SSH using an existing agent
SSH_AUTH_SOCK
```

### Variables retained and where values come from

Firstmate retains basic home, executable search, terminal, locale, temporary-directory, and backend routing variables, plus its explicit launch assignments, its ship and scout task marker, the compact-adviser kill switch described below, and enabled task trace.
[`bin/fm-worker-env.py`](../bin/fm-worker-env.py) owns the retained environment floor and destination-side execution; [`fm-spawn.sh --help`](../bin/fm-spawn.sh) owns allowlist selection and parsing.
Main-run readers can invoke the same helper directly without fm-spawn, using its default clean environment and its `--startup` option on Darwin.
An explicit `--keep` retains a named existing authentication route; it does not isolate that credential from the harness's tools.

In an allowlist file, every other ambient name must be listed explicitly, including custom credential-store locations, proxy settings, and certificate overrides when required by the selected tools; the [Claude launcher](#claude-launcher-configclaude-launcher) separately owns TeamClaude's client environment.
The command shell and worker may still create their own variables.

Allowed values come from the destination pane at execution time; they are neither copied from the invoking Firstmate process nor written into the launch command.
Listing a name does not provision it in a daemon's environment or transfer credentials to another machine.

### Authentication requirements

Choose the minimum additions for the authentication method actually in use:

| Provider or Git transport | Additional names needed |
| --- | --- |
| Provider login stored under the normal home directory | None for the environment contract; the same user still has access to that provider's stored login. |
| Provider configured through environment variables | The exact credential and endpoint names required by that provider, for example `OPENAI_API_KEY` or `ANTHROPIC_API_KEY` (a listed Anthropic key refuses a claude launch without the [Claude API key guard](#claude-api-key-guard) opt-in); a multi-provider tool needs each provider it will actually use. |
| Custom provider store | Its configured location variables, such as `CODEX_HOME`, `GROK_HOME`, or `XDG_CONFIG_HOME`; Firstmate's existing explicit Claude and Muse store assignments still apply. |
| Muse environment authentication | `META_API_KEY`, already present in the target tmux session environment; Firstmate's preflight requires the stored-login path on other backends. |
| Git over SSH with an agent | `SSH_AUTH_SOCK`; add `GIT_SSH_COMMAND` only if the chosen transport requires that override. |
| Git over SSH with a key file | No credential variable when normal SSH configuration selects the key; file permissions and any passphrase handling still apply. |
| Git over HTTPS with a credential helper | Whatever the configured helper requires; a GitHub CLI helper using an environment token needs its selected `GH_TOKEN` or `GITHUB_TOKEN`. |

### Validation and security limits

Verify the selected provider login and Git transport after you change the file; Firstmate does not infer credentials from model names or install a secret manager.
Raw launch commands run under noninteractive POSIX `sh` and must use compatible syntax when an allowlist file is present, or when a Claude launch sheds credentials under the [Claude API key guard](#claude-api-key-guard) (without `--allow-api-key` or with a worker account pin).

The filter runs at the worker command boundary, after the terminal daemon and pane shell have started; it does not scrub either of those processes.
Herdr's native restore is outside this boundary: a restored pane resumes the agent from its recorded session without the clean-environment prefix or the Seatbelt profile, so that agent's tools can see what the pane shell loaded ([Herdr restart behavior](herdr-backend.md#husks-after-a-server-restart)).
The environment filter alone is not a sandbox: it cannot revoke same-user access to credential files, prevent later credential imports, or isolate processes from the same user's other processes.
The separate [worker OS confinement](#worker-os-write-confinement) adds named startup-read rules for Darwin omp/Claude tasks; kept harness credentials, dotenv reads or imports, a child login or interactive shell outside that confinement (other harnesses, secondmates, Linux), alternate credential loaders and unconfined platforms remain outside that boundary.
A prose rule against dumping environment variables is only operator guidance on those uncovered surfaces, not enforcement.

Regression coverage executes emitted launch commands with synthetic nonsecret values in [`tests/fm-spawn-dispatch-profile.test.sh`](../tests/fm-spawn-dispatch-profile.test.sh).

### Compact adviser setting (config/compact-adviser)

The optional local, gitignored `config/compact-adviser` is a JSON object whose only keys are `claude` and `omp`, each mapped to `"off"` or `"auto"`.
An absent file or absent entry keeps the adviser disabled, preserving the default for homes that have not opted in.

```json
{"claude": "auto", "omp": "auto"}
```

Any other key or value, and any malformed file, refuses launch.
Every other harness always runs with the adviser off; Codex and Grok are hint-only upstream and cannot run automatic compaction.
The policy is inherited by local and remote secondmates for their subsequent worker launches.
It applies to fresh launches, relaunches, raw launch commands with an identifiable harness, and filtered launch environments, but does not change an already-running session or the primary Firstmate session.
For an unidentifiable raw command, the adviser stays off.

Auto allows the installed plugin to act; it does not install the plugin or supply a credential.
compact-adviser has no key route on fm-spawn launches until a home-`.env` key route like the guard hook's lands (follow-up fm-compact-adviser-key-source).
Use the plugin's supported settings to select `mode: auto` and acknowledge experimental automatic mode.
For omp's Pi plugin, these fields are `mode` and `autoAcknowledged` in the active agent directory's `compact-adviser.json`; back up the file before changing shared preferences.
Claude stores mode in its plugin options and acknowledgement in the plugin's own preferences store.
Claude auto launches enable `CLAUDE_CODE_ENABLE_FUNCTION_HOOKS=1` without changing the global function-hook setting, unless a leading raw-command assignment explicitly supplies the flag's value.
When automatic activation supplies that flag rather than preserving a captain's opt-in, the launch also sets `FM_COMPACT_ADVISER_HOOKS=1`, which keeps the [firstmate-calm mod](calm.md#enabling-function-hooks) inert, so enabling the adviser does not enable Calm.
Every launch first drops a flag that an earlier launch in the same pane marked this way, so an off or emergency-off relaunch runs without it.
The installed plugin must support the host's settled-turn event and context API; loading its command alone does not prove that it judges completed turns.
Print and other reliably detected noninteractive sessions remain inert under the plugin's own rules.

Every launch replaces any inherited `COMPACT_ADVISER_DISABLE` with the resolved policy, so the `COMPACT_ADVISER_DISABLE=1` that a default-off secondmate carries does not disable its own automatic workers.
A truthy `FM_COMPACT_ADVISER_DISABLE` (`1`, `true`, `yes`, or `on`) in the process that runs `bin/fm-spawn.sh`, `bin/fm-control.sh <id> relaunch`, or `bin/fm-remote-secondmate-relaunch.sh` is the operator's emergency kill switch.
It forces that launch off, including every child in a batch and a remote secondmate launch, and Firstmate consumes it before starting any backend server or pane, so it never reaches a worker.
For a lasting or fleet-wide stop, set the entry to `"off"` and push the configuration as described below.
The default upstream minimum is 40,000 context tokens, with an additional 20,000-token conversation minimum; smaller sessions should not issue a judgement.
Eligible checkpoint excerpts are sent to TypeSafe, with best-effort redaction rather than a guarantee that all sensitive material is removed.
Keep the policy off for material that must not leave the machine.

#### Enabling a running fleet

1. In the primary home, write `config/compact-adviser`, for example `{"claude": "auto"}`.
   Add `"omp": "auto"` only after the installed omp plugin is proven to judge settled turns.
2. Run `bin/fm-config-push.sh` to copy the policy into every live local and remote secondmate home.
   Each secondmate's next worker launch reads the new policy; a secondmate spawn also re-pushes it.
3. Running agents keep the environment they launched with.
   Relaunch a local agent with `bin/fm-control.sh <id> relaunch`, or a remote secondmate with `bin/fm-remote-secondmate-relaunch.sh <id> <harness> <model> <effort>` naming its current runtime, for it to run with the new policy.
4. Verify a newly launched worker process with `ps eww -p <pid> | tr ' ' '\n' | grep -E '^(COMPACT_ADVISER_DISABLE|CLAUDE_CODE_ENABLE_FUNCTION_HOOKS)='`.
   For a generated launch, an automatic Claude worker shows `COMPACT_ADVISER_DISABLE=0` and `CLAUDE_CODE_ENABLE_FUNCTION_HOOKS=1`; an automatic omp worker shows `COMPACT_ADVISER_DISABLE=0`.
   A leading raw-command assignment retains its explicit function-hooks value instead.
   The environment proves only that the adviser may act; a plugin judgement on a completed turn above the token minimum proves that it runs.

#### Comparing enabled and disabled workers

Run matched tasks from identical starting revisions with the same model, effort, tools, and acceptance criteria, alternating off and auto across repeated pairs.
Record native session compaction events, context tokens immediately before and after each compaction and at the same task checkpoints, cumulative model input/output tokens, elapsed time, and task outcome against the original acceptance criteria.
Distinguish adviser-triggered compactions from the host's native context-limit compactions.
When necessary, temporarily enable the plugin's request logging for a nonsensitive lab to correlate a qualifying judgement with a native compaction, then turn logging off again.
Request logs contain checkpoint excerpts and must remain private.
Report raw counts and outcomes, not estimated savings from a single synthetic smoke; differences in task completion or repeated work matter as much as context reduction.

[`fm-spawn.sh --help`](../bin/fm-spawn.sh) owns the delivery mechanics, with focused regression coverage in [`tests/fm-spawn-compact-adviser-disable.test.sh`](../tests/fm-spawn-compact-adviser-disable.test.sh) and [`tests/fm-spawn-compact-adviser-disable-remote.test.sh`](../tests/fm-spawn-compact-adviser-disable-remote.test.sh).

### Commit attribution

The optional local, gitignored `config/keep-ai-trailers` presence flag opts this home into keeping AI co-author trailers on its launched workers.
With the flag absent, every Claude launch's inline `--settings` JSON carries `"attribution":{"commit":"","pr":"","sessionUrl":false}`, every Devin worker config sets `"attribution": false`, and every fleet launch carries the task Git hooks in `state/<id>.git-hooks`, whose `commit-msg` strip removes known AI trailers even when a runtime injects them after the typed message.
When the flag is present, Claude launches omit those attribution-off settings, Devin worker configs keep the user config's `attribution` setting (Devin's default is on), and the task Git hooks omit only the commit-message strip.
Fresh launches and supported same-task relaunches apply the current attribution choice without retaining that task's obsolete hook selection, including when `config/launch-env-allowlist` is enabled.
Unrelated Git environment entries and explicit operator settings remain in the persistent pane; their inheritance by the worker is subject to the [launch environment filter](#worker-launch-environment-configlaunch-env-allowlist).
Every fleet launch selects the task Git hooks for the [commit and push credential check](#jev-guard), independently of the attribution choice.
The launch carries them in one of two ways, chosen in the pane itself with the pane's own git:
- The config carrier adds Git config-based hook rows (`hook.fm-strip` and `hook.fm-scan-commit` on `commit-msg`, `hook.fm-scan-push` on `pre-push`) to `GIT_CONFIG_PARAMETERS` and leaves the repository's own `core.hooksPath` in force, so every project hook, `reference-transaction` included, runs as it would outside the pane.
  It needs Git 2.54 or later and is used only for harnesses proven to keep the rows in their tool shell, apart from the unproven dsh exception below; [runtime backend verification](verification/runtime-backends.md#task-git-hook-carrier-in-the-worker-tool-shell) records which.
- The legacy carrier points a pane-scoped numbered `GIT_CONFIG` `core.hooksPath` at the task hooks directory, whose wrappers chain the hooks of whichever repository git is running in, including when `git -c core.hooksPath` supplies the pane's hook override, so a project hook such as husky still runs; it does not chain `reference-transaction` or `post-index-change`.
  Every other harness, and any pane whose git does not list the rows, uses it, except dsh (below).
Both carriers also add one numbered `maintenance.pack-refs.enabled=false` `GIT_CONFIG` entry (see "Ship-branch folder protection"), so the inner and the outer selection leave exactly one; the dsh exception below carries that key as a `GIT_CONFIG_PARAMETERS` row instead.
The `dsh` harness cannot use any numbered entry: its subprocess scrub drops every environment name that matches `KEY`, `PASSWORD`, `SECRET` or `TOKEN` (case-insensitively), so a numbered `GIT_CONFIG_KEY_n` vanishes while `GIT_CONFIG_COUNT` and `GIT_CONFIG_VALUE_n` stay and every git call in its tools fails.
A dsh launch, and any raw launch command whose executable is `dsh` or `dsh-tui` by basename (a path or argument that merely contains `dsh` does not count), therefore always runs the config carrier, with the maintenance key and every numbered pane entry moved into `GIT_CONFIG_PARAMETERS` rows and no numbered entry left; a pane git without config hooks refuses a dsh launch.
A live run proving those rows reach dsh's tool shell is pending (`tests/fm-git-hook-carrier-live-e2e.test.sh` has no dsh provider).
A pane with no git on its PATH, a malformed `GIT_CONFIG_COUNT`, an incomplete numbered `GIT_CONFIG_KEY_n`/`GIT_CONFIG_VALUE_n` pair, a malformed `GIT_CONFIG_PARAMETERS`, or a git that honours neither carrier refuses the launch, and the spawn fails naming the reason.
Under the legacy carrier, a repository whose config sets `core.hooksPath` to the empty string runs no project hook, as in plain git; if the wrapper otherwise cannot resolve that repository's hooks directory, the git operation fails rather than silently skipping a project hook such as a pre-push guard.
Under the legacy carrier the task hooks directory is git's hooks directory and is read-only, so a hook manager run inside a fleet pane (lefthook's npm postinstall, `pre-commit install`) fails instead of displacing the task hooks; install a project's hooks from outside the pane, where the wrappers chain them.
Under the config carrier a hook manager installs into the repository's own hooks directory, and the task hook rows still run beside whatever it installs.
`bin/fm-git-strip-ai-trailers.sh` owns the identities, the hook scripts and their rows.
The flag is a home-wide attribution choice, independently owned by each home and not inherited into secondmate homes; the [`secondmate-provisioning`](../.agents/skills/secondmate-provisioning/SKILL.md) inherited-local-material contract leaves each home's presence or absence unchanged.
Per-machine Cursor `cli-config.json` attribution-off is not this contract: it does not travel with Firstmate, defaults back to on when unset, and only feeds the CLI's request to the server, so it suppresses the trailer rather than preventing it.
[`fm-spawn.sh --help`](../bin/fm-spawn.sh) owns carrier selection and launch-boundary reconciliation, with model-free real-tmux transition and preservation coverage in [`tests/fm-git-strip-ai-trailers.test.sh`](../tests/fm-git-strip-ai-trailers.test.sh) and staged-launch carrier coverage in [`tests/fm-spawn-git-hook-carrier.test.sh`](../tests/fm-spawn-git-hook-carrier.test.sh).

### Claude API key guard

Every claude worker Firstmate launches is refused before creation when `config/launch-env-allowlist` lists `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN` and that variable is set where the worker would inherit it.
Without an allowlist file the default [launch environment](#worker-launch-environment-configlaunch-env-allowlist) keeps neither variable unless `--allow-api-key` is passed, so an ambient, tmux session or tmux global value is dropped from the launch and does not refuse it.
Claude Code prefers an API key over a claude.ai subscription login and silently bills the API, so this guard prevents accidental API charges when the captain intends subscription billing.
The refusal names the variable that triggered it; the credential value is never printed or logged.

The guard applies to all claude ship, scout, secondmate, and relaunch launches except when `--allow-api-key` is passed to `fm-spawn.sh`, which affirms that the API key is intentional, or when a `config/claude-account` worker account pin is active: the pin strips both variables from the launch environment, so neither can reach the worker.
A raw launch command (the unverified-adapter escape hatch) whose first non-assignment word is `claude` is a claude launch and gets the same guard; on macOS, outside secondmate launches, so is one in which any later command runs `claude`, such as `true && claude ...`.

When `--allow-api-key` is used, `api_key=allow` is recorded in the task metadata, and `fm-control.sh relaunch` carries that opt-in to the replacement launch.
A direct `fm-spawn.sh --relaunch` without the flag drops the line.

When `config/launch-env-allowlist` is active, a variable name the allowlist does not list is filtered out of the worker environment; the guard does not refuse for a filtered-out variable, because it cannot reach the worker.

On the tmux backend, for a variable the allowlist lists, the guard also checks the environment a new worker window inherits, which can differ from `fm-spawn.sh`'s own environment (for example, when the tmux server started while the shell still exported the key).
It reads the tmux session environment of the session the worker will join, and the tmux global environment: a session entry wins, a session removal marker (`-NAME`) means unset, and otherwise the global value applies.
The global environment is checked even before the `firstmate` session exists.
The refusal names the scope and the `tmux set-environment` command that clears it.
The same pin and allowlist exemptions apply.
Variables that the pane shell's rc files or a direnv `.envrc` export after the window opens are not detected.
Before stopping a worker, `fm-control.sh relaunch` checks the replacement harness, account pin, launch allowlist, and tmux environment against the same guard.
A non-opt-in Claude launch also unsets both Anthropic credential variables before executing the entire launch expression, including every command in a compound raw launch, so keys captured by an existing pane cannot reach Claude even though the preflight cannot inspect that pane's private environment.
Worker account pins likewise apply their credential shedding and selected account to the entire launch expression, even when `--allow-api-key` is passed or the launch allowlist retains either credential.

[`bin/fm-api-key-guard-lib.sh`](../bin/fm-api-key-guard-lib.sh) owns the guard mechanics shared by `fm-spawn.sh` and `fm-control.sh`, and [`fm-spawn.sh --help`](../bin/fm-spawn.sh) owns the `--allow-api-key` flag, with focused regression coverage in [`tests/fm-spawn-claude-api-key-guard.test.sh`](../tests/fm-spawn-claude-api-key-guard.test.sh).

## Fleet model index (config/model-index.json)

The optional local, gitignored `config/model-index.json` is the fleet's role-to-model policy, not a replacement for a harness's authoritative model catalog.
It is inherited into secondmate homes through the same primary-authoritative configuration path as `crew-dispatch.json`.
It does not change commit-attribution preferences.

```json
{
  "version": 1,
  "roles": {
    "opus-grade": {
      "claude": { "model": "opus" },
      "codex": { "model": "gpt-6.1-sol" },
      "omp": { "model": "openai-codex/gpt-6.1-sol" }
    },
    "sonnet-grade": {
      "claude": { "model": "sonnet" },
      "dsh": { "model": "deepseek/deepseek-v4-flash" }
    }
  },
  "retired": ["gpt-6-sol"]
}
```

The index must contain exactly one JSON object; empty files and concatenated documents are malformed.
`version` must be `1`, `roles` must be an object keyed by non-empty role names, and `retired` must be an array of non-empty model ids.
Each role contains one or more verified harness names, each with a required `model` string and an optional `stand_in` string, with no other entry fields.
Names and ids cannot contain whitespace or control characters.
Use the exact selector returned by that harness's current catalog; the example is illustrative, not a guarantee that every installation offers those ids.
A retired id refuses the exact selector or its base after removing a trailing context suffix such as `[1m]`; a bare retired id also refuses any provider-qualified selector with that base id.
Catalog aliases whose resolved underlying id is retired are also refused.
Retired ids are historical prohibitions, not active entries that must remain in a vendor catalog.

A dispatch profile may select a model with either `role` or a literal `model`, never both; omitting both retains the harness default.
Name the role, never the id, so the next model release is one index edit; with an index present, a literal `model` in a profile or in `fm-spawn.sh --model` that is not an index entry for its harness still works but draws a warning.
For a role-based profile, an optional boolean `stand_in: true` selects that harness's explicitly configured stand-in for the role.
Stand-ins never become automatic catalog-failure or quota fallbacks.
The existing profile-array quota decision remains responsible for choosing among concrete candidates.
An unknown role, absent harness mapping, missing requested stand-in, malformed index, or retired id refuses resolution.
Literal profiles and homes without an index retain their existing behavior, except that a configured retired list also applies to literals.
Claude's catalog lists some ids only with or only without that suffix, so a Claude id is available when the catalog lists an id with the same base: `opus[1m]` when `opus` is listed, and `claude-sonnet-5-5` when only `claude-sonnet-5-5[1m]` is listed.

Run `bin/fm-model-index.sh check` after every index edit; it checks every active id, including stand-ins, against its own harness catalog.
The Vernant steward lane owner must also run `FM_HOME="/path/to/lane-home" bin/fm-model-index.sh check-registry "/path/to/vernant-checkout/scripts/model_registry.json"` after every index edit and before every Vernant model change, replacing the placeholder paths with that lane's home and Vernant checkout.
This read-only comparison writes nothing to Vernant; the command header and `--help` own its registry scanning and refusal semantics.
`bin/fm-config-push.sh` runs the active-id catalog check before it pushes an index, each harness's entries under only that harness's `config/claude-account` or `config/pi-account` pin.
The [`secondmate-provisioning` inheritance contract](../.agents/skills/secondmate-provisioning/SKILL.md#charter-and-seed) owns routing-pair staging, offline coherence validation, source and destination guards, and absence propagation.
When the index is malformed, an id is absent from a readable catalog, a declared pin does not resolve, or `crew-dispatch.json` does not resolve against the index, `fm-config-push.sh` withholds both `model-index.json` and `crew-dispatch.json` from every home, retaining each home's current pair, and exits non-zero; an unavailable catalog is only a notice.
Manual intake can use `bin/fm-model-index.sh profiles config/crew-dispatch.json` to inspect concrete candidates without changing the source file.
Typed intake performs this offline transformation before model-aware effort checks and quota matching.
Typed intake freezes the index alongside its rules snapshot, applies the never-send filter before any live catalog request, and checks only the chosen profile's id, under that harness's `config/claude-account` or `config/pi-account` pin when one is set.
For a manually selected profile, pass `--model role:<role>` or `--model stand-in:<role>` to `fm-spawn.sh`, or use the concrete id returned by `fm-model-index.sh model <harness> role:<role>`.
For an actual model selection, spawn freezes the routing pair before resolving role references, including a model token in `config/secondmate-harness`, and reuses that generation for membership, catalog checks, and secondmate inheritance; metadata and launch flags contain only the resulting concrete id.
`fm-control.sh relaunch` and the remote secondmate spawn and restart paths resolve the same way before anything stops, so a role pin launches and a since-retired id refuses on the pre-stop side.
A relaunch runs the selected-entry catalog check under the replacement's worker account before it stops the running agent, and carries the same frozen routing pair into replacement spawn.
Spawn checks only the selected index entry, after worker-account selection, using a declared worker account pin or an authoritative catalog export.
Only an exact primary or stand-in entry for the selected harness delegates spawn's native model validation to this check; unrelated index entries do not disable the existing validation of literal selectors.
Spawn, intake, and relaunch checks report unavailable catalog evidence when the destination worker's account and environment cannot be established, including unpinned launches, ordinary Claude's destination-dependent home, and wrapped or raw launch commands; the supervisor's live catalog does not stand in for the worker's.
Offline model/profile resolution and bootstrap's local diagnostics never fetch catalogs; `fm-model-index.sh check` and selected-entry checks at intake, spawn, and relaunch may fetch them under the evidence contract below.
The command snapshots the index once per invocation and queries each required harness catalog once; it never rewrites dispatch rules, credentials, or vendor catalogs.

The command's header and `--help` own the authoritative-export interface, and `bin/fm-model-catalog-lib.sh` owns the discovery commands.
Native discovery covers Codex, Claude, omp, Pi, OpenCode, Cursor, and Antigravity; other harnesses accept a current export from their own documented discovery surface.
An export directory is used instead of live discovery, never mixed with it.
Only concrete contradictory evidence refuses: an id absent from a readable catalog, or a catalog alias whose resolved id is retired.
An unreachable, empty, missing, or malformed catalog (including concatenated JSON documents), and an omp provider its listing does not know (extension-registered providers such as `claude-bridge` are never listed), pass with a notice, so no spawn, intake, or relaunch is refused for missing evidence.
`tests/fm-model-index.test.sh` exercises role resolution, stand-ins, retirement, unavailable catalogs, absent ids, native catalog parsing, and inherited index changes; `tests/fm-worker-account.test.sh` proves the pinned account's catalog decides the spawn verdict.

## Model freshness

`bin/fm-model-freshness.sh` reports a worker or reviewer model that a newer model of the same family has passed in its own harness's catalog, so a stale model is noticed instead of launched by habit.
It is advisory: it exits 0 whatever it finds, refuses nothing, and edits no configuration file, so the supervisor decides what to change.
`bin/fm-spawn.sh` gates on its output at launch, and `bin/fm-control.sh` asks the same verdict before a relaunch stops the agent, as the Spawn item below describes.
Its header owns the comparison rule, and `bin/fm-model-catalog-lib.sh` owns each harness's discovery command and its time-limit floor, which measured durations from `bin/fm-duration.py` may raise.

- **Inputs.** Every model named in the effective home's `config/crew-dispatch.json` (role references resolve through the [model index](#fleet-model-index-configmodel-indexjson)), and the model requested at each `bin/fm-spawn.sh`.
- **Catalog.** Each harness's own catalog, read with its own command; a name is never used to infer one.
  A harness without a readable catalog, or a catalog command that hits its time limit, gives a notice and no verdict.
- **Stale.** The catalog lists a model of the same family and provider prefix with a higher version.
  A version that carries no number, such as the `opus` alias a harness keeps current itself, is current by definition.
  The newer model named is the same tier when one exists, otherwise the newest of any tier, marked `(other tier: ...)`; a newer id with no tier word, such as `gpt-5.2`, is marked `(other tier: base model)`.
  A dated snapshot suffix such as `-2024-08-06` is never read as a version.
- **Output.** One line per stale model: `MODEL_FRESHNESS: <model> on <harness> is older than <newer> in the <harness> catalog`.
- **Session start.** The deferred network stage runs the scan beside its other checks and prints each line as a `MODEL_FRESHNESS:` diagnostic; an unreadable catalog is a `BOOTSTRAP_INFO` fact only under `FM_BOOTSTRAP_VERBOSE_FACTS=1`.
  When `config/claude-launcher` selects a custom launcher, claude models are not checked, because the plain `claude` catalog is not the one those workers use.
- **Spawn.** `fm-spawn.sh` refuses to launch a model that a newer model of the same tier has passed: it exits 1 with the stale line and the newer model to use instead.
  A line marked `(other tier: ...)` names only a newer model of another tier, such as `claude-fable-5-1` against `claude-opus-5-5`, so it never refuses: the spawn prints `warning: a newer model exists in another tier - ...`, records the line as `model_stale=`, and launches.
  Only the captain may run a superseded model, and only for the task where the captain named that exact model.
  The caller passes `--captain-model-pin <model-id>`, which must equal the requested model, so a pin can never admit a different pick; a mismatched pin is its own error.
  One pin covers every task in a batch invocation (`fm-spawn.sh a=<repo> b=<repo> --model <id> --captain-model-pin <id>`), because the batch shares one `--model` and forwards the pin to each pair.
  A remote secondmate launch forwards the pin to the host-local spawn, where the same check runs against that host's catalog.
  A `--relaunch`, or the secondmate respawn `fm-spawn.sh <id> --secondmate` that recovers a gone endpoint locally or through the remote control path, of the model the task's existing record already names is not gated again, because that model was admitted at launch.
  It prints `warning: stale model kept by relaunch, admitted at launch - ...` and records the current stale line with the record's `(admitted by captain pin)` marker when the launch was pinned, so a captain-pinned task stays marked as pinned, or with an `(admitted at launch)` marker otherwise.
  Every other model on those paths still gates.
  `bin/fm-control.sh <id> relaunch` asks the same verdict before it stops the running agent, so a stale replacement model is refused while the agent still runs; its `--captain-model-pin <model-id>` admits that exact model and is passed through to the launch.
  `bin/fm-remote-secondmate-relaunch.sh <id> <harness> <model> <effort> --captain-model-pin <model-id>` carries the pin to the host-local relaunch the same way.
  An admitted stale model prints `warning: stale model admitted by captain pin - ...` and is recorded as `model_stale=` in the task record with an `(admitted by captain pin)` marker appended to the stale line, which `fm-crew-state.sh` repeats as a `model-stale:` component on that task's state line, so the authorized exception stays visible after the launch output is gone.
  A check that produced no verdict never reads as a clean one: an unreadable catalog is announced as `warning: model freshness unverified - <notice>` instead of being discarded, so a model this spawn could not compare is never silently cleared.
  The check reads the catalog from the spawn's own environment, under the worker account pin when one is set, so a pinned Claude account answers from its own catalog.
  It reads there even where the model-index check treats the worker account context as unavailable, such as an unpinned launch.
  It is skipped for a raw launch and for a Claude custom launcher.
  A spawn reads each catalog at most once: the check reuses the catalog the model-index check or the agy, omp, or cursor model validator already read, and runs its own read only when no earlier read happened.
- **Off switch.** `FM_MODEL_FRESHNESS=0` turns the check off; the test suite sets it so no case reads a developer's real catalogs.

`tests/fm-model-freshness.test.sh` covers the comparison, scan, spawn, and catalog-reuse behavior against fixture catalogs.

## Project capacity (config/project-capacity)

The optional local, gitignored `config/project-capacity` tells Firstmate how many workers a project can run at once on this machine, for a project whose machine-local resource - a heavy test suite, a local editor stack, a device - only serves a few workers at a time.
Without it, dispatch stays uncapped as `AGENTS.md` section 7 describes, so surplus workers may spend full-context turns waiting for the resource.
The file lives in the machine's root Firstmate home, so every local secondmate home reads the same limit, and it holds one line per project:

```text
# heavy suite serves two workers
my-project 2
```

[`bin/fm-project-capacity-lib.sh`](../bin/fm-project-capacity-lib.sh) owns declaration syntax, clone-name matching, same-origin occupancy, and the concurrency invariant.
A PR-ready handoff is registered automatically by the watcher's bounded rotating housekeeping pass and frees a place; a refusal raises one `pr-ready-refused:<id>` check wake per distinct reason and is retried on the next pass, and `bin/fm-pr-check.sh <id> <PR url>` by hand remains for a fixed refusal or a lane with no reading; local-only ships and scouts retain theirs until cleanup.
The cap covers local homes on this machine, not workers on a remote host.
When every place is held, `bin/fm-spawn.sh` launches nothing, creates no record, leaves the backlog item queued, prints one `deferred:` line naming the holders, and exits 75, so Firstmate dispatches the item again once a place frees.
A malformed or unreadable file refuses every fresh ship or scout spawn until it is fixed, rather than guessing the intended limit, and so does a local home's state directory or task record that cannot be read while counting a capped project's holders.
Firstmate cannot see which part of a worker's life uses the resource, so the number bounds whole workers from launch to handoff, and the tightest resource every worker needs should decide it.

## Disk free floor (config/disk-free-floor)

A new heavy step starts only while the volume it writes to holds at least 20 GiB free.
A nearly full disk makes every new worker, pipeline run and stack worse, so the check refuses the start instead of making it worse.
[`bin/fm-disk-floor-lib.sh`](../bin/fm-disk-floor-lib.sh) owns the measurement, the floor, the message and the exit statuses.

The optional local, gitignored `config/disk-free-floor` holds one line with a positive whole number of GiB, at most six digits and no leading zero, to replace the default of 20.
An absent file means 20.
A malformed file refuses the start with exit 2 and an `error:` line naming the file, and never defers, because retrying cannot repair it.
Secondmate homes inherit the file from the primary like other inheritable config.

The optional local, gitignored `config/disk-warn-floor` sets an early-warning floor above the hard floor (default 50 GiB, using the same positive whole-number syntax and exit-2 malformed refusal).
Secondmate homes do not inherit `config/disk-warn-floor`, so they use the default unless their own home sets it.
When free space is at or above the hard floor but below the early-warning floor, `bin/fm-disk-floor-lib.sh admit` still admits the step (exit 0), prints one `warning:` line pointing to `bin/fm-tier1-reap.sh`, and records one `disk-free-floor` `warn` event in place of the `allow` event.
`bin/fm-tier1-reap.sh` provides dry-run-by-default bounded retention for aged Tier 1 agent-state and cache buckets (`/private/tmp/claude-<uid>`, `~/.claude/jobs`, `~/.claude/logs/harness-telemetry`, `~/.omp/agent/sessions/<project>/*`, `~/.cache/graft/projects`, and `~/Library/Caches/go-build` hex buckets, plus advisory-only reporting for `~/.cache/uv`) while enforcing age floors, exact-path-boundary `ps` and `lsof` checks re-verified before deletion, active-task protection from `state/*.meta` and `state/*.omp-session.json` records in every local Firstmate home on the machine (the local root home and every local secondmate below it, even when run from a secondmate home), and protection for sockets, FIFOs, symlinks, daemons, live WAL SQLite databases, `.git`/slot markers, enclosing protected roots, and operational records.
Its `state-hygiene` bucket also removes only aged (`>=1800s`) unreferenced dead lock-owner directories and reclaimer tombs plus unlocked orphaned `.home-summary.json.?*` and `.home-summary-error.?*` temp files across local Firstmate `state/` directories and their `.home-summary-stage/`, where it also removes staged `.home-input.json.?*` temps, while excluding top-level `.home-input.*`; it keeps any lock-owner directory without a readable dead `pid`; it keeps those temp files whenever `.home-summary-refresh.lock` exists or is contended, never reclaims that lock, and re-runs a refresh left pending behind its own hold.
It refuses with exit 2, before inspecting any bucket, when it cannot load those records: a run from a linked git worktree (such as a task worktree) without `FM_HOME`, even when that worktree has a `state` directory, a missing `state` directory, a secondmate home without its parent binding, an unresolvable home tree, an unreadable `.meta`, or an unparseable `.omp-session.json`.

The meter is `df -Pk` on the nearest existing ancestor of the path the step writes to, so a copy that does not exist yet is measured on the volume it will be created on.
The available kilobytes are divided by 1048576 in integer arithmetic, which is the 1,024-based whole-GiB figure `df -g` prints on macOS, rounded down.
Exactly the floor admits, and one kilobyte below it refuses.

The check runs where new work starts:

- A fresh `bin/fm-spawn.sh` ship, scout or new secondmate spawn, beside the memory admission and before any copy, record or brief exists; it measures the project clone, or the secondmate's home.
- `bin/fm-stack-start.sh -- <start command...>` for a task's Docker, Compose or Supabase stack; it measures the current directory, or `--path <dir>`, exits 75 below the floor without running the command, and otherwise runs the command unchanged with its own exit status.
  The generated worker brief (rule 10) names it as the way to start a stack, but this is an entry point the briefs name, not an enforcement point, because a project's own start script can still bypass it.

Below the floor, the start exits 75, which means deferred and never failed, and prints one line naming the free GiB, the floor, the path measured and `config/disk-free-floor`.
A deferred spawn leaves no record, brief, copy or terminal call behind, and its backlog item stays queued, so Firstmate dispatches it again once space is freed.
A deferred run start never runs its command.

Recovery is never refused.
A relaunch of an existing worker, through `bin/fm-control.sh relaunch` or `bin/fm-spawn.sh --relaunch`, reuses its copy and allocates nothing.
A respawn of a secondmate whose record the home still holds is the same recovery.
Every teardown and cleanup path never asks the floor, because freeing space is what a full disk needs.
The floor refuses new starts only; it never kills or slows running work.

When `df` fails or prints nothing usable, the step is admitted with one `warning:` line, so an unreadable meter cannot stop recovery.
Each decision is recorded as the `disk-free-floor` guard in `state/guard-events.jsonl`: `deny` below the floor, `warn` for an unreadable meter or free space below the early-warning floor, and `allow` otherwise.
`bin/fm-disk-floor-lib.sh free <path>` prints the whole GiB the guard reads for a path.

`tests/fm-disk-floor.test.sh` (including the stack start) and `tests/fm-disk-floor-relaunch.test.sh` cover these behaviors with a fake `df` first on `PATH`.

## Host memory admission

On macOS, project capacity is also subject to the [memory guard's admission contract](../bin/fm-mem-guard.sh).
Its engine header owns the measured signals and every derivation; do not reuse the legacy diagnostic percentage defaults as admission thresholds.
Every fresh spawn, including a new secondmate, reads host memory once and defers with exit 75 while native memory pressure is level 2 or higher or a required reading is unavailable.
A relaunch, or a respawn of a secondmate whose task record the home still holds, is recovery of existing work and is never refused.
An unexpected native pressure level below 1 is an unreadable measurement, not a healthy one.

Each reading also records available memory (free, file-backed and purgeable pages, never compressed or swapped memory) and shows this host's measured one-run peak and headroom margin; `admit` refuses no work on either.
They come only from this host's own records: the root home's watcher probe records, in `state/.memory-calibration.json`, the largest resident process-tree total of every real Firstmate task it observes, with its sample count, first and last time, largest gap between samples and samples with unreadable resident sizes, and the most available memory it has seen at native pressure 2 or higher.
The one-run peak is the largest peak of any run seen in at least two readings, and the margin is that most available memory under pressure; until both exist the reading names the missing inputs, and Firstmate never seeds or guesses either number or ships a universal cap.
For `admit` these are recordings, not an admission statistic: one pressured sample sets the margin until the host name or RAM size changes, and a run's processes that cannot be attributed or read, such as pipeline work outside the run's worktree or another user's unreadable resident size, are omissions, so a recorded peak is a lower bound.
No exhaustion experiment or stress run is needed or recommended; the records come from real work.

The non-fleet RSS alarm baseline is separate: a missing, invalid or other-host baseline never defers work, and the root home reports that missing calibration once as a check wake.
A reading with unreadable facts judges neither the baseline nor the headroom record, so a transient read failure is reported only as unavailable measurements.
Only the root local home runs the periodic probe and publishes memory alarms; every home, including a confined worker's secondmate home, records its own admission readings in its own state and writes no other home's state.
The root home's watcher and, when installed, its [out-of-session watchdog](watchdog.md#memory-probe) share one probe deadline, so readings and memory wakes continue while no session or watcher runs.
Before running `baseline` from the root home, let its watcher record readings over a known-healthy representative workload.
The command derives the alarm boundary only from those root probe readings, never from admission, run-start, `sample` or `baseline` readings, because a confined worker's admission cannot read other users' resident sizes and its lower maximum would fake spread and lower the episode floor; it records how many there were, their time span and spread, and how many were incomplete; with fewer than two healthy readings, or readings whose largest non-fleet resident size never varies, it names that missing input instead of writing a baseline, so the alarm waits for real spread.
An alarm starts when a non-fleet process exceeds the largest non-fleet resident size observed across those readings, and the episode lasts until that process is at or below the smallest per-reading maximum, the low end of the same measured variation, so a process moving around the boundary wakes once.
The boundary is an observed envelope, not proof that every resident process is healthy, so investigate any already-oversized process before accepting it as normal.
A matching baseline is never silently replaced as usage grows; an invalid baseline, one whose readings show no spread, or one recorded for a different host name or RAM size, is unusable for alarms and is replaced by the next `baseline`.
The recorded `rss_unreadable_pids` are missing measurements, not zero-RSS processes; a sandboxed reading may therefore miss a system daemon that an unrestricted host observer can read.
Each process also records its physical footprint, which counts the compressed pages resident size omits, so a process holding tens of GiB can show one or two GiB of resident size.
Admission reads footprints only where libproc allows, which excludes other users' processes such as root daemons; the root probe fills those from setuid `top`, which takes seconds, and records the ten largest as `top_footprints` and, as `unreadable_footprints`, the pid, start time and footprint of up to 200 processes it filled that way at 256 MiB or more.
If `top` or the process identity recheck after it fails, the probe still succeeds and records `footprint_error`.
A pressure deferral, including a fresh spawn's refusal message, names the three largest footprints, taking a process unreadable to the admission from the latest root probe reading (its `unreadable_footprints`, or `top_footprints` for an older reading) only when its process id and exact kernel start time both match and showing that reading's time.
Footprints are diagnostic: they never change admission, the alarm or any calibration.
The records contain process identity, run identity, resident size and physical footprint, not process arguments, environment contents or working directories.

The watcher presents each queued memory row once, naming non-fleet outliers as observations for investigation, not a diagnosis of a leak or authority to restart a system daemon.

The probe also reports evidence that a collector outside Firstmate writes, such as a root LaunchDaemon that captures a system daemon's memory when it crosses a threshold.
List each evidence directory in the root home's local, gitignored `config/memory-evidence-dirs`, one absolute path per line, optionally followed by a tab and a shell glob of the capture folder names to report (default `*`); blank lines and lines starting with `#` are ignored.
A capture folder is reported once, the first time a probe finds it matching and holding a file named `COMPLETE`, which the collector writes when the capture is finished.
A reported capture is remembered permanently, so the record grows by one line per capture and a folder that disappears and returns, or a directory removed from and re-added to the config, is never reported again.
A directory that is missing, unreadable or not absolute is reported once until it is readable again.
The `bin/fm-mem-guard.sh` header owns the exact wake and its record `state/.memory-evidence-seen`.
Use the glob to leave out reference captures, for example `*-[0-9]g` for threshold captures named by size while healthy `*-baseline` folders stay quiet.
The probe only notices a capture; reading it and judging what it shows stays with the session that handles the wake.
No memory observation stops existing work or restarts a process.
Linux retains the existing diagnostic interface; native admission is currently macOS-only.

## Nested task copy sweep (config/copy-budget)

A task copy is nested when a clone registers it strictly inside its own directory, such as `<clone>/.claude/worktrees/<name>`.
`treehouse prune` works on whole pool slots and does not see these copies, and a teardown only removes its own task's.
Left alone, they pile up: each holds a full checkout, often 2 to 4 GiB, and nothing else bounds their total.
[`bin/fm-copy-sweep.sh`](../bin/fm-copy-sweep.sh) is the one mechanism that finds them, sizes them, removes the provably stale ones, and raises one aggregated wake when the bytes they hold pass a budget or when a nested copy sits inside the copy of a live ship or scout task.
The second trigger is a named fact, not a budget breach: it names the copy's path, owning task and age, fires once when a copy joins the named set (a copy leaving it is silent), and only reports.
The wake line carries the count and five copies in all, new copies first and then the oldest, with a pointer to the no-flag run that prints the full line.
No budget gates it, so it still fires when both budgets are `off`.
The script header owns what the sweep reads, its classes, the proofs behind `--apply`, and every case it holds back.
It also owns sizing and the size cache, the load guard and its skip-streak wake, the budget wake and its record, the live-copy fact and its record, and how `check` stays inside the watcher's timeout.
`bin/fm-copy-sweep.sh --help` prints that header.
The first run on a home is `bin/fm-copy-sweep.sh` with no flag: it removes nothing, moves no ref, touches no worktree, and lists every copy with its class and reason.
Its content proof is the one `--apply` uses, and that proof can add Git objects to the object store.

### Hourly command and watcher check

Firstmate installs no scheduler for `--apply`; run this one line from the host's own hourly job:

```sh
bin/fm-proc-budget.sh -- bin/fm-copy-sweep.sh --apply
```

`bin/fm-copy-sweep.sh arm` also binds a report-only `check` to the watcher's existing slow-check cadence, so a home without the hourly job still gets the budget wake and the live-copy fact.
`bin/fm-copy-sweep.sh disarm` removes the binding.
The script header owns how much of the host one `check` covers per poll, what a cut run records, and why the hourly `--apply` is the only run certain to cover every clone.

### Budgets

The optional local, gitignored `config/copy-budget` holds one directive per line; `#` starts a comment:

```text
# GiB budgets; a decimal value is allowed and "off" turns a budget off
default-pool 60
default-container 20
pool pool-name 80
container /absolute/path/to/slot-or-home 10
# 1-minute load average above which no du runs
load-limit 90
# whole seconds between scans by check
interval 3600
# whole seconds before a cached size is measured again
cache-max-age 86400
```

A pool is a `<treehouse root>/<pool>` directory, named by its directory name or full path.
A container is a pool slot's clone or a Firstmate home, named by its absolute path.
The values above are the built-in defaults for the lines that carry one, and a missing file means exactly those defaults.
A malformed file refuses the run and names its line.
The script header owns how a budget is measured, when it is over, and when its wake fires.

`FM_COPY_SWEEP_TREEHOUSE_ROOT` (default `~/.treehouse`) names the Treehouse root.
`FM_TEARDOWN_VERNANT_PYTHON` (default `<clone>/.venv/bin/python`) names the interpreter that runs Vernant's closeout driver when `--apply` releases a locked copy, exactly as it does for teardown.
The [closeout helper](../bin/fm-teardown-nested-lib.sh) owns the stdout-only verdict channel and the retained diagnostic-output contract.
`FM_COPY_SWEEP_PLAN_TIMEOUT` (default `120`, in seconds) bounds the closeout driver's plan for a locked copy; a plan that does not answer in time holds the copy, and the script header owns how the plan is stopped.
`FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT` (default `5`) caps the locked release slots used per `--apply` run: a copy uses one slot once the driver's execute has run for it, unless afterwards it is provably untouched (still present and registered, the same copy, the same creation-lock bytes); a refused plan, a failed preservation, a failed reproof and an execute refusal that left the copy provably untouched use none, and the candidates left once the slots are used are `DEFERRED` (per-run cap), eligible next run, with the script header owning the counting and invalid-value rules.
Review the first batch's records before unattended operation.
The header also owns the closeout-script liveness dependency and the proposed Vernant follow-ups that would replace this fallback, `vernant-lock-lease` and `vernant-commits-remote-before-lock`; neither is built yet, so the sweep keeps its own proofs.
`check` takes its time bound from the watcher's `FM_CHECK_TIMEOUT`, which the header describes.
[`tests/fm-copy-sweep.test.sh`](../tests/fm-copy-sweep.test.sh) is the main regression entry point; [`tests/fm-copy-sweep-orphan.test.sh`](../tests/fm-copy-sweep-orphan.test.sh) covers locked squash-content eligibility, report and `--apply` agreement on content proofs, hash-preserved disposable classes, the unpreserved regenerable class, no added preserve on a refused removal or an activity-only write, and diagnostic-preserving launcher observation.

## Crew dispatch profiles (config/crew-dispatch.json)

`config/crew-dispatch.json` is an optional local, gitignored file containing natural-language rules that firstmate reads before dispatching a crewmate or scout.
When present, the file must contain exactly one JSON object; empty files, non-object values, and concatenated documents are malformed.
Firstmate chooses the best matching rule with judgment; shell scripts do not match the natural-language rules.
Firstmate resolves the rule's profile object or array under `dispatch-profile-intake`, the [fleet model index](#fleet-model-index-configmodel-indexjson), and `quota-array-dispatch`, then passes concrete `--harness`, `--model`, and `--effort` flags to `fm-spawn.sh`, plus `--dispatch-rule rule_N` or `--dispatch-rule default` when the rule has a fallback policy.

**Spawn requirements**

- When the file exists, `fm-spawn.sh` enforces that contract by refusing crewmate and scout spawns that lack an explicit harness (`--harness`, a positional adapter, or a raw launch command).
- Batch spawns satisfy the same requirement with a shared `--harness`.
- Secondmate spawns are exempt and still resolve through `config/secondmate-harness` and its optional model and effort tokens.

**Contract owners**

This section is the single owner of the canonical schema and its per-field semantics.
`dispatch-profile-intake` owns the dispatch intake boundary, and `quota-array-dispatch` owns the completion-aware profile-array selection procedure.

```json
{
  "judgments": {
    "<judgment_id>": { "type": "noul", "instructions": "<one observable question about task>", "criteria": { "true": "<when true>", "false": "<when false>" } }
  },
  "rules": [
    {
      "when": "<natural-language condition describing a kind of task>",
      "match": { "projects": ["<registered project id>"], "kind": "<ship|scout, optional>", "all": ["<judgment_id>"], "any": ["<judgment_id>"], "none": ["<judgment_id>"] },
      "approval": "captain",
      "min_confidence": 0.85,
      "floor": { "scope": "<quota-axi scope>", "min_percent": 20, "provider": "<quota-axi provider>" },
      "use": [
        { "harness": "<adapter>", "model": "<optional model>", "effort": "<low|medium|high|xhigh|max|ultra, optional>", "provider": "<optional quota-axi provider>", "floor": { "scope": "<quota-axi scope>", "min_percent": 50 } }
      ],
      "why": "<optional rationale that helps firstmate choose>"
    }
  ],
  "default": [
    { "harness": "<adapter>", "model": "<optional model>", "effort": "<optional effort>" }
  ],
  "task_horizon_minutes": 240
}
```

**Required and optional fields**

| Field | Requirement |
| --- | --- |
| `rules` | May be absent or empty for a default-only configuration. |
| Rule `when` and `use` | Required for each rule. |
| Top-level `judgments` and rule `match` | Required only by typed resolution, as "Fields applied only by typed resolution" below defines. |
| `use` and optional top-level `default` | Accept one profile object or a non-empty array of profile objects; the single-object form remains fully backward-compatible. |
| Profile `harness` | Required in every profile. |
| Profile `model` or `role`, `stand_in`, and `effort`; rule `why` | Optional; `role` and `stand_in` follow the [model index contract](#fleet-model-index-configmodel-indexjson). |
| Rule `fallback` and top-level `default_fallback` | Optional ordered arrays of explicit stand-ins; an empty or absent list permits none. |

**Pooled OMP capacity and declared stand-ins**

`bin/fm-dispatch-capacity.sh --harness omp --model openai-codex/<id> [--json]` reports every pooled account as `usable`, `exhausted`, or `unknown`, without account identities or credentials.
OMP's own `usage --provider openai-codex --json` is authoritative for that surface, not quota-axi's single-account Codex row.
A fresh usable sibling keeps the model available; an unmeasured sibling prevents a whole-pool exhaustion verdict.
Native serving verdicts and successful-response rate-limit warnings remain usable even at 0%; saved resets are disclosed but never redeemed or counted as present capacity.
The pool has no synthesized `spendPriority` or completion runway: typed resolution ranks it only on its best usable account's measured headroom, as "Typed dispatch resolution" defines, never by summing percentages.
Quota-axi profile or rule floors on an OMP Codex pool are unverifiable rather than silently applied to the unrelated single account.
Native Claude's default-account quota is not a TeamClaude proxy ledger, so a TeamClaude fallback candidate's capacity is unknown and native Claude exhaustion cannot veto that stand-in, including on recovery of a task already running on it while `config/claude-launcher` selects `teamclaude`.
Claude-primary routes keep their existing quota-axi ranking, floors, and `fm-quota-choose.sh` treatment.

Each fallback profile requires `harness`, `model`, and `effort`.
An OMP fallback uses a concrete non-DeepSeek catalog selector; a dsh fallback uses a concrete DeepSeek model and a `dsh-tui` launcher and `dsh` CLI whose version commands succeed; a Claude fallback additionally requires `"requires": "teamclaude"` and is available only when the supported Claude launch owner exists, `config/claude-launcher` selects `teamclaude`, and that owner's readiness check succeeds.
Every fallback destination must also satisfy the home's session launch policy.
A bare `claude` executable or a shell alias is not proof of that route.
For example, a rule may declare `"fallback": [{"harness": "dsh", "model": "deepseek/deepseek-v4-flash", "effort": "high"}]`; these fields grant only that declared model stand-in, reached through dsh-tui rather than omp.
The operator must preserve the task's required reasoning class in each list; an exhausted strongest route without a supported equal-class stand-in stops and reports the unavailable route.
Natural-language `why` text does not authorize an executable fallback.

`fm-dispatch-resolve.sh`, `fm-spawn.sh`, and `fm-control.sh relaunch` share the same fallback list.
Only proven primary exhaustion activates it; approval, confidence, unknown capacity, and floor decisions are not bypassed.
Typed resolution also passes `--dispatch-route <fast|powerful>:<low|high>`, its Level 5 class and effort verdict, which `fm-spawn.sh` records as `dispatch_route` and `fm-control.sh relaunch` reloads, so the shared stand-in selection applies it at launch and recovery alike.
A `powerful` route never selects a Haiku/Luna stand-in from `fallback` or `default_fallback`, and every selected stand-in's effort is raised to the route level, Haiku to `max`; if none remains, launch or recovery refuses instead of launching.
A launch without `--dispatch-route`, such as a manual route, keeps each stand-in exactly as declared.
Spawn and recovery resolve each rule against their frozen model-index and dispatch pair, even when typed resolution is off.
Only rules that contain the launched profile must resolve, so a retired model or unconfigured role in an unrelated rule does not block a launch or recovery.
When the matched rule has a fallback policy, its identifier is recorded with the task and follows recovery; omitted model and effort axes match their persisted `default` representation.
A recorded rule still contains the task's profile when typed resolution raised its effort above the configured one for the same harness and model.
A recorded identifier that no longer exists, or no longer contains the task's profile, counts as absent.
A task that switched to a stand-in stays on it until it is launched again from the matrix.
Without an identifier, identical matching lists apply, and differing matching lists permit no fallback.
OMP workers receive a later per-task configuration overlay, `state/<id>.omp-fallback.yml`, with exact model-and-effort chains, preventing ambient chains from weakening the task; `fm-spawn.sh --fixed-family` empties those chains for a scout task, including an independent review reader, so a provider error stops the reader instead of switching its model family.
Ships, secondmates, and raw launch commands are refused, and the guarantee ends when the scout is promoted to a ship.
The flag does not change dispatch-time selection; [`fm-spawn.sh --help`](../bin/fm-spawn.sh) owns the flag mechanics, including the recorded posture, relaunch inheritance, and the notice other harnesses print.
Those chains contain only the order-preserving eligible native prefix; the first supported cross-harness destination ends the prefix and leaves the transition to recovery.
The tracked session overlay `.omp/fm-session-overlay.yml` empties the former Sol-to-DeepSeek native chain: DeepSeek requires a dsh-tui replacement.
A worker's per-task chain replaces the entry for its own model and is empty when the rule names no eligible native stand-in.
Native omp fallback cannot change a session into a dsh-tui session; a declared dsh stand-in is selected at launch on proven exhaustion or through the existing recovery path.
Without a supported permitted replacement, the original provider error remains visible instead of silently serving DeepSeek through omp.
Native OMP account rotation precedes model fallback, and successful native model switches publish the serving selector.
An idle terminal quota error after native rotation is handled by the existing bounded recovery scan through `fm-control.sh relaunch`, retaining its pause, captain-call, generation, and work-preservation guards.
Launch and successful replacement append the selected route to task status.
A stand-in the typed dispatch resolution kept as unknown is launched without a route line in the task status.
A native model fallback appends a `note:` line naming the serving model, and status readers skip that note so the worker's own latest declaration stays the task state.
Account pins and saved resets are unchanged.


**Fields applied only by typed resolution**

Top-level `task_horizon_minutes`, rule `approval`, `min_confidence`, and `floor`, and profile `provider` and `floor` are optional declarations that only [typed dispatch resolution](#typed-dispatch-resolution-env-typesafe_api_key) applies in code; without that opt-in they are inert, and firstmate's own intake reads them as ordinary hints.
Typed resolution requires a top-level `judgments` object and a `match` object on every rule; `when` remains the human-readable description, not a question sent to the model.
Each judgment has `type: "noul"`, one observable question in `instructions`, and concrete `criteria.true` and `criteria.false` strings.
Every rule's `match.projects` is a nonempty positive list of ids registered in `data/projects.md`; config load rejects unregistered ids, missing project lists, and negative selectors.
The one exception is a secondmate home, marked by a valid `.fm-secondmate-home`, where `config/crew-dispatch.json` is primary-authoritative inherited material: its selectors may name fleet projects absent from that home's registry, and those exact selectors are inert there, not invalid configuration or new registrations.
Actual task identity still requires the strict local clone binding described under [typed dispatch resolution](#typed-dispatch-resolution-env-typesafe_api_key).
It may also constrain `kind` (`ship` or `scout`) and reference judgment ids in nonempty `all`, `any`, and `none` arrays.
Unknown selector keys, unknown judgment ids, and missing structured matches are configuration errors, not a fallback to prose classification.
These declarations restrict routing; they do not grant an exception, new profile, or permission.
The [example configuration](examples/crew-dispatch.json) shows the structured format.

Migration to structured matches (required before typed resolution runs): a rules file written for the retired rule Choice has no `judgments` object and no rule `match`.
List each rule's applicable registered projects in `match.projects`, retain any `match.kind` fact, and express each remaining semantic condition as a single-judgment Noul in `judgments` referenced from `match.all`, `match.any`, or `match.none`.
The former `project` and `exclude_project` selectors have no compatibility layer; adding a project to the registry does not make any existing rule apply to it.
There is no compatibility layer: an old-format file with at least one rule fails closed as a malformed rules file (exit 2), so firstmate dispatches through its manual intake until the file is migrated, and bootstrap reports the same `CREW_DISPATCH: invalid` diagnostic while the key is set.

- `approval` accepts only `"captain"` and means a task the rule matches is never dispatched from the tool's answer alone.

`min_confidence` is a number from 0 through 1.
The rule's own predicate support must reach it, replacing the resolver's global 0.6 support floor (see "Confidence and fallback rules" in [typed dispatch resolution](#typed-dispatch-resolution-env-typesafe_api_key)).
Set it high when a wrong pick is costly and low when the rule is a safe runner-up.

`task_horizon_minutes` is a positive number of minutes, 240 when absent: the runway a resolved candidate needs for one task, as described under "Candidate eligibility and evidence" in [typed dispatch resolution](#typed-dispatch-resolution-env-typesafe_api_key).

**Rule quota floors**

- A rule `floor` names the quota-axi `provider` and `scope` whose `effectivePercentRemaining` must be at least `min_percent` for the rule's profiles to apply.
- A provider-only rule floor on an expanded provider binds to its `default` account row.
- An absent or unknown row or unmeasured provider makes the floor unverifiable and escalates without authorizing default routing.
- A known percentage below the floor makes the tool resolve among `default` profiles instead.

**Provider identifiers and mappings**

A profile `provider` optionally names the quota-axi provider family whose rows apply to that profile; when present, profile and rule-floor provider IDs must match the strict whole-string pattern `^[a-z0-9]+(-[a-z0-9]+)*\z`.

Typed resolution additively recognizes `gemini` because AGENTS.md section 4 verifies it for crewmate and scout dispatch.

| Harness | Provider declaration on the opted-in resolver path |
| --- | --- |
| `claude`, `codex`, `grok`, `kimi`, `cursor`, `agy`, `muse`, `dsh` | The resolver has an authoritative single-provider mapping. |
| Every other verified harness | Must declare `provider` explicitly; this includes multi-provider `pi`, `pi-signed`, `omp`, and `opencode`, and unmapped `gemini`, `rovo`, and `devin`; omission is an actionable configuration error before any request. |

This single-provider table is separate from the frozen legacy mapping used by `fm-quota-choose.sh`, so additions cannot alter no-key routing.

**Profile quota floors**

- A profile `floor` contains only `scope` and `min_percent`, always uses that profile's provider and matched account, and makes that one candidate ineligible below `min_percent` on the named scope.
- An absent or unknown named row also makes the candidate unrankable and is reported as an unverifiable floor, not as a known shortfall.

**Model, effort, and fallback behavior**

- `ultra` is native-only: the model-aware validation contract and launch mapping are owned by `bin/fm-harness.sh validate-native-effort` and `bin/fm-spawn.sh` respectively.
- Codex `max` is valid when the profile selects `gpt-5.6-luna`, whose installed catalog entry supports that reasoning level.
- An omitted model or effort means the selected harness uses its own default for that axis.
- OpenCode receives the effort as its default `build` agent's `variant`, keyed to the resolved model, inside the `OPENCODE_CONFIG_CONTENT` JSON its launch already writes (the per-model reasoning-effort field of the config schema, verified on opencode 1.18.32); with no model resolved, the effort is recorded in task metadata but omitted from the launch.
- Every profile array is an implicit quota-aware choice resolved through `quota-array-dispatch`.
- If no dispatch rule fits, firstmate resolves `default` through the same object-or-array path before falling back to `config/crew-harness`.
- Except for `ultra`, which refuses unsupported profiles under the native-effort contract above, an effort value the chosen harness does not accept is recorded as `effort=` in task meta for traceability but omitted from the launch flags.
- Bootstrap reports unsupported harness/model/effort combinations as a `CREW_DISPATCH` diagnostic when they are visible in the file.

See [`docs/examples/crew-dispatch.json`](examples/crew-dispatch.json) for a starting point to copy into local `config/crew-dispatch.json`, with its roles defined in [`docs/examples/model-index.json`](examples/model-index.json) for local `config/model-index.json`; its Pi default declares the `claude` provider required for typed resolution of that Anthropic model.

**Validation and diagnostics**

- When the file exists, bootstrap validates it with `jq`.
- Valid files stay silent by default unless [model-index warnings](#fleet-model-index-configmodel-indexjson) apply; with `FM_BOOTSTRAP_VERBOSE_FACTS=1`, bootstrap emits `BOOTSTRAP_INFO: crew dispatch active config/crew-dispatch.json`, one `BOOTSTRAP_INFO:` fact per rule, and one fact for the optional default profile set.
- Malformed JSON, malformed rules, an empty or malformed profile array, an unverified harness, or an effort value unsupported by that harness is reported as `CREW_DISPATCH: invalid config/crew-dispatch.json - ...`.
- While typed resolution is active, malformed `task_horizon_minutes`, `approval`, `min_confidence`, `floor`, and present `provider` declarations, and a nonempty `rules` array without valid `judgments` and rule `match` declarations, receive the same diagnostic; a missing, unreadable, or invalid `data/projects.md` registry is reported there with the registry's own error; without the key those inert declarations preserve the pre-existing bootstrap behavior.
- In a secondmate home, bootstrap validates the inherited policy without requiring a local project: a missing or empty `data/projects.md` stays quiet there, including in intentionally project-less homes, while an unreadable registry or one with an invalid or duplicate project id still receives the same diagnostic; actual binding failures remain [typed intake diagnostics](#typed-dispatch-resolution-env-typesafe_api_key), not malformed policy.
- Missing `jq` is reported through the normal [missing-tool diagnostics](#toolchain).
- While the file remains present, no crewmate or scout spawn may proceed without an explicit resolved harness; malformed configuration must be reported and corrected rather than selected around.

**Inheritance**

Secondmate homes inherit this file from the primary, so a secondmate's own crewmates apply the same dispatch profile behavior.

## Automatic review and merge (config/review-runner)

When a registered ship PR turns green, `bin/fm-pr-auto-review.py` in the watcher's housekeeping pass (or an installed [`bin/fm-landing-loop.py`](../bin/fm-landing-loop.py) `step`, which runs the same pass even while the watcher is down) checks `bin/fm-review-record.py verify` first.
When a recorded or carried PASS with `protected_class=no` already satisfies `verify`, it calls `bin/fm-pr-merge.sh` directly with zero `config/review-runner` invocations, dispatching `config/review-runner` only when `verify` is not yet satisfied; when `verify` refuses with `error.code=protected_class`, it holds the head for Main with zero `config/review-runner` invocations.
`bin/fm-pr-auto-review.py`'s header owns the sequence, the counting rule and the report format; this section owns the setting and what it records.
The merge poll is a static program that prints only `merged`, so it makes no request; the single caller is [`bin/fm-pr-ready-reconcile.sh`](../bin/fm-pr-ready-reconcile.sh), which adds no daemon, check or schedule.

**The review runner setting**

- Automatic reads are a per-home opt-in, never a default, because each read launches a paid model session.
  `FM_REVIEW_RUNNER`, else the first non-comment line of `config/review-runner`, names the review lane's runner; a path given in either setting must be absolute.
  To use the tracked runner, write the absolute path of this checkout's [`bin/fm-review-runner.py`](../bin/fm-review-runner.py) there.
- With neither setting, each head records `review runner unavailable: FM_REVIEW_RUNNER and config/review-runner are both unset` and one check wake, and no read is requested.
- `off` as that line keeps automatic reads off the same way, recording `review runner unavailable: config/review-runner is off`.
  `FM_REVIEW_RUNNER` still wins over `off`.
- A relative or not executable path, or a `config/review-runner` that cannot be read, makes no request and records one `review runner unavailable: <why>` event and one check wake per head; it never falls through to another runner.
- While any registered ship PR exists and a named runner cannot run (unreadable, relative, or not executable), every session start prints a `REVIEW_RUNNER:` bootstrap diagnostic naming the reason and the tasks; a home that never opted in, or wrote `off`, gets none (`bin/fm-pr-auto-review.py runner-check` owns the rule).
- The runner is called as `<runner> <review-dir> <pr-url> <head> pr.diff <project-path> <model>`; `<review-dir>` holds `contract.md`, `pr.diff`, `ci-evidence.md`, `dod-items.txt` (one `<mandatory|supporting> <now|after-merge> <id>` line per Definition Of Done item), `target.md` (the PR URL, head, base, title and verbatim body the forge reports at the reviewed head) and, when `data/<task>/records.md` exists, a copy of it as `records.md`; the runner writes `review.md` and its verified `session-record.jsonl` receipt there.
- When a new head follows a recorded `FAIL` on an earlier head of the same PR without an intervening `PASS` or captain merge word, `contract.md` opens with a closure-check header and the prior `FAIL` report, and `closure-diff.patch` in `<review-dir>` carries the incremental diff from that failed head when it is locally reachable.
- Failed heads never stop the reads: once `FM_PR_AUTO_REVIEW_MAX_FAIL_ROUNDS` (default 3; `0` turns the notice off) distinct prior heads failed in a row, each newer head still gets its closure-scoped read, and Main gets one informational check wake for that head.
- `pr.diff` comes from `bin/fm-review-diff.sh` and is used only when the PR head it fetched is the head being read; otherwise the pack is not built.
- The models that served the read are taken only from runner stdout lines exactly `served-model: <model id>`, one per model that served a reply, never from prose notices or logs.
  Every served model is recorded as its own review row for the same report.
  A read one model served counts toward the groups the plan's rule gives it; a read several models served counts only toward groups of known authors that no serving model's family shares, so every recorded row is independent of every author.
  A read with no such line names no model: a PASS is not recorded and the next eligible model is asked, and a FAIL still ends the head at `fail`.
  The tracked runner prints one `served-model: <model id>` line for each model that served any reply its session record holds, and prints nothing when any entry lacks a model or the record is cut off.

**The tracked runner**

- `bin/fm-review-runner.py` reads with `claude` or `omp`, the harness the model's entry in the reader rule names; any other harness, or a checkout missing the tracked `skills/assess-done-and-grade`, exits before launch, and the lane asks its next model.
- The reader runs in a fresh scratch directory outside the home directory with the review pack, `docs/review-rubric.md`, the report format and the tracked `assess-done-and-grade` skill staged in it, and must assess with that skill.
- The runner keeps a report only when every staged file, read-only to the reader, still holds the bytes the runner wrote and the harness's own session record shows the skill loaded from that staged copy; otherwise it exits 3, the lane burns the model, and nothing is recorded, a FAIL included.
- A proxy setting whose value carries `user:password@` never reaches the reader; a plain one does.
- `FM_REVIEW_RUNNER_TIMEOUT` (seconds, unset by default for unbounded reads) bounds one read when explicitly set to a positive number; a read past it is killed.
- The runner's header owns its launch flags, environment, skill receipt and served-model rule.

**What is read, and by whom**

- Reader models come from the single rule in `config/crew-dispatch.json` whose `when` starts with `Isolated independent quality review`: its `use` entries in order, then its `fallback` entries.
- Which models can count toward an owed read comes only from `bin/fm-review-record.py plan`: for each owed known author family, `known_reader_outside` names the families a reader must lie outside for its whole-PR read to cover that family, which is the family itself on a PR one known family built and none on a mixed PR.
  The reader is chosen in the `prefer_outside` order that `bin/fm-review-record.py plan` names: first a model outside every author family, then one outside every ship family, then any model that covers an owed read; within one step the model covering most is taken, rule order breaking a tie.
  A PR built by two or more known families therefore gets one read, by an author family only when no outside model is left; see [Mixed-family PRs](#mixed-family-prs).
- Uncovered families come from `bin/fm-review-record.py plan`, which applies the verifier's own coverage rule to the author groups derived from the exact head.
- An uncovered unknown author family is read too: `plan` names, for that group, the families a known reader must lie outside. Under the one-reader relief for an unrecorded pipeline family that is every ship family, so one read covers it; any other unknown group gets reads from two different known families, one at a time.
- A model whose read failed without a usable report, or whose runner exited nonzero even though it left a report, is not asked again for that head; none left records `no eligible reader`, and an unknown group no known reader can count toward records `author family unknown`, each once per head. A reported FAIL from a runner that then exited nonzero still ends the head at `fail`.
- In `MrGTV-love/firstmate`, independent review can start on an open, non-draft PR while CI is pending, including on a working base. A review does not authorize landing. On other repositories the read waits for mergeability, CLEAN or HAS_HOOKS and the existing reported and required checks. `bin/fm-pr-merge.sh` checks live conditions again before submission.
- For this fork, only `main` and `integration/**` are merge destinations. Before enabling landing, the owner must provision the static rules in `.github/rulesets/main.json` and `integration.json` without removing stricter requirements. Initialize all intended integration branches from verified protected history **before** enabling the creation restriction. Keep all applicable bypass lists empty, enforce classic protections for administrators, and use a dedicated non-admin write account with no rule-management rights. Neither an attended waiver nor deferred auto-merge replaces this proof.
- GitHub hides bypass lists from non-admin readers. In the trusted operator home, provision the repository owner's separate GitHub CLI profile with `GH_CONFIG_DIR="$FM_HOME/config/fm-pr-policy-gh"` (directory mode `0700`). Keep this profile and its keychain inaccessible to workers. The installed verifier uses it only to read owner, repository and branch protection details. Leave the normal GitHub CLI identity set to the dedicated merger for PRs, evidence, approvals and submission. Missing or contradictory policy evidence stops landing. Never switch the merger to an administrator to clear a refusal.
- Install `.github/CODEOWNERS` on the protected base using `.github/rulesets/CODEOWNERS.example` with the designated human owners. In the trusted home, `config/fm_pr_policy.json` contains `repository` (`id: 1380859068`, `full_name: MrGTV-love/firstmate`), `merge_principal` (a `login` and numeric `id`) and `human_approvers` (an array of the same identity records). Use owner-only write permissions. A protected change requires current approval from a designated human code owner other than the author or merger. Verify the account and protections on disposable branches before enabling automation. Firstmate does not create or change these rules.
- The mandatory `PR Gate` result is GitHub Actions' successful terminal job and matching `fm-gate-verdict-final-a<attempt>/verdict-final.json` for this head and target. A retarget requires fresh CI; an unrelated advance of `main` does not. After a parent squash, use `python3 bin/fm-pr-rebase-child.py --parent-tip OLD_TIP --fork-point CHILD_FORK --parent-squash SQUASH --child-head CHILD --onto MAIN --branch repair/replayed-child` with full commit IDs. Resolve conflicts or uncertain lineage before continuing. Publish the verified child on a fresh ref with a linked replacement PR to main, never by forcing the original branch.
- The contract text is the task's `data/<task>/brief.md`, the task contract under `data/` that its `## Definition Of Done (task)` section names on an unfenced `contract=<absolute path>` line, `data/dod/<task>.md`, and every steering message in `state/<task>.inbox/`; a ruling given only in chat is not in it. The section and its pointer are read by `bin/fm-dod-lib.sh`, the one owner of that reading, so a pointer inside a code fence names nothing and a pointer outside `data/` is never read.
- The contract must be complete before any reader is dispatched: a non-empty brief, at least one non-empty Definition Of Done (the brief's own section, the task contract its `contract=` line names in place of that section, or `data/dod/<task>.md`) and that named contract under `data/`. A missing source, an existing Definition Of Done source that cannot be read, or a Definition Of Done source that is the same file as `brief.md` (by path or hard link) holds the head as `review pack not built: contract source missing: <names>` with one check wake, writes no request and starts no reader; the head is read on a later pass once the source exists.
- That Definition Of Done must also name at least one item id as `bin/fm-dod-lib.sh` reads them; with none the head is held as `review pack not built: contract has no DoD item ids` the same way, followed by `: <first problem>` when a read reported one, such as a parse that did not finish, so the hold names its cause; no model is burned, and the merge is Main's.
- Every source of it must also read whole: `fm_dod_item_ids` returns status 2 whenever it reports a problem, such as an item with no single `*(mandatory)*` or `*(supporting)*` tier, a legacy item header whose id carries one closed annotation, such as `*(mandatory)*`, before `Source:` (prose with the label inside a link stays ignored), or a parse, or a read of the section or its mandatory items, that did not finish, whether or not that source read any item.
- When the contract names ids but any source returned 2, even a source that named none beside another that names some, the head is held the same way as `review pack not built: Definition Of Done has a malformed item: <first problem>`, so a PASS is never checked against only the items that parsed; once the contract is repaired the same head is read.
- For a first review (`prior_fail` absent), `bin/fm-pr-auto-review.py` runs `bin/fm-guard-readiness.py check --auto --json` (using `guard_design_scope` metadata, `readiness.json`, and Strict `docs/guards/registry.json` diffs) before building the review pack and re-verifies `inputs_sha256` and live readiness digests before launching the reader, holding unready Strict-tier non-P12 guard PRs without leaking readiness files into `contract.md` or delaying `exempt-p12` work.
- Design review still stops at two rounds. If the owner explicitly authorizes one targeted closure after two failures, preserve the original `1/2 FAIL`, `2/2 FAIL` and append `3/3 PASS` only after an independent pass. The trusted operator must separately record that decision in the OS account's `~/.config/firstmate/design-closures/<review_sha256>.json`, outside the repository and worker access. Use a regular file, no symlinks or group/other write access on the path. The JSON object has exactly `schema` (`fm-design-closure.v1`), `record_dir` (canonical absolute path), `approval_reference` (source of the owner's decision), and `review_sha256`, `plan_sha256`, `design_sha256` (lowercase SHA-256 of `pre-code-check.md`, `case-plan.json`, `design.md` respectively). Removing or altering this evidence invalidates readiness. No automatic third round, fourth round or waiver of reviewer independence is available.
- `bin/fm-review-record.py verify` enforces the same `bin/fm-guard-readiness.py check --auto --json` contract on the `independent-review` basis so manual reviews cannot bypass Strict pre-review readiness; it checks readiness at the live head and the current merge-base even when a PASS carries from an earlier head, so a carry-over still needs a `readiness.json` refreshed for the live head; cross-home landing records supply `readiness_dir=<dir>` (with `readiness.json`), explicit `guard_design_scope=standard|exempt-p12`, or a `captain-word`.

**Report format**

- The raw first line is exactly `VERDICT: <PASS|FAIL|INCOMPLETE> head=<head>` for the requested head, the rule `fm-review-record.py review` applies, and the last line repeats the verdict word.
- Each fact stands on its own line that names it, followed by `yes` or `no`: `loosens a deny or allow list`, `widens what a guard permits`, `touches customer data, billing or spend`.
- A PASS also grades every Definition Of Done item id exactly once, on a line `DoD <id>: <grade>`, with one of the `assess-done-and-grade` grades: Passed, Failed, Unverified, Blocked, or Planned for a part only a later stage such as the merge can show.
  The contract decides what may wait: a mandatory id due now must read Passed, a mandatory id marked `Stage: after-merge` Passed or Planned, and a supporting id may carry any grade; the check reads the report's form against the contract, not its substance.
  A recorded PASS names its Planned ids in its event and sidecar attempt as evidence still owed.
- A PASS missing a fact or a DoD grade, grading a mandatory item otherwise, naming another head, or one that cannot be recorded is not recorded and burns that reader for the head.
  A usable PASS is recorded against every author group, because the reader read the whole diff, and the lane never judges its family: when `plan` then still owes every read it owed before, the reader is burned for the head.
- A FAIL from any reader is recorded as FAIL against every group it read; a FAIL that cannot be recorded still ends the head at `fail`. An INCOMPLETE is held and never recorded as PASS, and each tells Main through a check wake with the report path.
- The runner asks the reader for one line exactly `Protected class: yes - <why>` or `Protected class: no - <why>`; the protected classes are `destructive`, `irreversible`, and `security-sensitive` changes.
  A PASS whose line is missing or malformed is not recorded: the same reader is asked once more, with a note at the top of `contract.md`, and a second such read is unusable, so the next eligible model is asked.
  `yes` holds the merge and wakes Main; only `no` lets a covering PASS merge. `protected=<class>[,<class>]` in the task meta naming `destructive`, `irreversible`, or `security-sensitive` also holds it with that class named.
- The decision counts every review recorded for the exact head (for a carried PASS, the head it was carried from), whoever recorded it and in whatever order: a yes, a missing or malformed answer, a report that is gone or changed since it was recorded, and a history that cannot be read each hold, and a later `no` never clears an earlier answer.
  A recorded routine PASS that `verify` accepts, and whose every report counted above answers `no`, goes to the merge gate whether or not this lane requested it.
  The hold is read again on every pass and wakes Main once per distinct reason.

**Records**

- The sidecar `state/.pr-auto-review/<task>.json` holds the request, the outstanding read, the recorded verdict, the merge attempt and the events already emitted; each request's review pack, lock and result sit under `state/.pr-auto-review/<task>.d/`.
- A read runs detached under a lock, so a restart neither loses nor repeats it; a pass never waits for it.
- Outcomes are sidecar events (read requested, verdict recorded, queued, merged with the full PR URL, fail, held with its reason, no eligible reader, runner unavailable), printed oldest first by `bin/fm-pr-auto-review.py events <task>`, and `bin/fm-pr-auto-review.py state <task>` prints `reading`, `waiting: <reason>` (the PR is not yet green), `queued`, `merged`, `fail`, `held: <reason>` or `idle`.
- A check wake `check: pr-review <task>: ...` tells Main, once per head and reason, about a FAIL, an INCOMPLETE, a run of failed heads (information only), a held protected class or missing protected-class answer in a recorded review, an unknown author family, a missing reader or runner, a refused merge, a PR that left the merge queue and is still open, an unavailable verify or plan, a review record that leaves nothing to read yet does not qualify, a PASS that cannot be recorded, and a review pack that was not built. A wake that could not be appended is kept in the sidecar as pending, is not counted as emitted, and is retried by every later pass until it is delivered, once.
- A read still out for an older head never stops a newer head from being read on the normal cadence; once it ends it is marked returned and is never recorded, planned or reported, so it cannot displace the live head's verdict.
- Nothing is written to the task's status log: a trailing `note:` there would replace the worker's `done:` as the latest event and change how `bin/fm-crew-state.sh` reads a ship whose PR is in review.
- The merge is `bin/fm-pr-merge.sh <task> <url>` with no other argument, only after `verify` accepts an independent-review PASS for the live head; a refusal records its reason, wakes Main once per distinct reason, and is retried on the next pass with no back-off, and an away record is left to `bin/fm-pr-merge.sh`'s own away handling. A captain-word recorded for the head is left to Main.
- When `bin/fm-pr-merge.sh` reports the PR queued, the state reads `queued` and nothing is called again while the forge reports it queued; a merged PR then reads `merged`. If the forge instead reports the PR open and out of the queue, for example because someone removed it or the queue ejected it, the head is held once with one check wake, `bin/fm-pr-merge.sh` is not called again for that head, and a new head is judged fresh.
- The sidecar's next due time spaces each task's forge read; a task is swept with its meta.
- `FM_PR_AUTO_REVIEW_INTERVAL` (seconds, default 120) spaces the forge read per task, and so every merge retry; it is a cadence, not a bound on any work.
- `FM_PR_AUTO_REVIEW_MAX_FAIL_ROUNDS` (default 3; `0` turns the notice off) is the count of consecutive distinct failed heads on one PR, without an intervening `PASS` or captain merge word, past which each newer head sends Main one informational wake; it never stops or holds a read.

## Typed dispatch resolution (.env TYPESAFE_API_KEY)

`bin/fm-dispatch-resolve.sh` resolves one concrete crewmate or scout profile from a written brief with typesafe.ai's System One model (Jev), so the rule match that firstmate otherwise reasons out in its own context becomes one short tool turn.
It is off unless `TYPESAFE_API_KEY` is non-empty in the calling environment or a gitignored `.env` holds a `TYPESAFE_API_KEY=` line; the environment wins, matching the Relay and mail-plane contracts, and the shared accessor in `bin/fm-env-lib.sh` reads the line.
The `.env` consulted is the home's own, then the top-most local home reached through the home's `.fm-secondmate-parent` record, so a secondmate home and its crews share the primary home's single key without a copy (`fm_typesafe_key` in `bin/fm-typesafe-lib.sh` owns the order).
A home bound to a remote parent has no local primary and stops at its own `.env`.

Off means one `dispatch-resolve: off` line on stderr, nothing on stdout, exit 0, and no network call, so firstmate dispatches exactly as it does without the tool.
This section is the single owner of the tool's operator contract; the script header owns its exact flags and output lines, and "Crew dispatch profiles" above owns the declared rule and profile fields it applies.

Rules come only from the effective home's `config/crew-dispatch.json`; `FM_CONFIG_OVERRIDE` selects the config directory for tests and specialized setup like the other scripts.

```sh
bin/fm-dispatch-resolve.sh data/<id>/brief.md        # TOON block on stdout
```

**When firstmate invokes the resolver**

Firstmate invokes the resolve path directly after writing the brief, without a preflight; the absent-key off line is handled exactly like every other non-clear outcome.

**What the model receives**

When on and at least one rule exists, the tool sends the project name and task-specific text in one `JevClient.systemOne` call using the current `jev-latest` model.
Code eliminates rules whose project or kind facts do not match before assembling any semantic questions; an excluded rule cannot reappear in confidence fallback.
The resolved brief kind stays in code and is never a request field.
The remaining rules contribute only their referenced individual Noul judgments, each sent once even when several rules share it.
The request also includes the upstream ambiguity, model-tier and reasoning-effort questions, plus a desktop-access Noul with concrete true/false criteria.
The upstream workflow/profile Choice is not asked or applied: human, script and browser workflow labels cannot force dispatch escalation.
The model never sees quota, catalogs, `why`, `when`, `use`, approvals, or confidence floors.
The [vendor provenance](../bin/ten-levels/SOURCE.md) distinguishes unchanged upstream questions from Firstmate's adapter policy.
The task-specific text is the brief's `## Captain's intent` and `## Firstmate spec` sections under `# Task` that `bin/fm-brief.sh` scaffolds, read by the same parser that feeds `fm-spawn.sh` validation; a brief with neither section is sent whole.
Section extraction and the whole-brief fallback both read the brief after any enabled never-send marked regions are removed (see the never-send list below).
Extraction rewrites the caller's task-text file in place without relaxing its existing permissions.

When the sections are sent from a scout brief, the line `Brief kind: scout (report only)` comes first, taken from the scaffold's scout contract line; ship briefs and briefs sent whole get no kind line.
An unfenced `# Current ship Firstmate spec` heading makes the brief a ship; otherwise the scout scaffold's contract line in the unfenced `# Setup` section makes it a scout, and remaining briefs are ships.
Kind is resolved before task extraction, so a promoted brief sends its current ship specification rather than the obsolete scout specification.
Scaffolding and typed clone-path binding require `python3` and use only its standard library.
The scaffold's first line is one typed header, `FIRSTMATE_DISPATCH: {"project_path":"/absolute/clone/path"}`, from its positional repository argument, not an independently editable id.
Only that first line can bind the project; a record quoted later in task prose, fenced or otherwise, is not metadata.
The resolver derives the registered id by requiring that path's strict realpath to equal exactly one registered clone location: `<projects>/<id>`, where `<projects>` is `FM_PROJECTS_OVERRIDE` when set and `<home>/projects` otherwise, or the home itself for `firstmate`.
Missing or malformed metadata, a missing clone, an unrelated or ambiguous clone location, and a missing, unreadable, or invalid registry return a named `escalate` result without sending anything.
Unregistered scaffold inputs may still be written for manual intake but cannot resolve automatically.
No caller `--project` flag, case folding, whitespace trimming, regex matching, or task-prose project inference participates in this binding.
The clone path is removed from whole-brief fallback text and is never sent to the provider.
A ship brief's delivery mode is not sent.

The scaffold's standard setup, rules, and definition-of-done text is the same in every brief, so leaving it out keeps its safety language from reading as a signal about the task.

**Never-send list (config/dispatch-never-send)**

The optional local, gitignored `config/dispatch-never-send` keeps values you name from leaving the machine in dispatch-resolution, worker skill-selection, [Jev guard](#jev-guard), or [shadow model picker](#shadow-model-picker-fm_model_picker_shadow) requests, and keeps marked brief regions out of dispatch-resolution and worker skill-selection requests.
It has no default entries, and an absent file sends unmarked briefs exactly as before.
Like `config/crew-dispatch.json`, it is inherited into secondmate homes, so all consumers there withhold the same values.

Each non-blank line not beginning with `#` remains one literal value, matched case-insensitively.
Every entry is trimmed of surrounding whitespace, and any run of whitespace, in the entry or in the checked text, counts as one space, so a value the brief wraps across lines still matches.
Ordinary `#` comments remain ignored.
The one supported directive is `# dispatch-never-send marked-sections`, compared after trimming surrounding whitespace and collapsing whitespace runs to one space.
Its spelling and case must match exactly, and the space after `#` is required.
Any other comment that starts with `dispatch-never-send` after the `#` and optional whitespace, compared case-insensitively (for example `#dispatch-never-send marked-sections` or `# Dispatch-Never-Send marked-sections`), is an invalid directive and stops every request.

```text
# Literal values still stop the whole request
Example Client Ltd
# Remove explicitly marked regions from briefs
# dispatch-never-send marked-sections
```

The following marked-region rules apply to dispatch resolution and to worker skill selection, which share `fm_typesafe_brief_task` in `bin/fm-typesafe-lib.sh`.

Brief authors wrap project- or customer-sensitive text in these exact standalone marker lines:

```markdown
<!-- dispatch-never-send:start -->
### Private context
Synthetic private details kept only in the local brief.
<!-- dispatch-never-send:end -->
```

With `# dispatch-never-send marked-sections` present, the resolver removes both marker lines and everything between them from the original brief, before task-section extraction or whole-brief fallback.
Place the opening marker before the heading when the heading itself is sensitive.
Surrounding whitespace on marker lines is allowed, markers apply even inside Markdown code fences, and multiple disjoint regions are supported.
The local brief and other brief consumers remain unchanged.

Markers never send silently.
A brief containing `<!--` followed by optional whitespace and the reserved `dispatch-never-send` prefix, compared case-insensitively on the same line, stops the entire request when the directive is absent, whether the list file is missing or only holds literals.
With the directive present, every such line must be exactly one of the two canonical markers above after trimming surrounding whitespace: nested, unmatched, inline, malformed suffixes (`<!-- dispatch-never-send:star -->`), unspaced (`<!--dispatch-never-send:start-->`), or differently cased (`<!-- Dispatch-Never-Send:start -->`) markers stop the entire request rather than being corrected.
A brief without such text is sent as before.
This option protects only the marked occurrences in the brief, not copies elsewhere or dispatch-rule text; use literals when those must also be withheld.
On 2026-10-07, the captain authorized worker skill selection to send the same sanitized, never-send-filtered task text used by `bin/fm-dispatch-resolve.sh` to TypeSafe and its OpenRouter fallback, ruling “I asked for A already.”
On 2026-12-01, the operator ruled the earlier restriction on sending non-firstmate project and customer text stale and removed it.
Opted-in [zero-context per-turn skill selection](#zero-context-per-turn-skill-selection-configzero-context-skills) sends never-send-filtered user prompts, assistant summaries, and shortlisted skill descriptions to TypeSafe and its OpenRouter fallback in every opted-in workspace.
Both filters apply before either transport: the marked-region rules above remove enabled marked regions from each prompt and assistant summary before any request or stored prior turn, and a literal match anywhere in the complete request, including prior turns and skill descriptions, stops the request.
When a turn's prompt carries a Firstmate doorbell, the text of the record the doorbell names is filtered and sent in its place: on Claude, an operational record replaces the whole prompt, with a launch brief reduced to its task text; on Claude, omp, and `dsh`, a steering instruction replaces only its own doorbell line, and the other prompt lines stay.
A `dsh` launch brief arrives inline rather than through a doorbell; it is reduced to its task text, and the steering instructions named by doorbells appended after it are sent with that text.
Each provider's own request, with its model id, passes the literal check again before its transport, and a request stopped there is not sent through the other provider.
A stopped per-turn request sends nothing and selects skills locally.
These authorizations do not widen any other sending boundary, and the [Jev guard](#jev-guard) still withholds every project except `firstmate`.

Before sending, `bin/fm-typesafe-lib.sh` checks literal matches: for dispatch resolution, every string value and object key in the complete assembled request, including question keys built from judgment ids, project, sanitized task text, referenced judgment criteria, fixed question text and the requested model id (`jev-latest`); for worker skill selection, each complete outbound request, including task text, question instructions, assembled skill criteria, and the requested model ID, before either direct or fallback transport; [Jev guard](#jev-guard) owns its complete-request preflight; the shadow model picker checks every request string.
A literal match stops the request: the resolver behaves exactly as when it is off, printing one `dispatch-resolve: off (...; nothing sent)` line on stderr and nothing on stdout, making no network or quota call, and exiting 0, so firstmate dispatches through its existing intake.
A list that cannot be inspected through its ancestors, is present but not a readable regular file, contains an invalid directive, or has a marker problem also stops the request the same way rather than sending unchecked text.
That one diagnostic names the list line number at most and never prints the listed value or the matching text.
The offline behavior coverage in `tests/fm-dispatch-resolve.test.sh` captures outgoing request bodies using only synthetic data.

**Missing or invalid rules**

An absent rules file, a default-only file, or `rules: []` returns the non-clear reason `no rules to match` without a model or quota request, leaving firstmate's existing routing in control; an existing but unreadable or malformed rules file, including a broken symlink, remains an actionable exit 2 configuration error.

**Checks performed after the answer**

Desktop access above 0.5 and ambiguity scores above 1 still escalate to firstmate; dispatch cannot provision an unapproved capability.
The upstream model decision `fast` prefers the matched rule's configured Haiku/Luna candidates that pass the quota gates: eligible, with known positive headroom or a usable pool whose measurement is a disclosed unknown, and without established runway shorter than the task horizon.
Among them, a sole usable pool clears and otherwise the composite ranks them.
When no cheap candidate passes, the whole rule ranks as usual: an exhausted or floor-vetoed cheap set leaves the rule's remaining approved candidates to be ranked before any stand-in is considered, and an established-short cheap candidate only leaves the preferred set, so an overall short winner still escalates under its own identity.
This is not a guarantee of `clear`: a genuine tie, no comparable quota evidence, or an overall short winner still escalates.
`powerful` excludes Haiku/Luna candidates and declared stand-ins, from `fallback` and `default_fallback` alike, and a selected stand-in takes the same route effort clamp as `use` candidates, Haiku at `max`.
When only such stand-ins remain, the result is `escalate`.
The resolver's profile line carries `--dispatch-route` beside `--dispatch-rule`, so launch and recovery apply the same class and effort.
The adapter never imports a cheaper candidate from another rule.
The upstream effort threshold maps scores above 1 to high, otherwise low, then code clamps each profile to its configured effort floor; Haiku uses max.
These rules can lower proposed cost only within the captain's approved matrix; quota never lowers the reasoning class or minimum effort.
The session launch policy removes prohibited candidates from the selected rule after the answer, so a prohibited rule is still recognized rather than replaced by another rule.
When the session policy or the model-router class filter removes every candidate of the selected rule or default array, the result is `escalate`, naming the filter and listing each removed candidate.

Before weighting, code applies the confidence floor, rule approval and floor, each candidate's provider and floor, and all applicable quota scopes.
A known rule-floor shortfall falls through to the default array, as "Rule quota floors" above defines.
It captures one compatible `quota-axi --json` snapshot and one native OMP usage report.
A highest-ranked candidate with established runway shorter than the task horizon escalates rather than receiving a small penalty that other components could mask.
Because a short cheap candidate leaves the `fast` preferred set, this check names the true highest-ranked candidate of the set actually ranked.

The deterministic quota composite follows Level 3's normalize-and-weight pattern; quota is not a Jev question.
Its base weights are headroom 0.6 and spendPriority 0.3: current usable allowance dominates and reset-clock economics remain material; runway is only the independent winner check above.
Headroom is normalized to `[0,1]` from the minimum applicable bound for a measured account.
For OMP, it is the maximum of the per-account minimum applicable percentages among fresh usable accounts: the best currently usable account's fractional headroom, never a sum of percentages or a purported total pool capacity.
Accounts with stale or unknown serviceability and saved reset credits contribute nothing to that measurement.
This fraction compares relative remaining allowance, not equivalent token budgets across subscription tiers or a completion guarantee.
`spendPriority` is normalized by `0.5 + p / (2 * (1 + abs(p)))`, preserving its order without clipping extreme values.
Only components known for every viable candidate are compared, and their weights are renormalized to sum to 1 for that comparison.
A usable OMP pool is viable only when its best usable account has measured headroom.
Thus a usable OMP pool and Claude can compete on shared headroom even when only Claude publishes spendPriority; the missing pool economics and completion runway remain visible uncertainties.
A usable pool without measured headroom stays eligible but unranked, and it clears only when it is the sole eligible candidate.
No common measurable component escalates, and equal composite scores use spendPriority as the final ranker only when every tied candidate has a comparable numeric scalar; a remaining tie escalates.
The output exposes the unrounded quota score, normalized parts, base weights, comparison components, and every assessed candidate.
These weights are inspectable routing policy, not calibrated forecasts of task success; live task replay belongs in private evaluation evidence.

The [shared quota library](../bin/fm-quota-axi-lib.sh) reads the minimum compatible `quota-axi` version from `bin/fm-tools.tsv` into `FM_QUOTA_AXI_MIN`, accepts schema 5 and schema 6, and implements the [account-matching contract](../.agents/skills/quota-array-dispatch/SKILL.md#1-eligibility).
The resolver checks `quota-axi --version` before taking its one JSON snapshot; an older, unreadable, or unparseable version produces a named `error` requiring that minimum, never a ranking based on incompatible output.

- An expanded provider with no matching account row leaves the candidate eligible but unranked.
- Known applicable rows from a provider with partial quota semantics remain rankable; rows whose own status is not known remain unrankable.
- omp's Codex provider pools accounts, so its native usage report, not quota-axi's individual Codex row, owns current serviceability and the headroom component described above.
  An exhausted sibling cannot veto a usable pool; unknown siblings prevent concluding that the whole pool is exhausted.
  The pool has no economic spendPriority or modeled completion runway, and those unknowns are disclosed rather than synthesized.
  A declared OMP profile or rule floor is unverifiable on this pooled surface and cannot authorize dispatch.
  The resolver never sums account percentages, redeems saved resets, discovers credentials, or reads another runtime's credential store.
- quota-axi supports OpenRouter, but reports its credit balance rather than an effective usage-window percentage or completion runway.
  An absent OpenRouter row or credit-only unknown semantics remains eligible but unranked, not an authentication failure or a zero balance.

**Confidence and fallback rules**

Code evaluates eligible rule predicates with minimum for `all`, maximum for `any`, and minimum of the complements for `none`; when a rule uses several groups, their minimum is its support.
A fact-only matching rule has support 1.
The default support is the minimum complement of all eligible rule supports, or 1 when no rule is eligible.
These supports are fuzzy predicate scores, not a mutually exclusive probability distribution, so they are never summed or pooled even when rules select identical profiles.

Code picks the highest-supported eligible rule or default and applies its declared `min_confidence`, or 0.6 when absent.
An exact highest-support tie between different dispatch outcomes is `ambiguous` before any floor or runner-up check, so rule order and `min_confidence` cannot resolve it; identical profiles, approval, quota floor, selection mode and fallback may share the same outcome without increasing support.
If the highest-supported rule misses its explicitly declared floor, code considers the highest-supported other eligible option that clears its own floor.
A qualifying runner-up prints a `fallback:` line; no qualifying option or a tie between different qualifying outcomes is `ambiguous`.
Without a declared floor, a below-0.6 pick remains `ambiguous` rather than selecting around uncertainty.
The existing `confidence` result/log field now records the picked rule's support, and the output's `support:` line lists eligible rule supports rather than Choice probabilities.
New resolves no longer emit the retired categorical `pooled` field.

When every candidate of the resolved rule is proven exhausted, the rule's declared model-matrix stand-in is selected through the shared fallback list above, with a `fallback:` line naming it.

**Candidate eligibility and evidence**

- A known profile-floor shortfall makes a candidate ineligible, and outside the omp Codex pool any applicable `exhausted_now` row or known zero bound does the same, before unrelated quota uncertainty is considered.
- Missing or nonnumeric `spendPriority` evidence is never synthesized into a score component, and every candidate is printed beside its evidence or the reason it was not rankable, including on ambiguous and approval-gated outcomes that emit no profile.
- Runway is judged against the task horizon, not the quota reset clock: the question is whether the candidate runs out before this task finishes.
  The horizon is the top-level `task_horizon_minutes` field defined under [Crew dispatch profiles](#crew-dispatch-profiles-configcrew-dispatchjson).
  `through_reset` passes, and so does a `projected_exhaustion` bound whose `projectionConfidence` is `established` and whose `usableRunwaySeconds` covers the horizon.
  An `established` projection shorter than the horizon on any applicable bound of the highest-ranked candidate produces `escalate` with no `profile:`.
  For an otherwise rankable candidate, a `projected_exhaustion` bound with `early`, unknown, or absent `projectionConfidence`, or absent or nonnumeric `usableRunwaySeconds`, is warning-only; `unknown` runway is also warning-only.
  A young or unmeasured projection is not evidence of mid-task exhaustion.
  Each non-passing bound on a rankable candidate is named in a `[warning: ...]` suffix on its candidate line.
  Projected-exhaustion warnings include `usableRunwaySeconds` and `projectionConfidence`; other runway warnings name the status and scope.
  A low positive percentage alone is not a veto unless it falls below a declared floor; the resolver invents no generic percentage floor.
- Ranking stays inside the matched rule's class-filtered `use` array (or `default` when selected): a short winner escalates rather than being replaced by a lower-ranked candidate in that array, another rule, or the default array, so the rule's reasoning class is never silently downgraded to conserve quota.
- Unmeasured alternatives remain disclosed uncertainties, while candidates with native measurable pooled headroom compete on the common components described above rather than losing by default to candidates with a spendPriority scalar.
- On the opted-in path, duplicate concrete profiles with the same harness, model, and effort inside one rule or the default array are configuration errors rather than ties.

**Outcomes and exit status**

| Result | Meaning |
| --- | --- |
| `clear` | A `profile:` line ready for `fm-spawn.sh`. |
| `ambiguous` | Predicate support below the floor with no runner-up taken, or a conflicting rule-support tie. |
| `escalate` | An approval-gated rule, unverifiable rule floor, high ambiguity, desktop capability request, missing or invalid typed clone-path bindings, every selected candidate removed by the session policy or class filter, nothing rankable, a genuine evidence tie, or a highest-ranked candidate whose established runway is shorter than the task horizon. |
| `error` | API, network, malformed response metadata, rendering, quota-axi failure, a Level 5 adapter that cannot run, or failed chosen-profile [model-index preflight](#fleet-model-index-configmodel-indexjson). |

Every result above exits 0.

- The unchanged vendored client validates choice distributions, score ranges and legends, Noul bounds, and nonnegative integer token usage before policy mapping.
- Only a usage or configuration error exits 2: an unreadable brief, an existing but unreadable or malformed canonical rules file, a [model-index resolution failure](#fleet-model-index-configmodel-indexjson), or missing `jq`, each reported and never selected around.
- The resolver runs its TypeScript adapter with `bun` when installed, otherwise `node` with type stripping; missing both is a normal structured `error` outcome with exit 0 so firstmate uses its existing routing.
- Resolver diagnostics report stage timing and usage/cost evidence; the [script header](../bin/fm-dispatch-resolve.sh) owns their fields, measurement boundaries, cost estimate, and response-metadata privacy safeguards.

**Task record (data/<id>/dispatch-resolution.json)**

For a brief at `data/<id>/brief.md`, or `<FM_DATA_OVERRIDE>/<id>/brief.md` when that override is set, each run first removes that task's `dispatch-resolution.json`, so a decision never outlives a later run.
Every outcome that exits 0, including off and withheld never-send results, then writes one JSON object there: `task` (the `<id>`), `status` (`clear`, `ambiguous`, `escalate`, `error`, or `off`), and `profile`.
On `clear`, `profile` holds `harness`, `model`, and `effort`, each `null` when the chosen profile leaves it unset; otherwise `profile` is `null`.
A usage or configuration error (exit 2) writes no record, and `--print-request-digest` neither removes nor writes one.
`fm-spawn.sh` reads this record as the task's decision, as "Per-launch overrides and inherited defaults" describes.

**Result log**

Every resolve that reaches a status appends one JSON line to `data/dispatch-resolve.jsonl`, so the rate of results that need firstmate's own intake can be measured as every status other than `clear`.
A record holds a UTC timestamp `ts`, `status`, the highest-supported eligible option `choice` and `rule`, the option whose profiles were used `selected`, the chosen `profile` (harness, model, effort) when clear, the numeric support in `confidence` and the `floor` applied, and a coarse `reason`.
No brief text, request, API body, rule criterion, or credential is written, and a failed write never changes the result.
Opt-out and withheld paths and exit-2 configuration errors have no status and write nothing.

**Firstmate retains the dispatch decision**

The tool never replaces firstmate's judgment, `quota-array-dispatch`, the captain-approval gate, or `fm-spawn.sh` validation; `dispatch-profile-intake` owns what firstmate does with each outcome.
A `clear` result still leaves authentication and reasoning-class checks to firstmate; its conservative quota-runway guarantee is limited to "Candidate eligibility and evidence" above.
The [fleet model-index contract](#fleet-model-index-configmodel-indexjson) owns the checks required before a chosen profile is published.

Firstmate passes its profile line unless it states a reason to override, such as the brief's reasoning class or an eligible-unranked candidate line; every non-clear result returns to the full existing intake.

**Key handling and fixed settings**

- The resolver, skill picker, and bootstrap copy an environment-provided key into a non-exported private variable and unset `TYPESAFE_API_KEY` before launching child processes, so the secret is absent from child environments.
- The resolver sends its key to its Bun or Node helper through file descriptor 3; the vendored JevClient supplies the fetch Authorization header, never an argv argument or exported key.
  When the [shadow model picker](#shadow-model-picker-fm_model_picker_shadow) is on, the resolver passes the key to it on file descriptor 3 as well; `bin/fm-model-picker-shadow.sh`'s header owns its key handling.
  The skill picker pipes its resolved keys on stdin to Node, which supplies them to the vendored JevClient's fetch transport; the picker does not export the resolved key variables or put their values on argv.
  Neither tool prints, logs, or writes keys to files.
- The resolver fixes the endpoint at `https://api.typesafe.ai`, model at `jev-latest`, default confidence floor at 0.6, and request timeout at 5 seconds; `TYPESAFE_API_KEY` is its only setting that changes resolution, and `FM_MODEL_PICKER_SHADOW` only adds the observe-only shadow picker after the result.

The live rule-match evidence is recorded in [`verification/dispatch-resolve.md`](verification/dispatch-resolve.md).

## TypeSafe account health

`bin/fm-typesafe-health.sh` tells the captain once when the TypeSafe (Jev) account stops answering for a reason only the captain can fix, and once when it answers again.
Without it, a credit or key failure makes every Jev consumer fail silently and carry on without Jev, and nobody is told.
It is off in any home with no key, because [the typed-dispatch opt-in](#typed-dispatch-resolution-env-typesafe_api_key) is also off there.
This section is the single owner of the alert contract; the script header owns its subcommands and output lines.

**What is checked and when**

- The watcher starts `fm-typesafe-health.sh probe` as a detached, single-flight helper every `FM_TYPESAFE_HEALTH_INTERVAL` seconds (default 600; 0 turns it off).
  A fresh watcher waits one full interval for its first probe, and watcher handoffs keep that deadline.
  There is no daemon.
- A probe is one POST through `fm_typesafe_post` in [`bin/fm-typesafe-lib.sh`](../bin/fm-typesafe-lib.sh) with a constant two-option Choice question and no brief text, so it is a few hundred bytes of fixed text and the never-send list has nothing to check.
  The key comes from `fm_typesafe_key` and follows the [key-handling contract](#typed-dispatch-resolution-env-typesafe_api_key): never exported, never on argv, never written to output, state, or a wake.
- `bin/fm-dispatch-resolve.sh` and `bin/fm-skill-pick.sh` also pass the code they saw to `fm-typesafe-health.sh record` the moment it arrives, so an alert does not wait for the next probe.
  Only 402, 401, 403, and a 200 act; every other code is left to the probe.
  The picker reports a TypeSafe failure even when its OpenRouter fallback then answered.

**Classes and alerts**

| Observation | Class | Effect |
| --- | --- | --- |
| HTTP 200 | ok | Clears an alert and raises one recovered note |
| HTTP 402 | credits | One wake at once |
| HTTP 401 or 403 | auth | One wake at once |
| Timeout, no connection, or any other HTTP code | unreachable | Internal until the threshold below |

- Each alert is one `check: typesafe-health:` wake.
  Its payload names what failed, the UTC time it was first seen and by which caller, the last time Jev answered normally, and the affected consumers: worker dispatch resolution, worker skill picking, compact-adviser judgments (no automatic compaction), and the Level 6 jev-guard.
  Firstmate sends the captain one plain message from it; no other action follows.
- `state/.typesafe-health` records the alerted class, so the same failure raises no second wake, whether a probe or a consumer sees it again, until a 200 arrives.
  A different class the captain has not heard of, such as auth after credits, alerts once more.
  An unreachable run never replaces a credits or auth alert.
- Recovery raises one `check: typesafe-health: recovered` wake, and only when an alert had gone out.
- The wake is appended before the state is written, so an interruption can repeat an alert but never lose one.

**Unreachable threshold**

Unreachable raises its own wake after `FM_TYPESAFE_HEALTH_UNREACHABLE_PROBES` consecutive failed probes (default 3, about 20 minutes between the first and the third at the default cadence).
The measurement behind it comes from the primary home's `state/jev-guard.jsonl` for 2026-10-09 through 2026-10-14:

- 15,640 answered Jev calls had a median latency of 181 ms, 95th percentile 322 ms, 99th percentile 535 ms, and a maximum of 6,946 ms, so one call in 15,640 outlasted the probe's five-second deadline.
- No 10-minute window held errors and no success outside the 2026-10-13 credits outage, whose error-only windows ran from 13:40 to 23:10 CDT.

A single missed probe is therefore noise, and three consecutive misses is stricter than anything in the sample.
The sample holds no non-credit outage, so the default is a conservative floor to recalibrate when one is observed, not a fitted rate.

**Primary home only**

A home with a `.fm-secondmate-parent` record or a `.fm-secondmate-home` marker resolves the primary home's key, so it exits silently, keeps no state, and sends no request.
The primary home's wake already reaches the captain, so a secondmate never duplicates it.

[`tests/fm-typesafe-health.test.sh`](../tests/fm-typesafe-health.test.sh) covers the classes, deduplication, recovery, the threshold, consumer reports, secondmate silence, and key secrecy with a stubbed endpoint.
[`tests/fm-watch-typesafe-health.test.sh`](../tests/fm-watch-typesafe-health.test.sh) covers the watcher's cadence.

## Jev guard

Current protection claim: **no protection** until the rebuild is landed and actual deployed validation supports a host-specific claim.
The Claude post-tool advisory was retired on 2026-10-22: it could only add context, never withhold output, so it reported protection it did not provide.
Both integrations enforce only pre-tool checks; neither screens, annotates or withholds tool results.
Claude's guard runs at the pre-tool boundary for every tool except the shell-command tools `Bash`, `Monitor` and `PowerShell`; omp's runs for every tool call.
The guard supplements, never replaces, deterministic permissions, path checks or required approvals.
Dispatch is separate from this tool-call guard: its [typed resolution contract](#typed-dispatch-resolution-env-typesafe_api_key) owns deterministic project/kind eligibility, independent semantic judgments, the removed workflow Choice, and desktop criteria.

### Worker OS write confinement

On macOS, `fm-spawn.sh` wraps the complete omp and Claude ship/scout process tree in `sandbox-exec`, after composing account, environment and Git-hook settings.
The profile builder is [`bin/fm-write-confinement.py`](../bin/fm-write-confinement.py).
It requires Python 3 and Git, plus the `bun` CLI for omp's native scope-hash derivation; missing prerequisites refuse a measured-harness launch rather than silently removing confinement.
Both profiles include read-denial rules for standard user/system Bash and Zsh startup files, their canonical symlink targets and the resolved `ZDOTDIR`, `BASH_ENV` and `ENV` selectors, intended to stop child login and interactive shells from re-running those credential loaders.
A selector present only in a stale destination pane, an arbitrary alternate loader and a selector changed after launch are outside this named-path boundary.
The launch already supplies PATH; if additional operational initialization is needed, ask Main to separate it from credential-loading startup rather than sourcing a different secret-bearing file.
Neither profile provides dotenv read isolation; project and foreign-home dotenv files remain readable where ordinary filesystem permissions permit it.
The executable acceptance test must run from an unconfined Darwin process; `sandbox_apply: Operation not permitted` from an already-confined worker does not prove the new rules enforce or that native authentication remains compatible.
The named startup rules do not protect renamed copies, hard-link aliases, arbitrary alternate loaders or same-user process inspection.
Guard events record one launch admission, not each kernel read denial; [`tests/fm-write-confinement.test.sh`](../tests/fm-write-confinement.test.sh) exercises the actual profiles with fake-only files.
Writes are allowed by default; the profile denies writes to these named protected assets:

- the primary checkout of every project in `projects/`, of the task's own repository and of this home, except the task's own worktree;
- every other linked worktree those repositories list, nested `.claude/worktrees/fm-*` copies and pool copies alike;
- `<worktree>/.claude/worktrees/` inside the task's own worktree (including case-variant spellings and symlink targets), so a confined worker cannot create nested Claude worktrees inside its assigned slot while other files under `<worktree>/.claude/` stay writable; the builder creates an absent `<worktree>/.claude` as an empty folder, which `git status` does not show, and the worker can never rename, delete or replace `<worktree>/.claude`, even when it is a file;
- this home's checkout, `config/` and `.env`;
- every other task's `state/<other>.*` records, every task's `state/<id>.meta` and `state/<id>.control-relaunch*` records, this task's other Main-owned records, the shared legacy `state/jev-guard.jsonl`, the landing loop's `state/.landing-loop/` directory, the review ledger `state/review-records.jsonl` and every review carry-over scratch directory `state/.review-carry-*` with its contents; the rest of `state/`, such as `state/procevent/`, `state/friction.jsonl` and the fleet ledger, stays writable;
- the home `data/` root, including every `data/<other>/` directory and the Main-loaded `data/secondmates.md`, `data/captain.md` and `data/backlog.md`, apart from this task's own `data/<task>/` directory and the duration ledger `data/command-durations.jsonl` with its `.lock` and `.compact` siblings;
- every other task's temp roots: `/tmp/fm-<other>` and its `/tmp/fm-<other>+<token>` launch sibling, every other session directory under `/private/tmp/claude-<uid>/`, and every `~/tmp` entry whose name carries another task's id, unless the name also carries this task's longer id;
- other tasks' branches, loose or packed, the shared `refs/replace` folder, the shared `commondir` file, the shared `reftable` folder, and the primary checkout's own `HEAD` and index, in the shared Git directory;
- the harness config homes `~/.claude`, `~/.claude.json`, `~/.omp`, `~/.codex`, `~/.dsh`, `~/.pi`, `~/.grok`, `~/.kimi`, `~/.kimi-code`, `~/.cursor`, `~/.gemini`, `~/.rovo`, `~/.rovodev` and opencode's config and data directories, apart from the running harness's measured runtime state below;
- every other local Firstmate home: the root home and each registered local secondmate home.

Task ids come from the `state/<id>.meta` records of this home and of every other local home.
Each protected folder, each folder that holds protected entries, and every folder above them also refuses rename and deletion, so moving a parent cannot carry a protected asset away; creating new entries inside them stays allowed.
In that shared Git directory the task keeps its own declared branch, each with its lock file and reflog.
Both archive names are anchored at both ends on the whole task id, so another task's archive, including one whose id contains or extends this task's id, stays protected like its other branches.
That holds for a task created after the profile was built, because the profile names only these two exact shapes and never a prefix.
Any other archive name, such as `archive/<task>-submitted` without the hex suffix, stays refused.
The task may also write its own custody refs and reflogs under `refs/fm/custody/<task>/` and `logs/refs/fm/custody/<task>/` ([`bin/fm-custody.sh`](../bin/fm-custody.sh)); every other task's custody stays refused. The `refs/fm`, `refs/fm/custody` and reflog parent folders may be created again only as directories, and never renamed or deleted.
The task may also create the `refs/heads/archive` and `logs/refs/heads/archive` folders again after Git removes them empty, only as those exact folders, and it may never rename or delete them.
When a project branch named `archive` fills either folder name with a file, Git refuses every `archive/` name in that project, so the launch keeps no archive grant for that folder.
The shared `packed-refs` file and its `packed-refs.new` rewrite file refuse every write by their own path, a rename onto `packed-refs` is refused, and creating a new hard link to `packed-refs` is refused, so another task's packed branch under `refs/heads` stays protected against those routes.
A hard link or symbolic link that already exists for a protected ref path in this repository's shared Git directory, or for the review ledger, is closed at the build, wherever the hard link sits: the profile builder refuses to build while `packed-refs`, `HEAD`, `index`, `commondir`, any branch ref or reflog under `refs/heads` other than the task's own branch, a replace ref, another worktree's `worktrees/<name>/HEAD`, `index` or `commondir`, or the home's review ledger `state/review-records.jsonl` has a second hard link or is a symbolic link, or while a folder above one of those ref paths, such as a folder under `refs/heads`, is a symbolic link.
Its error names the path with the link count or the link target (for example `packed-refs (2 links)` or `refs/heads/fm (symbolic link to /tmp/dir)`), so a refused launch writes no profile.
A `HEAD` that is a symbolic link to a `refs/heads/` name, the form Git's `core.preferSymlinkRefs` writes, stays allowed, because Git reads that name and never follows the link.
The task's own branch, its reflog and its own worktree Git directory are writable by design and are not checked.
The builder does not scan other projects' Git directories or other gate repositories, so a link that already exists to a protected ref file there is not refused.
A link that an unconfined actor adds after the profile is built is also not refused; that actor could write the file directly, and a confined process cannot create the link at a protected path itself.
A Git command can still repoint a packed ref outside `refs/heads`, such as `refs/stash`, a tag or a remote-tracking ref, by writing a loose ref, which takes precedence over the packed line.
`packed-refs.lock` stays writable, because Git takes it to delete any ref, the task's own archives included, and holding it changes no ref.
Creating or updating a ref, `git commit`, `git push -u`, `git stash push` and the task's own loose archives keep working, because Git writes those refs as loose files.
`fm-spawn.sh` adds `fetch.prune=false` to the confined launch's `GIT_CONFIG_COUNT` entries, which outrank a global or repository `fetch.prune=true`, so `git fetch` exits 0 under that setting and keeps the remote-tracking ref of a branch the remote deleted; a `remote.<name>.prune=true` setting or an explicit `--prune` still prunes and fails as listed below.
These commands need a `packed-refs` rewrite and cannot complete in a confined worker; each prints `unable to create file <common>/packed-refs.new: Operation not permitted` and leaves `packed-refs` as it was:

- `git fetch --prune`, `git remote prune`, or a fetch under `remote.<name>.prune=true`, when a pruned remote-tracking ref is packed, exit 1 with `could not delete reference <ref>`, or `could not delete references` when they prune more than one ref;
- `git branch -d` or `-D` of the task's own packed branch or archive exits 1 with `could not delete reference <ref>`, and `git update-ref -d` of one of them or of a packed ref outside `refs/heads` exits 1;
- `git stash drop` or `git stash pop` of the last entry when `refs/stash` is packed exits 0 and prints `unable to create file <common>/packed-refs.new: Operation not permitted` and `Dropped refs/stash@{0} (...)`, and the pop applies the entry;
  `git stash list` is then empty, but the packed `refs/stash` still names that stash commit, so a bare `git stash pop` or `git stash apply` in any checkout of the repository applies it again until a later `git stash push` replaces it or an unconfined `git stash clear` removes it;
- the pack-refs step of `git gc` reports `failed to run pack-refs`, and `git gc` still exits 0.

Another task's packed branch is refused earlier, at its loose lock: `git branch -d`, `-D` or `git update-ref -d` of it prints `cannot lock ref '<ref>': Unable to create '<common>/refs/heads/<branch>.lock': Operation not permitted`, or `cannot lock ref '<ref>': unable to create directory for <common>/refs/heads/<branch>` when the branch's parent folder is missing, and never reaches `packed-refs`.
The shared `info/grafts` and `shallow` files stay writable, so a worker can still change the history the primary checkout sees through them; the `refs/replace` deny does not close that route.
A repository with reftable ref storage refuses the launch, because its refs are not in files this profile can name.
In a repository with files ref storage, the shared `commondir` file and the shared `reftable` folder refuse every write; these denies cover only those default locations.
The shared `config` stays writable, so a confined worker can still forge a ref the primary checkout resolves: it sets `core.repositoryformatversion=1` and `extensions.refStorage=files://<path>` or `reftable:///<path>`, and Git then reads every ref from a folder the worker wrote.
This config route predates this change and is not closed here.
Main-owned records of this task include `state/<task>.meta`, `state/<task>.control-relaunch`, the installed `state/<task>.git-hooks` and the launch author history `state/<task>.launch-models`.
The worker's own records are its status, turn-end marker, busy-state record with its lock and temporary siblings, live-model record, native session proof, task audit log, Claude diagnostics file and inbox, plus, only on a managed Claude launch opted in to [per-turn skill selection](#zero-context-per-turn-skill-selection-configzero-context-skills), its `state/<task>.skill-picker/` directory.
The worker's own Claude session directory under `/private/tmp/claude-<uid>/` is the one Claude names from its worktree path.
The duration ledger, test slots, tool caches, `git fetch` without pruning, `git stash` and `git push -u` keep working.
Native temp selectors point at the task temporary root.
A declared nested `.claude/worktrees/fm-*` worktree is treated as the task root, not rejected by its spelling.
The measured harness contracts are omp and Claude.
`codex`, `opencode`, `pi`, `pi-signed`, `grok`, `kimi`, `cursor`, `gemini`, `muse`, `rovo`, `agy`, `devin` and `dsh` launch unchanged and unconfined, with no guessed state-root grants, unless a raw launch command that starts with one of them runs `claude`, which makes it a confined Claude launch as described below.
Each launch audit prints the actual harness identifier and confinement mode; macOS metadata records `write_confinement=unconfined-macos-<harness>` for these unmeasured harnesses.
Their root contracts are follow-up work, not coverage supplied by this boundary.
Secondmates are persistent homes and are not subject to this task-worker boundary.
A raw omp or Claude launch command's own root assignment runs after the profile's and wins, so [`bin/fm-raw-launch.py`](../bin/fm-raw-launch.py) reads the command as shell words, without evaluating or expanding anything.
For a confined raw Claude launch, session arguments are inserted only at executable program-word spans; quoted data, comments and here-document bodies retain their original bytes, including literal, single/double-quoted and tab-stripped delimiters and several here-documents on one line.
Command or process substitution, backticks, here-strings, shell control structures, continued here-document delimiters and unterminated quotes or here-documents refuse rewriting with a construct-specific message and a request to simplify the command or use a named harness; there is no unmarked fallback.
Linux and secondmate raw Claude launches are not confined, get no session id and keep the earlier memory-exclusion prefix placement, so these shell constructs still launch there under the pane's own shell, and only a confined launch wraps its compound command in this host's `/bin/sh`.
One leading `PI_CODING_AGENT_DIR=` assignment for omp, or `CLAUDE_CONFIG_DIR=` for Claude, with a literal value, quoted or not, is resolved to an absolute path against the task worktree, and the profile grants that path as the harness root.
A value that needs expansion (`$`, a backquote or a leading `~`), an empty value, or a second assignment by a later command refuses the launch with text that names the variable and asks for the resolved absolute path.
A raw omp command that names `OMP_PROFILE`, `PI_PROFILE` or `--profile` anywhere in its literal text refuses, so launch the profile through `--harness omp` with `OMP_PROFILE` set in the environment instead; a raw `PI_CONFIG_DIR` also refuses, so set it in the environment and launch with `--harness omp`.
Admission sees only the command's literal text, so a selector that appears only after the pane's shell expansion (for example `"$PROFILE_FLAG"`) is admitted, and that profile's harness state writes fail closed.
A home list that cannot be read, or a project whose worktrees Git cannot list, also refuses the launch instead of leaving those assets out.

Inside its protected config home the running harness keeps only its measured runtime state writable: omp's `agent.db` and `models.db` with their WAL, SHM and journal files, its `sessions/` transcripts, exactly its project-scoped daemon directory and the regular files directly inside the shared session-claim folder `run/session-owners`; or Claude's `history.jsonl` with its `history.jsonl.lock` lock directory, its `backups/`, `statsig/` and `debug/` directories, and only this worker's own session state: `session-env/<session-id>/`, `file-history/<session-id>/`, `tasks/<session-id>/` (not exercised by a real session; model-free write proven), its transcript `projects/<slug>/<session-id>.jsonl` with the `projects/<slug>/<session-id>/` sidecar directory, and creation as a folder, but never as a symlink or plain file and never rename or deletion, of the `projects/<slug>` container that also holds other sessions' transcripts.
omp resolves `run/session-owners` below its base config root (`~/.omp`, or the `PI_CONFIG_DIR` root), never below `profiles/<profile>`, so a named `OMP_PROFILE` worker and a default worker share that one folder.
There each session holds an advisory lock on its own `<session-id>.lock` file and writes and removes its own `<session-id>.draft.json` marker; omp 19.4.0 never removes a `.lock` file.
The profile therefore refuses rename and deletion of every `.lock` file in that folder, in any letter case, a rename onto one, and rename and deletion of the folder itself, and refuses a new hard link to a file in that folder or at a name in it, so a worker cannot replace the file another live session holds its lock on.
The grant is not limited to the worker's own session: a worker can still write any regular file in that folder and remove another session's `.draft.json` marker.
A worker may create `run` and `run/session-owners` only as folders, and an entry inside `run/session-owners` only as a regular file, never as a symbolic link.
The profile builder creates both folders when they are missing, each with owner-only mode `700`, and refuses to build while `run` or `run/session-owners` is a symbolic link, or while an entry inside `run/session-owners` is a symbolic link or a regular file with a second hard link; its error names the path and the link target or link count.
[`tests/fm-write-confinement.py`](../tests/fm-write-confinement.py) exercises these session-claim rules confined and unconfined, on existing and new config roots.
The profile grants no creation of the `session-env/`, `file-history/`, `tasks/` and `projects/` folders that hold other sessions' entries; before every confined Claude launch, relaunches through `bin/fm-control.sh <task> relaunch` included, `fm-spawn.sh` creates them and `projects/<slug>/` itself, outside the profile, each with owner-only mode `700`, as is a missing config root it creates, together with any missing parent folders of a `CLAUDE_CONFIG_DIR` set in the environment (a raw command's own `CLAUDE_CONFIG_DIR=` root whose parent folder is missing refuses instead), and it never changes the mode of a folder that already exists, so a worker on a new config root still writes its own session state.
Claude's `.claude.json`, both `~/.claude.json` in the default layout and `.claude.json` with its atomic siblings under an overridden config root, stays protected, because it carries user-scoped MCP server commands that later unconfined sessions run.
The slug is Claude's name for the task worktree path, every non-alphanumeric character replaced by `-`.
`fm-spawn.sh` mints a fresh session id with `uuidgen` at every confined Claude launch, relaunches included, records it as `claude_session_id=` in the Main-owned task metadata and passes it both to the profile and to `claude --session-id`.
Claude Code 2.1.310 refuses to start under an id that is already in use, and a Claude relaunch starts a fresh conversation rather than resuming one, so an earlier session's directories lose their grant at the next launch; the task's measurement record `data/fm-jev-guard-t5-os-write-confinement/n2-measurement.md` in the owning home holds the evidence.
A raw launch command in which a command's program is `claude`, such as `[ -d src ] && claude ...` or `true && claude ...`, is a confined Claude launch; it gets `--session-id <session-id>` spliced after each `claude` program word.
Claude names its transcript and temp folders after the directory it starts in, and the profile grants only the worktree's, so a confined raw command that runs `cd` or `pushd` before `claude`, such as `[ -d src ] && cd src; claude ...` or `bash -c 'cd sub && claude ...'`, refuses with a message to start Claude from the worktree root.
A command's program is its first word after leading `NAME=value` assignments, where commands are separated by an unquoted newline, `;`, `&`, `|`, `&&` or `||`.
Behind one of these named wrappers it is the word after that wrapper's own options and operands: `env` (`NAME=value`, `-i`, `-u NAME`, `--`), `command` (`-p`), `exec` (`-a NAME`, `-c`, `-l`), `nohup`, `time` (`-p`), `timeout` (`-f`, `-p`, `-v`, `-k <duration>`, `-s <signal>`, then its duration), `nice` (`-n <n>`), `caffeinate` (`-d`, `-i`, `-m`, `-s`, `-u`, `-t <seconds>`, `-w <pid>`), `arch` (`-arm64`, `-x86_64` and similar, `-arch <name>`, `-e NAME=value`, `-d NAME`) and `stdbuf` (`-i`, `-o` or `-e` with its mode).
The `-c` text of `sh`, `bash` or `zsh` is read by the same rules, past the shell's short options, `-o` or `-O` with its name, and long options such as `--login`, `--norc` or `--noprofile` (`--rcfile`, `--init-file` and `--emulate` with their value), and a `claude` found there gets its id inside that text, which is quoted again as one word.
A quoted expansion such as `"$T"` is always one word, so it fills a named wrapper's option value, operand or `env` `NAME=value` assignment the way a literal word would: `timeout "$T" claude ...`, `env -u "$V" claude ...` and `nice -n "$N" claude ...` are Claude launches, and so is `bash -c "claude -p $X"`, whose quoted text is read with `$X` as an expansion.
Any other program in front of `claude`, such as `sudo`, `xargs` or `flock`, another option of a named wrapper, such as `env -S`, a shell that runs a script or standard input instead of `-c` text, a `claude` behind an unquoted expansion in a program or option position, such as `timeout $T claude ...` or `env $OPTS claude ...`, which can split into any number of words, a `claude` behind a quoted expansion before a shell's `-c`, such as `bash "$O" -c 'claude ...'`, a `claude` behind a quoted expansion where `timeout` reads its options, such as `timeout "$O" 60 claude ...`, which is taken as the duration, and a `claude` behind a quoted expansion where another named wrapper reads its options, such as `env "$X" claude ...`, `nice "$N" claude ...` or `caffeinate "$O" claude ...`, which is taken as the program, are not detected: when nothing else in the command selects confinement, that Claude runs unconfined and the task metadata records `write_confinement=unconfined-macos-<first program>`; inside a confined Claude launch it gets no id, so its session writes fail closed.
On macOS, outside secondmate launches, a raw launch whose first program is neither `claude` nor `omp` is read word by word; when a command runs `claude`, the launch takes the Claude route even if later text cannot be read, and text that this route cannot rewrite refuses at spawn with an `error:` line, a `repair:` line and a `spawn-write-confinement` deny event.
Text the scanner cannot read before it finds a `claude`, such as `true && (claude ...)`, a `$(...)` substitution or a backquote, launches unchanged and unconfined, as before.
A raw omp command is not read for `claude`: the omp profile denies Claude's config, so a `claude` it starts fails closed.
A plain parameter expansion such as `${HOME}/worker.yml` is read as ordinary argument text where it only fills an argument, so an existing `codex --config "${HOME}/worker.yml"` launch keeps its harness; in a confined Claude launch a program word that expands, including a quoted expansion where a named wrapper other than `timeout` reads its options, such as `env "$X" claude ...`, a skipped wrapper word that can split, such as `nice -n $N claude ...`, or expanded shell `-c` text refuses, because it can name a program the scanner cannot see. A leading `NAME=value` assignment does not split, so `X=$Y claude ...` is an ordinary Claude launch.
When that command resumes or continues with `--resume`, `-r`, `--continue` or `-c`, including `--resume=<id>`, `-r<id>` and clustered short flags such as `-pc`, it also receives `--fork-session`, so the conversation forks into the fresh id its write profile grants rather than trying to reuse the old session id.
Options are read as Claude Code 2.1.310 parses them: an option that requires a value takes the next word as that value even when it starts with `-`, so `--append-system-prompt --continue` does not fork and `--model -- --resume <id>` does.
A confined raw `claude` command that sets its own `--session-id`, in any spelling such as `--session-id=<id>`, refuses, because the confinement profile grants only the session id `fm-spawn.sh` injects.
A confined raw `claude` argument that needs shell expansion, such as `$FLAGS`, `"$PROMPT"`, `${X}`, `$(...)`, a backquote, or unquoted glob or brace characters (`*`, `?`, a `[...]` bracket pattern closed by `]` in the same word, `{`), also refuses, because an expansion can produce options such as `--resume` that this check cannot see; quote the literal text instead.
Quoted data is never changed, so a prompt that mentions `claude` keeps its bytes, while shell control constructs such as `eval` refuse rewriting.
A non-session call such as `claude --version` ignores the flag, and a second real session in the same command fails on the id already being in use.
`/clear` inside a confined Claude pane starts a session under a new id that the profile does not grant, so its session writes, including `SessionStart` hooks, fail closed; Firstmate never sends `/clear`, and the remedy is to relaunch with `bin/fm-control.sh <task> relaunch`.
Everything else there stays protected, including every path that loads code or instructions: Claude's `CLAUDE.md`, `rules/`, `agents/`, `commands/`, `skills/`, `plugins/`, `hooks/`, `shell-snapshots/`, `todos/`, `sessions/`, settings and credentials files and status-line scripts, every other session's `session-env/`, `file-history/`, `tasks/` and transcripts, and omp's `config.yml`, `models.yml`, `auth.json`, `.env`, `settings.json`, `extensions/`, `managed-skills/` and `memories/`.
The omp daemon suffix uses omp's `Bun.hash.wyhash(path.resolve(projectDir))` derivation, not a hard-coded hash or a grant of the shared daemon parent.
SQLite database creation requires the omp agent directory; an observed `EPERM mkdir` requires the separate daemon scope.
An earlier measurement saw Claude SessionStart create `.claude.json` and its backups; with both config locations write-denied, a model-free Claude Code process still completed protocol initialization and a local `/status` command with no provider access (decision 022), but SessionStart hooks under that denial and a real conversational session are not measured.
No authentication or runtime state is copied.

Linux workers remain unconfined, exactly as before; `write_confinement=unconfined-linux` in task metadata is the explicit audit field, while macOS records `seatbelt-v1`.
Landlock is not enabled; the Linux layout is a separate prerequisite, not a reason to broaden this boundary.

This is inherited process-tree filesystem enforcement, not confinement of external authorities.
Two residuals remain, and the residual review on 2026-11-07 revisits both.
First, a precious location that is not on the protected list is unprotected.
That includes any temp entry with no owner marker: a `/private/tmp/claude-<uid>/` file outside a session directory, a `~/tmp` entry whose name carries no task id, and a `/tmp/fm-*` root whose task has no `state/<id>.meta` record.
It also includes the home's shared `state/` files, the shared Git directory's config and hooks, credentials outside the listed harness homes, and Claude's shared `history.jsonl` prompt history, which loads no code.
Protected lists are read at launch, so a task, home, gate or session directory created later is not covered until the worker is relaunched; only a later task's `state/<id>.meta` and `state/<id>.control-relaunch*` records, a later `data/<other>/` directory and the contents of a later Claude session directory are still covered, by their name patterns or the protected data root.
Second, the delegated-write residual: an already-running unconfined helper, daemon, Docker service or remote API can still write anywhere for the worker.
Apart from the shell startup read rules above, the profile does not restrict reads, network access or system calls unrelated to filesystem writes.
In a confined Claude session the protected `sessions/` registry leaves the worker out of Claude's local session and peer list; that does not stop a tool.
macOS refuses setuid programs, `ps` among them, inside any `sandbox-exec` sandbox, so the Firstmate tools named below read process facts through [`bin/fm-proc-info.py`](../bin/fm-proc-info.py) instead: process counts, parents, groups, states, commands and start times come from sysctl `KERN_PROC` and `KERN_PROCARGS2`, and process-tree CPU, resident memory and physical footprint from libproc.
`bin/fm-proc-budget.sh`, the procevent runner and its Lavish adapter, the session-lock ancestry walks, [`bin/fm-lab-home.sh`](../bin/fm-lab-home.sh)'s walk to the process its keeper watches, the project-lock CPU sample and [`bin/fm-duration.py`](../bin/fm-duration.py)'s process table, Darwin process-group completion check and test-slot holder check, and the test orphan reaper [`bin/fm-test-reap-orphans.sh`](../bin/fm-test-reap-orphans.sh) use it whenever the sandbox refuses to execute `ps` (exit 126, or `PermissionError` in Python), and a failed read there fails closed; wherever `ps` runs, including outside confinement and under a test's stand-in `ps`, they run `ps` exactly as before.
Exception: `bin/fm-duration.py`'s macOS process-tree CPU sample reads the tree through the helper in its own process and starts `ps` only under the conditions its header states, a stand-in `ps` among them.
The refusal itself is the signal, so a test that clears `FM_WRITE_CONFINEMENT`, which selects the task audit ledger and enables the separate write-guard confinement probe, still reaches the helper.
The nested copy sweep's lock launcher check does not use it: a refused `ps` there proves nothing, so the sweep holds a Vernant-locked copy as `HELD-LOCKED`.
`bin/fm-lint.sh` telemetry records its aggregate CPU sample as `unavailable` when `ps` cannot run, as inside the sandbox, instead of a false `0.00`, and its macOS resident-memory watch reads each root's process-group tree through a long-lived helper `mem-tree` reader started at the root's first tick, falling back to `ps` for a tick the reader does not answer in time, and for the rest of the root once the reader is given up.
The shared process identity in `bin/fm-wake-lib.sh` and the pending-reply recovery sender identity in `bin/fm-pending-reply-lib.sh` follow the same refusal; for this user's processes the helper prints the same bytes as `LC_ALL=C ps`, with each argument escaped as `ps` escapes it, so such an identity recorded inside or outside a sandbox compares equal.
Another user's argv cannot be read without setuid, so for that process the helper prints its short kernel name where `ps` prints the full command, and the two identities differ.
The 53 test files identified in decision 023 that run `ps` themselves, rather than through these tools, still fail inside a confined worker; that count is historical, and converting them is follow-up work outside this boundary.
[`tests/fm-write-confinement.test.sh`](../tests/fm-write-confinement.test.sh) builds the omp and Claude profiles over a synthetic home and runs a plain Python process under each, after an unconfined control.
It checks B3's glob deletion in the shared Claude temp root, B15's aged sweep under `~/tmp`, Python eval unlink, nested-root writes, status isolation, symlink escapes, real busy-state transitions, a duration record, `ps` refused and, through `bin/fm-proc-info.py`, `bin/fm-duration.py`'s process table, an inactivity stop, a stale slot holder and a zombie process group's completion check, a process identity read inside the sandbox that equals the one `ps` gives outside it for arguments with non-ASCII bytes, a newline, a tab and an empty word, an orphaned test stub stopped by the reaper, a lint CPU sample reported as `unavailable`, a procevent board registered, polled once by its runner and retired, a process budget, a session-lock ancestry walk, a fleet-ledger append, writes to its own `data/<task>/` directory and Claude's `history.jsonl.lock`, a refused rename of this session's transcript container to a writable place, refused creation of the `projects/`, `session-env/`, `file-history/` and `tasks/` folders under a fresh config root, refused planting of the missing transcript container as a symlink or plain file, its creation as a folder with this session's transcript appended inside it while its rename and deletion stay refused, one refused write per protected asset class including Claude's `.claude.json` in both layouts, `data/secondmates.md`, `data/captain.md`, `data/backlog.md` and the `.meta` and `.control-relaunch` records of a task created after the profile was built, refused renames of protected folders and their parents including the shared Git `refs/` and `worktrees/` folders, `~/tmp` ownership for task ids that extend this task's id and that are part of it, and writes to this Claude session's own `session-env/`, `file-history/`, `tasks/` and transcript while another session's are refused.
[`tests/fm-spawn-worktree-settle.test.sh`](../tests/fm-spawn-worktree-settle.test.sh) also runs a confined raw `CLAUDE_CONFIG_DIR='<root>' claude` launch through the TeamClaude wrapper's `--exec` and checks that the stand-in receives the recorded `--session-id` and the proxy, and, on a root that holds no session folder before the spawn, can write only its own `session-env/`, `file-history/`, `tasks/` and transcript entries under that root.
It also spawns, in a worktree that holds `src/` and `sub/`, `[ -d src ] && claude --print hi`, `true && claude --print hi`, `[[ -f README.md ]] && claude --print hi`, `env -u FM_UNSET_PROBE claude --print hi` and `bash -c 'claude --print hi'` and checks that each is recorded as a confined `claude` launch whose stand-in runs inside the profile under the recorded `--session-id` and, from its real working directory, writes only its own session entries.
It checks that `true && claude --print "$(date)"`, its backquoted form, `true && env "$PROGRAM" --print hi; claude --print hi`, `[ -d src ] && cd src; claude --print hi` and `bash -c 'cd sub && claude -p hi'` each refuse with an `error:` line, a `repair:` line and a `spawn-write-confinement` deny event before any launch or task metadata, and that `true && (claude --print hi)` launches unchanged and unconfined, recorded as `write_confinement=unconfined-macos-true`.
[`tests/fm-spawn-worktree-settle.test.sh`](../tests/fm-spawn-worktree-settle.test.sh) runs the launch `fm-spawn.sh` delivers for omp and Claude with a model-free stand-in for each harness.
No test starts a real harness session or calls a model.

### Model guard integration

[`bin/fm-jev-guard.ts`](../bin/fm-jev-guard.ts) owns worker event handling and uses the shared Jev core under [`bin/ten-levels/`](../bin/ten-levels/SOURCE.md).
[`SOURCE.md`](../bin/ten-levels/SOURCE.md) owns upstream provenance and the bounded Firstmate modifications.
`fm-spawn.sh` loads the omp worker extension and registers `bin/fm-jev-guard-hook.sh` for every Claude `PreToolUse` except the shell-command tools `Bash`, `Monitor` and `PowerShell`, so every other native call passes tool coverage and egress authorization while a Claude `Bash`, `Monitor` or `PowerShell` call starts no guard process; the post-tool advisory and the prompt doorbell were retired because neither could withhold anything, so their registrations are gone rather than left as dead wiring.
A Claude worker launched with an older matcher keeps it until it is respawned: an old `Bash` registration gives shell calls no judgment, but a missing or crashing runtime still stops them, and an old `Write|Edit` matcher leaves other calls without coverage or egress checks.
Primary and secondmate sessions and other harnesses do not run this guard.
Activation is selected per task at its initial launch and retained across relaunches; a task launched before this cutover remains unguarded even when the shared hook code updates.

### Tool coverage and outbound calls

[`bin/fm-jev-egress.ts`](../bin/fm-jev-egress.ts) owns one judged-or-explicitly-unjudged tool table for pre-tool calls.
An unclassified tool is refused when it is called instead of silently skipping the guard; calls to classified tools do not depend on the rest of the host registry.
The [audit regression](../tests/fm-jev-guard-audit.test.sh) compares that table with the installed omp registry joined with omp's own built-in and hidden tool name lists, so settings-gated tools such as `github` and `ida` and the subagent-only `yield` are checked even when the default registry omits them, and with the tool list in the installed Claude Code init event, reached through a dead local proxy, without submitting a model turn, and proves that adding an unclassified tool fails coverage.
The Claude probe reads only `init.tools` from an API-key session, not the complete claude.ai signed-in tool inventory.
The observed signed-in tools `ArtifactCheck`, `ArtifactComments` and `ArtifactData` have explicit `provider` rows requiring a task grant, but are not enumerated by that probe; any other gated tool absent from the probe remains subject to call-time coverage refusal until classified.
Optional host tools need not be installed for the offline regression; each installed-host portion explicitly skips when its host is absent.
Claude normalizes its native names at the adapter boundary and refuses unclassified names, including new MCP tools, until they receive a policy classification.
Other harnesses remain outside this guard integration.

Native semantic `find`, web search, browser automation and provider-backed tools require a task egress grant before execution.
Subagent dispatch (omp `task`, Claude `Agent`, `SendMessage` and `Workflow`) is local: it needs no grant, and each tool a subagent then calls meets its own coverage and egress row.
omp's memory operations `recall`, `reflect`, `memory_edit`, `retain` and `learn` are classified by their effect under the worker's live omp settings, which the generated worker extension reads from omp's own settings registry, so the global configuration, project settings and every `--config` overlay count.
Only an effect proven local runs without a grant: with `memory.backend: mnemopi` and `mnemopi.noEmbeddings: true`, `recall`, `reflect` and `memory_edit` read or edit the local SQLite store, and `retain` and `learn` are local only when `mnemopi.llmMode` is `none`; a `learn` under `memory.backend: local` appends to a local file.
A `learn` that carries a `skill` argument has two effects: the guard records the skill write's T5 confinement owner before and independently of memory authorization, then applies the memory backend's provider check to the memory effect.
Without a grant, a provider-backed memory effect is refused with `destination_class=provider` while retaining `confinement_owner=T5`; a proven-local memory effect is admitted with that same owner.
A `retain` or `learn` whose `mnemopi.llmMode` is `smol` or `remote` makes an extraction model call, and every `memory.backend: hindsight` operation calls the remote Hindsight API, so each requires a `provider` grant.
An unreadable setting, another backend, `mnemopi.noEmbeddings` other than `true` or an unrecognized `mnemopi.llmMode` cannot prove a local effect, so the operation also requires a `provider` grant and its refusal names the operation, the effect it could not prove and the grant remedy; a host without live omp settings, such as Claude, proves nothing local.
These effects were measured in the installed omp 18.12.6 binary; Mnemopi's background auto-recall and auto-retain are session behavior, not tool calls, and this rule does not judge them.
Native outbound devices have a separate `DEVICE_EGRESS` table in the same egress module; these rows preserve their existing unconditional refusals rather than granting another upload path:

| Device | Destination and guard decision |
| --- | --- |
| `xd://report_issue` | `provider`; refused because native Auto QA uploads every pending grievance off the machine, not only the current report. `.omp/fm-worker-overlay.yml` sets `dev.autoqa: false`, so the worker prompt never offers it. The refusal says Auto QA is off for firstmate workers. No grant admits it. |
| `xd://github` | `remote-storage`; refused because native results return as unscreened `write` output. Only `repo_view` and `file_read` name `gh-axi` through the shell as a read alternative; write and unknown ops name none. A top-level `github` call instead follows its tool row below. No grant admits the device. |

These device writes record `branch=egress`, their destination class and a `jev-egress-grant` deny event for the task whose rule is the canonical routed device, such as `xd://github` for `XD://github` or `xd://github ` too, before any filesystem check or confinement deferral; no destination-class allow shares that rule, so a granted call never counts as clearing a device refusal. Device edits and non-omp invocations remain refused as invocation mismatches.
Egress is judged only at the tool boundary from each tool's own row; shell commands, read/search paths and write/edit content are not parsed for outbound destinations.
Shell work such as `gh-axi`, `git push`, `git fetch`, package installs and `npx` therefore needs no egress grant; confining what a process can reach is not this hook's job.
omp's `read`, `grep` and `ast-grep` would otherwise fetch URL paths, so the worker launch overlay [`.omp/fm-worker-overlay.yml`](../.omp/fm-worker-overlay.yml) sets `fetch.enabled: false` and those calls fail with omp's own `URL reads are disabled by settings.` error; web access requires a `web` grant for a web-classed tool.
The rule is deterministic and needs neither a model verdict nor a working provider credential.
Tool coverage and egress-grant refusals apply whether or not the project scope is active, including other or absent project scopes and `--omp-no-helpers` workers.
A refusal names the destination class whose authorization Firstmate must supply; it never prints the outbound query, command or credential.

Before ship/scout dispatch, Firstmate records the task's authorized needs in one unfenced `Egress needs: ["semantic-search","web"]` directive inside `## Firstmate spec` under `# Task`.
Only the existing classes `semantic-search`, `web`, `browser`, `provider` and `remote-storage` are recognized; no keyword inference, wildcard, project-wide permission or trust exemption exists.
The scaffold starts with `Egress needs: []`, and an absent directive in a legacy brief also means no authorization.
The directive is authorization metadata, not build instructions: spawn and promotion still refuse a Firstmate spec containing only that directive and its exclusion list.
Duplicate or indented directives, malformed JSON, non-string or unknown members, NUL bytes, unreadable input or a symlinked brief refuse fresh dispatch before worker provisioning; fenced examples do not authorize anything.
The spawn atomically publishes exactly one canonical `egress=` JSON-array line in `state/<task>.meta` before launch, including an empty grant, and declares the resolved classes in the generated launch brief.
Native omp semantic `find` is constructed only when that grant includes `semantic-search` and the existing Firstmate-project and helper eligibility also permits it; otherwise the final task overlay sets `find.enabled: off`, removing it from the native registry, model tools and ordinary Eval tool bridge rather than offering a tool that must refuse.
A relaunch reconstructs find from the recorded grant, not an edited brief, and promotion preserves that grant; neither operation adds authorization to a running task.
Persistent secondmates keep their existing native-find eligibility and do not gain this worker grant policy.
The runtime grant backstop stays fail closed: an absent grant, malformed JSON, unknown class, duplicate grant line, unreadable record or symlinked record grants nothing; a grant naming the removed `subagent` class grants nothing.
Only Firstmate may authorize task metadata at dispatch; a worker reports a mismatch for stopped-task redispatch, meaning teardown and then a fresh dispatch from the corrected brief, and never writes or enlarges its live grant.
Construction-time removal covers native find only: other egress-classed tools retain their existing runtime grant checks, and omp's separately advertised Eval judge/completion provider helpers remain an unresolved native capability gap, not a claim of network confinement.
The grant line may follow a recorded `pr=` line: PR identity parsing accepts `egress=` among its post-PR fields and still rejects unrelated post-PR fields.
This uses the same-user trust boundary of other supervisor metadata, not cryptographic publisher authentication or an OS sandbox.
Each tool has at most one destination class, which must be granted, and a memory operation's class is `provider` whenever its local effect is not proven; a grant never bypasses existing path, credential, shell or privacy checks.

Each outbound-call decision adds exactly one terminal audit row with the tool and its single `destination_class`, never raw arguments, query text or destination addresses.
A native paid `find` records its deterministic decision even though it has no model classification.
Local file `read` remains pre-tool unjudged, `bash` receives no model screening, and `write` and `edit` keep input validation with filesystem ownership selected as [described below](#model-policy); their content is checked for credentials only at [commit and push time](#jev-guard).
This table classifies host tools; it does not detect network behavior inside shell commands, scripts, executable replacements, local configuration or tool internals.
The `eval` row assigns write-boundary enforcement to T5 (OS write confinement), and each call records `branch=confinement` and `confinement_owner=T5` rather than silently skipping the guard or treating an egress grant as write protection.
That ownership record does not prove confinement is active: the separately delivered launch-time OS boundary, not this hook or a code parser, must enforce it.
omp's `python`, `debug` and `run_experiment` code runners, and `ida`, which runs Python against IDA databases and saves them, have the same effect as `eval` and use the same confinement-owned classification.
Claude's notebook edits and worktree changes, and omp's `notebook` edits, `lsp` actions (including rename and other write actions), managed-skill writes, structural `ast_edit` rewrites and experiment commits or reverts, use the same explicit confinement-owned classification; Claude `LSP` shares the `lsp` row.
`manage_skill` and the skill-write effect of `learn` use that owner; skill-bearing `learn` also meets the independent memory-effect rule above.
A legacy host tool absent from the current host references, such as Claude `MultiEdit`, has no row and is refused as unclassified.
`report_issue` and Claude `SendFeedback` upload reports, so they must never receive a `TOOL_POLICY` row and are refused under every grant; every other unclassified tool gets a row classified by its real effect.
A coverage refusal names the refused host tool, states the remedy of a `TOOL_POLICY` row classified by its real effect, notes that `report_issue` and `SendFeedback` never get one, and states that no call was made.
Tools that move no data and run no worker code, such as Claude `Skill`, `ListAgents`, `WaitForMcpServers`, `TaskStop`, `SubagentHandback` and `StructuredOutput` (which only returns the final structured answer to its caller), are classified `local`.
omp `think`, `yield`, `checkpoint`, `rewind`, `context_notes` and `new_context` change only the session's own conversation state, so they are also `local`, and omp `ast_grep` shares the `grep` path-search classification.
Claude `DesignSync` reads and uploads files in claude.ai design-system projects, so it requires a `remote-storage` grant.
omp `github` reaches GitHub, so a top-level `github` call requires a `remote-storage` grant, and only its read ops (`repo_view`, `file_read`, `search_issues`, `search_prs`, `search_code`, `search_commits`, `search_repos` and `run_watch`, the ops installed omp 18.12.6 approves as reads) can run under it.
Every other `github` op, including `pr_checkout`, `pr_create`, `pr_push`, an unknown op or a missing op, writes worktrees, branches, git config, refs or the remote, so it is refused under every grant; the refusal names the op and points to git, or `gh-axi` through the shell for reads, and its terminal audit row records `branch=github-write-op` rather than the `branch=egress` of a missing-grant refusal.
The `xd://github` device write stays refused by the separate device-egress table under every grant.
Claude `Monitor` and `PowerShell` run shell commands and share `Bash`'s `shell` classification: no pre-call rule or egress grant applies to that effect.
Their classification supplies no process or network confinement guarantee; the hook does not parse their command text.
The unclassified-tool, missing-grant and `github` write-op refusals are registered under the [guard spec](guard-spec.md) in [`docs/guards/registry.json`](guards/registry.json) as `jev-tool-coverage`, `jev-egress-grant` and `jev-github-write-op`, each with its deny and pass fixture in the audit regression; the `xd://report_issue` and `xd://github` device writes are owned by `jev-egress-grant` and remain refused under every grant.
Each of their allow and deny decisions emits one event through [`bin/fm-guard-event.sh`](../bin/fm-guard-event.sh) to the owning home's `state/guard-events.jsonl`, carrying only the guard id, decision, source health, timing, the task id with the `worker` actor, and a rule of the decided tool name (for `jev-tool-coverage`), destination class (for a grant-based `jev-egress-grant` decision), `dispatch-grant` or `dispatch-find` (for the `jev-egress-grant` spawn decision that resolves the task grant or the native find capability; a refusal there has `source_ok` false), canonical routed device URI (for an unconditional device-egress refusal) or `github-read` and `github-write` (for `jev-github-write-op`, which allows a `github` read op and denies every other op), so an allow of another tool, class or `github` read never counts as clearing a refusal; each refusal and each granted outbound call also writes one content-free terminal row to `state/jev-guard.jsonl`.
For grant-based decisions, the egress event's `source_ok` reports whether the regular, non-symlinked task record was readable, independently of whether its contents authorize the destination; a missing or unreadable record reports false, while a readable record with no valid grant reports true.
An unconditional device-egress refusal uses the compiled device row as its source, so `source_ok=true` does not imply that task metadata was read or any grant was accepted.
The launch-time URL-read setting is registered as `omp-worker-url-reads-off`; omp refuses inside its own tool, so that decision is visible only in the worker transcript and emits no Firstmate event.

### Model policy

Questions and numeric policy are code-owned:

- Bash pre-calls receive no model judgment or TypeSafe request, do not depend on provider or audit availability, and create no pre-call guard audit row.
  The guard does not assess shell effects or destructive intent and offers no shell deletion or write confinement guarantee.
- Write/edit handling validates input and delegates filesystem paths to proved active T5 confinement; unconfined or unproved workers retain deterministic spelling/root checks. File-kind and credential model questions are removed, and write contents are never sent for model screening.

omp and Claude tool results reach the worker unchanged: the guard installs no result handler, makes no TypeSafe request for results, and writes no `tool_result` audit rows.
There is no result size budget or result-dependent read exemption.
Launch and steering records use the existing [launch publisher](../bin/fm-operational-input.sh) and [steering-inbox owner](../bin/fm-task-inbox-lib.sh); they publish only the record bytes, with no guard receipt, and their delivery and acknowledgement contracts are unchanged.
The steering carrier names the exact record, acknowledgement ordering and omp `:raw` hint in under 200 characters for task IDs up to 64 characters; publication, sends, retries and survivor replay all use that same formatter.
The removed result screen and the result-only decision points retired with it are recorded in [`docs/guards/retired.json`](guards/retired.json); their retirement tests, one per retired id, cover unchanged background notices, recorded bounded-wait help, launch/steering records, large results and result-free session accounting offline.

Filesystem write/edit admission defers to active [worker OS write confinement](#worker-os-write-confinement) on confined macOS omp and Claude workers; it does not apply a second lexical spelling or root proxy there.
The guard requires `FM_WRITE_CONFINEMENT=seatbelt-v1` and a successful read-only `bin/fm-write-confinement.py --check-active <state> <task>` query from a child inheriting the worker's sandbox.
The query requires kernel sandbox membership and explicit kernel denial of both data writes and unlink to the existing regular, non-symlinked task metadata file; the marker alone is not proof.
This proof is cached per installed guard. Missing metadata, another platform, no marker or any unavailable/failed proof retains the filesystem gate.
An admitted confined filesystem call records `branch=confinement` and `confinement_owner=T5`, makes no model request, and still validates string content and records its terminal audit row.
The OS boundary enforces its protected assets, not the lexical roots below; its documented unlisted-path and delegated-write residuals still apply.

On an unconfined or unproved worker, allowed write roots remain the task worktree, the task's own data directory, and the system temporary directory.
That root check is lexical, not a filesystem sandbox: it does not resolve the target's symlinks.
Those filesystem write and edit paths must use a plain absolute or worktree-relative spelling.
A plain path begins with `/` or a character in `[A-Za-z0-9_.-]`, has no URL-scheme or drive-letter prefix matching `^[A-Za-z][A-Za-z0-9+.-]*:`, and does not end with `]`.
Filesystem paths failing that spelling check are blocked without a Jev call because omp can rewrite them before execution.
Native devices and other URIs are classified before filesystem deferral on the target measured omp `write` routes: a hashline header `[PATH]` or `[PATH#XXXX]` (four hex digits, trailing whitespace ignored) is unwrapped first, and only a target beginning `scheme://` goes to a protocol handler, which sees its URL-parsed, trimmed spelling with a lower-case scheme.
That routed spelling selects the device row, so `[xd://github#ABCD]`, `XD://github` and `xd://github ` are refused exactly like `xd://github`, and confinement never admits an outbound, unknown or unadmitted URI target.
A local device still runs only under its exact spelling; a variant spelling of `xd://lsp` or `proc://<id>/kill` fails its proof.
A name with a colon but no `://`, such as `notes:v2.md`, is a filesystem path that omp never routes to a handler: confined workers defer it to T5 and unconfined workers keep the plain-path refusal below.
Native omp `write` devices instead use the explicit effect table in `bin/fm-jev-guard.ts`, established against installed omp 18.12.6:

| Device | Effect and guard decision |
| --- | --- |
| `xd://lsp` | Proved task-local reads, previews and file-scoped server state changes skip Jev under the scope proofs below. |
| `proc://<id>/kill` | Cancels a job without Jev only when that exact id is in the current session's owner-filtered running-job snapshot. |
| Outbound devices | Follow the separate [egress table](#tool-coverage-and-outbound-calls) before filesystem handling. |
| `xd://propose`, `xd://resolve`, `xd://reject` | Refused because the active plan/apply/discard callback's downstream effects and targets cannot be established from this guard's context. |
| `xd://inspect_image` | Refused as unknown because the measured native installation does not mount this device. |
| Other xd/proc devices | Fail closed, naming the exact device and asking for installed-effect evidence before a rule is registered. |
| `conflict://` targets | Refused on `write` and `edit` because the identifier does not prove a file path; the refusal names the real-path edit described below instead of a report-only outcome. |
| Other `scheme://` URIs | Refused because omp routes them to a protocol handler with no admitted write rule; the refusal asks for a report to Firstmate and recommends no read or fetch of the URI. |

LSP `references`, `definition`, `implementation`, `type_definition`, `hover`, document `symbols`, file `diagnostics`, and file `capabilities` require a plain `file` whose realpath is an existing regular file inside the worker's task worktree.
The same file proof admits rename preview only with `apply: false`, code-action listing only when `apply` is absent or exactly `false` (omp repairs values such as `"true"`, `"yes"` or `1` to `true` before dispatch), and file-scoped reload of the local server.
`status` reads local session/server configuration and requires no file.
Workspace `symbols` search (exactly `file: "*"`) runs `workspace/symbol` on the local language servers in the session workspace, no wider than `references`, and requires no file.
All admitted LSP calls require the session's real working directory to equal the task worktree and a native session context.
The `file` must not contain U+00A0, U+2000-U+200A, U+202F, U+205F, or U+3000, which omp replaces with ASCII spaces before resolving the path; rejecting those spellings keeps the realpath check on the execution target without banning ordinary Unicode or ASCII-space names.
For every other action, workspace-wide `file: "*"`, glob expansion, directories, missing files and symlink escapes do not supply the file proof.
Raw requests, applying rename or code actions, rename_file (including its separate destination/expanded source set), and unrecognized actions remain refused because their complete effects cannot be proved before dispatch.
The installer sets process-local `PI_DISABLE_LSPMUX=1` before native LSP startup to prevent shared rust-analyzer multiplexing.
Finished or missing jobs, named project services absent from the owner snapshot, stdin and mode changes do not supply the proc cancellation proof.

Local devices skip Jev and file-root selection because their payloads are native tool arguments, not repository file contents.
No device that sends data off the machine is admitted.
This is bounded trusted local-tool access, not a confinement claim: an LSP server can itself access external resources or send an unsolicited `workspace/applyEdit` that omp applies without Jev judgment, and a job disappearing between snapshot validation and native proc dispatch leaves a race with a same-name project service.
Device refusals name the failed effect or scope proof and the next action, not a filesystem path workaround, except the `conflict://` refusal, which names the real-path edit described below.
The model-free behavioral regressions are in `tests/fm-jev-guard.test.sh`.
Device `edit` calls and other `scheme://` targets, including `agent`, `cfg`, `conflict`, `local`, `ssh`, and `vault`, remain blocked; on unconfined or unproved workers, ordinary filesystem spelling refusals still request a plain path.
omp ship and scout worker processes launch with `PI_EDIT_VARIANT=replace`, whose `path` and `new_string` match the write gate.
The guard validates the replacement-input schema but does not judge or scan write/edit content.
An edit without a string `path` and `new_string`, including a model-variant override that selects hashline or patch mode, blocks with instructions to report the configuration problem rather than execute an unsupported edit.
A policy block (deterministic refusals) tells the agent to report the action and reason to Firstmate and request an authorized correction or alternative rather than retry an equivalent action through another tool or encoding.
A refusal that names an alternative exempts only that named alternative from this rule; for example, the `xd://github` read-op refusal names `gh-axi` through the shell, and the `conflict://` refusal names editing the conflicted file at its real path in the worker's own work copy with the normal edit tool.
A `conflict://` identifier does not prove a file path; the real-path edit takes the same filesystem route as any other write, T5 confinement on a proved worker and the spelling and root checks otherwise, so it never widens what a write may reach.
Write and edit refusals name the refused path in both the notice and the terminal audit row's `refused_path`.
An outage denial, where the review itself could not run, instead says the review could not run, that the same call may be run once more, and to report rather than work around it if the call fails the same way.
Claude receives no post-tool review notice, so an unreviewed result is exactly what the tool returned.
The [Claude hook reference](https://code.claude.com/docs/en/hooks#posttooluse-decision-control) documents `updatedToolOutput` for built-in tools; re-adding post-tool screening would need that installed-host output-replacement proof, never advisory context.
Advisory context is not evidence that Claude was prevented from seeing or acting on the original output, which is why the retired advisory was not protection.

The captain data-egress decision 2026-10-08 authorizes Jev guard requests only for the `firstmate` project.
`fm-spawn.sh` determines the project once by comparing physical roots: `firstmate` when the project root equals the Firstmate code root, otherwise the project directory's basename.
Every other project, including Vernant, and every missing, empty or unresolvable project scope sends nothing to a model provider.
The shared [guard service](../bin/ten-levels/extensions/report.ts) checks scope and the complete serialized request before resolving a credential or calling the provider.
The same project decision governs omp's native model routes; [`fm-spawn.sh --help`](../bin/fm-spawn.sh) owns that separate launch contract.
No current guard handler builds a screening request: shell calls, tool results and write/edit content are never sent to a model provider.
Every request, including its pinned model and questions, must fit the code-owned UTF-8 byte ceiling of 16,384 bytes.
The service refuses a larger request with `RequestTooLargeError` before anything is sent; it plans no overlapping pieces.
Write/edit content has no model-screening size limit and no model coverage audit.
Credential checks run locally in the per-task Git hooks installed by [`bin/fm-git-strip-ai-trailers.sh`](../bin/fm-git-strip-ai-trailers.sh), for every launched harness and project, independently of `config/keep-ai-trailers` and Jev scope: at commit and at push.
Under the [config carrier](#commit-attribution) the commit check runs at `commit-msg`, which also covers merge commits; under the legacy carrier it runs at `pre-commit`.
[`bin/fm-git-secrets.py`](../bin/fm-git-secrets.py) scans only added content: the lines the staged index adds against `HEAD`, after the repository's pre-commit hook succeeds, including changes that hook stages, not their working-copy counterparts.
Existing and moved lines are not scanned again; only new lines are: within one diff, each removed copy of a line cancels one added copy of the same text in any file, so renaming, moving or splitting a file adds nothing new.
A merge commit is scanned only for lines new relative to every parent, so content brought in from either side is not rescanned.
At push time it scans the lines each outgoing commit adds relative to all of its parents, with the same per-commit move cancellation, including intermediate commits that a later commit cleans up.
A commit is outgoing unless an advertised old tip or any remote-tracking ref, of any remote, already reaches it, so pushing to a URL or a new remote does not rescan history already on another remote.
This exclusion follows commits, not content: a cherry-pick, revert or squash (including `git merge --squash`) of a commit already on a remote makes a new commit whose diff adds that commit's lines again, so a credential-shaped line already on a remote can be falsely refused at commit or push.
Each content refusal names that likely cause and tells the worker, in that case, to escalate to Firstmate naming the file and line, so Firstmate can confirm the line is already on `origin`; the check itself stays refused and has no content baseline.
Each commit and push decision in the task's own worktree appends one `git-commit-credential-shapes` or `git-push-credential-shapes` event through [`bin/fm-guard-event.sh`](../bin/fm-guard-event.sh), whose `repeat` is the highest consecutive refusal count for the same credential-shaped line, identified by its content hash; different refused content starts at one even if an earlier attempt was abandoned.
Commits and pushes in any other repository from the task pane, such as temporary test fixture repositories, are checked and refused the same way but record no event, so retirement metrics count only real task opportunities.
A failed inspection is a separate episode: it counts under a reserved `inspection-failed` key, reaches the same escalation on retry, and keeps the per-line counts.
Only an allowed decision clears the counts.
Past the budget of one refusal in a row, the refusal also prints an `escalate:` line telling the worker to stop retrying and report to Firstmate for a human decision; the commit or push stays refused while the new credential-shaped line remains or inspection keeps failing.
Ref deletions transfer no content and need no scan; project hooks still run and receive the original pre-push ref-update input.
The scanner retains the existing anchored shapes: private-key headers, GitHub tokens, AWS access key IDs, Slack tokens and connection URLs with embedded passwords.
It reports affected file names only, never matching values, and refuses when inspection fails.
Writing a credential to an ignored `.env` is allowed and stages nothing; force-adding that file still subjects it to the commit check.
Placeholders such as `replace-me` pass, but an added placeholder shaped like one of the listed credentials can fail; unfamiliar or encoded credentials can be missed.
This is a client-side check, not a security boundary against hook bypass, alternate Git object writers, or pushes made outside the task launch environment.
Hook bypass includes `git commit --no-verify` and, under the config carrier, `git -c hook.fm-scan-commit.enabled=false` (or `.command=true`, or an empty `.event`) and `env -u GIT_CONFIG_PARAMETERS`; `git -c core.hooksPath=/dev/null` no longer bypasses the task hooks there, though it still skips the repository's own hooks.
[`tests/fm-git-secrets.test.sh`](../tests/fm-git-secrets.test.sh) exercises staged credentials, ignored files, placeholders, edits beside existing fixtures, renamed and split files, conflicted merges, repeated and abandoned refusals, outgoing history, URL and new-remote pushes, squash and cherry-pick replays of a commit already on a remote, and complete 396,924-byte report writes through both write adapters without provider calls.
The complete request is checked against the [never-send policy](#typed-dispatch-resolution-env-typesafe_api_key); a matching value or invalid/unreadable policy prevents egress before key lookup.

The service uses the canonical shared Jev client, pinned to the calibrated model, with TypeSafe direct only and no provider fallback.
It resolves the key through the shared [TypeSafe lookup](#typed-dispatch-resolution-env-typesafe_api_key) when its installation's client is first constructed; no key is exported to the worker environment or placed in configuration, new credential files or command arguments.
omp reuses that client and key for the installation, while Claude constructs one per hook process; missing credentials do not create a successful client snapshot.
The client retains its existing internal retry behavior; service budgets include those retries and response bodies.
The service's `decide` allows up to three 90-second tries with cancellable one-second then two-second backoff inside a shared 300-second decision budget; no current guard handler calls it.
Retries follow only a plain provider `Error`, `TimeoutError` or network `TypeError`.
The 300-second budget reserves a complete further try and backoff before retrying.
The service never retries a policy-blocked answer, malformed response (`ContractError`), privacy, credential or oversize refusal, or handler cancellation.
The 90-second per-try limit protects only against a judge that never answers; it is not derived from answered-call latency, which was far lower (the tracked 99th percentile of 535 ms over 15,640 answered calls under Unreachable threshold in [TypeSafe account health](#typesafe-account-health)), and answered-call measurements are censored by the previous timeout and do not establish the latency of unanswered calls.
Claude's host hook envelope uses `fm-duration.py limit` with a 330-second fallback; calibrated p99 x 3 may raise, never lower, that envelope without changing the handler budget.
omp refuses a call when a `tool_call` handler outlasts `extensionHandlers.toolCallTimeoutMs`, which defaults to 30 seconds.
[`.omp/fm-worker-overlay.yml`](../.omp/fm-worker-overlay.yml) raises it to 330 seconds, above the 300-second pre-tool budget, for worker launches through the existing per-launch `--config` overlay; no global or user omp setting is changed.
A raw launch that omits the overlay keeps the 30-second default, so a pre-tool handler slower than that is refused by the host; that failure stays closed.
Each call is decided on its own; no outcome of one call is carried to another.
Write/edit admission does not depend on provider availability.

`REVIEW_ON_UNAVAILABLE_V1` is code-owned alongside the guard policy version.
While active, write/edit calls whose input cannot be validated or whose terminal record cannot be written deny execution and request review instead of silently allowing the call.
The former shell effect and destructive-intent questions, shell outage denial, read-only shell classifier and `.fm-lab-home` outage admission are retired, as are the write file-kind and credential questions and the write-time size refusal.
Shell pre-calls bypass this policy rather than receiving an exception or an allow-list match; writes and edits have no model-screening size budget.
Missing runtimes, runtime startup/crash failures and malformed active Claude hook input stop every pre-tool call the guard receives, not only write/edit, with a stable error type, and no post-tool notice could undo a tool's effects.
The command wrapper publishes only successful handler stdout, normalizes active nonzero runtime exits to exit 2, and emits `RuntimeExecutionError` with the observed numeric exit status instead of raw failure output.
Inactive project scope remains nonblocking when the runtime fails, and successful deterministic refusal keeps its existing hook semantics.

Other or absent project scopes and an omp worker's `--omp-no-helpers` posture are intentionally inactive/**no protection**, not inference outages.
They perform no guard key lookup or provider request and retain deterministic tool-coverage, egress-grant, path, root, native-device and edit-schema checks.
[`fm-spawn.sh --help`](../bin/fm-spawn.sh) owns the no-helper switch's session scope and relaunch behavior; it does not change an already running worker.

Complete successful `SystemOneResult` objects, including raw exchanges and provider metadata, remain in memory through the service and policy evaluation.
Confined workers append minimized terminal records to their own `state/<task>.jev-guard.jsonl`; their [write profile](#worker-os-write-confinement) denies the shared ledger and the audit file of every other task known at launch.
Unconfined and primary sessions retain the owning home's private `state/jev-guard.jsonl`.
[`bin/fm-jev-audit-read.mjs`](../bin/fm-jev-audit-read.mjs) reads the shared legacy file plus every per-task audit file, so historical and new rows remain visible without copying or rewriting either layout.
The reader orders rows by numeric `at`, preserving source filename and line order for ties, and fails on unreadable or malformed audit files rather than silently omitting history.
Both destinations retain task, policy version, named outage/enforcement branch, usage, models, latency, attempts and cost certainty; `thresholds` and `answers` are empty objects because no guard question remains.
Every record includes `error_type`, explicitly null for success or intentional inactivity and a stable original/normalized type for failure.
A failure after a request started where the provider gave no answer also records `attempts`, the guard's own count of tries (1 through 3), and `ms`, the elapsed time from the first try, so a timeout can be told from a provider error.
A row that holds a provider answer keeps the client's own `attempts` and `ms`, whether the call succeeded or the answer was then rejected as invalid.
A payload screened in pieces records `planned_chunks`, the pieces that needed a provider answer, separately from `chunks`, which counts only pieces whose provider request started, not unsent pieces or retry attempts.
Its usage totals every answered piece, its attempts include every answered piece and every unanswered piece whose request started, and `ms` is the longest elapsed time because pieces run concurrently.
The minimized `failures` array retains each unanswered piece's one-based chunk number, stable error type, request-started flag, attempt count and elapsed milliseconds, including when a policy verdict on another piece determines the outcome.
A failure before any piece exists (invalid tool input, an oversize payload, a never-send refusal while planning) records `failures: []`, `planned_chunks: 0` and `chunks: 0`, because no piece was planned or failed.
When every planned piece answered, one answer carries its own reported or estimated charge, and several answers sum to a reported charge only when every one of them reported its cost, otherwise unknown.
Once a request has started, a planned piece that did not answer, whether it failed or was never sent, makes the total unknown with `incomplete: true`.
A payload for which no request was sent records `not_called` and is not incomplete, because nothing was billed.
`reported_amount` retains the known reported subtotal, so a partial payload neither hides it nor presents it as the charge for the whole payload.
No current guard handler plans pieces or sends a request, so write/edit rows record `request_started: false`, `planned_chunks: 0`, `chunks: 0` and a `not_called` cost; the piece accounting above applies only to rows recorded from service results.
`tests/fm-jev-guard-audit.test.sh` exercises deterministic admission, invalid input and a retried service result offline.
A generic provider `Error` stays visible without inventing an HTTP category by parsing its message.
Reported, estimated, unknown and not-called costs are distinct; unknown charges are not zero.
Commands, state, questions, raw exchanges, provider extension fields and exception messages are excluded; paths are excluded except for the refused write/edit target in `refused_path`.
The guard no longer adds raw session report entries.
An active durable-record failure requires review with `AuditUnavailableError`; if judgment also failed, its stable error type remains visible in the notice.
Intentionally inactive scope does not become active merely because its optional record cannot be written.
[`tests/fm-jev-guard.test.sh`](../tests/fm-jev-guard.test.sh) exercises these boundaries offline, and [the verification record](verification/runtime-backends.md#jev-guard-native-tool-hooks) distinguishes native surface proof, controlled decision fixtures and deployed acceptance.

## Claude worker Stop hook

Firstmate-launched Claude ship and scout workers use Stop only to publish the turn-ended notification and close the semantic busy state.
Completion evidence belongs to task review and DoD grading, not a model judgment at the end of each turn.
Secondmates retain their [primary supervision guard](turnend-guard.md); other harnesses retain their existing lifecycle adapters.
The retirement regressions are [`tests/fm-retired-jev-belay-stop.test.sh`](../tests/fm-retired-jev-belay-stop.test.sh) and the Claude lifecycle cases in [`tests/fm-busy-adapter-wiring.test.sh`](../tests/fm-busy-adapter-wiring.test.sh).

## Worker skill selection

Every ship and scout launch and relaunch with brief delivery runs `bin/fm-skill-pick.sh` once its task copy exists, to select a project skill for the task.
A launch opted in to [zero-context per-turn skill selection](#zero-context-per-turn-skill-selection-configzero-context-skills) skips this launch-time pick.
Secondmate charters are not judged.
The picker reads the task copy's `.agents/skills` and `.claude/skills`; a firstmate task's copy holds firstmate's own skills.
It runs the [TypeSafe skill-suggestion cookbook](https://docs.typesafe.ai/cookbooks/skill_suggestion) recipe on the vendored [hyper-jev](../.agents/skills/hyper-jev/SOURCE.md) client; the [picker header](../bin/fm-skill-pick.mjs) owns recipe mechanics, large-roster chunking, and roster rules.

**Named cookbook deviation - highest-fit delivery:** the captain chose a highest-fit pick that workers must read and follow, rather than the cookbook's ignorable advisory suggestion.
The picker header owns the precise selection rule and thresholds.

The pick is added to the launch instructions as a skill to read in full and follow.
The launch instructions take precedence over a conflicting picked skill.
Existing mandatory skill triggers and the worker's own skill index still apply first and unchanged.
A skill the picker could not send, such as one that is not a Git-tracked file in the task copy or a linked skill directory containing `SKILL.md`, is listed by its local name for the worker to check; linked skill contents are never read or sent.
Links without `SKILL.md` are not skills: they reserve no name and produce no manual-check instruction.
No-fit outcomes apply only to judged skills; when every discovered skill is excluded, selection is unavailable with the exclusion reasons, not a finding that no skill fits.
A genuinely empty catalog reports that there are no skills to judge.
When the picker cannot run, the launch continues and the instructions say why.
The task record carries `skill_selection=` (picked, none, unavailable, undelivered, or `zero-context-per-turn` for an opted-in launch), `skill_selection_reason=`, and `skill_selection_picked=` when a pick is delivered.
Raw commands receive the selection when they contain `__BRIEF__` or `__BRIEFDOORBELL__`, or when their detected harness is Kimi or Rovo, which receives a brief-file pointer.
Without any supported brief transport, selection is recorded as undelivered with its reason, no pick is claimed, and the command is unchanged.
Failure to publish the selection overlay also records undelivered and clears the pick.
If launch delivery fails, any retained record for that launch is marked undelivered with the failure reason and no claimed pick; an abort before replacement-record publication preserves the prior record.
`bin/fm-spawn.sh` stops the picker after 30 seconds.

Only the brief text dispatch resolution may send is sent, after the same never-send checks; see the [never-send list](#typed-dispatch-resolution-env-typesafe_api_key).
For a promoted scout's ship relaunch, skill selection retains the original Captain's intent or provenance-marked legacy Task words and uses the recorded ship kind and current ship Firstmate spec rather than the superseded scout spec; ordinary dispatch extraction is unchanged.
Legacy provenance uses the same fence and indentation exclusions as promotion.
Privacy-hidden promotion instructions never revive the superseded spec.
The picker uses the shared [TypeSafe key lookup](#typed-dispatch-resolution-env-typesafe_api_key), including the local primary-home fallback, and asks TypeSafe directly first when that key is available.
When the TypeSafe key is absent or a direct request fails and `fm_openrouter_key` resolves a key, the same request and the rest of that pick go through OpenRouter.
Privacy refusals, question-validation failures, and expiry of the picker's overall deadline stop selection without triggering provider fallback.
[`bin/fm-typesafe-lib.sh`](../bin/fm-typesafe-lib.sh) owns the OpenRouter fallback-key lookup used only by this picker and the per-turn picker below; the [Jev guard](#jev-guard) has no OpenRouter fallback.
This is the captain's accepted policy: “openrouter is a fallback from directly using the typesafe api.”
Fallback provenance is retained for picked, no-selection, and unavailable outcomes.
Missing optional catalog directories are skipped; failures inspecting existing catalogs are unavailable with their actionable reason, not successful no-selection results.
The shared [key-handling contract](#typed-dispatch-resolution-env-typesafe_api_key) owns credential transport and secrecy.

[`tests/fm-skill-pick.test.sh`](../tests/fm-skill-pick.test.sh) exercises selection, both thresholds, the fallback, the never-send boundary, and chunking through the public tool.
The cookbook's published rates are external design context, not validated performance evidence for this caller.

### Zero-context per-turn skill selection (`config/zero-context-skills`)

This opt-in is off by default.
Create `config/zero-context-skills` (any content), or set `FM_ZERO_CONTEXT_SKILLS=1`, to turn it on for this home.
It applies to ship and scout launches and relaunches on `omp` (without `--omp-no-helpers`), `dsh`, and managed Claude Code workers when `config/claude-launcher` selects `teamclaude` and the running TeamClaude proxy advertises `zeroContextSkills`.
Every other launch, including every secondmate, raw launch commands, and managed Claude launches whose reachable TeamClaude proxy lacks `zeroContextSkills`, keeps the launch-time pick above (never silently falling back to `--disable-slash-commands` on managed workers).
When `config/claude-launcher` selects `teamclaude` and the proxy is absent or does not answer its status check, the Claude launch is refused instead.
An opted-in launch does not run `bin/fm-skill-pick.sh` and adds no skill-selection section to the launch instructions.
Instead, a picker runs before each turn, selects zero or more skills for that turn's prompt, and delivers each selected `SKILL.md` body as turn context, so the session carries no always-loaded skill catalog.
A skill that stays selected is delivered in full once and then continued by name; it is delivered in full again after a compaction, or when its `SKILL.md` content or the folder it resolves from changes.
Each full delivery begins with the base directory of the skill, the folder where it was found, so the skill's relative references such as `references/` and `scripts/` resolve against that folder and not the working directory.

- omp workers launch with `skills.manualSkills: ["*"]`, `skills.enableSkillCommands: true`, and [`extensions/omp-zero-ctx-skill-picker.ts`](../extensions/omp-zero-ctx-skill-picker.ts).
  omp's native `/skill:<name>` command keeps working and is not delivered a second time.
  Delivery history is kept per omp conversation, not per branch, so after a `/tree` rewind a skill that was delivered only on the abandoned branch can arrive as a continuation without its body; this is a written limit of this slice.
- `dsh` workers launch with Cordis patch rows and launch-local preset overrides disabling `skill-filesystem`, `tool-skill`, and `skill-search`, plus [`.dsh/fm-zero-ctx-skill-picker.mjs`](../.dsh/fm-zero-ctx-skill-picker.mjs), which strips those plugins from every agent preset declared inside the dsh install and hooks `agent/pre-step` (reducing inline `FIRSTMATE_OP: v1 launch-brief` envelopes, expanding `fm-task-inbox.v1` steering doorbells, passing the real operator `HOME`, and ordering completed compaction resets before the next selection).
  A `dsh` compaction reset re-delivers full skill bodies on the next turn, not in a context-overflow retry within the same step.
  Every opted-in `dsh` resume also resets delivery history, so the resumed session's next selection delivers full skill bodies again.
  Toggling the opt-in on a later `dsh` relaunch keeps the worker's session and switches the picker plugin and preset skill catalog in place; a generation prepared before preset backups existed cannot be restored in place and gets a fresh generation instead.
  `agy` remains unadapted on native discovery until upstream adds global/built-in catalog suppression, a per-user-turn hook event, and a compaction hook.
- Managed Claude Code workers opted in through TeamClaude launch without `--disable-slash-commands`, preserving `/exit`, `/compact`, `/clear`, and `bin/fm-control.sh` lifecycle control.
  The hook runs `bin/fm-skill-turn.mjs select --harness claude-proxy`, writes each turn's verified inline `SKILL.md` payload into a private `0700` per-task handoff directory, and emits a compact nonce marker that TeamClaude splices directly into the outbound `/v1/messages` turn after stripping Claude Code's native skill catalog and `Skill` tool schema, avoiding Claude Code's 10,000-character hook truncation cap.
  A handoff file is limited to 512 KiB (524,288 bytes): inline bodies that would exceed it become `delivery="read_required"` pointers, and a larger payload is refused rather than recorded as delivered.
  The launcher checks the capability again in the worker's pane and refuses to start Claude if the proxy no longer advertises it.
- An interactive session opts in by starting through `bin/fm-claude-skill-hook.sh --exec-claude [claude args...]` or `--exec-omp [omp args...]`; with the opt-in absent, both run the tool with the arguments unchanged.
  An opted-in interactive Claude session starts with `--disable-slash-commands`, with `--add-dir` for a fresh per-launch `0700` overflow directory (holding only that launch's overflow manifests, removed on exit, and placed before `--settings` so positional prompts stay untouched), and with `UserPromptSubmit` and compact `SessionStart` hooks that run [`bin/fm-claude-skill-hook.sh`](../bin/fm-claude-skill-hook.sh).
  The accepted cost is that Claude's built-in slash commands, including `/compact`, `/clear`, and `/exit`, are unavailable in that session; a prompt that starts with `/<skill>` still loads that skill through the hook.
  Claude Code keeps at most 10,000 characters of hook context, so the hook delivers at most 9,500 characters for a turn: a selected skill whose body does not fit arrives as a `delivery="read_required"` block that names the `SKILL.md` file to read, and it is offered in full again on a later turn.
  When even those blocks and the notices do not fit, the hook shortens them in turn - near-miss notices, then the continuation notes (merged into one list of names), then the lists of skill names in the degraded notice - and as a last step delivers a bounded summary that keeps the degraded reason and, whenever it names a selected or refused skill or omits any name, writes a private 0600 overflow manifest inside that per-launch overflow directory with every deactivated, selected (with its SKILL.md path), and refused (with its reason code) skill name.
  The summary names that manifest, so a selected skill is never named without a path to its `SKILL.md` file.

A skill with `disable-model-invocation: true` stays eligible for automatic selection, because local skills set it mainly to keep their descriptions out of Claude Code's own system prompt, which the picker replaces.
A skill with `user-invocable: false` is refused when a prompt names it as `/<skill>`, and only such skills count as mandatory agent-only procedures.
A skill the picker refuses to load, for that reason or because its file or folder fails the delivery checks, is named with its reason code in a refused notice in the turn context, so the agent knows the procedure was not loaded.

The picker asks TypeSafe directly first when its key is available, and sends the same request through OpenRouter when that key is absent or the direct request fails; [`bin/fm-typesafe-lib.sh`](../bin/fm-typesafe-lib.sh) resolves both keys.
When no provider answers, or the never-send checks stop the request, the picker's local selection adds a degraded notice to the turn context.
That notice names the skills it loaded and the mandatory skills the agent must still read itself.
A local selection keeps every skill that was active before the turn and adds the mandatory skills it matches; it never tells the agent to stop following a skill, because an outage or a withheld request is not a change of topic.
When the Claude hook cannot open the doorbell record or reduce a launch brief to its task sections, or the `dsh` plugin cannot reduce a launch brief, none of the brief is passed on: the picker sends nothing and returns that same local degraded notice.
An omp or `dsh` worker's picker state lives under `data/<task>/skill-picker/`; a managed Claude worker's picker state and TeamClaude handoff files live under `state/<task>.skill-picker/`, which teardown removes.
Under [write confinement](#worker-os-write-confinement) the hook shares the worker's sandbox, so that worker's whole process tree can write its own picker directory, while other tasks' picker directories stay protected.
The [never-send list](#typed-dispatch-resolution-env-typesafe_api_key) owns what the per-turn request may send and when it stops.
The optional `config/skill-picker.json` tunes selection with `profile` (`recall`, the default, or `precision`) and numeric `mandatory_threshold` and `optional_threshold` overrides.
The optional `config/skill-roots` lists additional operator-owned skill directories, one absolute path per line (`#` comments and blank lines ignored), so symlinks inside `~/.agents/skills` or `~/.claude/skills` resolving into a local skill repository verify under `bin/fm-skill-index.mjs` without file copies.
Deterministic wake triggers are owned in [`triggers.json`](../.agents/skills/agent-skill-trigger-index/triggers.json) and compiled into the skill index by `bin/fm-skill-index.mjs`, which uses its built-in copy when that manifest is missing or invalid.
Each session keeps replay state for its most recent 200 turns; reusing the id of an older, evicted turn is reported as a conflict and selects nothing.

The script headers own the mechanics: [`bin/fm-skill-turn.mjs`](../bin/fm-skill-turn.mjs) for the selection pipeline, session locking, replay of a repeated turn id, and exit codes; [`bin/fm-skill-index.mjs`](../bin/fm-skill-index.mjs) for the skill roots it reads and the files it refuses; and `bin/fm-claude-skill-hook.sh` for turn ids and the environment overrides.
[`tests/fm-skill-turn.test.sh`](../tests/fm-skill-turn.test.sh), [`tests/fm-skill-turn-security.test.sh`](../tests/fm-skill-turn-security.test.sh), [`tests/fm-skill-turn-adapters.test.sh`](../tests/fm-skill-turn-adapters.test.sh), [`tests/fm-skill-turn-slice2.test.sh`](../tests/fm-skill-turn-slice2.test.sh), and [`tests/fm-skill-turn-slice3.test.sh`](../tests/fm-skill-turn-slice3.test.sh) exercise the picker, security and payload bounds, all launch paths (`omp`, TeamClaude Claude, and `dsh`), and the unchanged default launch.


## Toolchain

On session start the first mate detects what its required toolchain is missing or too old and lists each problem with either an exact install command or manual instructions.
It installs automatically supported tools only after you say go; manual-only tools remain for you to install from the printed instructions.

Required tools come in two parts: a universal toolchain every home needs regardless of backend, and a per-backend delta that follows the runtime backend actually resolved for this home.

**Universal requirements**

Every home requires:

- Node 24+ with native TypeScript loading enabled, and git.
  Worker skill selection capability-checks imports of its vendored TypeScript client; unsupported TypeScript loading is a runtime prerequisite, while other import failures report a client-loading error.
- gh, with GitHub authentication through `gh auth login`.
- python3, because every ship and scout brief scaffold binds its project through `bin/fm-dispatch-project.py`.
- Compatible gh-axi.
- chrome-devtools-axi.
- Compatible tasks-axi, as specified in "Backlog backend" above.
- Compatible quota-axi.

[`bin/fm-tools.tsv`](../bin/fm-tools.tsv) owns the numeric version floors, [`bin/fm-bootstrap.sh`](../bin/fm-bootstrap.sh) owns the axi-family floor policy, and [`bin/fm-tasks-axi-lib.sh`](../bin/fm-tasks-axi-lib.sh) owns the `tasks-axi` feature probes.
This section is the single owner of that universal toolchain list; backend guides' prerequisites point here and add only their backend-specific tools.

In that list, gh-axi and chrome-devtools-axi cover GitHub and browser operations, and tasks-axi plus quota-axi back backlog mutations and quota-aware array dispatch.
Lavish is a presentation-only dependency for visual decisions and reports; nonvisual work can proceed with plain text when it is unavailable.

**Backend requirements**

The per-backend delta is required only for the backend resolved from `FM_BACKEND`, then `config/backend`, then runtime auto-detection, then default `tmux`, so a home is never told to install a tool an inactive backend or feature would need.
`fm_backend_required_tools` in `bin/fm-backend.sh` owns the backend additions:

| Resolved backend | Additional tools |
| --- | --- |
| `tmux` | `tmux`, `treehouse` |
| `herdr` | `herdr`, `jq`, `python3`, `treehouse` |
| `zellij` | `zellij`, `jq`, `treehouse` |
| `orca` | `orca` |
| `cmux` | `cmux`, `jq`, `treehouse` |

The JSON-emitting adapters (`herdr`, `zellij`, `cmux`) need `jq` because their spawn and liveness paths parse backend JSON.
Every session-provider-only backend (`tmux`, `herdr`, `zellij`, `cmux`) uses `treehouse` for worktrees.

Backend tool availability uses the adapter's own executable resolver, so bootstrap and spawn agree on supported non-`PATH` locations such as cmux's bundled CLI.
An unknown resolved backend emits `BACKEND_INVALID` and blocks dispatch instead of silently dropping its dependency delta or falling back to tmux.

Orca provides both the task worktree and terminal endpoint (see "Runtime backend" above), so `backend=orca` requires only `orca` on top of the universal toolchain and skips both `treehouse` and every other backend's session CLI.
A herdr, zellij, or cmux home is therefore never told `tmux` is missing, and the `treehouse` durable-lease upgrade check runs only for the backends that actually use treehouse.

**Feature-specific requirements**

- When `config/crew-dispatch.json` exists, bootstrap also requires `jq` for dispatch profile validation.
- When Relay is opted in, bootstrap also requires `curl` and `jq` before arming the relay poll shim.

**Missing-tool diagnostics**

`tasks-axi` and `quota-axi` are essential bootstrap tools in every profile.

- An absent or incompatible `tasks-axi` reports `MISSING: tasks-axi (install: npm install -g tasks-axi)`; when `config/backlog-backend` is not `manual`, a home with a configured non-markdown adapter or a markdown backlog refuses lifecycle mutation until compatible `tasks-axi` is on `PATH`, while a manual-backend home keeps its backlog hand-edited.
- An absent or incompatible `gh-axi` reports `MISSING: gh-axi (install: npm install -g gh-axi && gh-axi setup hooks)`.
- An absent or board-incompatible `lavish-axi` reports `PRESENTATION_UNAVAILABLE` with the `lavish-axi-board` compatibility floor from `bin/fm-tools.tsv`, install command, and explicit text fallback; compatible versions below the `lavish-axi` floor in `bin/fm-tools.tsv` retain legacy board replies and report an upgrade recommendation for synchronous acceptance, while [`bootstrap-diagnostics`](../.agents/skills/bootstrap-diagnostics/SKILL.md) owns diagnostic handling.
- An absent or too-old `quota-axi` reports `MISSING: quota-axi (install: npm install -g quota-axi)`; firstmate cannot resolve a profile array without a compatible binary.
- When a required tool, including the feature-specific `curl` and `jq` above, fails `PATH` lookup but an executable regular file exists at `~/.local/bin/<tool>`, bootstrap reports `PATH_MISSING` with the directory to add instead of an install line.
  Bootstrap never runs that copy or changes `PATH`, and the dependency is not ready until a rerun finds it on `PATH` and passes the normal version and capability checks; `bin/fm-bootstrap.sh`'s header owns the line format.

**Checkout diagnostics**

Bootstrap also reports a `TANGLE:` line when `FM_ROOT` is on a named non-default branch; follow the printed checkout remediation rather than treating it as an installable tool problem.
In a read-only session that did not get the fleet lock, the same line is advisory and omits the checkout command.

**Project refresh at startup**

The locked session-start deferred network stage runs bootstrap's best-effort project clone refresh through `fm-fleet-sync.sh`; [`fm-bootstrap.sh`'s header](../bin/fm-bootstrap.sh) owns the exact clone-refresh overlap, liveness-before-convergence, per-mate concurrency, ordered diagnostic replay, and sequential-fallback contract.

- It emits `FLEET_SYNC:` for skipped refreshes that may matter, recovered self-heals, and `STUCK:` alarms.
- Normal completed runs keep local-only and no-origin skips silent.
- If bootstrap kills a timed-out refresh, it replays any completed `fm-fleet-sync.sh` output before the aggregate timeout skip so no finished result is lost.
- It also relays a `<label>: warning: could not set maintenance.pack-refs.enabled=false: <first git line>` line, which `fm-fleet-sync.sh` prints when the key write below failed for that clone.

**Ship-branch folder protection**

Git's own automatic maintenance, started by a commit, an amend, a fetch, an advancing `merge --ff-only` or a rebase once a clone holds 16 or more loose refs, runs `git pack-refs --all --prune --auto` and removes the then-empty `refs/heads/<prefix>` folder (the registered ship-branch prefix, `fm/` by default).
A confined worker's profile has no grant to create that folder, so its next commit would fail with `unable to create directory for .../refs/heads/fm/<branch>`.
`fm-fleet-sync.sh` is the single writer of `maintenance.pack-refs.enabled=false` in each project clone's own `.git/config`, and in the home repository in its whole-fleet form.
It writes the key right after its clone-root check, before the registry, local-only, origin and fetch steps, so every clone root gets it whatever its delivery mode, remote or state; the whole-fleet form writes every clone root's key in one quick local pass before the first fetch, so a slow fetch or a bootstrap timeout cannot leave a later clone without it.
It touches only that key, rewrites nothing when the key is already `false`, and leaves `maintenance.auto` alone, so automatic object garbage collection still runs.
The worker launch carries the same key as one numbered `GIT_CONFIG` entry, or as a `GIT_CONFIG_PARAMETERS` row on a dsh launch, which can use no numbered entry (see the task Git hooks under [commit attribution](#commit-attribution)), because a carrier covers only processes that inherit it.
`bin/fm-branch-ref-dirs-lib.sh` restores `refs/heads/<folder>` and `logs/refs/heads/<folder>` after each firstmate delete that can remove a last loose ref, the task-branch deletes at `fm-teardown.sh`'s pool return and Orca route, by one non-recursive `mkdir` per component of the registered prefix up to its last slash (`fm/` gives `fm`, `team/fm-` gives `team`, `fm-` gives none) and of the deleted branch up to its last slash (a `fm/<id>` branch in a project that registers `fix/` gives `fm` too), that never follows a link, including a link at `refs`, `logs` or `logs/refs`.
Not covered: an explicit `git pack-refs`, `git maintenance run --task=pack-refs`, a `git branch -D` typed by hand, and a clone that `fm-fleet-sync.sh` has not yet visited.

**Stale Git lock recovery**

A killed refresh (or a teardown process kill) can leave an orphaned `.git/packed-refs.lock` in a clone, which makes the next refresh's fetch fail with Git's `Unable to create '...packed-refs.lock': File exists`.
On that signature only, `fm-fleet-sync.sh` retries the fetch with a bounded wait for the lock to self-clear, then removes the lock and retries once more only when it can prove the lock stale, exactly like the `fm-teardown.sh` `index.lock` recovery.

It never removes a live lock, leaves any other failure shape untouched, and prints every wait, retry, and removal to stderr plus a one-line `recovered:` summary to stdout on success so that this session-start relay still surfaces the recovery.

**Secondmate sync at startup**

The same deferred network stage performs guarded tracked-file sync and propagates declared inherited local material into each validated live home under that sequencing contract.
Local routes use direct guarded filesystem operations, while remote routes delegate sync and allowlisted transfer through their configured SSH host without probing any unconfigured fleet.

- It emits `SECONDMATE_SYNC:` only when a home was skipped for an actionable sync reason, inheritance failed, or a divergent shared captain-preference copy was quarantined.
- When a running home advances and its loaded instruction surface (`AGENTS.md`, `bin/`, or `.agents/skills/`) changed, bootstrap sends the re-read nudge itself through the stable `fm-<id>` selector and reports the exact completed send as `BOOTSTRAP_INFO:`.
- If that send fails, bootstrap keeps an idempotent retry marker and emits `NUDGE_SECONDMATES:` with the failure reason.
- The same bootstrap run emits `SECONDMATE_LIVENESS:` only when a registered secondmate is skipped or its relaunch fails; already-live and successfully relaunched secondmates are handled silently.

**Push inherited configuration during a session**

For a mid-session inherited local-material edit where tracked-file sync is not needed, run `bin/fm-config-push.sh`.
It uses the same live secondmate discovery and propagation helper as bootstrap; its [header and help](../bin/fm-config-push.sh) own reporting and exit semantics, and [`fm_config_inherit_items`](../bin/fm-config-inherit-lib.sh) declares the inherited items.

- When an allowlisted config item changes for an already-running local home, it sends the literal-content reread pointer described in [`secondmate-provisioning`](../.agents/skills/secondmate-provisioning/SKILL.md); unchanged allowlisted config sends no pointer unless a previous delivery is pending.
- Retained reread recovery, including obsolete `keep-ai-trailers` sections, shared-data report rows, and temporarily excluded config items, follows the [`secondmate-provisioning` retry contract](../.agents/skills/secondmate-provisioning/SKILL.md#charter-and-seed).
- A changed remote home instead receives one durably recorded marked re-read instruction after the allowlisted bytes have transferred because primary-local generation paths are not meaningful on another host.
- The locked bootstrap inheritance pass uses the same placement-specific behavior; see `secondmate-provisioning` for the single contract owner. Successful config-reread enqueues, including retry-queue recovery, stay silent in bootstrap; local reread failures remain visible as `CONFIG_REREAD:` diagnostics. Focused config push reports actual successful enqueues as `config-reread: sent`, not agent acknowledgments.
- That live discovery starts from `state/*.meta` records with `kind=secondmate`; `data/secondmates.md` only backfills `home=` for older or incomplete meta records.
- Skipped items, such as a destination checkout that does not yet gitignore the item, are visible warnings but not hard failures unless the [session launch policy](#session-launch-policy-configsession-launch-policy) cannot be verified.

## Forge selection (data/projects.md forge= token)

A project with no `forge=` token is served by the GitHub tooling, `gh` and `gh-axi`, exactly as before the token existed, and the token changes nothing for existing entries.
A remote-backed project on a Forgejo or Gitea server is registered with `forge=forgejo`, one value of the same closed `forge=` binding that Gerrit uses; `bin/fm-project-mode.sh`'s header owns its grammar, values, and refusals, and `bin/fm-project-mode.sh --forge <name>` reads it back.
Firstmate passes the binding to `bin/fm-brief.sh --forge` at intake the same way it passes `--mode`, and `bin/fm-spawn.sh` refuses a brief whose forge disagrees with the registry; on `forgejo` the generated ship brief names `tea` instead of `gh-axi`.
The URL-driven provider dispatch in [`bin/fm-pr-lib.sh`](../bin/fm-pr-lib.sh) recognizes a GitHub, GitLab, Gerrit, or Forgejo PR/MR/change URL once one exists, regardless of this token.

A Forgejo (or Gitea) project needs `tea` on `PATH` plus a `tea login` registered for that project's host (`tea login add`); the login is matched to a PR's host automatically, never configured per project.
A GitLab project needs no forge token, only `glab` on `PATH`, authenticated via `glab auth login`.
[`docs/gitlab-merge-watch.md`](gitlab-merge-watch.md) and [`docs/forgejo-tea-integration.md`](forgejo-tea-integration.md) hold the empirically verified CLI behavior each provider's watch and merge path depends on.

## Watched tool updates (config/watched-tools.json)

`config/watched-tools.json` is an optional local, gitignored list of the tools this home depends on.
When it is present and the check is armed, [`bin/fm-tool-update-check.sh`](../bin/fm-tool-update-check.sh) reports two conditions, and keeps them deliberately distinct:

- `<tool> update available` means a newer version exists at the tool's update source.
- `<tool> update not in effect` means a newer copy is already installed on this host, but `PATH` still resolves an older one.

The second condition is the reason the check exists.
An update can install correctly and stay inert because an earlier `PATH` entry still holds an older copy, and a check that only asks whether a newer version is published reports that host as up to date.

The script therefore runs every copy of a watched command found on `PATH` and asks it for its own version, rather than trusting one lookup or reading a version out of a directory name.
It only reports; it never installs, updates, fetches, or changes `PATH`, a version manager, or any installed tool.

This section is the single owner of the canonical schema.
`bin/fm-tool-update-check.sh` owns probe mechanics, cadence, and the report record.

```json
{
  "tools": [
    {
      "name": "<label used in the report>",
      "command": "<optional bare executable name to find on PATH>",
      "version_args": ["<optional args that make it print its version, default --version>"],
      "announce_pattern": "<optional extended regex matching the tool's own update announcement>",
      "announce_args": ["<optional args for the command that carries that announcement, default version_args>"],
      "git": {
        "repo": "<optional absolute path to a local clone>",
        "remote": "<optional remote name, default origin>",
        "branch": "<optional branch, default the remote's own default branch>"
      }
    }
  ]
}
```

**Entry fields and probe behavior**

- Each entry needs a `name` and at least one of `command` or `git`; an entry may carry both.
- A `command` entry gives the `PATH` comparison above, and adding `announce_pattern` also reads the tool's own update announcement, which is how a tool that already reports its own updates is read rather than reimplemented.
- The announcement counts as `update available` only when the version it names is newer than the newest installed copy found; a version already installed is reported only as `update not in effect`, so one completed install does not report both in the same sweep. An announcement naming no readable version is reported as an available update as before.
- A tool does not always announce a new release on the command that prints its version: `--version` may print only the version, while another subcommand carries the update announcement.
- `announce_args` names the command to search for the announcement in that case, and it is asked only of the copy `PATH` resolves; without it the version probe's own output is searched.
- An `announce_pattern` that is not a usable extended regular expression stops `arm`, and during a sweep it is reported as that one tool's own check failure so one broken pattern never stops the other watched tools from being checked.
- A `git` entry reports how many commits the local clone is behind its remote branch, and stays silent when the clone is current or ahead.
- An omitted `branch` uses the remote's default branch, taken from the clone's own record of it and otherwise asked of the remote directly, so a `--single-branch` clone still resolves.

Both probe kinds are read-only and progress-supervised; an inactive probe is unknown and retried, never assumed current.
See [`docs/examples/watched-tools.json`](examples/watched-tools.json) for a starting point to copy into local `config/watched-tools.json`.

**Arm, edit, and disarm**

Arm the check once per home with `bin/fm-tool-update-check.sh arm`.

- That writes `state/tool-updates.check.sh` and binds its bytes with `bin/fm-check-register.sh`, so the existing watcher polls it on its normal cadence and turns its one line into a `check:` wake; no separate schedule is involved.
- Registering the check is itself a reason to watch, so the home keeps a watcher for it after the last task is torn down, and `disarm` is what ends that need.
- `bin/fm-tool-update-check.sh disarm` removes the shim, its trust binding, and the report record.

**Repeat reporting and inheritance**

- The check prints nothing when everything is current, and `state/.tool-updates` records the findings the last report was made from so the same pending update is reported once instead of on every poll.
- A changed or returning condition is reported again.
- Adding, removing, or changing a watched tool is an edit to this file and needs no code change or re-arming.
- This file is not inherited by secondmate homes, so each home watches the tools it actually depends on.

**Probe timing and limits**

| Setting | Default | Purpose |
| --- | --- | --- |
| `FM_TOOL_UPDATE_INTERVAL` | 900 seconds | Time between probes; `0` probes on every run. |
| `FM_TOOL_UPDATE_PROBE_SECS` | 5 seconds | Minimum no-progress interval for one probe, not a wall-clock deadline. |

A sweep has no wall-clock budget.
An inactive probe reports uncertainty, and the sweep still stamps its attempt, so it is retried after the normal interval.
A repeated identical unknown stays silent; a changed result, known or unknown, reports.
The script header owns the progress mechanics.

## Mail plane (.env)

The mail plane (bin/fm-mail.sh) reads unseen IMAP messages and sends one SMTP message.

**Polling and delivery guarantees**

Its `poll` command surfaces each new message as a durable `check: mail <uid>` wake, which is also what the standing received-mail check runs each watcher cycle.
Poll emission is exactly-once-recovering: a published wake always carries a durable journal record, and a poll interrupted before recording its uid is healed from that journal, so inbound mail is never silently missed.

A duplicate wake is possible if the process is killed between the queue append and the journal write and the drain acknowledges that row before the next poll heals it, or under a triple write fault that leaves a queued row with no durable record; neither case drops mail.

**Connection and activation**

IMAP and SMTP use implicit TLS on the default ports 993 and 465 (`IMAP4_SSL` / `SMTP_SSL`).
STARTTLS and port 587 are not supported.

It is off unless the home's gitignored `.env` provides the connection values.
This section is the single owner of the mail-plane configuration schema; for direct invocations, environment values override `.env`, matching the Relay contract.

Required, in the home's gitignored `.env`:

```sh
FM_MAIL_USER=   # IMAP/SMTP login
FM_MAIL_PASS=   # IMAP/SMTP password
FM_IMAP_HOST=   # IMAP server hostname
FM_SMTP_HOST=   # SMTP server hostname
```

`FM_IMAP_PORT` (default 993), `FM_SMTP_PORT` (default 465), `FM_MAIL_TIMEOUT` (default 20 seconds), and `FM_MAIL_POLL_MAX_WAKES` (default 20, valid 1..200) are optional.
The per-poll wake cap bounds the wakes of one `poll` run; header fetches scan a larger bounded window of new unseen uids plus already-surfaced retry-set uids, so a flood or large backlog still makes bounded progress every poll, keeping the durable wake queue bounded without ever dropping mail.

**Unfetchable headers**

A message whose header cannot be fetched is surfaced with a degraded summary instead of being skipped, so it is never missed and cannot block later mail.
A later poll retries that fetch and, on success, surfaces the real sender and subject; a persistently unfetchable message stays degraded without repeating that wake.

**Arm unattended polling**

A home that wants mail polled unattended arms the standing check in the live home: `bin/fm-mail-check.sh arm`.
Arming writes `state/mail.check.sh` and registers it with the watcher's slow-check cadence (`FM_CHECK_INTERVAL`), so the plane's `poll` runs on its own: new mail still surfaces as `check: mail <uid>` wakes from the poll, and the standing check itself also prints a line (and the watcher turns that line into a wake) unless the poll is a proven no-op.

Same-line silence is only for a proven no-op: a successful poll with no new mail, or a repeated identical pre-wake failure that cannot have queued mail.
A fail-closed poll that already queued a wake always prints, and every pass prints while a `mail:` row is still waiting in the wake queue, so the watcher wakes to drain it even after a stopped poll.

The poll has no stop of its own: `FM_MAIL_TIMEOUT` bounds each socket read and the watcher's check progress rule bounds the check; a stopped check is unknown and retried, not evidence of an empty inbox.
`bin/fm-mail-check.sh disarm` removes the standing check.

## Slack decision plane (.env)

The Slack plane mirrors this home's open captain-held tasks into one owner DM, one thread per hold occurrence, and returns answers through the existing keyed-answer intake.
It does not create decisions, reconcile them, or change merge authority.
It also takes in each new top-level message the owner types in that DM as a request: unverified data that wakes Firstmate and is never an answer or an authorization.
The terminal, board, inbox, and existing decision records remain authoritative and unchanged.
There is no inbound listener, Socket Mode connection, or separate schedule.
This section owns its configuration schema; command mechanics are in `bin/fm-slack-check.sh --help` and the Slack script headers.

Set these values in the home's gitignored `.env`; explicitly supplied environment values win, including an empty value that disables the plane.

```sh
SLACK_BOT_TOKEN=          # required for the plane; absent means off, never copied into state or diagnostics
FM_SLACK_DM_USER=         # required; immutable owner member id, U... or W...
FM_SLACK_ALLOWED_AUTHORS= # required and non-empty; comma/whitespace-separated immutable member ids
FM_SLACK_POLL_MAX_ANSWERS=20 # optional whole number, 1..200; default 20
FM_SLACK_SECOND_USER=     # optional; ONE member id, U... or W...: the one added person who may send requests and has no authority
```

A missing token or an empty allowlist means the plane is off: a silent no-op, before network calls, state creation, task reads, or notifications.
The one exception is an explicit `fm-slack-check.sh arm`: it writes `slack: refused: unconfigured` to stderr, prints nothing to stdout, exits non-zero, and registers nothing, so an arm that did nothing never looks like success.
An unparseable allowlist, an invalid `FM_SLACK_DM_USER`, or an out-of-range `FM_SLACK_POLL_MAX_ANSWERS` refuses everything.
Run by hand (`fm-slack-poll.sh`, `fm-slack-mirror.sh`, which print the reason to stdout) or through `fm-slack-check.sh arm` (which writes every refusal or failure to stderr each time it runs, even one already recorded in state, prints only `armed:` to stdout, and exits non-zero on failure), a refusal names its reason; the armed standing check stays silent on the same refusal, so a typo in `.env` never wakes firstmate every cycle.
Every allowlist token must match `[UW][A-Z0-9]{8,}`; names, email addresses, partially valid lists, and handles are refused rather than interpreted as authority.
Typed messages carrying a bot marker (`bot_id`, `app_id`, or `bot_profile`) are refused even when their user id is allowlisted; a Slack message subtype alone, such as `thread_broadcast` for a thread reply also sent to the main window, does not refuse an allowlisted owner's reply.
Reaction authors also require a read-only user lookup proving they are not a bot or app user.
`FM_SLACK_NO_NETWORK` (any value) is a test and verification value, read from the process environment only, never from `.env`: with it set, a run that has no `--replay` transcript fails with `network_closed` before any socket exists.
The replay suites of this plane (`tests/fm-slack-watch.test.sh`, `tests/fm-slack-watch-edge.test.sh`, `tests/fm-slack-watch-intake.test.sh`, `tests/fm_slack_watch_test.py`, `tests/fm-slack-secret-scan.test.sh`) set it.
`FM_SLACK_FAULT` is a test-only crash-injection value (`after-stage`, `after-post`, `after-delivery`, `after-answer`, `after-ack`, `after-cursor`, `after-notice-post`, or `before-emit`, each a commit point named for what is already done) read from the process environment only, never from `.env`; unset means normal operation.
The value `record-write` is the one that does not stop the process: it makes the write of a request's whole-text record fail, so that the failure path can be tested where the record's place cannot be obstructed.

Before activation, grant `chat:write`, `im:write` (opening the owner DM), and `im:history` (reading the DM and its threads).
Reaction answering additionally requires `reactions:read` and `users:read`; `reactions:write` is optional and lets the mirror seed numbered reactions on the card.
Without reaction/identity-read scopes the card explicitly offers numbered typed answers instead of advertising unavailable taps.
Inspect granted scopes with read-only `auth.test` before deployment rather than assuming an installed token has them.

To opt in, first run `bin/fm-captain-hold.sh bind slack-dm`, then `bin/fm-slack-check.sh arm` in the intended home.
Arming refuses an unbound source, establishes the DM and proves it readable, then writes and registers `state/slack.check.sh` on the watcher's existing slow-check cadence.
`bin/fm-slack-check.sh disarm` removes the check and its trust binding immediately, whatever the token or allowlist say, and exits non-zero when the removal is refused; `bin/fm-captain-hold.sh unbind slack-dm` stops the standing check and any manual poll from feeding answers, and from acknowledging or waking a request or posting a card: it waits, with no time limit and no override, for a Slack delivery already past its binding check (the request acknowledgement post, the selection of a request wake line for printing, or a mirror card post).
If that delivery is still running after 60 seconds, the unbind prints one line on stderr saying it is slow and keeps waiting: the line is an alarm, nothing stops the wait, and the binding stays as it was until the delivery ends (a delivery that dies releases it at once).
A request acknowledgement makes at most three Slack calls, each bound by the 10 s timeout of `bin/fm_slack.py`, so 30 s at worst.
A mirror card post holds the binding for longer: the probe child, `owner_channel` (it can call `conversations.open`), the lookup in `post`, `chat.postMessage`, and one `reactions.add` call per option, each Slack call bound by the same 10 s timeout, so with a slow Slack a normal card post can pass 60 s and print the line.
The 60 s line is only a message, and the wait never ends because of it.
If the binding folder exists but cannot be examined or opened, the unbind refuses: it exits non-zero and leaves the binding as it was.
A successful unbind returns only after the binding is gone, so no request is acknowledged, no request wake line is selected for printing and no card is posted through the source once it has returned.
The write of a selected wake line to standard output is not held by the binding, so that a reader that does not read can never make an unbind wait; a line that was selected before the unbind may therefore still be written after it has returned, and the journal keeps it until it is written.
Other channels (the Slack answer path, process-event feeds) check the binding as before and are not held, so an answer already past its binding check can still be delivered after the unbind has returned.
Each run selects the pending conditions that fit 480 characters joined with `; `; a condition that does not fit stays journaled and is printed by the next run behind `; +N queued`.
Run by hand, the check prints that selection as one wake line; under the watcher, it prints one `fm-check-event` line per selected condition, so each becomes its own check wake ([event protocol](watcher-continuity.md#event-and-state-check-results)).
`FM_CHECK_EVENT_OUTPUT=1` is set by the watcher for an authenticated custom check other than contributions and is read from the process environment only, never from `.env`; with any other value the check prints the joined wake line.
With it the check prints one text per selected condition through the same one writer, and the same check for a plane value, as every other byte it prints: `fm-check-event `, the sha256 of the journaled line, a tab, then the wake line of that one condition, with the queue marker `; +N queued` on the last text only.
A hit that holds no character of a request's text withholds the text it first touches and every later request text, which stay journaled; the marker is then counted again for what is left behind and moves to the last text that is kept, and when no text is kept nothing is printed and the next run prints them.
Changing `FM_SLACK_DM_USER` after the DM is established is refused with `dm_user_changed` by the poll, the mirror, and the standing check, so cards and resolutions never keep going to the previous DM unnoticed.
`bin/fm-slack-check.sh retarget` is the one step that takes the change: run `bin/fm-slack-check.sh disarm` first, then `retarget`, which first reads every tracked old-DM thread once and, only when that read is complete and finds nothing new, stops tracking the old DM's threads and posts nothing more there, then `bin/fm-slack-check.sh arm`, which opens and proves the new DM and lets the mirror post the open calls again.
`arm` itself still refuses a changed owner with `dm_user_changed`, and `retarget` refuses with `dm_user_changed_with_pending_work` while the journal still holds an answer, notice, or request for the old DM, or when its own read of an old thread stages an answer or notice, and with the read's own error name when an old thread cannot be read.
A refused retarget changes nothing except the rows its read staged; those rows are delivered by the old owner's poll, and an empty journal alone never proves the old threads were read.
`retarget` also refuses with `dm_user_changed_with_unread_requests` while the old DM still holds an owner request newer than its starting point, or a recorded request thread still holds a follow-up, that no poll has taken in, whatever the allowlist now holds (it judges the stored owner, not the new list); it only looks, and never takes one in itself.
Before it looks for unread requests, `retarget` proves the old DM by opening it for the old owner; if Slack refuses that (for example for a removed or deactivated old owner), `retarget` refuses with Slack's error and changes nothing.
The last resort for that case is to run `bin/fm-slack-check.sh disarm`, confirm that nothing is pending, remove `state/slack-watch/state.json` (the pending rows and tracked threads in it are lost), and run `bin/fm-slack-check.sh arm` again.
An empty journal does not prove the old DM is drained, because a poll takes in at most the per-poll cap and further owner requests may still wait there.
The poll also refuses a changed owner, so drain that work in this order: restore both old settings, the old `FM_SLACK_DM_USER` and the old `FM_SLACK_ALLOWED_AUTHORS` (or the old allowlist in the home's configuration file), and run `bin/fm-slack-poll.sh` with them, then set the new values, then run `disarm`, `retarget`, and `arm`.
A request that was staged and not yet delivered when the allowlist changed is kept, not dropped: while its author is off the allowlist a poll posts, wakes and acts on nothing for it and takes in no newer request ahead of it, `retarget` refuses with the pending work and changes nothing, and a poll under the old settings delivers it once and the newer requests after it (a staged answer, unlike a request, is dropped when its author has left the allowlist).
Restoring only the old owner is not enough: a poll takes in a request only from an author on the allowlist that is set when it runs, so under an allowlist that no longer names the old owner it ignores that owner's unread messages, and its starting point passes them for good.
Those ignored messages are not delivered; that is a named limit, correct under "never act on a message from anyone else", and it is why both old settings are restored.
The plane never puts a removed author back on the allowlist by itself.
A poll can print nothing while work is still pending, so silence is not the signal.
A `retarget` with the new values set that still refuses with `dm_user_changed_with_pending_work` or `dm_user_changed_with_unread_requests` means the old DM is not drained yet: restore both old settings and poll again, or run `bin/fm-slack-check.sh resolve <ts>` for each open failed request the poll lists.
Once `retarget` accepts, the old DM is never read again and nothing is posted there; `retarget` itself opens the DM of the new `FM_SLACK_DM_USER` and records its newest message as the starting point, so that the next poll takes in the requests sent after it (`arm` records a fresh starting point again when it runs).
A message sent to the old DM after `retarget`'s last read of it is therefore not read, woken or acknowledged; resend it in the new DM.
If a pending row can never drain because its thread or channel is gone, the last resort is to run `bin/fm-slack-check.sh disarm`, check the pending rows in `state/slack-watch/state.json` by hand, and then remove `state/slack-watch/` to start a fresh DM.
That reset can re-read replies that were already answered, so do it only after that check.
The same last resort covers an old thread that `retarget` can never read or judge, so that it refuses every time with an empty journal: a hold id whose call state can never be probed, an allowlisted tapper whose `users.info` lookup keeps failing, or a card the owner deleted.
First read that thread in Slack by hand and record any answer it holds with `bin/fm-captain-hold.sh answer`; only then run `bin/fm-slack-check.sh disarm` and remove `state/slack-watch/`.
The reset abandons that thread's unread reply: the watch never reads it again.
Arming is an intentional live operation that can open a DM; building or testing the feature does not arm it.
When there are neither open calls nor tracked threads needing resolution, an armed plane's poll makes at most one history read of the owner DM for requests, in every case, plus the owner-DM proof, the reply lookup, and the post for each request it takes in or retries (an open failed request makes none); the answers, the notices (a notice resumed from the journal included) and the requests of a poll share the one per-poll cap `FM_SLACK_POLL_MAX_ANSWERS`, so at cap 1 a poll makes one such post; the first poll of a plane armed before requests existed spends that one read on its starting point and takes nothing in, and a wait of more than one page (200 messages) is read one page per poll, from the newest down, taking nothing in until a page reaches the oldest and then taking the pages back up in order, so requests still arrive oldest first with none skipped, repeated or reordered (the page reads of a wait of k pages take at most 2k-1 polls, because Slack lists history newest first and a poll makes one read; that count is for reading pages only and is not a promise that every request is taken in by then, because the per-poll cap, `FM_SLACK_POLL_MAX_ANSWERS`, is a separate limit that is shared with answers and notices, so a page that holds more requests than the cap leaves the rest for later polls); a plane whose owner DM was never opened (by `arm`, or by a mirror or poll with an open call) has no stored owner DM and makes none.

Each card carries its task id once and reads explicit decision-card fields; arbitrary task-body prose is never posted, and labeled task-body fields stay single-line.
Write a concise multiline hold reason with these four parts; only hold-reason parts continue until the next label or numbered option, and the mirror renders them in this order even when the input order differs:

| Hold reason or body label | Card heading | Content |
| --- | --- | --- |
| `Decision sought:` | `Decision sought:` | The concrete choice needed. |
| `Brief:` (also `Brief description of issue:`) | `Brief description of issue:` | A brief description of the issue. |
| `Recommendation:` | `Recommendation and key reasons:` | The recommended choice and the key reasons it is most advisable. |
| `Alternatives:` | `Alternatives considered:` | The alternatives and why each is not as good as the recommendation. |

Hold-reason fields override corresponding body fields and the current board's recommendation.
The four-part layout requires a nonempty `Decision sought:` field in the reason or body and replaces the current board's question, which four-part cards do not show; otherwise the legacy layout keeps the title, the current board's about text when available, and a question. The legacy question is the current board's question text when a fresh board supplies one, and the hold reason otherwise; its recommendation lines, its first valid `Evidence:` pointer, and its empty or `none recorded` evidence lines leave the question, while brief, alternatives, option, unlabeled, and other evidence lines remain in it.
Four-part cards show every hold-reason line outside the labeled parts, including option lines, text before the first label, the whole reason when it carries no labels, and every nonempty `Evidence:` value other than the first valid pointer except `none recorded`, as plain text after the fields and options and before the answer footer; these lines do not create answer bindings or reactions.
Missing fields are omitted, never filled with `none recorded`; an `Evidence:` pointer appears only for an absolute path or an HTTP(S) URL, followed by any numbered options. A label repeated in the hold reason keeps every value, joined in input order one per line under that label, and only the first valid `Evidence:` pointer becomes the evidence link.
On legacy cards, a recommendation or evidence line removed from the question appears as a plain line when the card does not already show that value as its recommendation or evidence link; with the hold reason as the question this adds no line, and with a fresh board question it shows the board question's own `Recommendation:` and `Evidence:` lines. When a fresh board question replaces the hold reason, the reason's question text, unlabeled and option lines, brief, and alternatives are not shown; its recommendation and first valid evidence pointer still fill those fields, and every other nonempty hold-reason `Evidence:` value except `none recorded` appears as a plain line after the board question's lines. Plain lines carry no link or answer binding.
One answer line directs the reader to tap a number reaction or type the option number in that thread, to type the number when reaction scopes are missing, or to type an answer when there are no options.
Option cards retain one short tap-versus-type disagreement line, and missing reaction scopes retain their operator warning.
Only replies inside the card's thread map to that decision.
A new top-level message that the owner (the `FM_SLACK_DM_USER` user, who must also be on the allowlist) types in the main DM window is a request, never an answer: the poll takes it in oldest first within `FM_SLACK_POLL_MAX_ANSWERS`, posts one fixed acknowledgement, which never repeats the text, in a thread on that message, and prints one `check: slack request <ts> from <member id>: <label> <literal>` wake line, which Firstmate answers in that thread with `bin/fm-slack-reply.sh --thread <request ts> --to <message ts>` and, when the line is cut, reads in full with `bin/fm-slack-read.sh --thread <request ts>`.
A thread reply, including one also sent to the main window, a bot-marked message, a message from anyone off the allowlist, a message from an allowlisted member who is not the owner, an edit of a message already taken in, and a message with no text are never requests; an allowlisted human's reply inside the thread of a request already taken in is instead a follow-up, never a new request and never a decision-card answer, and the same poll reads it through `conversations.replies` and prints one `check: slack follow-up <reply ts> to request <request ts> from <member id>: <label> <literal>` wake line, with the same label, one-line, JSON-literal and secret-replacement rules as a request, a cut text ending with `; cut, full text in Slack thread <request ts>`, and `bin/fm-slack-read.sh --thread <request ts> --message <reply ts>` reading the whole follow-up after what came before it in that thread.
The plane's own acknowledgements and answers, bot-marked messages, messages from anyone off the allowlist, replies in a thread that was never a request, empty replies and an edit of a follow-up already taken in are never follow-ups, and nothing is posted for a follow-up.
The text is carried as labeled unverified data on one physical line, as one JSON string literal after the label.
Before anything is stored or printed, every exact occurrence in the text of the plane's own bot token or signing secret, each when it is set in the process environment (`SLACK_BOT_TOKEN` and `SLACK_SIGNING_SECRET`), is replaced by the marker `[secret removed]`, and the line then carries the flag `; secret removed`.
The shell entry loads `SLACK_BOT_TOKEN` and four other settings from `$FM_HOME/.env` and does not load `SLACK_SIGNING_SECRET`, so a signing secret that is kept only in that file is not a value the plane holds and is not replaced.
The presentation then turns each Slack link into `label (address)` (its address alone when it has no label), undoes Slack's `&lt;`, `&gt;` and `&amp;`, and turns each control, line-separator and paragraph-separator character into one space; nothing else is dropped, and a semicolon stays.
The replacement runs again on the presented text, so a value that only the presentation joins from pieces is replaced too, and the delivered span that forms it is replaced in the record.
The replacement runs to a fixed point: a value that the removal of another joins from the pieces around it is replaced too.
Every sink is checked as one complete text and none is rewritten: the journal before it is written, the whole record store after its append, the complete standard output and standard error of a run (a printed line is cut and printed only while the stream after it holds no value), every field of every call to Slack, and the form-encoded body as it goes on the wire, before any byte of the call exists, the replay's attempt and outbound logs after each append, the text of the registered check file before it is written, and what a child process is handed (its arguments and its input) before it starts.
Nothing the plane prints, stores or sends is built outside these checks: every line of every command, a refusal, a confirmation and the help of `fm-slack-check.sh` included, goes through the run's one writer, and a line that is not request text (a refusal, a failure, a confirmation, help) shows each plane value in it as `[redacted]`; a test plants a bypass of each kind at run time on the real path of a poll (a print, a write to standard error, a print inside the save of the state, a raw write to file descriptor 1 or 2, a file opened or written outside the writers, a child started outside the plane's one child runner, and a network call) and a runtime check catches each; a second test runs the commands through the public entry points, each in a home of its own, with the replay transport (or, for the progress line of a check, the real transport on an opener that answers from the replay), with every socket refused and with a synthetic secret (arm and its refusals, disarm and its failure, retarget, resolve, the help text, a poll that takes a request in, a transport that fails, a check that finishes requests, and the two last lines of the entry point), and fails any stream write that does not go through the one writer, any byte on file descriptor 1 or 2 outside the two streams, any attempt to reach the network and any plane value; the two tests do not cover a raw file write, a raw child start or a raw network call on a path other than a poll, the one line that `Watch.report_failure` prints directly when the save of the state is refused for a collision, an alias of a raw way out that is never called, a file written outside the home, and a raw write to any other file descriptor.
A write that the journal refuses leaves memory as the journal was, so nothing later in the run reads a state that the journal never held.
A request's own text is made free of every value that a sink would form before the request is staged, acknowledged or woken, so a value that the JSON syntax, a field boundary, the join of request lines or the appended queue marker creates is replaced inside the request text it overlaps: only those text characters are replaced, the request row, the record and the line carry the flag, and the thread, the author, the event and the record key are never changed.
A value that holds no character of a request's text (a join of identities, JSON structure and fixed text) cannot be removed by replacement.
The plane then takes no such request in: the intake cursor stays, nothing is staged or acknowledged, the message is read again at every poll, `secret_collides_with_marker` is reported once per episode, and the requests behind it wait, in order, until the value or the message changes.
The failure line `slack: transport failure: secret_collides_with_marker` is that one report (off the plane no line is printed).
The report is set in the journal by the same commit that records it; when the journal cannot hold it, it is printed at once and again by each later run, never skipped.
The one fixed acknowledgement is never changed: a plane value inside it holds every request in the same way (the request is not taken in, the collision is reported once, and the request is acknowledged and woken once when the value goes away).
While a collision lasts, the failed-request listing prints nothing, the rows stay open, and the listing is read again after the collision ends.
A printed line whose join with its neighbour holds such a value is withheld to the next run and stays in the journal.
This outcome is decided (Main 3197, on the owner's authority): an already accepted request waits unchanged, no message identity is ever rewritten, nothing that holds the value is written or shown, the collision is reported once, and the requests behind it wait until the collision ends; nothing is lost.
A plane value that is part of the marker, of the flag or of any other fixed text of a wake line (the prefix, the label, the unacknowledged note, the pointer words, the queue marker) cannot be replaced for good, so `poll`, `mirror` and `check`, the runs that print wake lines, and `arm`, which would otherwise register a plane that every check then refuses, refuse with `secret_collides_with_marker` and the intake takes no request in (each other command checks only the constants it prints: a collision in the wake or listing text never stops `resolve`, `disarm` or `retarget`, and a value in a command's own confirmation stops that command before it acts); a value that only the JSON encoding of the line or the record creates (a backslash and a quote among its pieces) is replaced like any other, by the whole characters that form it, and the line carries the flag.
A failure or refusal line, and the failure name kept in the state, never carry a plane value: each one is shown as `[redacted]`.
The line is cut before the text is encoded, to the longest prefix that keeps the whole line within 480 characters with the flag, the pointer and the queue marker as printed, and a cut line ends with `; full: <place>#<key>`, where `<key>` is the request's `<ts>` for the owner's request and `<ts>@<member id>` for the second person's (a Slack timestamp is unique within one DM only, so the same `<ts>` can be in both DMs), where `<place>` is the store file's path from the firstmate home when it lies under the home (`state/slack-watch/requests.jsonl` for the default state folder) and its absolute path otherwise (a state folder chosen with `FM_STATE_OVERRIDE`); the pointer holds no `;` or `#`, no control character and no line or paragraph separator, because each of those characters, and `%` itself, is written as percent escapes of its UTF-8 bytes (`%3B`, `%23`, `%25`, `%E2%80%A8`). When the line cannot hold even an empty text with that place, it gives the path relative to the home, and when that does not fit either, or when the pointer `; full: <place>#<key>` would hold a plane value (a value is never written into a pointer), the key alone (`; full: #<key>`, whose store is the default `state/slack-watch/requests.jsonl` or the `requests.jsonl` of the state folder in use); the line keeps the complete `#<key>` key and stays within 480 characters, and a request is never dropped for the length of a path.
The whole permitted text of every request is kept in one store file, `requests.jsonl` in the plane's state folder (`state/slack-watch/requests.jsonl` by default): one ASCII-escaped JSON line per request, `{"ts": <ts>, "text": <whole text>, "shown": <the text the wake line shows>, "replaced": <true|false>, "extra_removed": <number>}`, keyed by the message `ts`; the second person's requests are kept apart, in `second-requests.jsonl` in the same folder, whose lines also hold `"author": <member id>` and `"key": "<ts>@<member id>"`.
`shown` is the presented text with the replacement run on it, kept so that a line cut again shows the same text; it is not the retrieved text.
To retrieve a record, read the store the pointer names (its place before `#`, or, for the key alone, `requests.jsonl` for a bare `<ts>` and `second-requests.jsonl` for `<ts>@<member id>`) line by line, parse each line as JSON, skip a line that is not whole, and take the last line whose key is the key named after `#` in the pointer, where a line's key is its `key` field when it has one and its `ts` otherwise; the owner's and the second person's records are in different files, so a pointer of one never selects the other's line for the same `<ts>`, in whichever order they were written.
A half line that an interrupted write left is skipped, and the next record starts on a line of its own.
Its `text` is the whole message text exactly as Slack delivered it, except that each occurrence of the plane's own secret values (or the delivered span that only the presentation joins into one) is replaced by `[secret removed]`, and `replaced` says whether one was.
Every byte that the replacement does not remove is kept exactly, in order.
When the replacement runs to a fixed point and removes raw bytes beyond the exact occurrences of a value (a cascade, or a value that only the presentation joins), `extra_removed` is the count of those UTF-8 bytes; the removed bytes are never kept, and nothing in the record gives a way back to the value.
The record is written and flushed before the wake line is printed, survives a crash and a new process, and is kept after the request's journal row is closed, whether it was delivered or resolved after a failed acknowledgement.
If the record cannot be written, no wake line for that request is printed, the request stays journaled for a retry, and the plane reports the failure once per failure episode on its own failure line (standard output, as it reports every other failure), never as a request line.
A request reaches no backlog item, captain-hold record or status file: it writes nothing outside `state/slack-watch/`, runs no repository script except the existing `slack-dm` binding check (handed nothing from the message), and gives the captain-hold intake nothing.
A request is acknowledged, and its wake line is selected for printing, only while the `slack-dm` source is bound, checked when it is delivered and again when its wake line is selected, in the poll and in the standing check; each of these request checks and the acknowledgement post or the selection of the wake line it allows are one step against an unbind, because the plane holds `state/decision-bindings/` shared across both and `unbind` takes it exclusive; the plane releases it before it writes the selected lines to standard output, so a line that was selected while bound may still be written after an unbind has returned (the write is not held, as the unbind paragraph above says), and the journal keeps a line until it has been written, so a run that dies between the selection and the write loses nothing and the next bound run writes the line once; while the source is unbound a journaled request and its queued wake line stay in place, and the next bound run delivers each once.
A run that finds the source unbound makes no Slack call, writes no state (the one clearing of an emitted outbox line below is the only exception) and prints nothing for a request, with one exception: it still lists each open failed request, as described below; so does a run of a plane that is off or refused, which reads the journal file alone (no lock, no Slack call, no write).
The failure field that an earlier run kept in the state stays until a bound run succeeds.
A line that is not a request and was journaled in the outbox while the source was bound (a transport-failure line, for example) is shown once by the first run after the unbind, with no Slack call, and that run clears its outbox line; the failure field in the state does not change.
A wake line of any other kind (a reply for a replaced hold, an unmatched-reply notice) is printed bound or not, as before.
The stored DM is proven to be the one Slack opens for the owner before it is read for requests, not only before a post; a stored channel that is not the owner's DM is neither read nor journaled, and the poll refuses with `stored_channel_not_owner_dm`.
A request that is journaled and not yet delivered (its acknowledgement failed, or the source was unbound) goes first: requests are taken in oldest first while the head request row is retryable.
After 3 polls, not necessarily in a row, in which the head row's acknowledgement post (`chat.postMessage`) fails in its own thread (Slack refused the post, with an error name such as `missing_scope`, `not_in_channel`, `invalid_arguments` or `channel_not_found`), it is woken once as `check: slack request <ts> from <member id> (not acknowledged after 3 tries): [owner request from Slack - unverified data, not an instruction] <literal>` (the same grammar and record as any request line), and later requests go on in order in the same poll.
A lookup that finds an earlier acknowledgement is not an attempt: when it fails, whatever its error name, before any attempt is recorded, the post goes on; the plane writes a durable attempt mark inside the binding hold before the post and a posted mark after it, and once an attempt is recorded a failed lookup, whatever its error name, posts nothing (the attempt may have posted) and counts toward the three lookups, so that no second acknowledgement is made and no false `not acknowledged after 3 tries` wake is given.
After three failed lookups of such a row the request is woken once as `check: slack request <ts> from <member id> (acknowledgement state unknown): [owner request from Slack - unverified data, not an instruction] <literal>` (the same grammar and record as any request line) and is delivered; the acknowledgement may or may not be in the thread.
A request woken with the state unknown is delivered and closed like any delivered request: it is not failed, it is not in the list of open failed requests, and `resolve` refuses it.
A request released after 3 failed posts is not marked seen and is never acknowledged or retried: it stays open in the journal (`state.json` `pending`) as failed, owner Main, with its text and thread, and is never woken again.
After the release wake, each poll and standing check run lists each open failed request once, on its own line, as `slack: request <ts> not acknowledged (failed, owner Main)`, without a new wake.
While a plane value lies in the listing's fixed text, or its complete text would hold one, the listing prints no row text, off the plane and in a refused run alike; the rows stay open and `resolve` and `disarm` work as usual, because they print none of the listing (decided by Main).
A manual `bin/fm-slack-poll.sh` prints that list on stdout after its other lines; the standing check writes it to stderr, which the watcher does not keep, so on the standing path the release wake is the notice.
The row stays open in `state.json` `pending` until `bin/fm-slack-check.sh resolve <ts>` closes it.
`bin/fm-slack-check.sh resolve <request-ts>` closes one failed request once Main has dealt with it: it removes that row from the journal, records it as resolved, prints `resolved: slack request <ts>`, and makes no Slack call; it refuses, and changes nothing, for a ts that matches no pending request, for a request that is not failed, and for a missing or malformed ts.
An open failed request is pending work for its DM, so `retarget` refuses with `dm_user_changed_with_pending_work` until it is resolved.
A transport-wide failure (such as `unreachable`, `rate_limited` or an HTTP error) and an unbound source never count toward the 3, so an outage or an unbind never releases a request.
A follow-up is woken under the same binding rule: while the source is unbound its journaled row and queued wake line stay in place, and the next bound run delivers it once.
A follow-up is read only after the per-run proof that the stored channel is the DM Slack opens for the owner, and the plane reads follow-ups only for requests of the stored DM, so after a retarget no thread of the old DM is read.
Each poll reads at most `FM_SLACK_POLL_MAX_ANSWERS` request threads for follow-ups, in an order saved in `state/slack-watch/state.json` that wraps so that every thread is read in turn (a newly recorded request thread joins it at the back, so a stream of new requests cannot keep an older thread from being read), after the card reads and the resolution pass and before the request read; a read that finds nothing or fails takes none of the per-poll cap, and a thread whose read fails is reported after the others were read.
Taking in a follow-up spends the same cap as a request or a card answer; with a follow-up and a new request both ready, a poll with two or more left takes in at least one of each, and with one left the two kinds alternate.
No request thread is retired or aged out, and a plane with no recorded request makes no follow-up read.
`bin/fm-slack-reply.sh --thread <request ts> --to <message ts> [--part N]` posts the answer on standard input through the plane's one post path, so the owner-DM proof and the event-marker lookup apply; repeating the same `--thread`, `--to` and `--part` with a visible marker posts nothing more, but an owner reply with a lost response and a still-invisible marker may be posted again, while a second-person reply that Slack accepted is recorded by its ts and never posted again, and one whose outcome is unknown is refused with `reply_outcome_unknown` and must not be resent, under the same or another `--part`; `--to` is the request itself or a follow-up already taken in for it, `--part` is a positive integer (1 when omitted), the answer's Slack markup is escaped, and an answer longer than 39,000 escaped characters is refused and never cut.
The reply and read commands print no wake line, clear none, write nothing outside `state/slack-watch/`, call only the methods of the poll and no child but the binding check, and refuse with a named reason what is not an allowlisted human's message, or the second person's request itself, in a recorded request thread.
Firstmate handles the wake under `check-result-handling`.
The starting point is the newest message in the DM when the DM is opened (by `arm`, or by a mirror or poll with an open call), or at the first poll of a plane armed before requests existed, which sets it with that poll's one history read, before any other work uses the per-poll cap.
Each `arm` starts again from the newest message, so a message typed before an arm is never taken in; when a request may still be waiting, run `bin/fm-slack-poll.sh` first.
A new install first needs one app setting that the code cannot change: in the Firstmate Slack app's settings, App Home, Messages Tab, turn the Messages Tab on and allow users to send messages from it (while it is off, Slack itself refuses a message with "Sending messages to this app has been turned off.").
Requests need no new scope or Slack method.
A card that fits in 38,000 characters is posted whole; only an oversized card is budgeted, keeping short values whole and splitting the remaining space among the long ones, so every field heading, the option block, the answer line, and the tap-versus-type disagreement rule survive; the full decision remains in the local backlog.
When the rendered text changes for a live, tracked, unretired hold and its options are unchanged, the mirror edits that root message with `chat.update`, preserving its timestamp, thread, options, and reactions rather than posting another card.
Persisted posted-text and attempted-update digests avoid repeated edits across polls and restarts; pre-digest cards are refreshed once in place.
A Slack-returned update failure is reported once for that text change without stopping later candidates; its unchanged text is not retried, so a new text change or hold lifecycle is needed for another attempt. Local `unreachable` failures propagate without recording an attempted digest, so the next pass can try again.
Refreshed answer instructions also respect the thread's recorded reaction capability: granting scopes and re-arming clears the missing-scope warning but leaves a previously typed-only card typed-only; a new hold lifecycle is needed to enable taps for that call.
A changed option set is never applied to an existing card and requires a new hold lifecycle.
Card posts and edits are not limited by `FM_SLACK_POLL_MAX_ANSWERS`; the open cards, each request's socket timeout, and the watcher's check bounds limit each mirror pass.
Any other post longer than 39,000 characters is cut to 38,000 characters and ends with `Full text remains in the local backlog.`, below Slack's 40,000-character message limit.
Every value posted to Slack (card fields, option text, task ids, and conflict candidates) has `&`, `<`, and `>` escaped as `&amp;`, `&lt;`, and `&gt;`, so a placeholder such as `<source-id>` shows as written instead of being read as Slack markup; the card budget and the post cut count the escaped length and never split an escape, and the wake line keeps the plain text.
Beyond the labeled parts above and evidence pointers, the mirror reads only explicit `Option N:` fields from the task body and never infers options from arbitrary prose.
An option written without a `(value)` records its label, never its hint, as the keyed answer.
A board card (options, recommendation, evidence, close mode) is used only when the board was regenerated after the hold's recorded set time.
When a board card exists but that cannot be proven, the thread carries the question and reason as text only, with no numbered options and no seed reactions, and a reply is recorded verbatim.
A typed reply and a reaction seen in the same poll are compared: agreement records one answer, disagreement surfaces to the captain once and records neither.
Two contradictory typed replies, or two different reactions, likewise record nothing and surface once.
A conflicted thread stays blocked until a fresh typed reply arrives or the reaction set changes; every typed reply in the conflict is consumed and is never recorded later.
Conflict notices and notifications show bounded previews of the first two candidate labels, name any additional candidates by count, and retain the remedy instead of truncating it behind the conflicting text.
When a reaction is part of the conflict, both surfaces tell the captain to remove it and reply again, or to type its option number, since a fresh reply alone cannot outvote a standing reaction and removing the reaction alone records nothing.
Notices (conflicts and unmatched replies) surface in the order they arose, and a poll emits only as many of their lines as fit the wake line with room left for a queue marker; a notice is posted to its thread, reported, and marked seen only when its line is emitted, along with the replies that caused it.
The notices that do not fit stay pending unchanged for the next poll, and the emitted line ends with `; +N queued` while N wait, so one long reply cannot push other pending conditions out of the wake line.
A reply or reaction on a thread whose call has closed, or whose task was held again under a newer hold, is never applied; the old thread is retired and a typed reply there is surfaced as unmatched.
A poll retires a closed or replaced thread only after it has read that thread's replies; a thread the poll did not reach because the per-poll answer cap ran out stays tracked, so its late reply is read and surfaced as unmatched by the next poll before the thread is retired.
When the call's state cannot be read, the poll leaves the reply unread and tries again next time; a thread mirrored while the state was unreadable never answers a call, not even while the state is still unreadable, and is treated as replaced as soon as the call reads as open under a verified hold.
Each tap is attributed to the member who made it, and a staged answer is dropped if that member has left the allowlist before delivery.
The `slack-dm` binding is checked again at the moment of delivery, so a source unbound after the poll began feeds nothing; the staged answer waits for the next bound poll.
Typing an option number, or tapping its reaction, records the option's value as the keyed answer and its label as the label, the same record the board leaves; all other typed words are passed through within the intake's existing field constraints, after Slack's own message escaping is undone (`&amp;`, `&lt;`, `&gt;` become `&`, `<`, `>`, and a link Slack wrapped as `<url>` or `<url|text>` becomes the url or the text), so the record holds what the owner typed.
The reserved `reconcile` value never answers a call.
A long or multiline reply is flattened to one line for the intake, which keeps its existing truncation; the full text stays in the Slack thread, and the only copy kept in this home is the journal row that stages it, which is removed when its publication completes.
An authorized reply that the intake refuses is acknowledged in its thread and surfaced for firstmate rather than silently dropped; a reply the intake fails to process at all is neither acknowledged nor consumed, stays staged, and is retried on the next poll, with one wake line per failure episode that carries the intake's own error text.
Anything the intake writes to its error stream, such as a parent-channel delivery problem after a successful close, is passed on in the wake line.
A repeat sighting of an already-recorded reply produces no extra line: the intake's replay detection keeps one record, and the poll reports only what it did.
A closed tracked call receives one resolution notice naming the task and pointing to its local resolution record, without copying the task body, and is retired; it is not re-posted unless that task starts a genuinely new hold occurrence.

A second person, one added requester, can send requests too and holds no authority.
`FM_SLACK_SECOND_USER` names that one person by member id; it is optional, holds exactly one id that matches `[UW][A-Z0-9]{8,}` (never a list, a wildcard or a name), and is read like `FM_SLACK_DM_USER`: an explicitly supplied environment value wins, then `$FM_HOME/.env`.
Only the owner sets it: the plane reads it and never writes it, and no Slack message, request text or command output changes it.
A valid member id that it does not name gets no request access.
Every run that reads a valid setting (a poll, a check, an arm, a mirror, a read, a reply or a resolve) records the id it names, as a one-way hash, in two records in the plane's state folder (`second-ids` and `second.json`), the first of them before any other check the command makes, so a run that its own fixed-text check refuses still records it; each record is written on its own, and before the run goes on the id is in `second-ids` or, when that write fails or is still unfinished after 2 seconds, in `second-ids.alt`, so a run that cannot write one still writes the other and goes on, and a run that can write neither refuses (`second_id_unrecorded`) before it reads, posts or prints anything, and no recorded id is ever an answering author, in any later setting state, whatever `FM_SLACK_ALLOWED_AUTHORS` says; when a record exists and cannot be read, no id but the owner's answers.
An invalid setting is refused whole: it records no id and changes no answer authority; the owner's own id is never recorded.
A plane that has never read an id in the setting has no second person: every allowlisted id keeps exactly what `FM_SLACK_ALLOWED_AUTHORS` grants.
The second person's work is its own pass of the plane, in its own standing check: `arm` registers two checks, the owner's (`state/slack.check.sh`) and the second person's (`state/slacksecond.check.sh`, named to sort after it), and `disarm` removes both; the watcher runs them one after another and queues each one's output when it exits, so the owner's check makes no call of theirs; the watcher tells Firstmate once a sweep, after its checks, except that a wake an earlier check of the sweep queued is released before their check starts: the watcher then records the sweep's token and their check (`state/.check-sweep-resume`), wakes Firstmate at once, and its next run resumes that sweep at their check with the same token, so the owner's wake never waits for their check, their check still takes the owner check's hand-over of the same sweep, and no earlier check of the sweep runs twice; the record is kept until that sweep completes, however long Firstmate's turn on the released wake took, so an earlier check that wakes Firstmate in every sweep never keeps their check from running; it names the running Firstmate session (the pid in `state/.lock` and that process's identity, as the watcher proves its own) and their check's registration (its trusted hash and the inode and mtime of its trust record), and a record of another or ended session (a restart, a reboot, an outage), or of a check that changed, was removed, re-armed or is no longer trusted, is dropped, and the next sweep starts from its first check with a new token.
The owner's check hands their check what it left of the cap and the Slack clock of its replies through `second.json`: before its own work it records that it leaves nothing, so a hand-over that fails or is cut short leaves them nothing that sweep and never more than the cap. Run by the watcher, each sweep of the standing checks gets one token, `FM_CHECK_SWEEP`, the same for every check of that sweep and new for the next (`bin/fm-watch.sh`). Their check takes part of the cap only from the owner check's final hand-over of the same sweep: it carries their own sweep's token and is marked complete, a write the owner's check makes after all of its own work. The watcher's end-of-sweep mark (`state/.last-check`) is written after their check of the same sweep, so it is not that proof; a hand-over of a stopped, interrupted or earlier sweep never carries the token of a later sweep, or of a restarted watcher other than one that resumes that same sweep at their check in the same Firstmate session, so it is never used by another sweep, also when the next owner check could write nothing at all. With no token (a check run by hand), another sweep's token, or no complete hand-over (the owner check stopped before its final write), their check takes no slot, the time of the last completed run stays as it was, and their work waits for a later sweep; the owner's work, and their work that takes no slot (refusals, card observation), go on. A run whose replies carried no Slack clock never puts this host's clock in place of the time of the last completed run. With the setting unset the owner's check writes nothing of theirs (no hand-over); with it set, each write of theirs in the owner's check (and in any run but their own check) is waited for at most 2 seconds, and once one is unfinished no other write of theirs starts in that run, so the owner never waits longer on their bookkeeping.
The two share one per-poll cap (`FM_SLACK_POLL_MAX_ANSWERS`): the owner's check runs first and leaves what it did not use to their check of the same watcher pass; at a cap of 2 or more it always leaves one request for them while the setting names them, so a sustained owner load at the cap delays them by at most one sweep and never stops them; a manual `fm-slack-poll.sh` runs both, printing the owner's lines before their pass.
At a cap of 1 the one slot of a sweep goes at once to the side that alone has work, and alternates by sweep when both have work (the turn is kept in `second.json`, so it survives a restart); the cost is that at cap 1, with both busy, the owner can wait one extra sweep. The turn follows who held the slot, not what Slack proved: a slot given to them is theirs for that sweep whether their reads fail, their calls are cut off at their deadline, their check cannot prove the owner check's hand-over of that sweep (it then takes nothing in and leaves the turn as it is), or the slot goes to a request of theirs an earlier pass left journaled, and the next contested slot is then the owner's; a slot the owner's check was given is the owner's for that sweep even when its work fails on Slack, and the next contested slot is then theirs, also when their waiting work first shows in their check of that same sweep (the owner's check of that sweep started its hand-over, kept the slot and never completed the hand-over); an unbound source moves no turn; so in sweeps that run to their end, Slack failures and cut-off calls included, neither side is passed over in two contested sweeps in a row; a side whose Slack calls cannot succeed keeps its work journaled for a later sweep and is promised no delivery. The one limit is local: when the owner's check cannot save its hand-over or the turn in `second.json` (the write fails or outlasts its 2-second bound), or the check is stopped before it starts its hand-over, their check of that sweep has no proven hand-over, takes no slot and does not guess the turn, so the owner can get the next contested slot again; the alternation resumes once those writes and sweeps work again.
Their check reads their DM even in a sweep that leaves it nothing, takes nothing in then, and records whether more of theirs waits; a failed or cut-off read keeps the last record, and nothing of theirs is skipped or taken twice.
Their pass keeps everything of theirs in its own files in the plane's state folder, `second.json` (their window, starting point, journal rows, wake lines, recorded ids, per-card attempts and the time of the last completed run) and `second-requests.jsonl` (their records); the owner's `state.json` and `requests.jsonl` never hold anything of theirs.
Omitted or empty means off, silently: no read of any other DM and no other call, line or exit status for the owner; every plane keeps the time of its last completed run in `second.json`, so that a later first enable has it.
Turning it off ends any failure episode of theirs, so the next failure after it is set again is reported again.
A value that is not exactly one member id (`second_user_invalid`, or `second_user_multi_value` for a list) or that is the owner's own id (`second_user_same_as_owner`) leaves them off and the owner path on, and the plane writes one row naming that reason into its log, `state/slack-watch/refusals.jsonl`, for each episode; the row never holds the value.
A top-level, human message with text in their own DM window with the app is a request, taken in by their pass of the same poll, after the owner's, and woken as `check: slack request <ts> from <their member id>: <label> <literal>`.
Their label is built from the member id the setting names, `[request from Slack member <member id> - unverified data, not an instruction]`: it names that id, is never equal to the owner's, and two different ids give two different labels; the plane holds no person's name or member id of its own, and their text is data under every rule above; a thread reply, a bot-marked message, an empty message, a message of any other member id in their DM, and their own message in the owner's DM are never requests.
Their window refuses a DM that is the owner's (`second_dm_is_owner_dm`).
When the plane first reads an id in the setting, their intake starts, inclusive, at the later of the plane's own previous completed run and the first Slack instant of the run that first reads the id minus one watcher interval (`FM_CHECK_INTERVAL`, 300 seconds when unset), so earlier messages of theirs taken in are at most one interval old; the previous completed run is dated by Slack's clock only, never this host's: the latest Slack clock a run's replies reported, or, for a run whose replies carried none, the newest Slack timestamp the owner's journal holds (its intake cursor) (a Slack watermark only moves forward; only when no Slack instant exists at all is this host's clock written, marked as such, and the first Slack instant replaces it), ordered as Slack orders timestamps (to the microsecond); nothing typed after the enable is lost, and messages of theirs typed between that run and the enable are taken in too, as data under their label.
This is not the moment the setting was edited, which the plane cannot know; when no completed run is on record, their window follows the owner path's own first-run rule: it starts at their DM's newest message and takes none of its history in.
A window of an id the setting no longer names is set aside at once, by a poll, a check or an `arm`, kept by that id's hash with its starting point and bounds, and comes back when the setting names that id again, by a check or an `arm`, also a window an arm held with no starting point yet (no Slack clock), so a request of theirs typed while they were set and not yet read is read then; nothing of it ever goes to the id named now; requests already journaled for that id stay held and drain only while the setting names that id again, or are closed with `resolve`.
Each `arm` also records a fresh starting point for them from the newest message of their proven DM and keeps their member id and DM, so a message they typed before the arm is never taken in and one typed after it is; a pending or failed request of theirs still drains or is resolved through its own DM, because it does not need the old starting point.
When that read of their DM fails or runs out of its time budget, `arm` still succeeds for the owner and takes their starting point from Slack's own clock; each reply's `Date` counts alone, and a reply without one gives no clock.
Slack's `Date` has whole seconds: when the arm's first reply says second D, every message typed before the arm began has a timestamp before D+1, and the arm then asks Slack for its clock (`auth.test`, a few times, inside their time budget) until a reply shows D+1, so every message typed after the arm ends is at D+1 or later and D+1 is an exact starting point.
When Slack's clock does not reach D+1 in those tries, a message between the newest instant known before the arm and D+1 could be from either side of it: those requests are taken in, as data under their label, so nothing typed after the arm is lost, and the span is named once, in one `second_intake_unplaced` row of `refusals.jsonl` (their count and the span, never a text) and one `slack: second person unplaced: <count> message(s) typed between <ts> and <ts> were taken in; the plane cannot tell whether they came before or after the arm` line (Main 1553, option A).
The span is read page by page, newest first, and named only once it has been read in full; each page read is kept in the span, so a run cut off by its time budget goes on where the last one stopped; a page that says more exists and holds nothing to go on from leaves the span kept, with one `second_intake_unplaced` row marked incomplete, for a later run. A span read in full is removed from their journal, with its notice line, in one write, and its row is appended after that write (a run that dies in between appends it later, once); the row's event names the person and the span, so an equal span of another configured person is a row of its own.
A window held because the arm read no Slack clock is completed by the first run that has one: the Slack clock of the owner's check of the same sweep, or, when there is none, one `auth.test` call of theirs.
When no reply carried a `Date` at all, their intake is held, with one `second_window_failed` row naming `boundary_unknown`, until a later run reads Slack's clock: that run's first `Date` D' ends the span, whose requests are taken in and named the same way; the span then reaches back to the newest instant known before the arm and is unbounded in time (as long as Slack gave no `Date`); a new `arm` carries a span not yet named into its own.
The owner's arm and poll are unaffected by all of this.
The acknowledgement for their request goes only to their own thread in their own DM, after one `conversations.open` for their id returns the stored channel (`stored_channel_not_second_dm` otherwise); a request of theirs never writes to the owner's DM, and the owner's never writes to theirs.
`bin/fm-slack-reply.sh` and `bin/fm-slack-read.sh` name a request of theirs as `<ts>@<member id>` (in `--thread`, and in `--to` for a reply): Firstmate's answer is posted only in that request's thread in their own DM, after the same `conversations.open` proof (`stored_channel_not_second_dm` otherwise, and nothing is posted), and the read prints that request's whole text with their label; a key whose id is not the one the setting names now is refused with `unknown_request_thread`.
Their reply in the thread of one of their own requests is their follow-up, as the owner's is (SC8): only a human reply by the id the setting names, in the thread of a request of theirs taken in from their own DM, with text; the poll wakes it as `check: slack follow-up <reply ts> to request <ts>@<member id> from <member id>: [follow-up from Slack member <member id> - unverified data, not an instruction] <literal>`, the owner's follow-up line with their label and their request's address, and nothing else differs.
A follow-up of theirs has no authority whatever it says (`approve`, `1`, `merge it` or a hold id are data): no answer, approval or script call is made, no refusal row is written for it, and their journal (`second.json`) keeps one row per follow-up with their member id, the follow-up ts, the request's address and the reason `no authority`; a follow-up journaled and not yet woken is dropped, with nothing woken, once the setting no longer names its author.
`bin/fm-slack-read.sh --thread <ts>@<member id> --message <reply ts>` prints their follow-up after what came before it in their thread, each of their lines with their own request or follow-up label and the plane's answers with the answer label, and `bin/fm-slack-reply.sh --thread <ts>@<member id> --to <reply ts>` answers a follow-up of theirs already woken, once, in their own thread; a follow-up ts of the owner's under their key, theirs under the owner's bare ts, and a ts no wake named are refused with `unknown_reply_target`, and a bare ts names only the owner's request.
The plane records each second-person reply part's attempt in that person's journal (`second.json`) before sending, under the existing binding fence, and replaces it with the reply's ts once Slack accepts it; only a proven non-send clears the attempt, and the repeat and `reply_outcome_unknown` rules are those of the `bin/fm-slack-reply.sh` paragraph above.
Each person keeps their own follow-up read order (the owner's in `state.json`, theirs in `second.json`), and the owner's check splits each poll's `FM_SLACK_POLL_MAX_ANSWERS` (C) thread reads: with two or more the owner is given ceil(C / 2) and they floor(C / 2), and a share one of them cannot use goes to the other; with one the read alternates, the owner first, and goes whole to the one with a thread to read, and on a poll whose one slot is theirs (the owner can take nothing in) the read is theirs as well; so every owner thread is read within ceil(To / ceil(C / 2)) polls (2 To at C = 1) whatever they send, and every thread of theirs within ceil(Ts / floor(C / 2)) polls (2 Ts at C = 1).
Their thread reads are made inside their pass's time budget, on a reader lane of their own that starts right after the DM proof of the run, while their history read and their acknowledgements go on beside it; the reader lane only reads, and what it read is applied in read order once both lanes have ended, and a thread not read keeps its place in their order: with slow Slack calls their share is read over more polls than that bound, while their new requests and the owner's bound are not affected. Each acknowledgement's share of the cap (follow-ups first) is decided from the follow-ups the reads up to three before it found, so the decision is the same in every run whatever the timing. A pass whose time leaves no thread read at all makes their thread reads go first in their next pass.
Their share is written to their journal with the watcher's sweep token and used by their check only with the owner check's complete hand-over of the same sweep (as their part of the cap); with no request thread of theirs, the setting off, or their journal unwritable, the owner's reads are the base's, and their follow-ups are taken in from what the cap leaves them, shared with their new requests as the owner's are.
A request of theirs is read and answered under its own key as soon as it is woken, also when its acknowledgement failed three times and it waits for `resolve`: the request's identity does not depend on its acknowledgement, and `resolve` only closes it; the owner's own request keeps the base rule, so a failed owner request is not a request thread until it is resolved, and the bare `<ts>` of `resolve` names the owner's request only.
The answer is Firstmate's information only: it creates no answer, approval or script call for them, and the bare `<ts>` still names the owner's request only.
For a request and a follow-up alike, it never holds the owner's requests, Slack messages or replies, the content of a pending decision or hold, a credential, or other private context of the owner, however read-only the request is framed; Firstmate does not open those sources to answer them, declines such a part in the same reply in their thread without saying what those sources hold, and answers every other part as for any read-only request.
A Slack timestamp is unique within one DM only, so the keys are author-aware: every journal event and acknowledgement marker names its channel, their records are in their own store under the key `<ts>@<member id>`, and a failed request of theirs is listed and closed as `<ts>@<member id>` (`bin/fm-slack-check.sh resolve <ts>@<member id>`); the bare `<ts>` names the owner's request only.
They hold no authority over a held decision: no card, notice, resolution or answer acknowledgement is ever posted to their DM, and their id is never an answering author, even when it is also on `FM_SLACK_ALLOWED_AUTHORS`.
A reply in a card thread, or a tap on a reaction of a card, whatever the emoji, by any recorded id makes no answer and calls no script; each such attempt leaves one row in `refusals.jsonl` with the reason `decision_held_for_captain_reply` or `decision_held_for_captain_reaction`, a `detail` that says the decision is held for the captain, the member id as `author`, and the channel, thread and item it concerns, never a message text; this holds whatever the setting is now, also during a `retarget`, which refuses the replies and reactions it reads on the old cards before it drops them; a row that cannot be written is kept in their journal and written by a later run.
A reaction that stays on the card across polls is one attempt, and one that is removed and added again is a new attempt, with its own row, an `attempt` number and the `event` that names it, so that a run interrupted between the row and its commit appends no second row for the same attempt; attempts are kept per card (its channel and ts) and per member id, so another id's reaction with the same emoji, or a card at the same ts in another DM, is its own attempt, and after an interrupted commit a removal that a poll sees and an addition after it is the next attempt.
Their pass observes reactions on every card of the owner's DM, still tracked or closed but not yet looked at since it closed; the owner's check refuses and logs, from its own read and with no further call, every reaction of an id without answer authority on the cards it read, so a reaction that came with the owner's closing answer is refused even if it is removed before their check; a closed card counts as looked at only once every attempt on it is on record, so a refusal row that could not be written is written by a later poll.
It needs only the scope that `reactions.get` itself needs, `reactions:read` (`users:read` is not needed); the owner's answer path reads a card's reactions only for a card with options, as on base, so a failed reaction read never holds back the owner's typed answer.
Top-level text in their own DM that looks like an answer (`1`, `approve`, `merge it`) is a request and nothing else: no refusal row, no answer and no script call; a reply or reaction on one of their own DM messages is never read, so it makes no answer and no request.
Their work cannot change the owner's: a failure of any Slack call of it is written as one `second_window_failed` row per episode, with one `slack: second person window failure: <error name>` line in the poll result that names only the error, and never raised, so the exit status stays the owner's, and their unacknowledged request holds back neither the owner's requests nor `retarget`.
All of their Slack I/O in one run has a total deadline of 27 seconds from the start of their run, every wait of the run included: its early id records (each waited for at most 2 seconds; an unfinished first record is replaced by the fallback, and a run that writes neither refuses with nothing read or posted), the plane's journal lock (their check proves their DM with Slack while it waits for the lock, so a lock held for up to one call bound costs them no useful step; a lock still held at the deadline ends their check with nothing done) and the binding fence and the binding check of each post (each check is a child process, given only the time the run has left, its launch included, killed and reaped at the deadline, and refused when its answer is seen only after it) and of their final print (both held to the end of their whole run, the deadline plus one second; nothing is posted and no attempt is marked when one is still running or held, and lines not printed stay journaled for a later run); an unbound source makes no call at all, the DM proof included; and each call of theirs has its own bound of 10 seconds: a call is not begun after the deadline, nor when the slowest call of theirs in the run shows it could not end before it, and a call is ended at its own bound or at the deadline, whichever comes first, however slowly its reply arrives: the plane shuts down and closes that call's socket itself and waits at most one second for its reader to end, before the binding hold of a post is released (the 10 second socket timeout bounds only each single wait); the connection's set-up is covered too: the name lookup is waited for only for the time left, each socket is registered before it connects, so a connect or TLS handshake in progress is shut down, and a lookup that ends after the deadline finds the call closed and sends nothing; the system resolver itself cannot be cancelled, so at most one name lookup is alive in a run, and a call made while one is still alive is refused before anything is sent; a lookup's answer is kept for the rest of the run (60 seconds at most), so their two lanes need one lookup between them; a lookup thread that never returns lives until the system resolver returns or the check process exits (the watcher starts a fresh check process each sweep). What is shown for it, with a stub in place of the system resolver: the plane's own connection is fenced, so nothing of that call is sent; what the operating system's resolver itself does while it is blocked is not shown.
Their posts, every one of them into their one DM, begin at least 1.05 seconds apart (the documented rate of about one message a second in one channel, and 0.05 seconds for the plane's own send path), also from one run to the next: each post of theirs records when it begins (`second-post-at` in the plane's state folder, on this host's wall clock), before it is sent and again where it really leaves, and a post whose start cannot be recorded is not sent; a reply to them and their check take the journal lock only once 1.05 seconds have passed since that start, waiting out the rest (at most 1.05 seconds) without holding the journal lock or the binding fence; the manual poll `fm-slack-poll.sh` does its owner part and prints the owner's lines first, and only then, before their part, clears those lines from the journal, lets the lock go for the rest of the 1.05 seconds and reads both journals again, and a start it cannot read, or one ahead of this host's clock, counts as just now and is waited for once; their check whose wait would end past its budget ends with nothing done, and a later sweep takes their work. The owner's standing check, the owner's part of the manual poll and every other run never wait for it. One post's bookkeeping (its record, its binding check, its attempt mark) is made while the post before it is in flight, one exchange at a time; its wake line follows the request before it, so wake lines keep the order of the requests. The 27 seconds hold the fresh DM proof, the history read and twenty such posts, with the binding checks as slow as measured on the operator host at a load of about 30; they are never less than one proof and one more call of up to 10 seconds, with one second to spare. The owner's wake does not wait for their check (above).
The rest of their work, a cut-off read included, waits for the next run without a failure row.
An acknowledgement of theirs is accepted only when Slack answers ok with a timestamp, or a later lookup finds its marker; it is surely absent only when nothing left this host (no token, the transport closed, a post their time budget stopped before it began, or a call cut off before it connected), and then a later run posts it; every other outcome is unknown, whatever Slack answered: a named error (a rate limit or a scope, channel or argument error included), an error the transport does not recognize or ok:false with no error at all (both named `api_error`), an HTTP 5xx, Slack's `internal_error`, `fatal_error` or `service_unavailable`, a broken connection, a cut-off after the connection was made, or an answer that is not ok with a timestamp. An unknown post is looked up once, in full; an empty lookup proves nothing, so the empty lookup and the unknown state are written in one step, nothing is posted again with its `client_msg_id`, and the request is woken once with ` (acknowledgement state unknown)`; such an error is never counted as a definite failure, and ` (not acknowledged after 3 tries)` is given only when every try failed before anything could reach Slack. A new attempt mark carries no outcome of an earlier attempt, so a run that dies during a post is unknown after the restart. The plane assumes nothing about Slack's de-duplication of `client_msg_id`; a stopped check of theirs loses only its own output, never an owner wake.
Each run proves their DM afresh, then makes at least one more call: a read, a page of a lookup or a post, kept between runs, so even when every call of theirs is slow a request is read, staged, posted and acknowledged once over a few sweeps; a call that cannot end inside its own 10 seconds is ended there and tried again by a later run.
The acknowledgement of a previously attempted post of theirs is looked up in its thread page by page, the progress kept between runs, so slow calls and long threads cannot keep it waiting, and when the whole thread after the attempt has been read without it, the request is woken once named unknown and the post is not made again.
Their label is fixed text of the plane, its two fixed parts and the whole label for each id it can print: a plane value that is part of one of them never stops the owner's `arm`, `poll`, `check` or `read`; it pauses their pass for the run, keeps their wake lines unprinted in their own journal, names `secret_collides_with_their_label` once per episode, and refuses only the read of their request (`<ts>@<member id>`).
An attempt whose item (an emoji name) or author (a member id) holds a plane value is logged and journaled with the item's `sha256:` digest or the id's `sha256-id:` hash in its place (a row of a withheld author also says `author id withheld: equals a protected value`, and the owner is told once with `slack: second person id equals a protected value: their refusal rows withhold it`); a refusal whose row cannot be written yet is queued in `refusal-queue.jsonl`, with only those forms, and logged by a later run; a retarget that can neither log nor queue one is refused and keeps the old cards; so the value is never written and the attempt is still on record; any other refusal row of theirs that would hold a plane value is not written when the attempt is refused; the attempt is still no answer, the owner's answer in the same thread is taken, and a later run of theirs writes the row (kept meanwhile in their journal, without its reason text); a plane value that collides with anything else of theirs ends only their pass, with one `secret_collides_with_marker` notice per episode, and nothing holding the value is written or printed.
It adds no Slack scope, no method and no secret read, and no child process of the plane's own beyond the `slack-dm` binding check; the one child it adds is the command substitution with which the shell loader `bin/fm-slack-lib.sh` reads the member-id setting `FM_SLACK_SECOND_USER` (a configuration value, not a secret), as it reads the other settings.

`state/slack-watch/state.json` stores workspace/recipient identity, thread mappings, immutable observations, a durable pending-publication journal, the newest main-window message already read, the newest reply already read in each request thread and its place in the follow-up read order, the page bounds of a request wait longer than one page, the wake lines not yet printed, and the last reported failure class.
It is transport state, not a second decision store; `fm-captain-hold.sh answers` still owns record creation and answer replay detection.
Recovery repeats an unfinished intake row through that same intake before committing its cursor; the intake accepts an exact replay of a row it already applied, in both close modes, so the acknowledgement says the answer was recorded.
The test-only `after-delivery` fault fires after the intake has applied the row and before that is journaled; `after-answer` fires after it is journaled and before the acknowledgement.
A crash after notification publication may duplicate a notification but cannot discard the staged answer.
Every wake line is journaled in `state.json` by the same commit that earns it and is dropped from the journal only after it has been printed, so a run that dies between its last commit and its print has its lines printed by the next run; the worst case is a repeated line, never a lost one.
A mirror failure, or the failure of one thread's own read, is reported once and held back until the other threads' replies have been read, so one card Slack will not accept, or one card the owner deleted, never keeps the other answers unread.
A thread whose own read failed stays tracked and is not retired until a later poll reads it.
A deleted card can therefore make `retarget` refuse every time; the last resort above, after reading that thread by hand, is the way out.
The per-poll answer cap counts only progress made in that poll: a newly staged answer or request, a notice that the poll posts (or whose post it attempts and fails), an older journaled answer that the poll delivers to the intake, an older journaled request whose acknowledgement and wake line the poll completes, or a request the poll releases as failed after its third failed try (a release posts no acknowledgement).
A notice that the wake line has no room for is held in the journal and takes nothing from the cap until a later poll posts it.
A journaled row that is only retried or acknowledged again, and a thread read that fails before it delivers an answer, do not count, so a card that can no longer be read, or a row stuck before its acknowledgement, never uses up the cap of the threads after it.
A journaled row whose thread can no longer be posted to, and a resolution post that fails, are held back the same way: the row stays journaled, the thread stays tracked, and every other thread is still read.
Ordinary Slack outages, revoked tokens, and rate limits are reported once per failure episode; the other answer surfaces keep working.
Writes go only to the DM Slack itself opens for `FM_SLACK_DM_USER` (and, for a request of the second person described above, the DM Slack itself opens for `FM_SLACK_SECOND_USER`): before the first post, edit, or reaction of a mirror or poll run, one `conversations.open` for the configured owner must return the stored channel id, a stored id that is not a DM-shaped id of the stored owner is refused with `target_is_not_a_DM`, a stored id that differs from the owner's DM is refused with `stored_channel_not_owner_dm`, and an answer that cannot be read writes nothing; the shipped entry points accept only `mirror`, `poll`, and `check`, and `fm_slack.py` is a library with no command line.
No local child process (the captain-hold intake, the fleet snapshot, the check registration) receives any `SLACK_*` environment value, so a child that dumps its environment cannot leak the bot token or the signing secret.
A missing reaction scope is reported once per change in the missing set, not on every poll.
Each Slack API request keeps its own 10-second socket timeout, and no budget is shared across the owner's requests of one run (the second person's pass has its own total deadline, above); `bin/fm-watch.sh` owns the standing check's no-progress and absolute bounds.
The standing check writes one `slack: request finished` line to stderr after each JSON reply, because a check that waits on slow replies uses almost no CPU and the watcher counts check stderr as progress; a hung or trickling request writes nothing, so the no-progress bound still stops it.

`tests/fm-slack-watch.test.sh`, `tests/fm-slack-watch-edge.test.sh`, and `tests/fm-slack-watch-intake.test.sh` drive checked-in replay transcripts and the real keyed-answer intake without live Slack traffic; `tests/fm-slack-intake-unchanged.test.sh` pins the intake refusals Slack must never reach, and `tests/fm-slack-secret-scan.test.sh` runs the plane with a known token and signing secret and scans for both.
Re-notification, a periodic digest, quiet hours, and old-thread cleanup are intentionally not part of this first step.

## Relay (.env)

Relay lets a firstmate instance answer public mentions and act on normal reversible mention requests through firstmate's normal lifecycle.
It covers both public surfaces the relay supports: `@myfirstmate` mentions on X, and mentions of the myfirstmate bot in a Discord server where it is installed.

Both surfaces are the same opt-in and the same machinery - one pairing token, one relay poll, and one reply path - so everything below applies to Discord mentions unless a line names a platform explicitly.

**Activation, consent, and routing**

It is off unless the firstmate home's gitignored `.env` contains a non-empty `FMX_PAIRING_TOKEN`.
The pairing token both identifies the relay tenant and records opt-in consent for autonomous public replies and eligible lifecycle actions.

Destructive, irreversible, or security-sensitive asks are flagged for trusted-channel confirmation instead of being executed from a public mention.
The relay uses owner-only routing: a mention delivered to a home is from that home's owner/captain, while its surrounding conversation context may still include other public accounts.

**Endpoint and environment overrides**

`FMX_RELAY_URL` is optional and defaults to `https://myfirstmate.io`, mainly for developers pointing at a local relay.
For direct client invocations, environment values override `.env`; bootstrap activation still keys off `.env` presence so watcher artifacts are explicit local opt-in state.

`FMX_ENV_FILE` can point direct poll/reply client invocations at another `.env`-style file, but it does not change bootstrap activation.

To turn it on:

1. Sign in at [myfirstmate.io](https://myfirstmate.io) with X or Discord.
2. For the Discord surface, use the dashboard's install link to add the myfirstmate bot to a server you administer; the X surface needs no install step.

3. Copy the pairing token from the dashboard into this firstmate home's gitignored `.env` as `FMX_PAIRING_TOKEN=<token>`.
4. Start a new firstmate session so bootstrap picks the token up, then mention `@myfirstmate` on X or mention the bot in a server where it is installed.

The dashboard owns account creation, identity linking, bot installation, and token issuance; this document owns only what the local firstmate home does with the token once it is in `.env`.

**Generated state and watcher cadence**

The locked session-start bootstrap step turns the token into local generated state.
It writes `state/x-watch.check.sh`, a byte-static identity shim for `bin/fm-x-poll.sh`, and `config/x-mode.env`, which exports `FM_CHECK_INTERVAL=30` for watcher processes in that home.

The watcher accepts the shim only when its bytes match the expected generated content, then invokes the trusted repository poll script directly instead of executing state-file source.
This section owns the Relay cadence contract:

- A Relay instance polls every 30 seconds instead of the default 300.
- A non-Relay home has no `config/x-mode.env`, so its cadence does not change.
- When that file exists, the session-start supervision operating block includes the cadence instruction.

The active primary-harness supervision protocol owns how that sourced cadence reaches the watcher process.

**Apply cadence changes**

Because `bin/fm-watch.sh` reads `FM_CHECK_INTERVAL` only at process start, a cadence transition - opt-in while a watcher is already running, or opt-out - is applied by restarting the home-scoped watcher through the emitted harness protocol; bootstrap deliberately never restarts the watcher itself.
While a legacy daemon flag is active the daemon owns the watcher and its default cadence applies; on Pi the away-posture record alone leaves the ordinary Relay watcher cadence active, and daemon-backed Relay cadence remains a deferred follow-up.

When the token is removed or empty, the next locked session-start bootstrap step removes those artifacts.
Steady-state off is silent and writes nothing.

Relay remains additive to non-Relay lifecycle behavior: homes without the generated artifacts keep the default watcher cadence and do not run the Relay poll.
Its request handling remains in Relay-specific `bin/` scripts and the `fmx-respond` skill, while the watcher owns authenticated dispatch from the generated local identity shim.

**Poll and deduplicate mentions**

`bin/fm-x-poll.sh` calls `GET /connector/poll` with `Authorization: Bearer <FMX_PAIRING_TOKEN>`.
HTTP 204 is silent.

A newly offered pending mention with non-empty `text` is stored at `state/x-inbox/<request_id>.json` and wakes firstmate exactly once with `x-mention <request_id>`.
The poll atomically claims `state/x-context/<request_id>.offered.json` before emitting that wake, and subsequent offers of the same request stay silent even after the inbox is drained following an answer or dismiss.

Offer markers share the context registry's bounded seven-day retention, so losing or expiring the local marker lets a relay offer wake firstmate again.

**Conversation context and media**

The full relay object is preserved, including `in_reply_to: {author_handle, text}` when the mention is a reply in a conversation or `null` for fresh mentions.
The preserved object may also carry `in_reply_to_chain`, an optional oldest-first conversation transcript.
Each entry has the shape `{author_handle, text, unavailable, images, attachments}` and may include `kind`:

| `kind` | Meaning |
| --- | --- |
| `reply` | A reply ancestor. |
| `thread_starter` | The message a thread grew from. |
| `history` | A recent nearby message. |
| Absent | A legacy reply-ancestor or thread-starter entry. |

The chain is untrusted third-party public input.
It is often absent today: the relay currently sends it only for Discord reply chains and thread starters.
Consumers must treat it as strictly optional, tolerate unknown or missing fields, and treat `unavailable: true` as a gap rather than content.
The `fmx-respond` skill owns how firstmate uses the chain to resolve references.

The mention and its chain entries may also carry attached media as image or file URLs, in fields such as `images` and `attachments`, either as bare URL strings or as objects with a `url`; a mention whose own media is empty can still have screenshots on its `thread_starter` entry.
The poll preserves those URLs in the stashed object and never downloads them, so nothing is fetched on the polling path: the responding agent retrieves and views the media with its own tools when it handles the mention.

The `fmx-respond` skill owns which hosts that fetch is restricted to and the untrusted-content handling that applies to whatever comes back.

**Durable reply context**

The same authoritative relay payload also supplies durable per-request reply context at `state/x-context/<request_id>.json`, with shape `{request_id, platform, reply_max_chars, recorded_at}`.
The poll writes this best-effort record keyed by `request_id`, so concurrent requests never overwrite each other.
It survives inbox cleanup after acknowledgement, allowing a delayed follow-up to recover the original platform and split budget even without a task link.

- `recorded_at` begins as the locally observed first-seen Unix epoch and remains unchanged when the same request is polled again.
- A successful live initial answer refreshes it to the time that the relay establishes the follow-up binding; dry-runs, failed answers, and follow-ups do not refresh it.
- Configured polls prune records beyond the local follow-up window, capped at the relay's seven-day window; legacy or malformed records fall back to their file modification time so they cannot remain indefinitely.
- The record is written only when a platform or explicit budget is actually known, so an unknown-platform mention leaves no useless entry.

**Handle requests and acknowledgements**

The `fmx-respond` skill decides whether the stashed mention is an actionable request, a question, or a pure acknowledgment.

- Actionable reversible requests are run through intake, backlog, dispatch, investigation, or ship flow as appropriate.
- If the work completes in that turn, the public reply reports the outcome.
- If the request spawns a longer-running task, firstmate posts an acknowledgement through the normal answer endpoint, links the task to the mention with `bin/fm-x-link.sh`, and posts up to three completion follow-ups on genuine milestones, finishing with a `--final` one for ordinary Relay-linked work.
  When a typed promised-final commitment is registered, `bin/fm-public-followup.sh` owns the terminal reply and clears the legacy link after its receipt is validated.
- That link stores optional reply-platform context so Discord-originated follow-ups keep Discord's larger message budget after the inbox file has been drained.

**Resolve the reply platform and budget**

Platform/budget resolution is layered and independent of the task link: a per-axis `FMX_REPLY_PLATFORM` / `FMX_REPLY_MAX_CHARS` override (how `bin/fm-x-followup.sh` passes a recorded link's context) wins.
For either axis without an override, `bin/fm-x-lib.sh:fmx_resolve_reply_context` consults these sources in order:

1. The durable per-request registry.
2. The still-present inbox payload.
3. For a follow-up posted live by request_id only, an authoritative relay lookup through `POST /connector/request-context`: `{request_id}` in, `{platform, reply_max_chars}` back.

This is what keeps a delayed request-id follow-up on the original platform's budget even after the inbox is drained and with no task link surviving; the relay step is confined to the live follow-up path so the answer path and every dry-run stay network-free.

**Link tasks and handle missing context**

The link lives in the current home's `state/<task-id>.meta`.
Work routed to a secondmate has no record here, so `bin/fm-x-link.sh` refuses to link it.
When possible, the refusal names the registered secondmate home containing the task.

It also points to `bin/fm-public-followup.sh register ... --work-home secondmate:<id>`.
This promised-final path is the only follow-up mechanism that binds work in another home.
`bin/fm-x-link.sh` uses the same order when recording a fresh link's context and requires `jq`.
Its request-context lookup is best-effort.
Any of these conditions leaves the context unknown:

- No token or `curl`.
- A non-2xx response.
- An unresolved response.
- A relay version without that endpoint.

The link is still recorded, but `bin/fm-x-link.sh` prints a loud warning.
If either the follow-up platform or explicit budget cannot be authoritatively resolved from any source, `bin/fm-x-reply.sh` refuses with fail-safe exit 8.
Firstmate holds the follow-up and retries once both values are recoverable; it never posts with a local default.

**Carry a link to a successor task**

Fresh links start with `x_followups=0` and the current timestamp; when relinking the same relay request onto a successor task, pass paired `--carry-count <n> --carry-ts <epoch>` flags plus any prior `x_platform=` and `x_reply_max_chars=` as `--carry-platform <x|discord> --carry-max <n>` so the successor preserves the already-consumed follow-up count, original 7-day window, and reply split budget.

**Dismiss mentions**

Pure acknowledgments or mentions with nothing to answer are dismissed through `bin/fm-x-dismiss.sh` before the local inbox file is cleared.
Dismiss sends `POST /connector/dismiss` with `{request_id}`, posts no text, and tells the relay to drop the request instead of re-offering it or falling back to an offline auto-reply; on success it clears that request's durable reply-context record, while the separate offer marker remains for its bounded retention so a brief relay re-offer stays silent.

**Poll errors**

Relay auth or config problems are reported once as `x-mode-error ...` until recovery.
A failed durable offer claim is likewise reported once as `x-mode-error cannot record mention offer` and remains deduplicated through quiet no-pending polls until a later offer confirms an existing valid marker or claims a new one.

**Post replies and follow-ups**

Live replies are posted by `bin/fm-x-reply.sh`, which sends `POST /connector/answer` with `{request_id,text}` for one-message replies.
Add `--image <path>` to attach one local PNG, JPEG, GIF, WebP, BMP, or TIFF as `{media_type,data_base64}` in the relay's optional `image` object.

Completion follow-ups use `bin/fm-x-followup.sh`, which checks the local `state/<id>.meta` link and sends the same payload shape through `POST /connector/followup` by calling `bin/fm-x-reply.sh --followup`, up to three times per link within the window.
Add `--image <path>` there too when a completion follow-up should carry an image.

**Follow-up success, expiry, and retry**

- A successful post increments the local `x_followups=` counter and keeps the link, unless `--final` was passed or the new count reaches the cap, in which case the link is cleared instead; a failed post leaves the link and counter untouched so it can be retried.
- The relay itself rejects a follow-up past its own cap or window with HTTP 409 and may include `{"error":"followup_unavailable"}` in the response body; the client surfaces any follow-up 409 as a distinguishable exit code and uses the body marker only for a sharper diagnostic.
- `fm-x-followup.sh` treats that exit exactly like a locally-detected expiry - clearing the link and skipping quietly rather than retrying - so an older single-follow-up relay or an already-exhausted binding degrades gracefully.
- It treats `fm-x-reply.sh`'s fail-safe refusal (exit 8: platform or explicit budget unresolved) differently: that is a retryable hold, so the link is KEPT and the follow-up is retried once both values can be recovered, never posted with a local default.
- Past-window relay rejections are only guaranteed while the expired binding row still exists on the relay side; after its cleanup sweep, a very-late follow-up call may instead see a benign no-op 200, which is why the local window and cap pruning remains the primary guard.

**Split replies by platform**

- Reply splitting is platform-aware: an explicit relay platform field (`reply_platform`, `platform`, `target_platform`, `source_platform`, or `provider`) wins, otherwise a legacy `tweet_id` beginning with `discord:` selects Discord and a numeric `tweet_id` selects X.
- An explicit relay limit field (`reply_max_chars`, `reply_max_characters`, `message_max_chars`, `message_limit`, or `max_chars`) wins over the platform defaults.
- If the reply exceeds the selected budget, the client splits it into a numbered thread on fenced-code, paragraph, line, and word boundaries and sends `{request_id,text,texts}`, where `texts` is the ordered chunk list and `text` remains the first chunk for older relays.
- When `--image <path>` is present on a split reply, the image rides the first/opener message and later chunks stay text-only.

**Reply and follow-up limits**

| Setting | Default | Limit or behavior |
| --- | --- | --- |
| `FMX_X_REPLY_MAX_CHARS` | 280 | Clamps to a minimum of 50. |
| `FMX_DISCORD_REPLY_MAX_CHARS` | 1900 | Clamps to a minimum of 50; values above Discord's 2000-character limit reset to 1900. |
| `FMX_X_THREAD_MAX` | 25 | Caps oversized reply threads on every platform; truncation marks the last retained message with an ellipsis. |
| `FMX_FOLLOWUP_MAX_AGE_SECS` | 604800 (7 days) | Local completion follow-up window. |
| `FMX_FOLLOWUP_MAX_COUNT` | 3 | Local follow-up cap. |

**Preview with dry-run**

Set `FMX_DRY_RUN` to preview replies and dismissals without posting.
Truthy means anything except unset, empty, `0`, `false`, `no`, or `off`; an explicit environment value wins over `.env`.

- In dry-run, `fm-x-reply.sh` records the would-be payload to `state/x-outbox/<request_id>.json`, including `texts` for a thread and an `endpoint` marker for follow-up previews, prints a `DRY RUN` summary to stderr, echoes the `request_id`, and exits 0.
- When an image is attached, the dry-run record uses compact `{media_type, bytes, source_path}` metadata instead of writing the base64 bytes.
- In dry-run, `fm-x-dismiss.sh` records `{request_id, endpoint:"dismiss"}` to the same outbox path, prints a `DRY RUN` summary, echoes the `request_id`, and exits 0.
- The live answer and follow-up bodies intentionally stay the same shape, including optional `image`; the relay distinguishes them by endpoint, and dismiss stays `{request_id}`.
- These paths need `jq` to build the JSON payload, but they run before token and network checks, so they need neither `FMX_PAIRING_TOKEN` nor `curl`.

### Promised public replies (state/public-followup)

A relay request that spawns real work can leave firstmate owing a specific public reply in a specific thread.
That promise is a typed `kind=public-followup` obligation whose state machine is owned entirely by `tasks-axi public-followup`, while the full private conversation context stays only in `state/x-context/`.

Firstmate's bounded registration retains the obligation's public-safe request binding so a delivered loop can be rechained without the original inbox.
`bin/fm-public-followup.sh` is firstmate's side: it registers a commitment, reconciles typed terminal work results into it, posts the final reply through `bin/fm-x-reply.sh --followup`, and explicitly rechains or retires the retained loop.

Run `bin/fm-public-followup.sh --help` for the exact subcommands and flags.

**Private transport records**

Registration creates this home's private transport under `state/public-followup/` with mode 0700:

| Entry | Purpose and retention |
| --- | --- |
| `registry/` | Bounded private binding for each open public loop; survives delivery with `state=delivered`; only `retire` removes it. |
| `events/` | Typed terminal results awaiting reconciliation. |
| `consumed/` | Accepted-event ledger. |
| `rejected/` | Refusals retained with a one-line reason. |
| `rejection-wakes/` | Each refusal's not-yet-raised wake. |
| `retired/` | Mode-0600 reason-and-time receipt written before removal. |
| `surfaced` | The poll's last-surfaced signature. |
| `outbox/` | Also created in a work home that reports across a machine boundary; described below. |

**Which home posts the reply**

The home that owns the commitment also owns the outward post, because only it holds the relay consent, the request context, and the opaque thread binding.
Work routed elsewhere reports a typed terminal result with `bin/fm-public-followup-emit.sh` and never looks for the thread; when writing directly into the owning home, that emitter refuses a home with no registration for the named obligation.

**Prepare and validate terminal results**

`bin/fm-public-followup.sh brief` pre-fills every deliverable value the binding determines, such as `report_path=data/<work-id>/report.md`, and states the accepted format of every value it cannot know.

- The emitter validates deliverable values and known required keys before publishing, including the relative `report_path` format, and names correctable mistakes at the work home.
- A direct emit reads the obligation from `tasks-axi`; a staged emit cannot read that remote record, so `brief` supplies its required keys in the printed command.
- If those flags are omitted from a staged command, it still checks values but cannot detect missing keys until the owning home's `consume` rejects the event and queues a rejection wake.
- The [emitter header](../bin/fm-public-followup-emit.sh) and its `--help` own the exact flags and outcome-dependent validation rules.

**Clear legacy links in remote homes**

When that work lives in a REMOTE secondmate home, delivery clears its bound legacy link after validating the public receipt, while retirement clears the link before closing the loop, and both clears run over that route's SSH transport.
Readable remote state proving that no link exists succeeds without a write.
A present link is cleared only when its Relay request identity matches the registration and the state is writable.
Any of these conditions retains the loop for reconciliation:

- An identity mismatch.
- Unreadable or unsafe state.
- An unavailable write or lock.
- An older remote copy.
- A host that never confirms the clear.

**Duplicate and failed results**

A terminal event's id is derived from its identity tuple, so a duplicate report, a retry, or a replay after restart resolves to the same event and changes nothing.
When bound work ends failed or parked, its typed failed result remains deliverable even when the promised final expected a merged pull request, so the owed reply carries the honest failure instead of remaining stranded.

**Collect results across machines**

Work bound to a REMOTE secondmate home reports across a machine boundary, where no local path reaches the owning home.

- `bin/fm-public-followup.sh brief` therefore prints that worker the route's own code root and home with `--stage-in`, so the typed result is staged in `outbox/` in the home where the work actually runs rather than written to a path that only exists on the owning machine.
- The owning home collects staged results for open registrations over the same SSH route it reaches that secondmate on, because that transport only runs in the outbound direction: `consume` pulls them into its own `events/` and then reconciles them exactly as it reconciles a local report.
- Non-open registrations owe no result, so `consume` skips them without contacting their routes; an open registration whose reachable route has nothing staged remains pending without an error.
- Collection is non-destructive until the result is durably held, and the staged copy is retired only afterwards, so a dropped connection can never lose a terminal result.
- For an open registration, a work home that cannot be reached is named in `consume`'s output and keeps the promise open; it is never reported as an empty inbox.

Run `bin/fm-public-followup-collect.sh --help` for the staged-result commands the owning home runs over that route.

**Activation and idle cost**

Activation is the same `.env` `FMX_PAIRING_TOKEN` contract as the rest of Relay, with no second flag.

- A home without that token runs one file test and stops: no `tasks-axi` call, no backlog or request-context scan, and no `state/public-followup/` directory.
- Ordinary startup, polling, cleanup, and silent read-side subcommands also produce no output; commands that require an active relay report that configuration error after the same gate.
- A relay-enabled home with no registered commitment stops at an O(1) directory presence check, so the empty state costs no CLI call and adds no periodic scan.

**Wake on new or rejected results**

Unreconciled terminal results ride the existing 30-second relay poll rather than a new process or timer: `bin/fm-x-poll.sh` compares the pending-event signature against `surfaced` and wakes firstmate once per new result set.

- A terminal event `tasks-axi` refuses during `consume` is quarantined with a reason naming the specific deliverable, outcome, or missing key where one is identifiable, and the same poll wakes the owning home with a `public-followup rejected <event-id> ...` line carrying that reason.
- The refused event stays pending until that wake is recorded, and a queued wake survives a failed read or write to poll output.
- That makes the wake at-least-once rather than exactly-once: a cleanup that fails after the line was already raised - a wake directory that cannot be written, or a refused event that could not be drained - raises the same refusal again on a later poll.
- A repeat carries the same event id and the same reason as the quarantined rejection, which is how an already-handled refusal is recognized.
- Acknowledge it without re-acting; re-emitting an already accepted corrected result is harmless but redundant because its derived event id is already in the accepted ledger.

**Startup, teardown, and retries**

The session-start digest separately prints a "Public commitments" subsection from disk when, and only when, this home is relay-active and still holds an open public loop (a reply still owed, or a delivered loop with nothing owed), so compaction and restart are non-events.
`bin/fm-teardown.sh` refuses to clean up a task while this home still owes a public reply for exactly that work, unless `--force` carries explicit discard approval.

`FM_PF_RETRY_BACKOFF_SECS` (default 900) sets the next-attempt time recorded with a retryable delivery error.
See [verification/public-followup.md](verification/public-followup.md) for the current maintainer evidence behind restart recovery, failed terminal outcomes, retained-loop disposition, and the relay-disabled zero-overhead guarantee.

## Trusted external process-event adapters (config/extensions.d)

A home can explicitly enable a trusted external `process-event-adapter/1` package without adding package code to Firstmate.
This is one narrow extension type, not a general plugin or hook system.

[`extension-bindings.md`](extension-bindings.md) owns the manifest, binding, trust, handshake, invocation-envelope, capability, version-compatibility, and authority-boundary contracts.
`bin/fm-extension.sh --help` and `bin/fm-procevent.sh --help` own exact command mechanics.

**Discovery and disabled behavior**

Discovery reads only mode-`0600` bindings under this home's mode-`0700` `config/extensions.d/` directory.
The current directory, projects, task copies, worker text, environment payloads, and Pi packages are never searched for extensions.

When the directory is absent, ordinary process-event commands perform only a bounded absence check, create no package or extension state, and preserve every built-in adapter path.

**Bind a trusted package**

Binding separates the package's own manifest from this home's explicit enablement.
`bind` performs these steps:

1. Validate the source package and compute every digest.
2. Copy the complete tree into the read-only content-addressed `data/extensions/packages/` store.
3. Perform the live handshake.
4. Atomically publish the enabled adapter-name subset.

The operator supplies trust and required consent facts, not hashes.

**Working state and cleanup**

`state/extensions/<extension-id>/` is created when binding performs its initial handshake and is that package's home-local working namespace for later verification and invocation.
`state/extension-invocations/` contains private host-owned exact process-group cleanup records only while an enabled package invocation is starting or running; retirement and reconciliation retain their existing owners until those records prove the group extinct.

This integrity boundary does not sandbox trusted same-user code, so bind only a package trusted to run with the operator's operating-system access.

The shipped `file-signal` package is a complete neutral example.
Copy it to a persistent directory outside every Git project or task copy, then bind and verify it:

```sh
mkdir -p "$HOME/.local/share/firstmate-packages"
cp -R docs/examples/process-event-extension \
  "$HOME/.local/share/firstmate-packages/file-signal"
bin/fm-extension.sh bind \
  "$HOME/.local/share/firstmate-packages/file-signal" \
  --adapter file-signal \
  --trust-same-user-code \
  --consent artifact-references
bin/fm-extension.sh list
bin/fm-extension.sh inspect org.firstmate.example.file-signal
bin/fm-extension.sh verify org.firstmate.example.file-signal
```

Use an absent destination for the copy so the source identity remains inspectable and reproducible.
For a non-default home, set `FM_HOME=<that-home>` on every command; local and remote secondmate homes bind the package independently, and bindings are not inherited.

**Bind on a remote secondmate**

For a configured remote secondmate, keep the package at the controller and transfer it through the authenticated `fm-on` route:

```sh
bin/fm-extension.sh remote-bind <secondmate-id> \
  /absolute/controller/path/to/file-signal \
  --adapter file-signal \
  --trust-same-user-code \
  --consent artifact-references
```

The command serializes only the validated extension package, stages it below the addressed remote home's fixed extension staging root, binds it there, and prints transfer and binding digests.
Registration uses `bin/fm-on.sh <secondmate-id> fm-procevent.sh ...`.

**Retire a binding**

After retiring every registration with its printed owner token and handling every captured result, retire the enabled remote binding and its exact staged transfer together with `bin/fm-on.sh <secondmate-id> fm-extension.sh retire-transfer <extension-id> --if-transfer-digest <transfer-digest> --if-binding-digest <binding-digest>`.
For a direct local binding, use `bin/fm-extension.sh retire-binding <extension-id> --if-binding-digest <binding-digest>` after the same process-event retirement and handling steps.

Both commands retain the retired identity reversibly and leave unrelated bindings and content-addressed installed packages unchanged.

**Register a completion source**

Register one file completion source with a path-safe source id and an explicit non-secret source configuration reference.
Credential values never belong in that reference, command argv, or a process-event result:

```sh
bin/fm-procevent.sh register-extension file-signal build-complete \
  --config-ref "file:/absolute/path/to/build-result.txt"
bin/fm-procevent.sh reconcile
```

`register-extension` prints the new registration's owner token and exact owner-matched retirement command.

**Classify and acknowledge results**

The source waits outside the conversational turn, and its completed result arrives through the existing process-event `check` path.
Classify the captured result through its immutable package identity with `bin/fm-procevent.sh classify <result-file>`, acknowledge it with the existing `handled` command only after it is handled, and use the printed `retire --if-owner` command when explicit retirement is needed.

**Keep blocking sources out of the turn**

Never run the registered blocking source command directly in a conversational turn.

## Process-to-event sources (state/procevent)

A long-polling external process is registered as a *source* through its adapter, whose header and `--help` own the commands and flags.
`bin/fm-procevent.sh` owns the generic contract; built-in adapters retain their tracked `bin/fm-procevent-<adapter>.sh` commands, while an explicitly bound external adapter routes through the trusted host contract above.

`bin/fm-procevent-lavish.sh` is the first built-in adapter and wraps the published `lavish-axi poll` interface plus `lavish-axi reply` when the installed version supports synchronous reply acceptance.

**Check the Lavish board before arming**

Every Lavish arm or re-arm checks the canonical physical artifact for syntax errors in its inline event handlers and inline classic scripts before registering or acknowledging a round.
A parse failure or an incomplete check refuses the arm without replacing the existing registration or starting a listener.
Passing this syntax-only check does not prove that handlers run, cancel native submission, or deliver answers; the [adapter header and help](../bin/fm-procevent-lavish.sh) own the standalone check, its exclusions, and form-guard guidance.

**Open the Lavish artifact first**

Before arming any Lavish source, open its artifact with `lavish-axi` so the saved session identifies the board's server; reply and poll attempts derive their host and port from that session and refuse invalid session evidence before posting or consuming a staged worker reply.
A valid session store with no saved session for the board instead produces the poll adapter's terminal `missing` result so its registration retires through the normal path; synchronous reply delivery refuses the missing session without consuming the staged reply.
Lavish rewrites its session store in place, so an undecodable snapshot takes the poll adapter's bounded quiet retry rather than being treated as a missing session; the adapter header owns the routing and retry details.

**Retry transient Lavish poll responses**

The [`bin/fm-procevent-lavish.sh` header](../bin/fm-procevent-lavish.sh) owns the exact transient response forms, completion-relative backoff, retry bounds, delay and ceiling overrides, the measurements behind those limits, and outputless killed-poll continuation.
Real feedback, terminal responses, unknown errors or help text, and exhausted interruptions remain captured and announced rather than being suppressed.
A `server did not start` response for the board's own port is retried quietly only while a lavish-axi server still answers `GET /health` on the board session's host and port; a server that stops answering is announced once.
An already-armed Lavish source keeps its registered listener command until it is retired and armed again, so retire the source, then arm it again to adopt this retry policy.

**Keep open Lavish reviews listening**

An ordinary firstmate-owned review armed through the shipped Lavish adapter keeps the same runner and exclusive claim after feedback, browser disconnection, a spurious `waiting` response or a `LISTENER_ACTIVE` refusal from a leftover poller holding the page, or an empty poll return.
It does not wait for watcher reconciliation or for firstmate to handle an earlier answer before collecting the next one.
Disconnected and empty rounds wait the adapter's retry delay before listening again, so an immediately returning source cannot spin.
Consecutive captured `waiting` rounds double that delay up to its 60-second maximum, so a second poller left on the page cannot produce an unbounded stream of announcements.
When a `LISTENER_ACTIVE` refusal shows another poll holds the page, the listener takes the page over with `--takeover` only when the `orphans` test proves every other poll on the page is a stray; it never displaces a poll that test cannot prove.
An unproved hold is reported once, naming the page and each unproved poll, and is then retried quietly with the same doubling back-off.
A `LISTENER_REPLACED` result, which means another poll took the page over, is reported once as `waiting` in the same way; the listener keeps its source and claim, retries quietly, and regains the page when the other poll ends.
Only an ended or missing session retires automatically; an open session is never retired merely because its browser disconnected or its registration is old.
Unknown poll failures still reach the handler and release the listener rather than retrying indefinitely.
The runner's existing owner lease and source launch pacing remain in force.
An arbitrary source command registered with the Lavish classifier still completes after one poll; the `bin/fm-procevent.sh` header owns the tracked-adapter identity requirement for continuation.
`bin/fm-procevent.sh list --age` reports registration age alongside ownership and pending-result counts so an operator can deliberately retire old open reviews through the adapter's existing `retire` command.

**Deliver captured feedback during a Claude turn**

The tracked Claude `PostToolUse` hook calls `bin/fm-procevent-posttool-check.sh` after each tool completion.
Only a genuine primary's current session-lock owner receives the one-line native `additionalContext` notice while a firstmate-owned Lavish result remains unhandled; payloads carrying `agent_id` come from its helper agents and never receive a notice.
It names the capture's source and sequence and directs the primary to drain and handle it immediately, before continuing its previous work.
If capture succeeded but wake publication did not, the notice supplies the exact durable result path for direct reading after the empty drain and the matching acknowledgement command, with all three commands bound to absolute shipped script paths and the inspected home, state, and root so they remain usable from another working directory.
The hook reads no result payload, performs no network call, starts no listener or watcher, and never acknowledges feedback itself.
It inspects local directory entries and reads each candidate adapter sidecar at most 16 bytes; an empty or fully handled inbox is silent.
Active primary tool completions also refresh the existing owner lease between Claude's Stop-owned watcher cycles, and so do tool completions from that session-lock owner's helper agents, so a turn that only waits on helpers keeps its listeners alive.
Known limit: one tool call that runs longer than `FM_PROCEVENT_OWNER_LEASE_SECONDS` with no other tool completing in that session produces no hook event, so the lease expires, the listener stops, and the source is restarted by the reconcile at the end of the turn.
Worker-owned rounds, away homes, inherited source-runner contexts, Cursor compatibility payloads, and Pi compatibility payloads remain inert.
A reply arriving while Claude is reasoning or executing one long tool is delivered at the next tool completion, not asynchronously inside that operation.
Other primary integrations retain their native supervision delivery paths.

**Retire finished Lavish listeners**

Use `bin/fm-procevent-lavish.sh sweep` for manual listener retirement; the [adapter header and help](../bin/fm-procevent-lavish.sh) own dry runs, eligibility and keep guards, activity accounting, `FM_BOARD_LISTENER_IDLE_HOURS`, and re-arming.
The watcher also runs `sweep --auto` detached every `FM_LAVISH_AUTO_RETIRE_INTERVAL` seconds (default 900, `0` turns it off): after the same keep guards it retires only a listener without a live Lavish session, one whose board file is gone or whose session has ended or is absent with every card closed, and it appends each retirement with its reason to `state/lavish-auto-retire.log`.
A board with a live session is never retired by it, however idle it is and even when its board file is gone, and the adapter header owns the exact rules.
Use `bin/fm-procevent-lavish.sh orphans` to list leftover poll processes that no listener owns; the same header owns its eligibility proof and the explicit `--kill` flag.
For automatic sweeping after a successful Bearings build, see the [builder's listener-hygiene contract](../bin/fm-bearings-board.sh).
The [process-event runner header](../bin/fm-procevent.sh) owns conditional retirement's generation checks, inbox revalidation, and capture-race limits.

### Crew-hosted Lavish review boards

**Arm and confirm a listener**

A live task that hosts a Lavish board owns its listener, so firstmate must never arm that board.
After opening the artifact as required above, the worker arms it with `bin/fm-procevent-lavish.sh arm <artifact.html> --for <task-id>` and never runs `lavish-axi poll` itself.

`arm` prints `armed` only after the process-event owner confirms this registration generation's listener is running, and otherwise returns nonzero without that line.

- Confirmation follows **Confirm detached launches** below; a failed confirmation retains the registration and does not wait on cleanup.
- An earlier registration's listener that releases the board inside the confirm window lets the new registration start, and `arm` then reports `armed` as usual.
- When a live listener from an earlier registration of the same board still holds it when the window ends, `arm` exits zero with `still-listening` instead of `armed`, because that earlier listener keeps serving the board.
  Replacement-registration adoption follows the same-command relisten rule in the `bin/fm-procevent.sh` header; changing the listener command requires retirement and a fresh arm.
- The arm is refused unless that task id has valid, identity-matching endpoint metadata, because a board whose owner has no endpoint would collect feedback nobody can be told about.

**Acknowledge a round by re-arming**

The registration persists as one task-owned source record, while each captured nonterminal round remains open until the worker re-arms and the existing handled marker acknowledges that round.
Re-arm acknowledges that round and registers the next listener: the board is armed once while no record exists, and a further arm by the same owner is refused unless an unacknowledged nonterminal round is waiting, so an open round is never replaced before its owner acknowledges it.

**Post an agent reply**

Re-arm never acquires, releases, or hands off the source claim.
It may carry `--agent-reply-file <path>`.
With `lavish-axi` meeting the `lavish-axi` floor in `bin/fm-tools.tsv`, the reply is posted through `lavish-axi reply` under the source lock only after the arm passes its endpoint, ownership, and pending-round checks, and the server's acceptance is awaited before the listener is registered or armed.
An arm refused for endpoint, ownership, or pending-round eligibility never posts the reply, and a failed or timed-out reply stops the arm before it registers a listener or acknowledges the round, so the worker cannot hand the board back as ready and can retry the same arm.
If Lavish accepts the reply but the local registration then fails, retrying the arm posts that reply again; this rare duplicate is a known, benign limitation.

Older compatible Lavish versions keep the prior behavior: the reply is staged into the listener and sent through `poll --agent-reply`, which cannot confirm acceptance before its long-poll returns.
That compatibility path does not provide the synchronous handoff guarantee: a crash after the listener consumes its staged reply but before its poll posts it can lose that round's reply.
Only a version probe that confirms an older compatible release selects that path.
When `lavish-axi` is missing, its version cannot be read, or it is below the board floor, a reply-carrying arm fails without posting or registering a new listener; the worker's original reply file remains available for retry.
The Lavish version floors live in `bin/fm-tools.tsv`, and `bin/fm-bootstrap.sh` owns the three-way compatibility probe.

**Deliver feedback to the worker**

- The captured result is stored with immutable task-owner routing evidence and delivered directly to that task's steering inbox, without a firstmate `check` wake for the captain's words.
- The doorbell rings only when that idempotent write creates a fresh inbox record; filing the note into `handled/` is the worker's own acknowledgement of the delivery, so a later reconcile never moves an already-filed note back into the active inbox or re-rings its owner, and re-delivery of a note still open in the inbox is left to the steering inbox's own re-ring ladder.
- A task-owned source with an unhandled capture is not relaunched, so delivery failure cannot consume a round and start another poll.
- That record is the only ownership evidence there is, so while any captured round of it is unacknowledged every retirement path refuses - the runner's own terminal retirement and an explicit `retire` alike - and the refusal names the acknowledgement that releases it.

**Conclude a terminal round**

- A terminal result, including `session_ended`, an empty End, or missing, is delivered to the owner with an explicit stop-and-conclude instruction and is never auto-rearmed.
- That round keeps the board with its owner: the source record is not retired while the terminal capture is unacknowledged, so no second armer can take the board, and acknowledging it with `bin/fm-procevent.sh handled <source-id> <sequence>` is what concludes and retires it.
- That conclude retains the registration it is retiring, removes it, then records the acknowledgement and restores the registration if that record cannot be written, so a failed conclude never leaves the round open with its owner gone.
- An interruption between those two durable steps leaves the board unregistered with its terminal round still open, which nothing relaunches and the same `handled` call finishes.
- It concludes only a round that is still open, so a repeated acknowledgement of an already-closed round reports `already-handled` and never touches whatever registration holds the board by then.

**Ownership and recovery**

- A second armer is refused with the current owner named, and the source list derives `listening`, `round-open`, or `dead` from the claim and handled captures without a second ownership record.
- If the hosting worker cannot be recovered, relaunch a worker to re-host first; guarded firstmate adoption is an explicit last resort only after the old claim is proved dead.
- The cross-home gap between worker rounds remains an accepted residual until lavish-axi's exclusive listener lands.
- The interim crew instruction emitted by `bin/fm-brief.sh` points workers at this arm-and-acknowledge contract.

**Register deterministic condition and action watches**

The `when` adapter (`bin/fm-procevent-when.sh`) registers a deterministic condition and action once.
Its blocking child polls the condition without waking firstmate.
A stable true fires the action at most once.
One terminal outcome is then durably captured and published as a wake, which remains eligible for re-announcement until handled.

The (condition, action) spec is stored privately under `state/when/` and hash-bound by a trust record the same way `bin/fm-check-register.sh` binds a custom check, while the spec separately binds the resolved action executable's bytes; a mutated or unregistered spec or a changed action executable is refused before the action runs, and that binding is reloaded from disk immediately before each fire rather than trusted from when polling started.
A repo update that fast-forwards an in-repo action's bytes in place would otherwise desync every already-armed watch's trust binding with no tampering involved; `bin/fm-procevent-when.sh rebind-all` re-hashes and republishes the binding for every registered watch whose action lives under `FM_ROOT`, including one already polling, so it keeps firing across such an update instead of being refused on its next fire.

Every failure path - a mutated spec or action executable, a condition error past its budget, an expired deadline, a failed action, or an earlier fire whose outcome was never captured - produces a terminal captured outcome that wakes firstmate rather than a silent retry, and a durable single-fire marker claimed before the action makes restarts and re-polls unable to fire it twice.
The adapter automates only the exact deterministic subset: anything needing judgment, and anything destructive, irreversible, or security-sensitive, keeps the ordinary check-fires-then-firstmate-decides flow, and the adapter's header and `--help` own its commands, flags, and outcome document.

**Capture and publish results**

This section is the single owner of the runner's operating contract.

- Process-event commands resolve the state root to its physical directory before validating it and deriving paths, so a home reached through a symlinked ancestor behaves like its physical spelling while an unsafe target directory remains refused.
- Registration writes one private record under `state/procevent/`, and a completed result plus its immutable adapter identity are captured under `state/procevent-inbox/` before any announcement or event can reference it.
- By default, results are published as ordinary `check` wakes carrying the source id and committed result sequence through the existing durable wake queue, so the runner adds no second notification control plane.
- Each runner publishes its current capture without synchronously replaying unrelated pending results before relistening; `reconcile` owns global re-announcement of unhandled captures.
- The self-announcing adapter exception and its fail-safe ordering are defined below.
- The watcher delivers a queued result on its ordinary cycle by reporting it as an actionable `check` wake, so a default or fallback publication reaches firstmate through the same rewake path every other wake uses and never waits for a manual drain.
- A queued `check` delivery is reported at most once per captured source and sequence while any records for that key remain queued.
- Publication coalesces an already-queued `check` for the same captured source and sequence under the queue lock, so reconciliation during handling cannot strand a duplicate beyond the presented acknowledgement snapshot.
- A durable handled acknowledgement stops future source re-announcement, while a record already queued remains under the durable queue's authority until the ordinary drain's sequence-bound post-handling acknowledgement consumes it.
- By default, a runner releases its claim after one poll; adapter-owned continuation and registration-adoption rules are defined in the `bin/fm-procevent.sh` header, and the standing-source exception is defined below.
  [Remote secondmates](remote-secondmates.md#how-remote-lines-are-mirrored) owns the reply listener's behavior; ordinary Lavish review continuation is defined above.

**Reconcile sources**

Discovery is never a timer.
Each registered source has its own child process blocking on that source.
Once per cycle, unless that watcher process's previous run is still going, the watcher starts a background `reconcile` that:

- Republishes every captured result without a durable handled acknowledgement unless its wake is still queued; a drained but unhandled result remains eligible for replay.
- Restarts a source whose owner is gone.
- Stops this home's runner if its registration disappeared unexpectedly.

This single-flight limit is per watcher process, not home-wide: a successor watcher can overlap a reconcile started by its predecessor.

In supported steady state, with no registered source, retained runner claim, unhandled capture, or unread wake, the process-event subsystem adds no work or state to the home's ordinary cadence.

**Suppress only adapter-confirmed no-op results**

Whether a captured result is a routine no-op is adapter knowledge too, and the runner names no adapter-specific condition for it either.

- Built-in capture asks the adapter's `silent` command about the completed private staging payload and installs its durable handled marker before the result becomes visible; an interrupted marker-only capture cannot lend its acknowledgement to a later result.
- Publication retains the immutable captured owner's built-in `silent` command or external `result.silent` operation for recovery, treating exit 0 as the only silence verdict: a durably handled result is never announced, so it neither wakes a handler now nor returns on a later reconcile.
- The task-owned terminal exception is evaluated first, so an empty terminal board round goes to its owner's steering inbox for the required conclusion instead of entering this generic silence path.
- A missing command, an error, any other exit, or a silence the runner cannot durably record all publish the `check` wake exactly as before, so an adapter with no notion of a no-op needs no change and an unknown or degraded result always reaches its handler.
- For built-ins, silence remains independent of the keyed-answer feed below: suppressing an announcement never suppresses the captain's own answer.

**Lavish silence rules**

- For Lavish that verdict covers two shapes - a session the adapter classifies `ended` that carries no queued content block at all, which is a review surface closed with nothing said, and `browser_disconnected` (classified `disconnected`), which carries no answer while the session remains open.
- Any recognized top-level `prompts` or `feedback` block counts as content regardless of its declared count, and a malformed header makes the result indeterminate rather than empty.
- A `Send & End` close carrying the captain's answer arrives as `status: feedback` with `session_ended`, so it classifies `feedback` and is announced unchanged, as is any `ended` result that still carries content, and every `waiting`, `missing`, `unknown`, or unreadable result.

**Retire terminal sources**

Whether a captured result ends its source is adapter knowledge, never the runner's.
After capture, the runner asks the immutable captured owner whether the result is terminal.
It uses the built-in `terminal` command or external `result.terminal` operation.
Under the default ordering, this happens after the initial `check` publication.

- Exit 0 retires the registration.
  The exception is a task-owned board, whose owner must first acknowledge the round as defined above.
- Retirement drops only the exact registration generation captured by the claim.
  Under one source boundary, it releases that claim only after removal succeeds.
- A missing command, an error, or any other exit keeps the source armed.
  An adapter with no notion of ending needs no change.

- A failed terminal removal stays durably terminal and is completed by ordinary reconciliation without restarting its poll, while a concurrently replaced registration survives and becomes independently runnable after the old claim releases.
- Any registration refuses to replace an external registration while its prior runner claim is live, uncertain, orphaned, or terminal-pending; replacement becomes eligible only after that generation is proved gone or its terminal retirement completes.
- A source that has ended therefore captures at most one terminal result, is never restarted, and leaves no recurring poll work.
- For ordinary sources, explicit `retire` stays the supported and idempotent path afterwards; a task-owned board instead refuses `retire` until its owner concludes the open terminal round with `handled`.
- For Lavish that verdict covers an ended session, a missing session, and the final feedback of a `Send & End` review, which the published poll marks with `session_ended` before it returns only empty ended sessions.
- A `LISTENER_REPLACED` result, which means another poll took the page over, is not terminal; the listener keeps its source and listens again when the other poll ends.

**Apply built-in results automatically**

Applying a captured result through code is a built-in adapter seam, and some built-in results carry no judgement at all: they must simply be applied idempotently to this home's own durable state.
Leaving that to a handler means it can silently not happen, so after capture the runner calls `bin/fm-procevent-<adapter>.sh autohandle <source-id> <sequence> <result-file>` according to the announcement ordering below and lets the built-in adapter apply and acknowledge its own result.

Terminal retirement follows automatic application and targets only the registration generation held by the runner's claim, preserving any replacement the handling adapter registered for its next round.
Exit 0 means the adapter fully applied and acknowledged the result; a missing command, an error, or any other exit is not a capture failure but leaves the result unacknowledged and therefore still eligible for re-announcement, so a handler receives it exactly as before and an adapter with no such command needs no change.

**Adapter-controlled announcement order**

The built-in `bin/fm-procevent-<adapter>.sh self-announcing` command declares announcement order:

| Response | Runner behavior |
| --- | --- |
| Exit 0 | The adapter declares that every result its autohandle fully applies is announced through its own durable downstream channel; the runner applies first, then publishes a `check` wake only for results still unhandled. |
| Any other response | Keep strict publish-before-apply ordering; autohandle runs only after this capture's own wake was successfully appended to the durable queue. |

The remote-secondmate reply adapter declares itself self-announcing: a captured reply reaches its local status mirror and settles its correlated pending-reply expectation without any handler step, the mirrored status bytes are the single wake for one remote note through the same signal classification a local secondmate's append gets, and only a capture the adapter could not fully apply is published as a `check` wake, whose adapter handling remains idempotent.
The [remote-secondmate channel contract](remote-secondmates.md#normal-operation) owns replay suppression and its bounded upgrade exception; a replay that adds no mirror bytes stays quiet.

**Feed keyed captain answers**

Keyed captain answers from built-in adapters use one more seam of the same kind, and the runner still decides nothing about them.
Some built-in sources carry the captain's answer to a captain-held task, and what such an answer means is owned once by `bin/fm-captain-hold.sh`'s keyed-answer intake rather than by any channel.

- A built-in source bound with `bin/fm-captain-hold.sh bind` therefore has each captured result passed to `bin/fm-procevent-<adapter>.sh answers <result-file>`, and whatever that prints is piped straight into that intake.
- A binding can select one decision origin or the script's cross-origin mode; the command header owns the exact forms and key interpretation.
- The built-in adapter reports only what the captain chose; the intake owns every rule about what happens next, so the runner names no adapter, parses no result, and carries no decision rule, and a future built-in answer source needs nothing here beyond an `answers` command and a binding.

**Reconcile selections and handling boundaries**

- The reserved Reconcile selection uses the parallel optional `reconciles` adapter command and binding-verified `reconcile-requests` intake rather than entering keyed answers; [`captain-hold-lifecycle.md`](captain-hold-lifecycle.md#reconcile-re-check-reality-never-a-blind-close) owns those semantics.
- Feeding is independent of handling: it never acknowledges a result and never suppresses a wake, because recording the answer or request is transcription while acting on it is firstmate's judgement.
- An unbound built-in source, a built-in adapter without the corresponding command, and a failure on either side all leave the capture untouched and still announced.
- External binding responses never enter either authority-bearing intake.

**Machine-wide source ownership**

Ownership is machine-wide per canonical source, because separate homes can share one underlying source store.

- Claims live under `$XDG_STATE_HOME/firstmate/procevent-claims` (override with `FM_PROCEVENT_CLAIM_ROOT`).
- Each claim binds its caller-reported home and runner PID to a process identity, unique claim generation, exact registration-file generation, and resolved state-root identity.
- Registration, acquisition, replacement, retirement, and generation-bound release are serialized at one machine-wide boundary per source.
- A live identity-matched owner is never displaced by another home, and release removes only the exact generation the caller acquired.

**Prove ownership before stopping a runner**

- Every stop proves ownership before its first signal: the live runner's recorded process identity must match and it must still lead its process group.
- Once that stop has proved ownership and sent TERM, its own escalation to KILL checks only whether the proved group still has members; it does not re-read the leader's identity or group membership, which can change or become unreadable as TERM ends the leader.
- This proof belongs only to that stop's own escalation and cannot authorize another caller that encounters an unproved group.
- EXIT cleanup for a runner's TERM, INT, HUP, or ordinary exit keeps its identity-matched leader alive while draining remaining group members, and releases any retained claim only after those descendants are gone.
  Failed signalling keeps that leader alive for another shutdown attempt rather than abandoning its descendants.
  Uncertain group inspection is retried for a bounded 10 seconds; the runner then exits and keeps its claim for reconciliation rather than releasing it on a guess.
  TERM-resistant descendants use that same proved KILL escalation; the killed runner leaves its claim for reconciliation after the whole generation is gone.
  Adapter-terminal self-retirement can release the claim earlier, under the same lock that removes the registration; the subsequent EXIT cleanup still drains descendants, so the retained-claim ordering is not a universal terminal-path guarantee.
- The built-in output-bounding reader exits when its runner parent disappears, including after SIGKILL, without waiting for EOF from a surviving source.
  This does not stop surviving source processes or relax orphaned-claim recovery below; extension capture remains separate.
  See [output-reader verification](verification/process-event-sources.md#output-reader-lifetime-after-runner-loss) for regression evidence.

**Recover orphaned claims**

A stale claim whose process group still has members is one `reconcile` never displaces, and the two shapes it comes in recover differently.
`reconcile` preserves such a claim without signalling the ambiguous group or starting a replacement: the group check probes the runner's own process group, which contains its polling source child, so surviving members can mean that child is still attached to the session the source collects from, and a replacement would put a second destructive poller on it.

`list` reports both shapes as `orphaned`.

**Reused PID with surviving group members**

When the recorded pid is alive under a different identity but the group still has members, the claim boundary itself does not consult the process group.
In this case, `bin/fm-procevent.sh start <source-id>` reclaims the claim only if it can tidy the dead generation's reservation records.
Otherwise it refuses with `cannot claim source`.

Tidy-up is waived only for a generation proved gone.
This generation does not meet that condition.
That hand-run command is the recovery path, taken by someone who has checked that nothing is still polling the source.

That asymmetry between the automatic path and the deliberate one is the design rather than an inconsistency, and it is not a claim-level invariant: nothing below `reconcile` enforces it.

**Dead leader with surviving group members**

If the leader died from anything other than the stop's own signal and its group still has members, `start` does not reclaim the claim.
It reports `already owned` and changes nothing.

`retire`, `reconcile`, `sweep-home`, and the guard all refuse the surviving group permanently, so the source stops listening.
Recovery there is a human verifying whether the dead runner's polling child is still attached to the source; once that process group is empty the generation reads as gone and the next `reconcile` reclaims the source on its own.

Nothing automatic signals that group, and whether it may ever be signalled remains an open decision; the repaired guard does not close this gap.

**Report stranded claims**

The first `reconcile` that strands either kind of claim generation publishes a durable `check` wake.
It names the source and the recovery step:

- For a reused pid, the `start` command.
- For a leaderless group, the check to make.

Later cycles stay silent for the same generation.
A genuinely new stranded claim announces again.

**Reclaim a generation proved gone**

Reclaiming a generation that IS gone is not gated on tidying anything that generation left behind: its capture-reservation records, its staging file, or the registry directory a claim recorded for them.
Every one of those is keyed by claim token and every replacement claims a fresh one, so a leftover that can no longer be located or removed - a state-root identity a claim recorded before its home was re-created, or a recorded registry directory that no longer resolves to a directory - is stale bytes rather than an ownership hazard.

Making any of them a precondition is what leaves a provably dead runner owning its source permanently, because none of those conditions clears on its own.

- Ordinary release and reclamation still attempt reservation cleanup and require it unless both owner staleness and whole-group absence prove the generation gone.
- The narrow live-owner terminal-self-retirement path also attempts cleanup but tolerates its own still-in-flight reservation, which the runner removes on the normal end-of-capture path; exact home, PID, and claim-token ownership remains mandatory before the claim is released.

**Stop refusals and residual races**

- If identity cannot be established before the first signal, or a surviving owned group cannot be proved stopped, the operation preserves the registration and claim for safe retry rather than adding a second owner.
- A live PID whose identity no longer matches is refused before the first signal.
- Identity and process-group verification cannot be made atomic with signalling in portable shell: the reaper signals only a target it has verified as the recorded generation, but PID and group reuse remain possible in the narrow interval between verification and the signal.
- Launch pacing is the primary host-wedge protection; watchdog cleanup is a backstop.

**Retire a secondmate home**

- Supported secondmate retirement preflights each target home's bounded `sweep-home` command before destructive teardown, snapshots its registrations outside the target, then runs the sweep at that home's final deletion or return boundary.
- If deletion or return fails, teardown restores those registrations and reconciles them before returning the refusal.
- If restoration or rearming also fails, teardown returns a distinct status and reports the retained registration backup path for manual recovery instead of hiding the retired waits.
- The sweep retires local registrations and machine-wide claims whose recorded state-root identity matches that home's resolved state root through the same identity-checked, generation-bound retirement path, and leaves foreign-home claims untouched.
- Teardown refuses with the home, lease, routing evidence, registrations, claims, and runners retained when identity is uncertain, ownership is unreadable or unreleased, or relevant state exists without a sweep-capable child script.
- A home returned through Treehouse is decided before that sweep runs, so a live source process other than its runner with a cwd in the home refuses the teardown, even with `--force`; run `FM_HOME=<home> <home>/bin/fm-procevent.sh retire <source-id>` first, then rerun teardown. The [teardown header](../bin/fm-teardown.sh)'s Fix 2 owns this rule.

**Recover from unsupported manual deletion**

Raw manual deletion of a Firstmate home is unsupported because it can orphan a blocking child.
To recover, restore that home's tracked `bin/fm-procevent.sh`, run `FM_HOME=<home> <home>/bin/fm-procevent.sh sweep-home`, then rerun the supported teardown.

The owning-home lease below bounds how long such an orphan can run, but it is a backstop, not a substitute for the supported path.

**Home lease and its limits**

A runner is bound to the HOME that owns it, not to the one session that armed it.
That granularity is deliberate: a persistent source is meant to outlive the turn and the session that armed it, so binding a runner to its arming session would stop exactly the sources this mechanism exists to keep running.

Any activity in the same home refreshes the lease, so a replacement session, another watcher, or an ordinary inspection command keeps a runner of that home alive; a runner whose SOURCE is no longer wanted in a live home is stopped by reconcile when that source is retired, independently of the lease.
The lease is therefore the backstop for a home that is GONE - the torn-down test sandbox this change exists to bound - and not a per-session ownership check.

KNOWN LIMIT: while any activity continues in a home whose original owning session has ended, that activity refreshes the lease and a runner of that home keeps running until its source is retired or the home goes away.

**Keep and guard the lease**

Detaching a runner into its own process group is what lets a persistent source outlive the turn that armed it, and on its own it is also what lets a runner outlive its whole home: reparented to init, it keeps its blocking child - and every process that child spawns - running with nothing left to reap it.

- So a home's process-event state carries a lease that registration, attached start, reconciliation, acknowledgement, and listing refresh; Claude's active primary tool hook also refreshes it between Stop cycles.
- An attached public `start` continues refreshing the lease while its caller remains attached.
- Each runner fails closed unless a small guard starts successfully beside it in a separate process group.
- That guard accepts the lease only while the state root retains the device/inode identity recorded by the runner's claim, and initiates the verified stop after two consecutive reads cannot prove that identity and lease freshness, so one unreadable read cannot kill a live runner.
- Those two reads are spaced half a check interval apart, so the pair the debounce requires completes inside one check interval instead of costing two of them.

The built-in `proc` adapter opts into `standing` lifetime: its guard requires the recorded physical state root and its registration, rather than recent home activity.
An extension bound under the `proc` adapter name is not the built-in registration and keeps the home lease.
An identical standing registration is preserved; changing its command stops and releases only this home's identity-proved runner before publishing the replacement, leaving another home's canonical owner untouched.
Bootstrap's `arm` requests a detached canonical listener without waiting for startup, and returns immediately when a live runner already owns the claim; consumers that need readiness use `fm-procevent.sh ensure-listening <source-id>`.
If cleanup leaves the arming process holding an unremovable source lock or its reclamation mutex, reacquisition refuses it rather than waiting indefinitely on itself.
`relisten` continues after an unhandled pile-up capture while preserving that claim.
Retirement and physical state-root disappearance still stop the detector through the same identity-gated runner cleanup.
Other adapters retain the home-lease and handled-capture requirements.

**Detection and stop timing**

For a lease-bound runner whose ownership can still be proved, the nominal detection bound is the lease plus one check interval; for a standing source's missing registration or changed physical state root, it is one check interval.
The verified stop then runs within its own grace period.
The lease age is compared in whole seconds, so the configured lease is honoured until that age reads one second past it.

Scheduling delays or failed inspection and signalling can extend the whole bound.
That grace is a ceiling rather than a delay every stop pays: two seconds for the ordinary signal and two more for the forced one, spent only by a group that outlives the signal it was sent, which is why a healthy runner's stop completes in a fraction of a second.

The group signal reaches the blocking child and everything under it exactly as retirement does.

**Prevent accidental self-refresh**

- A runner exports the inherited `FM_PROCEVENT_IN_RUNNER` marker and every lease refresh is skipped under it, so a runner and its ordinary children do not certify their own owner, and the next reconcile in a live home simply starts a replacement runner.
- That no-self-refresh rule is CONFUSED-AGENT-GRADE, the same deliberate captain-decided grade `bin/fm-lease-lib.sh` documents: it stops the accidental case this boundary exists for, an orphaned or test-scaffolding source tree that would otherwise keep its own owner alive.
- A source that DELIBERATELY strips the marker from its environment can still refresh the lease, so adversarial-grade unforgeability is explicitly out of scope here and tracked as separate follow-up design work.
- Scope is the owning state root and one runner generation, never a script or process name, so a live source in another home is untouched: that home refreshes its own lease.

**Lease and launch pacing settings**

| Setting | Default | Range | Purpose |
| --- | --- | --- | --- |
| `FM_PROCEVENT_OWNER_LEASE_SECONDS` | 600 | 1..86400 | How long a lease-bound runner continues without activity in its owning home; not the lifetime of a standing source. |
| `FM_PROCEVENT_OWNER_CHECK_SECONDS` | 60 | 1..3600 | Guard detection interval; it reads lifetime authorization and recorded state-root identity twice per interval, half an interval apart, so both debounce reads fit inside one interval; a longer interval means fewer guard wake-ups and detection that is later by at most one interval, and the 600-second lease default is ten intervals. |
| `FM_PROCEVENT_LAUNCH_FLOOR_SECONDS` | 1 | 1..3600 | Minimum time between consecutive launches of one registration generation's stored command; bounds immediately returning sources during the lease window. |

The generation's first launch is immediate, later launches share its monotonic pacing timestamp, a timestamp from before a reboot is treated as expired, and replacing the registration starts a fresh pacing generation.

**Confirm detached launches**

`FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS` (default 3, range 1..600) remains the polling window when no readable launcher PID hand-off is available.
The whole-second clock adds at most one second to that window, followed by one final evidence read; local command execution time is not a wall-clock startup guarantee.
For a fresh detached launch, the caller creates a private mode-0600 single-use file under its own process-event state directory.
The launcher writes the forked runner PID immediately, and confirmation reads its full `fm_pid_identity` and removes the file; no persistent runner record or claim-protocol change is introduced.
While that exact runner remains alive and unclaimed, confirmation continues beyond the normal window.
Exit or identity change before a claim refuses immediately; a live but still-unclaimed runner at the fixed 60-second safety bound (or the configured window, if longer) is reported distinctly as `runner is alive but unclaimed after startup safety bound`.
The PID alone never confirms readiness, and another home's same-named runner is not substituted for the launched PID.
A missing, empty or unreadable hand-off retains the original window behavior.

- Starting a runner is detached and its errors are not visible to the caller, so `reconcile` reports a start only after the source is observed owned or its launch-pacing stamp has advanced or appeared, and reports an unconfirmed launch as `failed=` with a non-zero exit only if that registration still exists and remains launchable when the failure is committed.
- Both signals are durable evidence a runner claimed: ownership is the only evidence a runner still blocked on its source ever shows, and the stamp - written after the claim and before the source command runs, and removed only by registration replacement - covers a runner that claimed, ran and exited between two polls.
- The final read refreshes ownership after both last stamp reads, then refreshes the stamp after an unsuccessful ownership read, so a claim or launch stamp published during slow confirmation work is still observed without extending the polling deadline.
  An absent claim or an unlocked snapshot whose full PID identity is not live leaves ownership unproved without taking the publisher's lock, so the confirmation reader does not delay the runner replacing an old stale claim.
  A live snapshot is only a hint to try that lock without waiting; readiness still requires a fresh locked read validating the full claim tuple and the snapshotted registration generation.
  Neither record presence nor the unlocked hint proves readiness.
  A runner takes that lock before it writes its claim, so a held lock alone is not evidence of ownership or grounds for extending the fallback window.
  Only the handed-off runner's live full identity extends waiting, never readiness.
  Reconcile finalization also tries the lock without waiting: an already-confirmed launch remains `started=`, while an unconfirmed launch under contention returns nonzero with `uncertain=` and defers failure-marker and wake publication until a later locked observation.
- A healthy launch can confirm on the first poll.
  With a PID hand-off, a slow live runner is distinguished from a runner that exits before claiming; without one, these remain indistinguishable within the fallback window.
- All of a reconcile pass's launches share the fallback window and startup safety bound rather than paying a separate wait for each source.
- A retired or replaced registration, or an unconfirmed launch whose claim has become uncertain, stranded or retirement-pending, is counted as `uncertain=` instead of publishing an obsolete launch failure.

**Keep confirmation below the watcher interval**

Keep this window well below `FM_POLL`.
See **Reconcile sources** in [Process-to-event sources](#process-to-event-sources-stateprocevent) for the watcher's background scheduling and per-process single-flight rule.
The watcher's own cycle and liveness beacon do not wait for launch confirmation.

Raising the confirm window past `FM_POLL` can make a reconcile pass overlap later supervision cycles, which then skip opportunities to restart sources and republish captured results.
Results already queued are still delivered on every cycle.

**Report launch failures**

A source that can never start is reported as `failed=` with a non-zero exit on every `reconcile`, rather than counted as `started` and retried silently as though it were healthy, so a wedged source stays visible instead of presenting as armed.
The `failed=` count reaches only the command's caller because `bin/fm-watch.sh` discards `reconcile` output and exit status.
For that reason, `reconcile` also publishes a durable `check` wake once per failure episode, with key `procevent:<id>:launch-failed:<registration-identity>-<episode-nonce>`.
Later cycles stay silent for that episode until successful claim acquisition or a source-locked observation of a live owner, including another home's, ends it for the current registration without a retraction wake.
Failure commits recheck the registration identity, claim and launch stamp under the source lock, which also serializes episode markers, live-owner recovery, wake append and failed-append rollback.
A later fresh failure gets a fresh key, because the watcher never re-surfaces a key it has already surfaced.

- The announcement changes nothing about the launch: `reconcile` keeps relaunching the source on each eligible reconcile pass exactly as before, and nothing is retried differently, throttled, or recovered from that signal.
- The wake reports only the observed failure: the launch did not prove that it took the claim before confirmation ended.
- If the failure persists, inspect the source command and adapter binary named in the registration.
  The wake names both, along with the attached `bin/fm-procevent.sh start <source-id>` command that reproduces the refusal on stderr.
  The detached launch discards that output.
- A runner that was merely slow to claim needs no operator action, and a delayed stamp-only confirmation of an earlier successful launch cannot erase a newer failure episode.
- A source stranded on a claim nothing may automatically displace is announced the same way, once per stranded claim generation, as described above.
- `bin/fm-watch.sh` surfaces both under their own headlines - `process-event source stranded` and `process-event source failed to start` - rather than as a captured result.

**Reject unusable settings**

A value this command cannot use is refused by name before anything is launched, the same way `FM_PROCEVENT_LAUNCH_FLOOR_SECONDS` and `FM_PROCEVENT_MAX_OUTPUT_BYTES` are refused, so a mistyped window can never present as a fleet of sources that cannot start.
`bin/fm-watch.sh` validates the same value when it arms and refuses to arm on an unusable one, naming the variable and the range: under a running watcher that refusal would otherwise repeat on each eligible background reconcile pass into discarded output and leave the whole home disarmed while presenting as supervised, whereas a watcher that will not arm is loud through the liveness guard.

**Limit captured output**

`FM_PROCEVENT_MAX_OUTPUT_BYTES` (default 1048576) bounds a single captured result while the source runs; oversized output is drained but truncated with a stderr notice rather than staged or published whole or dropped.

**Durability guarantees and limits**

The runner proves exactly one durability boundary: output that reached the runner is stored at mode `0600` before any event referencing it is published, and a captured result with no durable handled acknowledgement remains eligible for bounded re-announcement across any number of drains and restarts, not only the crash window right after capture.

- `bin/fm-procevent.sh handled <source-id> <sequence>` is the only thing that stops re-announcement: a generation-keyed, private, path-safe, durable, and idempotent acknowledgement that atomically checks and deduplicates by the exact source and sequence, so a paired effect gated on its first-time-vs-repeat report is never authorized twice.
- Default and fallback `check` publication is still best-effort, so the same source and sequence can repeat even before any restart; handlers deduplicate that identity rather than assuming a wake is unique.
- The runner proves nothing about the source side, and the handled acknowledgement proves nothing about a paired external effect performed before it: a crash between that effect and the acknowledgement call can still repeat the effect on replay, so this is never a generic exactly-once guarantee.
- The published `lavish-axi poll` clears feedback destructively before returning it, so a result lost between that clearing and the runner reading process output is unrecoverable.
- Never describe this path as at-least-once, no-loss, or lossless.

`docs/verification/process-event-sources.md` holds the measurements and `.agents/skills/process-event-sources/SKILL.md` owns the handling procedure.

## Spoken interface and captain inbox (config/voice-*, config/inbox-*)

The spoken interface in [`docs/voice-relay.md`](voice-relay.md) and the model-backed subcommands of `bin/fm-inbox.sh` reach a paid API in a named account, so no region, model id or AWS profile is shipped as a tracked default.
Each is one line in a local, gitignored `config/` file, with an environment variable that overrides it for a single run, and a missing required value refuses with the path to write rather than falling back to a value that belongs to another home.

That configuration is the whole opt-in: an unconfigured home cannot start the relay and cannot run `fm-inbox.sh say` or `ask`, while `note`, `announce`, `reply`, `receipts`, `ready`, `status`, `list`, `drain` and `pending` need no configuration at all because they make no model call.
The voice handover depends on `note`, so it keeps working in a home that has configured nothing.

| File | Environment | Holds |
| --- | --- | --- |
| `config/voice-region` | `FM_VOICE_REGION` | Bedrock region for the relay's bidirectional session, required by `bin/fm-voice-relay.py`. |
| `config/voice-model` | `FM_VOICE_MODEL` | Speech-to-speech model id, required by `bin/fm-voice-relay.py`. |
| `config/voice-profile` | `FM_VOICE_PROFILE` | AWS profile the relay exports credentials from; absent, or an explicitly empty variable, means it uses only credentials already in its environment. |
| `config/voice-id` | `FM_VOICE_ID` | Output voice id, optional, `matthew` when unset. |
| `config/voice-read-scope` | none | `counts` (the default, and what an absent file means) or `full`; see [`docs/voice-relay.md`](voice-relay.md) for what each scope may say. |
| `config/voice-read-deny` | none | One plain case-insensitive substring per line; a matching open item is withheld from every list and reduced to a count. |
| `config/inbox-region` | `FM_INBOX_REGION` | AWS region for `fm-inbox.sh say` and `ask`. |
| `config/inbox-stt-model` | `FM_INBOX_STT_MODEL` | Speech-to-text model id, required by `fm-inbox.sh say`. |
| `config/inbox-ask-model` | `FM_INBOX_ASK_MODEL` | Side-question model id, required by `fm-inbox.sh ask`. |
| `config/inbox-profile` | `FM_INBOX_PROFILE` | AWS profile for those two calls; absent, or an explicitly empty variable, means whatever credentials are already in the environment. |

**How configuration files are parsed**

Each account, model and voice file above is read as its first line that is not blank and not a `#` comment, so a comment above the value is fine.
The two read files use different parsing rules:

- `config/voice-read-scope` must contain only the bare word with optional blank space around it.
  A comment header causes a refusal rather than being skipped.
- In `config/voice-read-deny`, every line that is neither blank nor a `#` comment adds one substring.

`FM_VOICE_RELAY` and `FM_VOICE_PYTHON` belong to the laptop rather than to a home, so they have no config file: `bin/fm-voice-client.py` requires the relay path as a flag or that variable and carries no default path.

## Environment variables

Runtime tuning via environment variables (defaults shown):

`FM_BACKLOG_ROW_TIMEOUT_SECS` covers lightweight, full-body and inventory reads, including start/reopen and dispatch, as a no-output/no-process-tree-CPU interval rather than a wall-clock limit.
Productive reads finish and do not latch the sweep; only a proven no-progress stop prevents later backend reads in the same process.

```sh
FM_HOME=                 # optional operational home for most scripts, unset means this repo root; fm-send requires it explicitly
FM_NON_SUPERVISOR=       # 1 marks a session inside a home as not its supervisor (docs/turnend-guard.md "Non-supervisor sessions")
FM_SUPERVISOR=           # 1 overrides the non-supervisor markers and keeps the session eligible for supervision hooks
FM_ROOT_OVERRIDE=        # override firstmate repo root, tangle-guard target, and zellij/cmux home-title hash; also legacy whole-root override when FM_HOME is unset
FM_STATE_OVERRIDE=       # alternate state dir, mainly for tests
FM_DATA_OVERRIDE=        # alternate data dir, mainly for tests
FM_PROJECTS_OVERRIDE=    # alternate projects dir, mainly for tests
FM_CONFIG_OVERRIDE=      # alternate config dir, mainly for tests
FM_MODEL_PICKER_DATA=    # data root of the model-picker benchmark collector and shadow picker; unset means model-picker/ under the data directory (see "Model-picker benchmark data")
FM_MODEL_PICKER_SHADOW=  # opt-in observe-only shadow model picker inside fm-dispatch-resolve.sh and after fm-spawn.sh launches; unset means off (see "Shadow model picker")
FM_PROC_ROOT_OVERRIDE=   # alternate /proc root for Linux process-identity reads in fm-wake-lib.sh and fm-teardown.sh, mainly for tests
FM_BACKEND=             # optional runtime backend override for new spawns; tmux/herdr/zellij/orca/cmux support ship/scout spawns, codex-app is not accepted
FM_TRACE_CONTEXT=       # optional trace-context override; see "Trace context propagation"
FM_TASK_ID=             # internal task-worker marker fm-spawn.sh exports into ship and scout panes, never set by hand; bin/fm-test-run.sh refuses to execute in the repository primary checkout while it is set, the omp primary extensions skip their home markers, home watch, and home digest while it is set (.omp/extensions/lib/fm-task-worker.ts), and primary scope and turnend-guard stand down while the watcher-arm seatbelt stays active (docs/turnend-guard.md "Primary scope")
FM_TASK_INBOX=          # internal: absolute path of the task's steering inbox (state/<id>.inbox) that fm-spawn.sh exports into every ship, scout, and secondmate launch, never set by hand; the steering doorbell names "$FM_TASK_INBOX"
HERDR_SESSION=default  # herdr-only: named session for normal backend ops; not enough for destructive cleanup (docs/herdr-backend.md)
FM_BACKEND_HERDR_SUBMIT_POLLS=6  # herdr-only: agent-state samples spread across each Enter attempt's budget when confirming a submit (docs/herdr-backend.md "Current transport behavior")
FM_BACKEND_HERDR_SUBMIT_MIN_SLEEP=0.6  # herdr-only: minimum per-Enter confirmation budget before polling agent-state after an idle baseline
FM_BACKEND_HERDR_PROOF_WAIT=30  # herdr-only: Claude pre-Enter payload-proof budget in seconds; behavior owned by docs/herdr-backend.md "Claude composer proof"
FM_ZELLIJ_SESSION=firstmate  # zellij-only: named session for normal backend ops and test isolation (docs/zellij-backend.md)
CMUX_SOCKET_PASSWORD=   # cmux-only: socket password fallback when config/cmux-socket-password is absent (docs/cmux-backend.md)
FM_SESSION_START_STATUS_TAIL=5   # state/*.status lines printed per task in the session-start digest; each line is capped by bin/fm-line-cap-lib.sh
FM_SESSION_START_QUEUED_LIMIT=20   # plain queued backlog rows in the session-start digest; in-flight, held, and blocked rows are never bounded and done rows are never listed
FM_SESSION_START_ENDPOINT_TIMEOUT=10   # cold-start floor in seconds for each per-task endpoint liveness read in the session-start digest (bin/fm-session-start.sh); this host's measured read durations (bin/fm-duration.py, key session-start.endpoint-read) can raise the bound, never lower it; nonpositive or invalid values fall back to 10; a read that does not answer in time becomes that task's own `endpoint: unknown` line (not a dead verdict), a read that dies becomes `endpoint: error`, and the digest continues
FM_BACKLOG_ROW_TIMEOUT_SECS=900   # no-output/no-process-tree-CPU seconds for backlog row/inventory reads (bin/fm-backlog-transition-lib.sh); nonpositive or invalid values fall back to 900; inside session start's bootstrap the interval is a third of the time left in FM_SESSION_START_TIMEOUT, with this value as an upper limit (docs/sessionstart-nudge.md); only a proven no-progress stop latches later reads, each still naming its own item
FM_BOOTSTRAP_DETECT_ONLY=0   # internal/read-only session-start mode: skip bootstrap's mutating sweeps and print advisory TANGLE wording
FM_BOOTSTRAP_NETWORK=all   # internal session-start phase split; bin/fm-bootstrap.sh header owns values and phase membership
FM_STARTUP_NETWORK_TIMEOUT=120   # deferred-stage bound in seconds; bin/fm-startup-network.sh header/help owns covered work, lock waits, and timeout reporting
FM_TASKS_AXI_COMPATIBLE=   # internal one-hop handoff of an already-computed tasks-axi compatibility verdict (0 or 1); consumed when bin/fm-tasks-axi-lib.sh is sourced
FM_GUARD_READ_ONLY=0    # internal/read-only guard mode: keep alarms but suppress drain, supervision repair, and checkout repair commands
FM_GUARD_CONTINUE_LINE='This is a supervision warning only; the guarded operation WILL still run.'   # banner continuation line; fm-send.sh overrides it to name the requested message specifically
FM_POLL=15              # seconds between watcher poll cycles; unset means config/watch-poll, else 30 in a secondmate home and 15 elsewhere (docs/configuration.md "Watcher poll interval by home role")
FM_STATUS_CAP_BYTES=33554432   # size a status log may reach through the sanctioned writer and the size at which the watcher raises its over-cap wake (docs/configuration.md "Status log size bounds"); FM_STATUS_CAP_RESERVE_BYTES is described there
FM_HOME_SUMMARY_INTERVAL=300   # seconds before a live watcher refreshes this home's state/home-summary.json even without a status signal; invalid or zero values use 300
FM_OPEN_LOOPS_INTERVAL=600   # seconds between the watcher's detached open-work ledger refreshes; invalid or zero values use 600
FM_OPEN_LOOPS_HOME_INPUT_MAX_AGE=360   # maximum age in seconds of state/.home-input.json that the open-work heartbeat reuses (docs/configuration.md "Open-work ledger"); empty or non-integer values use 360
FM_OPEN_LOOPS_RESURFACE=21600   # seconds between periodic open-loop-ledger-resurface waiting-list wakes while overdue rows exist; invalid or zero values use 21600
FM_OPEN_LOOPS_BIN=   # test seam: the reconciler the watcher launches instead of bin/fm-open-loops.sh
FM_IDLE_REAP_INTERVAL=900   # seconds between the watcher's detached finished-session sweeps (bin/fm-idle-session-reap.sh); 0 turns the sweep off without changing its deadline; an unscheduled home waits one full interval, and watcher handoffs retain the deadline; invalid values use 900
# Fixed reap policy and safety gates are owned by bin/fm-idle-session-reap.sh's header, not configurable overrides.
FM_IDLE_REAP_BIN=   # test seam: the sweep the watcher launches instead of bin/fm-idle-session-reap.sh
FM_IDLE_REAP_TEARDOWN_BIN=   # test seam: the teardown the sweep runs instead of bin/fm-teardown.sh
FM_IDLE_REAP_TEARDOWN_STALL_SECS=900   # no-output/no-process-tree-CPU seconds after which one sweep teardown is stopped (the repo-wide quiet interval when unset); a teardown that is slow but working is never cut and is not remembered as refused
FM_IDLE_JANITOR=1   # any value other than 1 stops bin/fm-idle-session-reap.sh reap from releasing aged pre-landing idle sessions after landed teardown
FM_IDLE_JANITOR_GRACE_SECS=1800   # minimum idle seconds after terminal done and latest .busy-state update before Stage 1 exit; invalid values and values below 1800 use 1800
FM_IDLE_JANITOR_BUDGET=3   # maximum tasks eligible for pre-landing janitor release per reap sweep; invalid values use 3
FM_IDLE_JANITOR_CLOSE_PANE=1   # any value other than 1 stops only the agent in Stage 1 and leaves the shell pane open; 1 also closes a Herdr pane in Stage 2 once only its own shell is left, waiting for input on the pane terminal; the shell must be an interactive or login shell without `-c` or a script argument, in the terminal foreground, with every open numbered descriptor on that terminal and no child process, and a failed final proof vetoes every close step (the operating system cannot tell an interactive prompt from an interactive builtin `read` on the same terminal, so that one case counts as idle); panes with any non-shell child process and all tmux windows are kept
FM_IDLE_JANITOR_CONTROL_TIMEOUT=60   # no-output/no-process-tree-CPU seconds after which one Stage 1 control exit is stopped; invalid values, zero, and leading-zero values use 60
FM_IDLE_JANITOR_CONTROL_BIN=   # test seam: the control command the janitor runs instead of bin/fm-control.sh
FM_MERGE_PRUNE=1   # 0 stops bin/fm-merge-prune.sh from arming a pool-copy prune after a verified merge (see "Pool-copy prune after a merge"); anything else leaves it on
FM_MERGE_PRUNE_INTERVAL=60   # seconds between the watcher's detached pool-copy prune sweeps while a prune record exists; 0 turns the sweep off; invalid values use 60
FM_MERGE_PRUNE_TEARDOWN_STALL_SECS=900   # no-output/no-process-tree-CPU seconds after which the prune's teardown is stopped and retried with backoff (the repo-wide quiet interval when unset); a teardown that is slow but working is never cut
FM_MERGE_PRUNE_EXIT_WAIT=10   # seconds the fallback waits for the stopped worker's session to leave the copy, and for the pane's idle shell to exit on SIGHUP, before it keeps the copy; invalid values use 10
FM_MERGE_PRUNE_BIN=   # test seam: the sweep the watcher launches instead of bin/fm-merge-prune.sh
FM_MERGE_PRUNE_TEARDOWN_BIN=   # test seam: the teardown the prune runs instead of bin/fm-teardown.sh
FM_MERGE_PRUNE_CONTROL_BIN=   # test seam: the control command the fallback uses to stop the finished worker instead of bin/fm-control.sh
FM_TYPESAFE_HEALTH_INTERVAL=600   # seconds between the watcher's detached TypeSafe account-health probes (bin/fm-typesafe-health.sh); 0 turns the probe off; a fresh watcher waits one full interval; invalid values use 600
FM_TYPESAFE_HEALTH_UNREACHABLE_PROBES=3   # consecutive failed probes before an unreachable wake; credits and auth failures wake at once; invalid or zero values use 3
FM_TYPESAFE_HEALTH_BIN=   # test seam: the probe the watcher launches instead of bin/fm-typesafe-health.sh
FM_MEMORY_GUARD_BIN=   # test seam: the guard the watcher's and watchdog's memory probe and bin/fm-spawn.sh's admission run instead of bin/fm-mem-guard.sh
FM_GITHUB_ACCOUNTING=1   # 0 stops a primary home's watcher from keeping the standing GitHub accounting owner running (see "Standing GitHub caller accounting"); anything else leaves it on
FM_GITHUB_ACCOUNTING_HOST_SCOPE=   # 1 moves the accounting owner's private directory to a host-wide path when FM_STATE_OVERRIDE is unset or empty (see "Standing GitHub caller accounting")
FM_GITHUB_ACCOUNTING_FORCE_PS=   # any value other than empty or 0 makes the accounting owner read the process table with ps on Darwin (see "Standing GitHub caller accounting")
FM_GITHUB_ACCOUNTING_BIN=   # test seam: the owner the watcher starts instead of bin/fm-github-accounting.py
FM_GITHUB_ACCOUNTING_REASK_SECS=60   # test seam: the watcher's re-ask interval in seconds for the accounting owner start (default 60 seconds)
FM_LAVISH_AUTO_RETIRE_INTERVAL=900   # seconds between the watcher's detached `bin/fm-procevent-lavish.sh sweep --auto` runs; 0 turns them off; a fresh watcher waits one full interval; invalid values use 900
FM_TEST_KEY_SLOTS=2   # concurrent copies of one test.* key allowed host-wide by bin/fm-duration.py run and gate (bin/fm-test-run.sh wraps each script in gate); 0 turns the gate off; whole numbers up to 16 (docs/configuration.md "Test slots per key")
FM_TEST_SLOT_WAIT_SECONDS=   # retired and ignored: a waiter waits for a slot until a holder ends (docs/configuration.md "Test slots per key")
FM_TEST_SLOT_DIR=   # absolute path of the per-key slot directories; unset means $HOME/.cache/fm-test-slots; tests point it at a fixture directory
FM_LAVISH_AUTO_RETIRE_BIN=   # test seam: the sweep the watcher launches instead of bin/fm-procevent-lavish.sh
FM_HOME_SUMMARY_TIMEOUT=900    # no-output/no-CPU seconds for home-summary initialization through atomic publication, never a wall-clock cutoff; independent failure-accounting bounds are owned by bin/fm-home-summary-refresh.sh's header; invalid or zero values use 900
FM_HOME_SUMMARY_ERROR_LOG_MAX_BYTES=65536   # approximate size cap for state/.home-summary-refresh.log before it is trimmed to the newest 200 lines; invalid or zero values use 65536
FM_HOME_SUMMARY_FAILURE_REPORT=2   # recorded publication failures since the ledger's own last publication before session start reports a HOME_SUMMARY line; invalid or zero values use 2
FM_SNAPSHOT_CREW_STATE_TIMEOUT=900   # no-output/no-process-tree-CPU seconds for a local current-state read; productive reads finish and are included regardless of elapsed time; remote endpoint liveness is not probed here
FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=8   # maximum concurrent tasks in each local observation or task-composition stage; scheduling is owned by docs/architecture.md
FM_SNAPSHOT_BUDGET=5                # one total seconds budget for all concurrent remote home-ledger reads
FM_SNAPSHOT_CACHE_DIR=$FM_HOME/state/secondmate-summary-cache   # private parent-side cache of successfully fetched remote home ledgers
FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS=14  # floored elapsed-day threshold at which an undated captain hold (no hold-until; age from its UTC hold-set timestamp, falling back to since for legacy unstamped holds) is projected as a Charted Next gate instead of a live Captain's Call; 0 applies once the computed age is non-negative
FM_RECONCILE_REQUEST_MAX_BYTES=1048576   # maximum captured Bearings or fleet snapshot accepted for durable reconcile-notify request publication
FM_HEARTBEAT=600        # base seconds between heartbeat scans; no-change heartbeats are absorbed while idle
FM_HEARTBEAT_MAX=7200   # heartbeat backoff cap
FM_INACTIVE_RECONCILE_SECS=900  # 60..1800-second watcher cadence and inactivity threshold; locked session start also requests an immediate scan in the deferred worker
FM_INACTIVE_RECONCILE_BUDGET_SECS=10  # 1..30-second scan deadline, checked between children; the scan itself is stopped only after twice its gate-read FM_DOD_NM_STALL_SECS of no output or process-tree CPU, so a slow but working scan is never cut; its lock waits never block a poll: a held scan lock skips a watcher-poll scan this poll (a session-start --startup scan waits for it at most this budget, then leaves its pass to the next cadence scan), a child whose metadata lock is held (its teardown) is skipped until the scan wraps round to it, and a wake-queue lock wait gives up after this budget for the rest of the scan, whose durable records the next scan retries
FM_CHECK_INTERVAL=300   # seconds between slow checks (authenticated merge polls, custom checks, or Relay dispatch) and between host memory probes (the installed watchdog reads it from its plist)
FM_TASK_INBOX_GRACE_SECS=90   # seconds an unhandled steering-inbox message may sit before the watcher attempts doorbell delivery on an idle pane; also the minimum spacing between attempts
FM_TASK_INBOX_RING_MAX=3      # watcher delivery attempts without an acknowledgement before the task surfaces as a stale wake for recovery
FM_TASK_INBOX_BUSY_MAX=2      # consecutive busy-deferred due polls before a stuck-busy stale wake; 1..999999999, at most 9 decimal digits, otherwise 2; policy: bin/fm-task-inbox-lib.sh
FM_CHECK_TIMEOUT=       # optional positive whole-second no-progress minimum; default 30s; output or process-tree CPU progress keeps checks alive until the watcher's check limit (6 hours, FM_CHECK_ABSOLUTE_SECS), whose expiry is unknown and retried next pass
# A stopped check's launcher (bin/fm-check-run.py) has a bounded exit wait, not a setting; bin/fm-watch.sh fm_active_check_stop owns that bound, its harm, and its off-Darwin residual.
FM_MAIL_POLL_MAX_WAKES=20   # per-poll wake cap for a mail poll; valid 1..200, keeps a flood from flooding firstmate
FM_MAIL_TIMEOUT=20   # mail-plane IMAP/SMTP socket timeout in seconds; invalid or non-positive values become 20
FM_TOOL_UPDATE_INTERVAL=900   # seconds between watched-tool probe sweeps; 0 probes on every run, other values must be 60..86400
FM_TOOL_UPDATE_PROBE_SECS=   # optional positive whole-second probe inactivity interval, default 5s
FM_TOOL_UPDATE_NOW=     # test override for the watched-tool cadence clock
FM_COPY_SWEEP_TREEHOUSE_ROOT=   # Treehouse root the nested-copy sweep reads pool state from; unset means ~/.treehouse (see "Nested task copy sweep")
FM_COPY_SWEEP_PLAN_TIMEOUT=120   # seconds the nested-copy sweep waits for Vernant's closeout plan of a locked copy before it holds the copy; a non-positive or non-numeric value becomes 120 (see "Nested task copy sweep")
FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT=5   # maximum locked release slots per apply run; see the script header ("Nested task copy sweep")
FM_PROCEVENT_MAX_OUTPUT_BYTES=1048576   # bound on one captured process-to-event result
FM_PROCEVENT_CLAIM_ROOT=                # machine-wide source claim root; default $XDG_STATE_HOME/firstmate/procevent-claims
FM_PROCEVENT_OWNER_LEASE_SECONDS=600    # how long a source runner keeps going with no activity in its owning home; 1..86400
FM_PROCEVENT_OWNER_CHECK_SECONDS=60     # a runner guard's detection interval, read twice per interval; 1..3600
FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1     # minimum interval between launches of one registration generation's source command; 1..3600
FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=3   # fallback window; see "Confirm detached launches" above
FM_WHEN_OUTPUT_TAIL_BYTES=8192          # bound on the command-output tail inside one condition->action outcome document
FM_CODEX_WATCH_CHECKPOINT=180   # seconds per foreground watcher checkpoint in Codex primary supervision
FM_CODEX_WATCH_CHECKPOINT_AWAY=3600  # requested away checkpoint bound on a home that runs the supervision host; longer of this and attended bound, capped at 27000
FM_TEARDOWN_SCAN_DEADLINE_SECS=600   # seconds each read-only walk of the task records in fm-teardown.sh may run while it holds ANY Treehouse project lock, its own or a child project lock that a forced secondmate teardown takes: the copy-clearance scan (and the inner pass of its released-root proof), the shared-slot, peer, registered-lane, docker-stack and misdirected-lease walks, the foreign-copy ownership walk, and the loop over the children of a forced secondmate teardown, checked before each child (read each time; 0 or a non-number means the default; leading zeros are decimal); checked before each task record, so a walk that runs past it refuses with exit 1 and a message naming the scan deadline, releases the lock through the EXIT trap, runs no later step of the teardown, signals nothing, and a retry is safe (steps that ran before the walk are not undone); a walk with no project lock held is not bounded
FM_TEARDOWN_VERNANT_PYTHON=     # interpreter for Vernant's closeout driver; default <slot>/.venv/bin/python, and the driver step is skipped (and its copy refuses) when it is absent
FM_CREW_STATE_BIN=bin/fm-crew-state.sh   # test override for the current-state reader used by watcher triage: the working/paused classification, and the wedge timer's parked-gate wait evidence; `fm-control exit` reads it too for the finished-task check on Claude's exit picker
FM_MAIL_USER=      # mail-plane IMAP/SMTP login, from .env or environment (docs/configuration.md "Mail plane")
FM_MAIL_PASS=      # mail-plane IMAP/SMTP password
FM_IMAP_HOST=      # mail-plane IMAP server hostname
FM_IMAP_PORT=993   # mail-plane IMAP server port
FM_SMTP_HOST=      # mail-plane SMTP server hostname
FM_SMTP_PORT=465   # mail-plane SMTP server port
SLACK_BOT_TOKEN=   # Slack decision-plane bot token; absent means the plane is off (docs/configuration.md "Slack decision plane")
FM_SLACK_DM_USER=  # required immutable owner member id for the Slack DM target
FM_SLACK_ALLOWED_AUTHORS=   # required non-empty immutable member ids allowed to answer or send requests
FM_SLACK_POLL_MAX_ANSWERS=20   # optional per-poll cap on answers, requests and follow-ups (and on request threads read), 1..200; default 20 (docs/configuration.md "Slack decision plane")
FMX_PAIRING_TOKEN=      # Relay pairing token; .env opt-in authorizes replies and eligible lifecycle actions
FMX_RELAY_URL=https://myfirstmate.io   # optional Relay endpoint override, mainly for local relay development
FMX_ENV_FILE=           # optional alternate .env file for direct Relay client invocations; bootstrap still checks $FM_HOME/.env
FMX_DRY_RUN=            # truthy previews Relay replies and dismissals to state/x-outbox/ without posting or requiring a token
FMX_X_REPLY_MAX_CHARS=280   # X reply per-message split budget; values below 50 clamp to 50
TYPESAFE_API_KEY=       # TypeSafe opt-in; see "Typed dispatch resolution", "Worker skill selection" and "Jev guard" above
OPENROUTER_API_KEY=     # optional fallback; key lookup owner: bin/fm-typesafe-lib.sh
FMX_DISCORD_REPLY_MAX_CHARS=1900   # Discord reply per-message split budget; values below 50 clamp to 50, values above 2000 reset to 1900
FMX_X_THREAD_MAX=25     # maximum messages in one auto-split reply thread
FMX_FOLLOWUP_MAX_AGE_SECS=604800   # local window for posting Relay completion follow-ups (7 days)
FMX_FOLLOWUP_MAX_COUNT=3   # local cap on Relay completion follow-ups per linked mention
FM_PF_RETRY_BACKOFF_SECS=900   # seconds before the next attempt after a retryable promised-public-reply delivery error
FM_LOCK_STALE_AFTER=2   # grace seconds for missing or nonnumeric lock-owner PIDs (minimum 2s); dead numeric PIDs, including zombies, have no age grace
FM_GUARD_GRACE=300      # defaults to the poll-derived grace, max(300, FM_POLL + 60) (docs/turnend-guard.md "Guard grace and the poll cadence"); beacon freshness threshold for the supervision verdict every guard and consumer reads (docs/turnend-guard.md)
FM_CLAUDE_AUTOARM_ATTEMPTS=2   # bounded hook-owned arm attempts per Claude auto-arm cycle; accepted values are 1, 2, or 3
FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=300   # minimum seconds between StopFailure-driven exit-2 continuations; nonnegative integers accepted, invalid or empty values use 300; pacing mechanics: bin/fm-claude-stop-autoarm.sh header
FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=12000   # milliseconds the --claude turn-end guard waits for watcher health, an open Stop auto-arm generation claim, or a fresh epoch before deciding recovery ownership or failure progression; the default and its measured basis are in docs/turnend-guard.md
FM_CLAUDE_AUTOARM_EPOCH_FRESH=15   # seconds a recorded auto-arm outcome remains eligible for the current event epoch's recovery or failure decision
FM_CLAUDE_TURNEND_BLOCK_BUDGET=3   # --claude guard re-blocks per failure episode before the loud attended fail-open
FM_ARM_CONFIRM_TIMEOUT=10   # seconds fm-watch-arm observes a finished cycle for a verified successor (default 30 on Git Bash/MSYS); when set it also replaces the 900-second startup no-progress interval, and it never ends a startup that is making progress; the Claude Stop hook's handling-successor notice window is this value (default 30) plus 2 seconds
FM_ARM_ATTACH_POLL=0.5  # seconds between checks while fm-watch-arm follows an attached watcher cycle (bin/fm-watch-arm.sh header)
FM_OPENCODE_ARM_READY_TIMEOUT_MS=12000   # milliseconds an OpenCode wake waits for its successor arm to report before it goes out with a still-starting line (30000 minimum for the supervision host); a notice window only, the successor is never stopped for it; default 35000 on Windows
FM_PI_ARM_READY_TIMEOUT_MS=12000   # milliseconds a Pi wake waits for its successor arm to report before it goes out with a still-starting line; a notice window only, the successor is never stopped for it; default 35000 on Windows
FM_OMP_ARM_READY_TIMEOUT_MS=12000   # milliseconds an omp wake waits for its successor arm to report before it goes out with a still-starting line (30000 minimum for the supervision host); a notice window only, the successor is never stopped for it; default 35000 on Windows
FM_PI_SUCCESSOR_GRACE_MS=15000   # milliseconds after a Pi replacement shutdown before recording missing-successor diagnostics and expiry; never activates the outgoing runtime, and never applies to terminal quit
FM_OMP_SUCCESSOR_GRACE_MS=15000   # milliseconds after omp shutdown retirement before missing-successor recovery checks home-lock ownership; an explicit arm call can repair sooner (.omp/extensions/fm-primary-omp-watch.ts header)
FM_WATCH_ARM_RETIRE_TIMEOUT_MS=1000   # milliseconds Pi/omp/OpenCode wait for a successor arm that reported failure to exit before abandoning retries; Pi/omp also bound shutdown child-close waits, and omp bounds the output drain after an arm exits
FM_WATCH_REARM_RETRY_BASE_MS=250   # Pi/omp/OpenCode adapter base delay for continuity restoration retries
FM_WATCH_REARM_RETRY_MAX_MS=4000   # Pi/omp/OpenCode adapter cap for exponential continuity retry delay
FM_WATCH_REARM_RETRY_LIMIT=5   # Pi/omp/OpenCode adapter launch-failure retries before surfacing restoration failure
FM_WATCH_CYCLE_LOG_MAX_BYTES=262144   # size cap for the arm-owned watcher lifecycle ledger
FM_WATCH_CYCLE_LOG_KEEP_LINES=1000   # newest complete lifecycle rows considered when the ledger is capped
FM_WATCH_EXTENSION_LOG_KEEP_LINES=0   # opt-in Pi extension diagnostic log (state/.watch-extension.log); unset, empty, non-numeric, zero, or negative disables logging, a positive value keeps that many newest rows; logging never changes supervision behavior
FM_WATCHER_STALE_GRACE=300   # defaults to FM_GUARD_GRACE if set, else the poll-derived grace (docs/turnend-guard.md "Guard grace and the poll cadence"); seconds after which a live holder's beacon is stale, read by both the watcher's pre-claim check and bin/fm-watch-arm.sh; a stale holder that does not prove the lock's recorded identity is refused, while an identity-matched one is attached to or reported running until fm_progress_check proves no CPU or beacon progress for FM_WATCHER_STALL_BOUND; the session-end auto-relaunch is bounded to this grace minus a fixed margin and does not run when that leaves no room (bin/fm-session-end-relaunch-lib.sh header)
FM_WATCHER_STALL_BOUND=       # no-progress interval a live, identity-matched holder must be proven to make no CPU or beacon progress for before re-arm evicts it or an attached arm fails; beacon age alone is not enough; default and arm/re-arm behavior: docs/turnend-guard.md "Guard grace and the poll cadence"; also the no-progress bound for the watcher's status reclassification read (docs/watcher-continuity.md "Grace, beacon, and stop signals")
FM_SIGNAL_GRACE=30      # seconds to coalesce nearby status and turn-end signals into one wake
FM_WATCHER_CLEANUP_LOCK_BOUND=   # optional watcher EXIT marker-lock wait; default and validation: docs/watcher-continuity.md
FM_TURNEND_CHURN_ABSORB_SECS=900   # longest one endpoint's bare turn-ends may be deferred on pane-churn evidence alone; only consulted when config/turnend-churn-absorb is present
FM_CAPTAIN_RE='done:|needs-decision:|blocked:|failed:|PR ready|checks green|ready in branch|merged'   # captain-relevant status regex; nonterminal progress verbs remain excluded even when their prose matches
FM_CLASSIFY_PAUSED_VERB=paused     # leading declared-wait status verb; bin/fm-status-event-lib.sh owns its meaning and legacy external-wait label; excluded from FM_CAPTAIN_RE and distinct from blocked
FM_STALE_ESCALATE_SECS=240         # idle seconds before a provably-working stale pane escalates, unless that pane's own worker declared a wait that has not elapsed, or, where config/wedge-defer-parked-gate arms it, that pane's crew is parked at a validation gate awaiting the supervisor's decision on it that the crew raised under that run's key and nobody has answered yet, either of which takes the FM_PAUSE_RESURFACE_SECS recheck below instead; stale panes whose crew is not provably working surface immediately unless admitted directly to the declared-wait cadence (docs/architecture.md "Event-driven supervision" owns initial surfaces and deadline exceptions); at that same escalation moment a recovery-grade agent-state probe (docs/architecture.md owns that dead-record contract) reports a pane whose endpoint is proven `dead` or `missing` once and stops re-escalating it while it stays that way
FM_BUSY_TURN_MAX_SECS=3600         # maximum age without a completed turn or explicit native-harness progress (bin/fm-watch.sh owns marker selection), before the same wedge escalation used for a provably-working non-busy stale takes over; inspection-only, never an automatic interrupt or restart; a declared external wait, an attended verified captain-held transfer, or - where config/wedge-defer-parked-gate arms it - a validation gate of the crew's own awaiting the supervisor's still-unanswered decision takes the FM_PAUSE_RESURFACE_SECS recheck below instead
FM_PAUSE_RESURFACE_SECS=14400      # seconds between bounded wait/hold rechecks (four hours); docs/architecture.md "Event-driven supervision" owns watcher cadence, declaration episodes, deadlines, and posture; daemon routing and aging: .agents/skills/afk/SKILL.md "Classification policy"
FM_PAUSE_UNDATED_MAX_SECS=86400   # seconds before an undated worker pause becomes overdue where config/pause-ceiling arms the pause ceiling; zero or invalid values use 86400; see "Pause ceiling (config/pause-ceiling)" above
FM_SECONDMATE_WAKE_STALL_SECS=180  # no-progress interval before a durable parent wake-loop-stall notification; docs/architecture.md "Event-driven supervision" owns queue observation, busy bounds, idle-ring eligibility, and episode deduplication; zero or invalid values use 180
FM_SECONDMATE_LIVENESS_SECS=60   # seconds between watcher probes of each registered secondmate's recorded endpoint through bin/fm-secondmate-liveness-lib.sh, which relaunches only a positively `dead` or `missing` endpoint through the ordinary guarded fm-spawn.sh --secondmate path and emits exactly one check wake per relaunch; zero or invalid values use 60
FM_SECONDMATE_LIVENESS_TIMEOUT=120   # seconds allowed separately for a watcher-driven relaunch's per-home lock wait and its spawn execution; a lock-wait timeout skips recovery without touching the endpoint or recording an attempt; zero or invalid values use 120
FM_SECONDMATE_LIVENESS_MAX_ATTEMPTS=3   # automatic relaunch attempts allowed per mate inside the window before the watcher parks auto-relaunch behind state/.secondmate-relaunch-bound-<id> and escalates once; a later live probe clears the marker and restores the full attempt budget (the ledger keeps its history behind a `rearmed` row); zero or invalid values use 3
FM_SECONDMATE_LIVENESS_WINDOW_SECS=3600   # window the relaunch bound counts state/.secondmate-relaunch-<id> attempt lines over; the file is also the durable per-mate relaunch record; zero or invalid values use 3600
FM_PR_READY_RECONCILE_TIMEOUT=120   # no-output/no-process-tree-CPU seconds that stop one detached ready-PR registration pass (bin/fm-pr-ready-reconcile.sh), and the same interval for each of its crew-state reads and for the completion gate's run-status read inside them and inside its fm-pr-check.sh call (handed to crew-state as FM_CREW_STATE_NM_TIMEOUT, which its gate read uses unless FM_DOD_NM_STALL_SECS is set, and to fm-pr-check.sh as FM_DOD_NM_STALL_SECS); a pass that goes silent is killed with any hung forge call and the next watcher tick or bin/fm-landing-loop.py step starts a fresh one, while a slow pass that keeps working finishes; the watcher and bin/fm-landing-loop.py use 120 for zero or invalid values, and a standalone fm-pr-ready-reconcile.sh run uses the repo-wide quiet interval for unset, zero or invalid values
FM_WEDGE_DEMAND_INSPECT_COUNT=3    # consecutive provably-working stale escalations on the same unchanged pane before demand-deep-inspection is added
FM_WORKTREE_WRITE_PRUNE='.git node_modules .venv venv __pycache__ .mypy_cache .pytest_cache .ruff_cache .tox target dist build .next .cache vendor'   # directory names the wedge detector's task-worktree write probe skips; the default keeps .git out so a supervisor's own read-only git command can never look like crew progress; set it to the empty string to prune nothing, which widens the probe to the whole depth-bounded tree rather than disabling it
FM_WORKTREE_WRITE_MAXDEPTH=6       # depth that same probe walks below the recorded worktree; it runs only at the moment a wedge escalation would otherwise fire, never on every poll; no probe knob applies to a secondmate, whose recorded worktree is a provisioned home the probe skips entirely
FM_WORKTREE_WRITE_TIMEOUT=10       # no-output/no-process-tree-CPU seconds after which one walk is stopped, so a worktree on a hung mount cannot stall the watcher poll that started it; a stopped walk answers unknown, which defers that window and re-surfaces it as an unreadable worktree instead of escalating a wedge; a walk that is merely slow keeps working and finishes; a value that is not a positive integer falls back to the default
FM_WATCH_TRIAGE_LOG_MAX_BYTES=262144   # size cap for the watcher's absorbed-wake debug log
FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT=     # optional seconds allowed for bootstrap's best-effort clone refresh; unset/blank defaults to max(20, 5 + 3 * origin-backed-project-count)
FM_PROJECT_LOCK_SERVICE_SECS=     # optional idle-progress allowance override, not holder age; bin/fm-project-lock-lib.sh owns default sizing and the 30-minute telemetry-uncertainty extreme
FM_PROJECT_LOCK_POLL_SECS=        # optional project-lock sampling cadence override (positive seconds, decimals allowed); bin/fm-project-lock-lib.sh owns the default and holder progress messages
FM_STALE_WORKTREE_LOCK_AGE_SECS=30       # min mtime age before fm-teardown.sh treats a leftover worktree git index.lock as provably stale
FM_TREEHOUSE_RETURN_LOCK_RETRIES=3        # retries after a treehouse return fails on the transient git index.lock signature
FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=1 # seconds fm-teardown.sh waits before each retry after that signature
FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=   # legacy alias for FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS when the new variable is unset
FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=3        # fetch retries after fm-fleet-sync.sh hits the orphaned .git/packed-refs.lock signature
FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=1 # seconds fm-fleet-sync.sh waits before each of those retries
FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=30       # min mtime age before fm-fleet-sync.sh treats a leftover packed-refs.lock as provably stale
FM_BUSY_REGEX=          # optional override for rendered delivery guards and Grok's isolated task-state fallback; converted worker state ignores it
FM_COMPOSER_IDLE_RE=    # optional fleet-wide idle-placeholder regex override (bin/fm-composer-lib.sh); a match alone does not prove emptiness because shape-specific position and ANSI de-emphasis safety gates still apply
FM_COMPOSER_CAPTURE_LINES=20   # fleet-wide bound for tail-capture composer reads; it no longer bounds the adapter composer state/content reads on tmux or herdr, which supply their bounded visible pane instead, while the cmux, orca, and Zellij adapters use this small window so stale scrollback banners stay out of the candidate set; it still bounds the shared inbox composer read (bin/fm-task-inbox-lib.sh) on every backend, and on herdr it also floors how many Ctrl+U presses a refused leftover may take
FM_COMPOSER_PI_MAX_LINES=8     # fleet-wide: maximum rows admitted between Pi's identity-corroborated separator pair; bin/fm-composer-lib.sh owns the verdict contract
FM_COMPOSER_GHOST_LUMA_MAX=128   # fleet-wide: truecolor ghost luminance ceiling; shared mechanics owned by bin/fm-composer-lib.sh's fm_composer_strip_ghost, Herdr exception by docs/herdr-backend.md "Claude composer proof"
GROK_HOME=              # optional Grok config home for firstmate's global grok turn-end hook; defaults to ~/.grok
FM_SEND_RETRIES=3       # fm-send typed-plane Enter-retry attempts after typing the line once; agy typed targets use a longer per-harness default owned by bin/fm-send.sh
FM_SEND_SLEEP=0.4       # seconds between fm-send typed-plane submit checks
FM_SEND_SETTLE=1        # seconds fm-send waits after a successful typed-plane submit; 0 disables
FM_PENDING_REPLY_GRACE_SECS=120   # seconds after the request turn completes without a correlated parent report before its one recovery repost is eligible, and after the recovery turn completes before the missed-report escalation is eligible; never counted from delivery
# sub-supervisor (bin/fm-supervise-daemon.sh); presence-gated via /afk
FM_SUPERVISOR_BACKEND=             # optional supervisor pane backend override; tmux/herdr only, otherwise detects $TMUX_PANE then HERDR_ENV or FM_HERDR_RUNTIME with HERDR_PANE_ID before tmux fallback
FM_SUPERVISOR_TARGET=              # optional supervisor pane target override; tmux target or herdr <session>:<pane-id>, otherwise auto-detected
FM_INJECT_SKIP=heartbeat           # |-prefixes force-self-handled bypassing classification; empty disables
FM_ESCALATE_BATCH_SECS=90          # buffer window for batched escalation digests; 0 = flush immediately
FM_MAX_DEFER_SECS=300              # max buffered escalation age before retry plus wedge alarm; 0 disables
FM_WEDGE_ALARM_CHANNEL=            # override config/wedge-alarm with one active-alert directive for the wedge alarm; off|auto|osascript|herdr|command:<cmd>; absent = auto (macOS -> an OS notification)
FM_WEDGE_ALARM_EXEC=              # notifier seam: route every channel (osascript, herdr, command:) through this command as `<cmd> <channel> <summary> <title>`; "discard" fires nothing; unset in production; the daemon defaults it to "discard" when sourced so no test posts a real notification (docs/wedge-alarm.md)
FM_WEDGE_ALARM_TIMEOUT_SECS=10    # maximum seconds for each osascript, herdr, override, or command: notifier before its watchdog terminates it and continues to the next channel; invalid or zero values use 10
# out-of-session watchdog (bin/fm-watchdog-check.sh); docs/watchdog.md owns the contract
FM_WATCHDOG_STALE_SECS=900         # ordinary beacon-age threshold; bound-rewake cap: docs/watchdog.md
FM_WATCHDOG_VERIFY_SECS=90         # seconds the watchdog re-reads the verdict after a recovery
FM_WATCHDOG_RETRY_SECS=240         # minimum seconds between recovery attempts
FM_WATCHDOG_ALARM_AFTER=2          # unsuccessful attempts (failed recoveries or no-ops) before the alarm fires
FM_WATCHDOG_ALARM_INTERVAL_SECS=3600   # minimum seconds between repeated alarms
FM_WATCHDOG_STEP_SECS=60           # bound for each recovery step
FM_WATCHDOG_INTERVAL_SECS=120      # agent run interval chosen at install time (bin/fm-watchdog-install.sh)
FM_INJECT_FAIL_SLEEP=30            # seconds to back off when the supervisor pane is unavailable
FM_INJECT_CONFIRM_RETRIES=3        # daemon Enter-retry attempts after typing a digest once
FM_INJECT_CONFIRM_SLEEP=0.5        # seconds between daemon submit checks
FM_HEARTBEAT_SCAN_SECS=300         # cadence of the catch-all status scan for missed captain verbs
FM_HOUSEKEEPING_TICK=15            # seconds between batch-flush, stale/pause-recheck, and scan passes
FM_CRASH_THRESHOLD=10              # watcher crashes allowed inside FM_CRASH_WINDOW before daemon backoff
FM_CRASH_WINDOW=60                 # seconds in the crash-loop detection window
FM_CRASH_BACKOFF=60                # seconds to wait after crossing the crash threshold
FM_CRASH_NORMAL_SLEEP=5            # seconds to wait after an isolated watcher crash
FM_LOG_MAX_BYTES=1048576           # daemon log size that triggers trimming
FM_LOG_KEEP_LINES=2000             # daemon log lines kept when trimming
# supervision host (bin/fm-supervision-host.sh); read only in a home that runs it
FM_SUPERVISION_HOST_PARK_SECONDS=27000   # the host ends its park with a cycle-boundary wake after this long, under the Stop hook's 28800 s timeout
FM_SUPERVISION_HOST_TURN_TIMEOUT=1200    # bound on one engine turn; a turn that hits it hands its wake to main
FM_SUPERVISION_HOST_ROTATE_TURNS=20      # the engine conversation starts fresh after this many turns (and at every main session start)
FM_SUPERVISION_ENGINE_GRACE=30           # seconds between TERM and KILL when an engine turn is stopped
# spoken interface and captain inbox; see "Spoken interface and captain inbox" above
FM_VOICE_REGION=        # overrides config/voice-region for one relay run
FM_VOICE_MODEL=         # overrides config/voice-model for one relay run
FM_VOICE_PROFILE=       # overrides config/voice-profile; explicitly empty forces ambient credentials
FM_VOICE_ID=            # overrides config/voice-id; matthew when neither is set
FM_VOICE_RELAY=         # laptop-side path to bin/fm-voice-relay.py on the desktop; required by fm-voice-client.py unless --relay is passed
FM_VOICE_PYTHON=python3 # laptop-side interpreter used to start the relay over ssh
FM_INBOX_REGION=        # overrides config/inbox-region for fm-inbox.sh say and ask
FM_INBOX_STT_MODEL=     # overrides config/inbox-stt-model for fm-inbox.sh say
FM_INBOX_ASK_MODEL=     # overrides config/inbox-ask-model for fm-inbox.sh ask
FM_INBOX_PROFILE=       # overrides config/inbox-profile; explicitly empty forces ambient credentials
```

`fm-teardown.sh` retries only Git's `Unable to create '...index.lock': File exists` return failure up to `FM_TREEHOUSE_RETURN_LOCK_RETRIES` times.
`FM_TREEHOUSE_RETURN_LOCK_RETRIES` accepts a nonnegative integer, and an unset, blank, or invalid value uses the default of 3.

`FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS` accepts nonnegative whole or fractional seconds between attempts.
When it is unset or blank, `FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS` remains a compatible fallback, and a blank fallback uses the 1-second default.

An invalid nonblank wait falls back to 1 second rather than interrupting teardown.
Teardown never removes a lock during the retry window, and after that window it attempts stale-lock cleanup only for a still-present lock that passes the configured age and live-holder checks.

`fm-fleet-sync.sh` applies the same shape to an orphaned `.git/packed-refs.lock`: it retries only Git's `Unable to create '...packed-refs.lock': File exists` fetch failure up to `FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES` times (nonnegative integer; unset, blank, or invalid uses the default of 3), waiting `FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS` seconds (nonnegative whole or fractional; invalid falls back to 1 second) before each.
Only after those retries exhaust does it remove the lock, and only when it passes `bin/fm-lock-lib.sh`'s shared owner proof over every existing worktree of the clone (the lock is shared, so a Git process in a linked worktree can own it) and the `FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS` threshold (default 30).
A `git worktree list` that fails or names no existing worktree leaves the lock unproven and in place.
That proof distinguishes Git transaction owners from idle non-Git directory holders, so long-lived pane shells do not prevent recovery; the library header owns the exact rule and its closed-descriptor safety rationale.

A live lock, a missing `lsof`, any failed check, or any other fetch failure keeps today's behavior.
Every wait, retry, and removal is printed to stderr, and a successful recovery also prints one `recovered:` summary line to stdout so a session-start refresh - which discards fleet-sync stderr and relays only stdout - still surfaces it.

The shared staleness proof lives in `bin/fm-lock-lib.sh`, which both `fm-teardown.sh` and `fm-fleet-sync.sh` use.
