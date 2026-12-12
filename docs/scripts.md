# The bin/ toolbelt

The first mate drives these; interactive entrypoints work by hand too, while `*-lib.sh` files are sourced helpers.
Each row is one purpose clause only: the script's own header comment is the authoritative description of its behavior, flags, and contracts, so read the header before first use.
If you have changed away from the firstmate home in an interactive shell, invoke these scripts by absolute path through the repo's `bin/` directory; the scripts self-locate internally after they start.

| Script                   | Purpose                                                                              |
| ------------------------ | ------------------------------------------------------------------------------------ |
| `fm-session-start.sh`    | Compose lock, bootstrap, and wake drain into the single ordered session-start digest |
| `fm-sessionstart-nudge.sh` | Print the native session-start hook nudge when the primary has not already run the digest |
| `fm-sessionstart-run.sh` | Route a native session-open hook to the full digest, a context re-emit, or the nudge |
| `fm-operational-input.sh` | Construct and parse the canonical cross-language operational-input protocol |
| `fm-bootstrap.sh`        | Detect toolchain and fleet problems, run the locked session-start sweeps, and install approved tools |
| `fm-startup-network.sh`  | Run session start's network checks and inactive-outcome scan off its blocking path, retaining reports and durable findings |
| `fm-fleet-sync.sh`       | Refresh project clones with safe fast-forwards, self-heals, `STUCK:` reports, bounded recovery from an orphaned `.git/packed-refs.lock`, and the one write of `maintenance.pack-refs.enabled=false` in every clone |
| `fm-fleet-snapshot.sh`   | Print structured fleet snapshot JSON and write only observational caches (its header owns which; schema `fm-fleet-snapshot.v1`) |
| `fm-home-summary-refresh.sh` | Atomically publish this home's structured summary ledger                         |
| `fm-fleet-ledger.sh`     | Append the opt-in fleet activity ledger's records ([contract](fleet-ledger.md))      |
| [`fm-open-loops.sh`](../bin/fm-open-loops.sh) | Reconcile this home's recorded obligations ([ledger contract](configuration.md#open-work-ledger-configopen-loopsjson)) |
| [`fm-model-picker.sh`](../bin/fm-model-picker.sh) | Collect Artificial Analysis benchmarks for the model picker, with calibration tables ([data layout](configuration.md#model-picker-benchmark-data-fm_model_picker_data)) |
| `fm-fleet-view.sh`       | Render the fleet snapshot as a human Markdown view                                   |
| `fm-bearings-snapshot.sh` | Project the bounded remote-ledger fleet snapshot to compact TOON; `--include-prs` adds live GitHub enrichment |
| `fm-bearings-board.sh`   | Build and arm the stable interactive `/bearings lavish` fleet board                  |
| `fm-secondmate-reconcile.sh` | Queue Bearings reconcile requests for later supervision delivery and ask each mismatched home through its durable inbox with a per-home cooldown |
| `fm-update.sh`           | Guarded self-update of firstmate and local or remote secondmate homes, reconciling redundant divergence and classifying every live mate left on the target commit for restart or fallback nudge |
| `fm-secondmate-restart.sh` | Persist open conversational work, then restart eligible second mates or report the fallback outcome |
| `fm-secondmate-restart-lib.sh` | Shared second-mate restart capability and persistence-request contract |
| `fm-on.sh`               | Execute one tracked Firstmate command in a configured remote secondmate home, using its job worker except for the doctor bootstrap |
| `fm-remote-job-lib.sh`   | Shared bounded remote job queue, worker readiness, LaunchAgent contract, and filesystem-composed PATH |
| `fm-remote-job-worker.sh` | Long-lived remote queue worker for tracked `fm-*.sh` commands in the account runtime |
| `fm-remote-job-reap-orphans.sh` | Explicit account-wide administration for remote job workers left by a pruned code root; not invoked by task teardown; its header owns the safety rule |
| `fm-remote-doctor.sh`    | Check, and with `--fix` repair, one remote account's second-mate readiness (remote job worker, Herdr, Aqua launch agents, PATH, and required tools) |
| [`fm-backlog-handoff.sh`](../bin/fm-backlog-handoff.sh) | Move queued backlog items into a secondmate home; its header owns route-specific wake outcomes and retries |
| `fm-backlog-receive.sh`  | Idempotently ingest one confined remote handoff outbox through tasks-axi             |
| `fm-captain-hold.sh`     | Hold tasks for the captain, record the captain's answers, withdraw a hold a recorded captain ruling made moot, gate investigation completion, and report record divergence between the status log and the backlog |
| [`fm-brief.sh`](../bin/fm-brief.sh) | Scaffold ship (explicit `--mode`, plus the project's registered `--forge`), scout, secondmate-charter, and Herdr-lab briefs, with Captain's intent and Firstmate spec subsections on ship/scout; emitted ship/scout briefs own the private-service cleanup rule |
| [`fm-dod-lib.sh`](../bin/fm-dod-lib.sh) | Own ship/scout worker role scope, ship definitions of done, the [task Definition of Done](configuration.md#task-definition-of-done-ship-and-scout-briefs) section, contract template and the fresh-spawn contract check, and the named-head reachability gate on ship `done:` acceptance |
| [`fm-prepush-check.sh`](../bin/fm-prepush-check.sh) | Before pushing a ship branch, report the current worktree's changed-line count for the reviewer, check its merge with the base, run the repository's own fast CI guards when it ships them, then run its pre-commit-configured `pre-push` hooks; size never fails the check, and its header owns the base, size report, merge, guard, runner, and skip rules |
| [`fm-brief-heading-lib.sh`](../bin/fm-brief-heading-lib.sh) | Shared brief-section and legacy captain-provenance reader |
| [`fm-skill-pick.sh`](../bin/fm-skill-pick.sh) | Pick the project skill a ship or scout worker loads at launch ([operator contract](configuration.md#worker-skill-selection)) |
| [`fm-skill-turn.mjs`](../bin/fm-skill-turn.mjs) | Select and deliver skills before each turn for an opted-in session ([operator contract](configuration.md#zero-context-per-turn-skill-selection-configzero-context-skills)) |
| [`fm-skill-index.mjs`](../bin/fm-skill-index.mjs) | Build the compiled skill index the per-turn picker reads from the authorized skill roots |
| [`fm-claude-skill-hook.sh`](../bin/fm-claude-skill-hook.sh) | Claude hook adapter for the per-turn skill picker, and the opted-in interactive Claude and omp launcher |
| [`fm-typesafe-lib.sh`](../bin/fm-typesafe-lib.sh) | Shared TypeSafe credential, transport, and never-send boundary ([operator contract](configuration.md#typed-dispatch-resolution-env-typesafe_api_key)) |
| [`fm-typesafe-health.sh`](../bin/fm-typesafe-health.sh) | Probe and record the TypeSafe account's health and alert the captain once on credit or key failure ([operator contract](configuration.md#typesafe-account-health)) |
| [`fm-jev-guard-hook.sh`](../bin/fm-jev-guard-hook.sh) | Run the ten-levels jev-guard as a Claude worker tool hook ([operator contract](configuration.md#jev-guard)) |
| [`fm-model-index.sh`](../bin/fm-model-index.sh) | Validate the home model index, resolve dispatch model roles, and print a harness catalog ([intake contract](configuration.md#application-model-roles)) |
| [`fm-model-freshness.sh`](../bin/fm-model-freshness.sh) | Report a dispatch or requested model that a newer model of its family has passed in its harness's catalog ([operator contract](configuration.md#model-freshness)) |
| `fm-herdr-lab.sh`        | Provision and guardedly operate an isolated, never-default Herdr lab session         |
| `fm-herdr-lab-viewer.py` | The pty engine behind `fm-herdr-lab.sh viewer`: one real foreground Herdr client on a non-zero window grid |
| `fm-lab-home.sh`         | Mint disposable lab homes, manage isolated tmux socket directories, and stop a lab's tmux servers and owned processes at teardown or when its owner ends; teardown never stops a Herdr session through Herdr's session records, and reaps only what the reaper's ownership proof attributes to the lab, including a Herdr server provisioned from inside it |
| `fm-live-lab.sh`         | Build and operate a disposable live supervision lab; see its header for usage and readiness contract |
| `fm-herdr-ci-cleanup.sh` | Snapshot and tear down only job-owned `fm-lab-*` sessions in the Herdr CI lane       |
| `fm-test-run.sh`         | Behavior-test runner: selection, portable lanes, bounded concurrency, budgets, coverage guard, timing/JSON; refuses to execute in the repository primary checkout when `FM_TASK_ID` marks a task worker |
| [`fm-test-fixed-waits.py`](../bin/fm-test-fixed-waits.py) | List and refuse fixed wall-clock bounds that decide a test's positive outcome; `fm-lint.sh` runs its check, and its header owns the patterns and annotations |
| [`fm-test-reap-orphans.sh`](../bin/fm-test-reap-orphans.sh) | Reap processes provably owned by an ended lab or test run; its header owns the safety contract |
| [`fm-scratch-legacy-reap.sh`](../bin/fm-scratch-legacy-reap.sh) | One-time removal of old unowned scratch entries from before `fm-scratch-lib.sh` in the directory named by the required `--tmpdir`; dry run unless `--apply` |
| `fm-test-isolation-proof.sh` | Concurrent isolation harness and portable candidate set owner |
| `fm-cpu-pass.sh`         | Host-wide CPU-worker reservations for test bursts ([protocol](cpu-pass-pool.md))      |
| `fm-cpu-pass.py`         | The engine behind `fm-cpu-pass.sh`                                                   |
| [`fm-proc-budget.sh`](../bin/fm-proc-budget.sh) | Bound a command tree's process growth (`--own-procs` counts only the tree's own processes) and, with `--memory-kib`, its memory; its header owns the budget contract |
| [`fm-copy-sweep.sh`](../bin/fm-copy-sweep.sh) | Find, size and remove provably stale nested task copies, and wake once when their bytes pass a budget or a nested copy sits inside a live task's copy ([configuration](configuration.md#nested-task-copy-sweep-configcopy-budget)); its header owns the classes and proofs |
| [`fm-custody.sh`](../bin/fm-custody.sh) | Hold a task's unlanded commits at `refs/fm/custody/<task>/<sha>`, release them once landed or dropped, and prove whether a copy's commits are landed, held, or neither; its header owns the record and the predicate |
| `fm-load-report.sh`      | Record host load and judge it with pipeline agent durations ([recipe](cpu-pass-pool.md#judging-the-pool)) |
| `fm-load-report.py`      | The engine behind `fm-load-report.sh`                                                |
| `fm-proc-guard.sh`       | Count the user's processes against the per-user limit and write one process census when a pile-up holds ([framework](host-guards.md)) |
| `fm-proc-guard.py`       | The engine behind `fm-proc-guard.sh`                                                 |
| [`fm-github-accounting.py`](../bin/fm-github-accounting.py) | Record standing GitHub quota and `gh`/`gh-axi` caller observations in private state, without controlling callers or proving attribution ([operator contract](configuration.md#standing-github-caller-accounting)) |
| `fm-ensure-agents-md.sh` | Manually initialize project agent-memory files (see the helper's header and help) |
| `fm-guard.sh`            | Warn on primary-checkout tangles, main-session pending wakes, and unhealthy supervision |
| [`fm-drift-check.sh`](../bin/fm-drift-check.sh) | Read-only repository drift audit for primary-checkout state, local branches too far ahead or stale without an origin ref, and stray or prunable worktrees; its header owns the flags |
| [`fm-main-checkout-hook.sh`](../bin/fm-main-checkout-hook.sh) | Opt-in Git `pre-commit` and `pre-merge-commit` guard blocking direct commits or merges in the primary checkout while permitting linked worktrees; its header owns `install`, `remove`, `status`, and the override |
| `fm-guard-lint.sh`       | Validate the guard registry against the nine spec rules, require every refusal site to map to a guard, and enforce the shrink-only allowlist ([spec](guard-spec.md)) |
| `fm-guard-sites.py`      | Enumerate every refusal site in the runtime code and map each to a registry entry for `fm-guard-lint.sh` ([signatures](guard-spec.md#refusal-sites)) |
| `fm-guard-refcheck.sh`   | Prove every wired hook path resolves, every registry path exists, and no retired guard is referenced live |
| [`fm-pr-guards.sh`](../bin/fm-pr-guards.sh) | Run the advisory test-size report and the guard-reference, guard-registry and touched-guard checks as one entrypoint for `fm-prepush-check.sh` and CI's `Test coverage guard` job; its header owns the checks and the base |
| `fm-guard-event.sh`      | Append one guard decision event per call, never influencing the decision it records |
| `fm-home-write.sh`       | Write one untracked, gitignored record under `$FM_HOME/data/` when a background session's worktree guard refuses Write and Edit there; refuses every other target unchanged |
| `fm-home-write.py`       | The engine behind `fm-home-write.sh`                                                 |
| `fm-guard-metrics.sh`    | Compute per-guard and per-rule opportunities, fires, override rate, refusal-to-bypass ratio, clear cost, and the retirement verdict |
| `fm-guard-workarounds.py` | Report read-only evidence of base-merge-only head changes ([spec](guard-spec.md#instrumentation)) |
| `fm-guard-readiness.py`  | Validate Strict-tier pre-review guard readiness records (hashed case plan, pre-code different-family check, contract-criteria trace, and decision-point fault coverage) before first review dispatch and independent review verification |
| `fm-supervision-liveness-lib.sh` | Shared supervision verdict, owner table, and reason vocabulary for the guards, inbox readiness, and the watchdog |
| `fm-primary-scope-lib.sh` | Shared checkout-vs-home and supervisor-hook eligibility gate (`fm_supervisor_hook_active`) for tracked hooks |
| `fm-init-home.sh`        | Initialize a directory as an operational primary home (`.fm-primary-home` and `state/`) |
| `fm-session-lock-lib.sh` | Shared session-lock ownership from harness ancestry, a trusted Claude session id, a tagged native DSH Web session id, or an agy rewaker's secret-bound delegate in a `config/agy-async` home, for fm-lock.sh and the Claude Stop auto-arm, plus the read-only lock inspection behind `fm-lock.sh status` and `fm-inbox.sh ready` |
| `fm-claude-fast-lock-lib.sh` | Claude-hook-only fast path to the `fm-session-lock-lib.sh` ownership verdict, falling back to that library before any mutation |
| `fm-proc-chain.py`       | The read-only bounded process-ancestry walk behind `fm-claude-fast-lock-lib.sh` |
| `fm-claude-stop-autoarm.sh` | Claude Stop/StopFailure `asyncRewake` hook; see [watcher continuity](watcher-continuity.md#claude-stop-hook) |
| `fm-claude-hold-release.sh` | Claude `UserPromptSubmit` and `StopFailure` hook releasing main's presentation hold when a turn ends without Stop (docs/watcher-continuity.md) |
| `fm-turnend-guard.sh`    | Shared primary turn-end guard predicate so no turn ends blind (docs/turnend-guard.md) |
| `fm-turnend-guard-grok.sh` | Grok Stop-hook adapter for the primary turn-end guard                              |
| `fm-kimi-turnend-hook.sh` | Surgically install or remove Kimi's guarded global crew turn-end hook                |
| `fm-arm-pretool-check.sh` | Stable PreToolUse transport for the watcher-arm command policy (docs/arm-pretool-check.md) |
| `fm-arm-command-policy.mjs` | Semantic owner of the watcher-arm PreToolUse policy (docs/arm-pretool-check.md)   |
| `fm-supervision-instructions.sh` | Render the session-start primary-harness supervision block or the one-line repair instruction |
| `fm-home-seed.sh`        | Transactionally provision a local secondmate home and maintain `data/secondmates.md` |
| `fm-remote-home-seed.sh` | Register and provision a whole secondmate home on an SSH-reachable host              |
| `fm-remote-readiness-lib.sh` | Shared remote second-mate readiness gate: check and, when needed, repair then re-check through `fm-remote-doctor.sh` |
| [`fm-project-origin-lib.sh`](../bin/fm-project-origin-lib.sh) | Accepted origin-form owner shared by both remote provisioning boundaries |
| `fm-spawn.sh`            | Spawn crewmates, scouts, `id=repo` batches, and secondmates on the resolved harness and runtime backend |
| `fm-git-strip-ai-trailers.sh` | Strip known AI commit trailers at commit-msg time, install a fleet launch's task Git hooks including the credential checks, and print their config hook rows |
| `fm-backend.sh`          | Runtime-backend selection, meta helpers, selector resolution, and operation dispatch |
| `fm-backend-hometag-lib.sh` | Shared per-installation home-tag derivation for zellij tab and cmux workspace titles |
| `fm-composer-lib.sh`     | Single fleet-wide owner of composer shapes, capability-aware screen classification, and verdicts |
| `fm-agent-process-lib.sh` | Backend-neutral harness-process name classifier shared by the tmux and herdr adapters |
| `backends/tmux.sh`       | Verified tmux session-provider adapter                                               |
| `backends/herdr.sh`      | Herdr session-provider adapter with its own required CI lane                         |
| `backends/zellij.sh`     | Experimental zellij session-provider adapter                                         |
| `backends/orca.sh`       | Experimental Orca backend adapter owning both worktree and terminal                  |
| `backends/cmux.sh`       | Experimental cmux session-provider adapter                                           |
| `fm-config-push.sh`      | Push declared inherited local material to live local or remote secondmates and send the placement-specific config reread when changed |
| `fm-project-mode.sh`     | Resolve a project's registered delivery posture, forge binding, or ship-branch prefix from `data/projects.md` for fleet sync, home seeding, and the forge agreement a ship spawn or scout promotion applies |
| `fm-forge-detect.sh`     | Propose a clone's forge binding from its origin remote for project-add intake, never recording it |
| `fm-merge-local.sh`      | Fast-forward a `local-only` project's local default branch after approval            |
| `fm-review-diff.sh`      | Review a crewmate branch or resolved PR head against the authoritative base          |
| `fm-marker-lib.sh`       | Compatibility entry point for the from-firstmate carrier owned by `fm-operational-input.sh` |
| `fm-task-inbox-lib.sh`   | Single owner of durable steering-inbox records, acknowledgement, doorbells, and the delivery-attempt ladder |
| `fm-pending-reply-lib.sh` | Parent-owned secondmate pending-reply expectations, recovery, and keyed escalation lifecycle |
| `fm-secondmate-report.sh` | Optional helper that resolves the parent channel itself and appends a correlated status or document-pointer report, with opt-in child results ([configuration](configuration.md#correlated-reply-child-state-configreply-child-state)) |
| `fm-status-append.sh`    | Sanctioned worker append to a task status log: size-capped, refusing loudly with exit 75 at the cap or when the log stays locked past its 10 s lock wait |
| `fm-status-cap-lib.sh`   | Single owner of the status-log size cap, the read limits and tail window, the capped append, and over-cap detection |
| `fm-status-cap-guard.sh` | Investigate a status log or sidecar over the cap once: name its writer and growth, and stop each process holding it open for writing with SIGSTOP |
| `fm-extension.mjs`       | Bind, inspect, verify, and strictly invoke trusted external process-event adapter packages |
| `fm-extension-launch-barrier.mjs` | Publish one exact static core-owned invocation group before package code runs |
| `fm-extension.sh`        | Expose extension binding commands through the tracked shell and remote-home command boundary |
| `fm-procevent.sh`        | Register, supervise, capture, classify, acknowledge, and safely retire built-in or explicitly bound process-event sources |
| `fm-procevent-remote-reply.sh` | Relay the remote-secondmate status stream through non-destructive process-event deltas |
| `fm-procevent-quota.sh`  | Wake Firstmate when tracked quota drops below a threshold, is exhausted, or cannot be polled |
| `fm-procevent-proc.sh`   | Run the standing process pile-up detector as a process-event source and wake Firstmate with its captured outcome |
| `fm-procevent-when.sh`   | Fire a trust-bound deterministic action at most once when its registered condition holds, then wake with the outcome |
| `fm-watch-arm.sh`        | Verified home-scoped watcher arm wrapper with loud cycle endings and bounded lifecycle ledger |
| `fm-watch-checkpoint.sh` | Run one bounded foreground watcher checkpoint for Codex-style supervision            |
| `fm-watch.sh`            | Singleton-safe watcher: absorb benign wakes, detect stalled local-secondmate wake queues, and exit on actionable ones |
| `fm-inactive-reconcile.sh` | Reconcile long-inactive direct crewmate terminal outcomes without forge access |
| `fm-idle-session-reap.sh` | Report parked sessions (`scan`, `janitor-scan`) and run landed teardown plus bounded pre-landing finished-session release (`reap`) |
| `fm-idle-reap-lib.sh` | Shared automatic-reap eligibility for scan and locked teardown admission |
| `fm-session-janitor-lib.sh` | Pre-landing finished-session janitor classification, two-stage lock-verified release, and read-only endpoint absence proofs |
| `fm-merge-prune.sh` | Prune a merged task's pool copy right after its PR merges: run teardown unforced, remove the copy teardown returns, retry transient refusals, and keep or remove a refused copy only on live proof |
| `fm-merge-prune-lib.sh` | Provable-scratch proofs for the merge prune's fallback (clean, landed, scratch-only, unused, nested copies) |
| `fm-afk-contract.sh`     | Own the away-or-quiet record's posture, schema, entry, read-back, archive, and cross-subsystem authority lock |
| `fm-afk-start.sh`        | Run the common sourceable away-mode daemon entry in the foreground                      |
| `fm-afk-launch.sh`       | Own away/quiet entry (same-turn record write, then read-back), exit, rollback, and any backend terminal lifecycle |
| `fm-afk-return.sh`       | Own deterministic return shutdown, the return brief, catch-up evidence, and the firstmate-actionable blocker gate |
| `fm-supervisor-target-lib.sh` | Resolve the shared supervisor target and backend for the daemon and launcher       |
| `fm-supervise-daemon.sh` | Presence-gated away-mode sub-supervisor: self-handle routine wakes, guard injection by the detected primary harness, escalate batched digests, alert on failed delivery |
| `fm-crew-state.sh`       | Print one deterministic current-state line for a crew                                |
| `fm-tangle-lib.sh`       | Shared default-branch resolution and primary-checkout tangle classification          |
| `fm-timeout-lib.sh`      | Single owner of hard-bounded command execution and its fallback watchdog |
| `fm-scratch-lib.sh`      | Single owner of per-command scratch entries in the shared temp dir: owner-named, released by the command, reaped after a KILL |
| `fm-task-docker-lib.sh`  | Single owner of which Docker containers, networks, and volumes belong to a task, and of their removal at teardown |
| `fm-timing-lib.sh`       | Single owner of the deferred network stage's per-step elapsed-time records, inert unless a run asks for them |
| `fm-supervision-lib.sh`  | Shared supervision-need predicate |
| `fm-ff-lib.sh`           | Shared guarded fast-forward/reconcile helper for origin pulls and secondmate syncs, with durable divergence markers |
| `fm-lock-lib.sh`         | Shared "is this git lock provably abandoned?" proof used by teardown and fleet-sync   |
| `fm-branch-ref-dirs-lib.sh` | Single owner of restoring a project clone's ship-branch folders (the registered prefix's and the deleted branch's) after a last-loose-ref delete (teardown) |
| `fm-config-inherit-lib.sh` | Shared primary-to-secondmate inherited local-material propagation and config-reread delivery |
| `fm-tasks-axi.sh`        | Run `tasks-axi` against this home's backlog from any working directory               |
| `fm-tasks-axi-lib.sh`    | Shared backlog-backend selector and `tasks-axi` compatibility probe                  |
| `fm-backlog-transition-lib.sh` | Pair task-record changes with their backlog transitions and replay interrupted closes |
| `fm-application-roles.py` | Check pending application roles against live catalogs and quota before launch |
| `fm-quota-axi-lib.sh`    | Shared `quota-axi` compatibility floor and quota snapshot schema validation           |
| `fm-quota-choose.sh`     | Choose the first candidate with known positive quota from an ordered harness:model list |
| `fm-vendor-auth-probe.sh`| Run one hard-bounded, non-destructive authentication probe of a named vendor CLI and report the fact |
| [`fm-wake-drain.sh`](../bin/fm-wake-drain.sh) | Inspect, present, and acknowledge actor-local wake rows; its header owns query and presentation modes |
| `fm-wake-grant.sh`       | Serialize Pi supervision-branch wake-row claim activation, publication, release, and deactivation |
| `fm-wake-lib.sh`         | Shared durable wake queue, recovery generations, portable locks, and watcher identity/health helpers |
| `fm-path-lib.sh`         | Fork-free `dirname`/`basename` equivalents with no source-time side effects             |
| `fm-classify-lib.sh`     | Shared wake classifier and cursor-backed presentation scans; its [header](../bin/fm-classify-lib.sh) identifies the composed status and UTC contract owners |
| `fm-send.sh`             | Steer a task via a durable inbox record plus doorbell, or send a supported key or typed harness invocation through the recorded backend |
| `fm-branch-prompt.sh`    | Emit the shared supervision branch's byte-stable system prompt ([pi-supervision-branch.md](pi-supervision-branch.md), [supervision-host.md](supervision-host.md)) |
| `fm-branch-outcome.sh`   | Own the supervision branch's append-only outcome store, cursors, bounded status-coverage indexes, and session-start replay |
| `fm-lease.sh`            | Claim, release, inspect, and sweep per-task supervision leases                       |
| `fm-lease-lib.sh`        | One owner of the supervision lease contract and the main-only role-partition guards  |
| `fm-control.sh`          | Agent lifecycle control plane for an exact task id; [agent-control.md](agent-control.md) owns its verb contract |
| `fm-control-lib.sh`      | One executable owner of the control-plane verb allowlist, per-harness interrupt/exit mechanics, per-backend capability, and the endpoint-absence proof both `exit` and `relaunch` read |
| `fm-control-worktree-lib.sh` | Worktree-relocation proof; [agent-control.md](agent-control.md#relocating-a-task-whose-worktree-is-gone) owns the recovery contract |
| `fm-busy-lib.sh`         | Single owner of the semantic busy-state contract: verdicts, source attribution, and per-harness sources |
| `fm-busy-event.sh`       | The only writer of a task's semantic busy-state record and native-harness progress marker; arms an incarnation and applies lifecycle events |
| `fm-tmux-lib.sh`         | Shared tmux pane primitives for composer capture, verified submit, and the submit-time busy check |
| `fm-peek.sh`             | Print a bounded tail of a crewmate endpoint                                          |
| `fm-check-register.sh`   | Bind an intentional custom watcher check to its current bytes                       |
| `fm-check-unregister.sh` | Retire a custom watcher check and its trust binding by validated task id            |
| `fm-check-lib.sh`        | Validate custom-check registrations, prepare private execution snapshots, and queue custom-check event and state output |
| `fm-tool-update-check.sh` | Report watched tooling with an update available, and updates installed but left inert by PATH order |
| `fm-startup-growth-check.sh` | Daily metadata-only growth check for startup memory and tracked startup/instruction surfaces |
| `fm-pr-lib.sh`           | Own canonical task and PR validation plus private atomic PR-poll publication, merge-notification identity, and retirement |
| `fm-pr-poll.sh`          | Provide the byte-static watcher program for validated pull-request, merge-request, and Gerrit-change poll sidecars; with `config/pr-degraded-watch` present it also reports post-ready degradation for GitHub checks, GitLab head pipelines, and merge-train drops (see [GitLab merge watch](gitlab-merge-watch.md)) |
| `fm-contributions.sh`    | Observe owned publications, retain exact-head judgments, measure required actors, and wake on maintainer or configured review-bot signals |
| `fm-pr-check.sh`         | Record validated task `pr=` and `pr_head=` values, then atomically arm a static merge poll that also wakes on degraded ready PR/MR states when `config/pr-degraded-watch` is present; refuses GitHub drafts and persistent secondmate records (see [architecture.md](architecture.md)) |
| `fm-pr-ready-reconcile.sh` | Run by the watcher and by `fm-landing-loop.py step`: register each ship's declared `PR <url>` ready signal, or its checks-green `fm-crew-state.sh` PR from a full ci log reading skipped for that pass as unknown when it goes silent, through `fm-pr-check.sh` so a missed supervisor step cannot hold a project-capacity place; a refusal raises a check wake and is retried on the next pass; a registered PR is stepped through `fm-pr-auto-review.py` |
| `fm-pr-auto-review.py` | Called by `fm-pr-ready-reconcile.sh`: check `fm-review-record.py verify` on a green registered PR first, merge through `fm-pr-merge.sh` when it is already covered, and otherwise request the exact-head reads `fm-review-record.py plan` still owes, a reader outside every author family first, record each verdict, and merge on a covering PASS; its header and [Automatic review and merge](configuration.md#automatic-review-and-merge-configreview-runner) own the sequence and the runner setting |
| `fm-review-runner.py` | The tracked runner a home opts in to through `config/review-runner`: one exact-head read by a claude or omp reader assessing with the tracked `assess-done-and-grade` skill, kept only on a session-record receipt that the staged copy loaded |
| `fm-landing-loop.py` | Standalone ready-PR pass: `step` runs `fm-pr-ready-reconcile.sh` under the watcher's stall rule independently of Main's watcher, so registered ready PRs keep stepping through auto-review and the guarded merge while the watcher is down; `status` prints the last pass |
| `fm-landing-loop-install.sh` | Install, inspect, or remove the macOS `launchd` user agent (`docs/examples/fm-landing-loop.plist`) that runs `fm-landing-loop.py step` on an interval |
| `fm-pr-merge.sh`         | Record PR metadata, enforce the header's review and live-forge preconditions, and refuse an outcome it cannot prove landed or queued |
| `fm-pr-close-items.sh`   | Close the backlog items a merged pull request names, run by `fm-pr-merge.sh` and by hand to retry; its header owns the reasons it reports |
| `fm-pr-closes-lib.sh`    | Own the closes block, the one block of `Closes-backlog-item:` and `Train-member:` lines read from a pull request body |
| `fm-review-record.py`    | Record reviews and captain merge words, derive author evidence from task meta and `.launch-models`, verify named independent coverage from `state/review-records.jsonl`, and plan the reads still owed; its header and `--help` own the record and relay interface |
| `fm-pr-state.sh`         | Read-only: print one line per GitHub pull-request blocker it can see, reporting on checks that have reported rather than verdicting merge-readiness |
| `fm-pr-reviewers.sh`     | Read-only: suggest reviewers from GitHub's own author mapping of recent commits on a pull request's changed files, never requesting one |
| `fm-merge-outcome-lib.sh` | Publish a confirmed merge's durable, role-routed supervision outcome                 |
| `fm-merge-authority-lib.sh` | Resolve merge authority at the gate, persist it against the accepted canonical PR, and identity-check its later poll consumption |
| `fm-answered-by-lib.sh` | Derive who answered a decision (home role or recorded source) for the ledger and a captain hold's record |
| `fm-parent-channel-lib.sh` | Resolve a secondmate home's parent channel and append a captain-facing outcome line to it at most once |
| `fm-promote.sh`          | Promote a scout task in place to a protected ship task with an explicit delivery mode, write the ship instructions carrying that mode's definition of done, and supersede the task's brief so a later relaunch cannot revive stale scout delivery text |
| [`fm-teardown.sh`](../bin/fm-teardown.sh) | Fail-closed teardown: return landed ship worktrees, require completed scout deliverables, remove the task's own Docker stacks, reap its custody archive branches once the merged PR proves them carried, and retire secondmate homes |
| `fm-harness.sh`          | Detect the running harness, resolve crew or secondmate harness, model, and effort, and validate the native-only `ultra` effort |
| `fm-lock.sh`             | Per-home firstmate session lock                                                      |
| `fm-x-lib.sh`            | Shared Relay config, relay, and reply-threading helpers                              |
| `fm-x-poll.sh`           | One bounded Relay poll: stash newly offered mentions, emit their once-only wake, and raise queued public-followup rejection wakes at least once |
| `fm-x-reply.sh`          | Post or dry-run preview a composed Relay reply or follow-up                          |
| `fm-x-dismiss.sh`        | Dismiss a skipped Relay mention at the relay without replying                        |
| `fm-x-link.sh`           | Link a spawned task to its originating Relay mention in task meta                    |
| `fm-x-followup.sh`       | Detect, post, and cap completion follow-ups for a Relay-linked task                  |
| `fm-public-followup-lib.sh` | Shared Relay gate, mirrored deliverable validation, open-loop state, locking, and private transport paths |
| `fm-public-followup.sh`  | Brief, reconcile, and deliver typed public commitments, surface refusals, then rechain or retire retained loops |
| `fm-public-followup-emit.sh` | Validate and report one typed terminal work result into its owning home, or stage it when that home is remote |
| `fm-public-followup-collect.sh` | Read and retire the typed terminal results a remote work home staged for the home that owes the public reply |
| `fm-inbox.sh`            | The captain's out-of-band capture surface: queue a note (optionally idempotent by request id), announce or repair its wake, record a durable primary reply, and emit bounded receipts and primary-readiness JSON |
| `fm-mail.sh`             | General-purpose mail plane: read unseen IMAP mail, send one SMTP message, or surface new mail as a `check` wake via `poll` (configuration in the home's gitignored `.env`) |
| `fm-mail.py`             | The IMAP/SMTP engine behind `fm-mail.sh` |
| `fm-mail-check.sh`       | Standing received-mail poll: `arm` registers a watcher check that runs `fm-mail.sh poll` on the watcher cadence (new mail still wakes via the poll; the check's own line also wakes unless the poll is a proven no-op), `disarm` removes it |
| `fm-slack-lib.sh`        | Slack environment resolution and the Python entry point used by the Slack commands |
| `fm_slack.py`            | Slack Web API client with bounded waits, classified errors, and token redaction |
| `fm_slack_replay.py`     | Deterministic replay of the Slack methods the plane uses; opens no socket |
| `fm_slack_watch.py`      | Mirror open captain calls into DM threads, deliver authorized replies to the keyed-answer intake, take in new DM messages of the owner and the optional second person as acknowledged, woken requests and thread follow-ups (the second person's named `to request <ts>@<member id>`), post Firstmate's answer into a request thread in the DM of the request's author, and journal pending publication |
| `fm-slack-mirror.sh`     | Mirror open captain calls into one owner-DM thread per call |
| `fm-slack-poll.sh`       | Poll tracked DM threads and deliver authorized typed or reaction answers through `fm-captain-hold.sh answers`, and take in new DM messages of the owner and the optional second person as acknowledged, woken requests and the follow-ups in their threads (the second person's named `to request <ts>@<member id>`) |
| `fm-slack-reply.sh`      | Post Firstmate's answer, read from standard input, into the thread of one request the plane took in (the second person's named `<ts>@<member id>`, posted only in their own DM and never holding the owner's requests, messages, replies, decisions, holds or credentials); the same answer event posts once |
| `fm-slack-read.sh`       | Print the full text of a request (the second person's named `<ts>@<member id>`) or a follow-up (the second person's read with `--thread <ts>@<member id> --message <reply ts>`, answered with `fm-slack-reply.sh --to <reply ts>`) that a wake line only previewed, with what came before a follow-up in its thread, as labeled unverified data |
| `fm-slack-check.sh`      | Standing Slack poll: ordered `arm` after the `slack-dm` binding, `check` on the watcher cadence, `disarm` as the hard off switch, `retarget` after `FM_SLACK_DM_USER` changes, and `resolve <request-ts>[@<member id>]` to close one failed request (the bare ts names the owner's) |
| `fm-voice-relay.py`      | Hold the spoken conversation on this host, answer from the records, and hand real work to `fm-inbox.sh` ([voice-relay.md](voice-relay.md)) |
| `fm-voice-client.py`     | The laptop end of the spoken interface: capture, playback, and turn timing over SSH; audio devices unverified |
| `fm_voice_frame.py`      | The wire format both machines share, copied to the laptop beside the client          |
| `fm_voice_records.py`    | What a spoken answer may read, and the handover that queues real work                |

## Task-owned Docker teardown

[`fm-task-docker-lib.sh`'s header](../bin/fm-task-docker-lib.sh) owns object attribution, protected-stack precedence, volume safety, retry metadata, and the Docker call timeout.
[`fm-teardown.sh`'s header](../bin/fm-teardown.sh) owns cleanup ordering, forced-descendant cleanup, reassigned-slot handling, prerequisites, failure/retry behavior, and the live-producer residual.
The worker Docker instructions rendered by [`fm-brief.sh`](../bin/fm-brief.sh) own how ship and scout workers mark resources and isolate Supabase configuration.

[`tests/fm-teardown-docker.test.sh`](../tests/fm-teardown-docker.test.sh) provides portable regression coverage; [`tests/fm-task-docker-live-e2e.test.sh`](../tests/fm-task-docker-live-e2e.test.sh) checks the library against a real Docker daemon and declares its prerequisites through [`fm_live_gate`](../tests/lib.sh).
