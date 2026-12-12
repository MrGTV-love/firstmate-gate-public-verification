# Primary turn-end supervision guard

This doc explains the check that stops a primary Firstmate session from ending a turn while its work has no live supervision, and how each harness enforces that check at its turn boundary.
It is for operators working out why a turn end was blocked or followed up, and for anyone changing a harness turn-end hook.

This is the authoritative current contract for the "no turn ends blind" primary backstop referenced from AGENTS.md section 8.
The liveness predicate lives in `bin/fm-supervision-liveness-lib.sh`; `bin/fm-turnend-guard.sh` owns the turn-end decision.
Primary scope lives in `bin/fm-primary-scope-lib.sh`, shared with the native session-start adapters in [`sessionstart-nudge.md`](sessionstart-nudge.md).
Harness hook files adapt each enabled primary harness integration's turn-end mechanism to that shared predicate.

The Bash PreToolUse guard denies unsafe watcher-arm commands before execution rather than detecting a blind turn end afterward.
Its separate owner is [`arm-pretool-check.md`](arm-pretool-check.md).
Do not infer this guard's scope, loop safety, or compatibility tradeoffs for that guard.

## Find a topic

| Question | Start here |
| --- | --- |
| What the guard enforces | [Current invariant](#current-invariant) |
| Which sessions are in scope and what counts as supervision need | [Primary scope](#primary-scope) and [supervision need](#supervision-need) |
| How the turn-end check and the mid-turn pull warning judge watcher health | [Strict watcher check at the turn boundary](#strict-watcher-check-at-the-turn-boundary) and [pull-warning verdict by supervision model](#pull-warning-verdict-by-supervision-model) |
| Away and quiet mode | [Away and quiet mode daemon ownership](#away-and-quiet-mode-daemon-ownership) |
| How long a beacon stays fresh | [Guard grace and the poll cadence](#guard-grace-and-the-poll-cadence) |
| How each harness blocks or follows up | [Harness integrations](#harness-integrations) |
| Claude's Stop auto-arm cooperation, block budget, and fail-open | [Claude cooperative mode](#claude-cooperative-mode) |
| Cursor's parked hook | [Cursor park](#cursor-park) |
| Antigravity's parked hook and opt-in background supervision | [Antigravity park](#antigravity-park) |
| Known gaps | [Compatibility limits](#compatibility-limits) |
| Tests and live evidence | [Regression coverage](#regression-coverage) |

## Current invariant

`bin/fm-guard.sh` is a pull-based warning that runs only when another supervision command invokes it.
The turn-end guard closes the remaining gap at the primary's own turn boundary.

The guard acts at that boundary when both of these hold:

- The [supervision-need predicate](#supervision-need) finds work that requires supervision.
- No identity-matched watcher has a fresh beacon.

The beacon is `state/.last-watcher-beat`, which `bin/fm-watch.sh` touches every cycle, as [Guard grace and the poll cadence](#guard-grace-and-the-poll-cadence) describes.
When the guard acts, the harness integration must do one of two things:

- Block the turn end.
- Force one bounded follow-up that uses the recovery instruction from the emitted session-start protocol.

The mid-turn pull warning and turn-end guard share the [same liveness predicate](#pull-warning-verdict-by-supervision-model).

Away and quiet mode are the one place the turn-end guard accepts a different supervisor.
While `state/.afk` exists, in either mode (`bin/fm-wake-lib.sh`'s `fm_afk_mode`), the daemon owns supervision.
A live identity-matched daemon with a fresh beacon then satisfies that boundary in place of a watcher process holding the lock.

The guard remains a backstop.
[`watcher-continuity.md`](watcher-continuity.md) owns normal continuity.

## Guard predicates

For supervision, the turn-end guard checks primary scope first, then supervision need, then watcher health.
The mid-turn pull warning in `bin/fm-guard.sh` shares that health check, as described under [pull-warning verdict by supervision model](#pull-warning-verdict-by-supervision-model).

### Primary scope

The guard first calls the shared primary scope.
A pane that `FM_TASK_ID` marks as a task worker is never in scope, even in a marked secondmate home or a plain checkout.
This guard also exits on that marker before it arms its parent-home busy-record writer, so a worker's Stop never writes the parent's busy state.
The OpenCode watch-arm, turn-end, and sessionstart plugins and the Pi watch, supervision-branch, and Calm extensions do not read the shared scope, so each stands down on the same marker itself; the watcher-arm seatbelt hosts (the OpenCode pretool plugin and the Pi and omp turn-end extensions) stay registered, and [`tests/fm-primary-hook-scope.test.sh`](../tests/fm-primary-hook-scope.test.sh) pins both directions.
A secondmate home runs its own primary Firstmate session, so a genuine `.fm-secondmate-home` marker includes it whether the home is a linked worktree or plain clone.
The marker must meet both of these conditions:

- It is a regular non-symlink file.
- Its whitespace-stripped first line is a non-empty identifier containing only letters, digits, dots, underscores, and dashes.

An unmarked checkout or invalid marker falls through to the git-dir check.
That check keeps crewmate and scout linked worktrees inert because their git dir differs from their git common dir.
It also requires `AGENTS.md`, `bin/`, and the effective state directory.

### Non-supervisor sessions

A session can run inside a primary home without being its supervisor.
It is a non-supervisor when `FM_SUPERVISOR` is not `1` and either `FM_NON_SUPERVISOR=1` or `CLAUDE_BG_SESSION_CREDENTIAL` is non-empty.
`fm_is_non_supervisor_session` in `bin/fm-hook-host-lib.sh` owns that predicate for the shell hooks, and the Pi, omp, and OpenCode extensions apply the same rule.

Such a session stands down from these surfaces:

- The [session-start run and nudge wrappers](sessionstart-nudge.md#shared-wrapper-and-safety).
- The shared turn-end guard, which also skips the parent home's busy record, and the Cursor park.
- The Claude Stop auto-arm, before it touches the state directory.
- The Claude and Cursor [dialog mirror](supervision-host.md#the-dialog-mirror) writers, the Claude presentation-hold release, and the Claude Lavish reply check.
- Session-lock acquisition in `bin/fm-lock.sh`, so a directly run `bin/fm-session-start.sh` stays read-only.
- The Pi watcher and branch-supervision extensions, except the latter's renderers for saved transcript entries, and the Pi turn-end extension's loaded marker and session-start delivery.
- The omp watcher extension, except a local secondmate's task-session proof, and the omp turn-end extension's loaded marker, session-start delivery, and live-model record.
- The OpenCode watcher arm.

The [DSH primary launch boundary](sessionstart-nudge.md#dsh) clears all three variables.
`tests/fm-turnend-non-supervisor.test.sh`, `tests/fm-sessionstart-non-supervisor.test.sh`, `tests/fm-pi-watch-non-supervisor.test.sh`, and `tests/fm-omp-non-supervisor.test.sh` hold the regressions.

### Supervision need

For an in-scope primary, the guard counts in-flight work from `state/*.meta`.
These sources also count toward supervision need:

- Registered `state/procevent/*.source` records require supervision even though they have no task metadata, except the built-in `proc` registration: the standing process pile-up detector does not by itself require a watcher, while an extension bound under the `proc` adapter name or another adapter registered as `proc-guard` still does.
- Every mode treats `state/x-watch.check.sh` as supervision need, so Relay polling remains guarded without an in-flight task.
- A custom check registered with `bin/fm-check-register.sh` counts the same way, so an operator's home-level poll keeps running after the last task is torn down.
- An unread `state/.wake-queue` record keeps delivery active after its last source or task ends; acknowledging the final wake releases that need.

The default cross-harness mode exits silently with no supervision need.

### Strict watcher check at the turn boundary

Otherwise the guard calls `fm_watcher_healthy <state-dir> <watch-path> [grace-seconds] [home]` from `bin/fm-wake-lib.sh`.
It is the same PID-strict identity-matched lock and fresh-beacon check used by `bin/fm-watch-arm.sh`.
Under that check:

- A stale beacon blocks even when a watcher pid is live.
- A fresh leftover beacon blocks when the lock is missing, dead, or identity-mismatched.

The turn-end guard needs that strict check because it fires at the turn boundary.
At that boundary the auto-arm is bringing a fresh watcher up for the upcoming idle period.
The guard cooperates with that arm rather than trusting a beacon left by the cycle that just ended.

### Foreign session-lock owner

When an active home instead has a live session lock held by a verified harness that the current session does not own, the Claude guard emits a read-only ownership diagnostic and allows the turn to end safely.

Ownership is the shared `fm_session_lock_owned_by_self` verdict in `bin/fm-session-lock-lib.sh`.
The current session owns the lock when either of these holds:

- The recorded pid is a member of the current session's contiguous harness ancestry.
- The trusted Claude session id recorded beside the lock in `state/.lock-session` matches this hook's own environment while the recorded pid is still a live harness.

That second signal keeps a background Claude session owning its own lock after the transient helper chain between its hooks and its recorded owner is recycled.
The library's header owns the trust gate (`CLAUDE_PID` must be a Claude-shaped member of the current run).
`bin/fm-lock.sh` owns the sidecar and the line-1 anchor it records for such a session.
A lock tagged with a native DSH Web session id never takes either path alone: it requires both the recorded server ancestry and that exact tagged id, as the library header records.

A Claude session that does not own the lock cannot arm or repair the home without stealing the live owner's lock, so blocking it would create an unbounded loop.
The lock-owning session remains responsible for restoring supervision.

The exception has these limits:

- Malformed, absent, dead, or ancestry-uncertain lock records do not satisfy this Claude-specific exception and retain the ordinary guard behavior.
- A missing or mismatched sidecar or an untrusted id adds nothing to the verdict, so a live owner outside the ancestry still takes this exit exactly as before.

### Pull-warning verdict by supervision model

`bin/fm-guard.sh` uses the same `fm_supervision_liveness` verdict as the turn-end guard, owned by `bin/fm-supervision-liveness-lib.sh`.
That verdict is a table of owners, `FM_SUP_OWNERS`, where each row names an owner, the scope that accepts it, and the proof that it is live now.
Boundary rows (a live watcher and the away/quiet daemon) serve both guards and every consumer, while consumer rows (the extension hand-off and the Claude auto-arm) serve only inbox readiness and the watchdog.
A new supervisor is one row and one proof, never an edit to each reader.
A fresh leftover beacon, a rewake ledger, or loaded extension markers alone never substitutes for the [live-owner proof](#strict-watcher-check-at-the-turn-boundary).
This applies to persistent, Claude auto-arm, Pi, pi-signed, and omp primaries alike, including hand-offs without a watcher lock.
The [away/quiet daemon proof](#away-and-quiet-mode-daemon-ownership) is shared as well.
The warning remains advisory, while the turn-end guard retains its harness-specific continuation and budget decisions.
The banner keys its once-per-episode dedup on the failing condition rather than the beacon mtime; branch actors still leave the primary's warning episode alone.

#### Extension model

Inbox consumer readiness and the watchdog read the same verdict in its consumer scope, which neither guard above reads.
Its extension row's proof is `fm_extension_owns_supervision`, accepting the Pi or omp extension pair that the session recorded.
Both primary extensions must be recorded at their current on-disk builds by the live process named in `state/.lock`, and Pi's watcher marker must name an active generation rather than a retiring hand-off.
On omp, a live lock holder permits only that exact process to record itself or arm a watcher; descendant sessions cannot borrow ancestry.
A marker may be written before a live session claims the lock, but arming still requires exact ownership, and the turn-end extension reasserts its marker at turn boundaries after session start claims the lock.
omp never inherits Pi's proof because its two source files and markers are distinct.
For these model-aware consumers, a fresh beacon and genuinely unheld watcher lock may prove a hand-off only with that extension ownership; any recorded watcher pid still requires the strict identity and home/path match.
The warning and turn-end guard do not use this hand-off tolerance.

### Away and quiet mode daemon ownership

While `state/.afk` exists the daemon (`bin/fm-supervise-daemon.sh`) owns supervision and runs the watcher one-shot, in either away or quiet mode.
The watcher exits on every wake and the daemon starts its replacement.
A turn boundary therefore regularly lands in a hand-off where no watcher process holds the lock and nothing is wrong.

The turn-end guard therefore accepts `fm_afk_daemon_owns_supervision` from `bin/fm-wake-lib.sh` as proof of supervision on that path.
The proof requires both of these:

- `state/.afk` must exist; the predicate does not distinguish away from quiet mode.
- This home's `state/.supervise-daemon.lock` must name a live pid whose current process identity still matches the identity the daemon recorded for itself.

That is the same identity discipline the watcher lock uses.
A recycled pid, a lock left behind by a killed daemon, and a daemon that never recorded its identity all fail it.

A daemon that cannot record its own identity at startup logs a warning and keeps running, because a supervisor must not refuse to run over an unreadable `ps`.
That warning is what names the cause when the guard then keeps refusing away/quiet-mode turn boundaries for the rest of that daemon's life; in Claude mode those refusals stay inside the [block budget](#failure-progression-and-block-budget).

The proof covers ownership only, never freshness.
The guard still requires a fresh beacon, with these results:

- A daemon that stops restarting its watcher still blocks once the beacon passes grace.
- A home with no daemon and no watcher blocks exactly as it did before.

That beacon check uses the same poll-derived grace as every other supervision check, described below.
It uses that grace because the daemon starts a fresh one-shot watcher only after it finishes handling the previous wake.
That handling can legitimately outrun a fixed 300-second window under load (a slow registered check, a busy supervisor pane) with the daemon perfectly healthy throughout.

With `state/.afk` absent the daemon lock proves nothing and the strict watcher predicate is unchanged.

### State directory, grace, and missing input

- `FM_STATE_OVERRIDE` wins over `FM_HOME/state`, and `FM_HOME` wins over repository-root `state/`.
- `FM_GUARD_GRACE` overrides beacon freshness; unset, it is the poll-derived grace below.
- If `jq` is missing or hook stdin is empty, the guard exits 0 because it cannot safely read loop-guard fields.

### Guard grace and the poll cadence

`bin/fm-watch.sh` owns beacon publication; [`watcher-continuity.md`](watcher-continuity.md#grace-beacon-and-stop-signals) describes its progress checkpoints and bounded-check waits.
Its terminal poll wait can still age a healthy beacon by `FM_POLL` seconds.
`bin/fm-session-end-relaunch-lib.sh` also refreshes it before its deadline-bounded relaunch call.

A fixed 300-second grace default stops correctly bounding staleness once a home's `FM_POLL` reaches or exceeds it.
A perfectly healthy watcher mid-wait would then read stale at the edge of every full poll cycle by definition.
That is exactly what a long-poll home (`FM_POLL=300`) hit against the Claude Stop-hook auto-arm (`bin/fm-claude-stop-autoarm.sh`).

Every supervision reader therefore derives its default grace from the configured poll instead of a bare constant:

- That hook.
- The turn-end guard and its harness-specific wrappers, and the pull warning.
- Inbox readiness and the away-return health check.
- `bin/fm-watch.sh`'s own pre-acquisition staleness check (the "lock held by live pid but heartbeat is stale" refusal for a holder that does not prove the lock's recorded identity) and `bin/fm-watch-arm.sh`, which both read `fm_watcher_stale_grace` so they agree on "already running".

All of them use `max(300, FM_POLL + 60)`.
The default never drops below the historical 300-second floor for the common short-poll case, but grows with the poll cadence once that cadence would otherwise outrun it.
`fm_poll_derived_grace` in `bin/fm-wake-lib.sh` is the single owner of that formula.
`fm_watcher_beacon_fresh` and `fm_watcher_beacon_age` there are the only readers of the beacon's age.
`bin/fm-lint.sh` fails on a numeric grace default or a direct beacon-age read anywhere else in core `bin/`.

Beacon age alone never replaces or refuses a live holder that proves the lock's recorded identity: that holder is a slow cycle, which a fresh arm attaches to and a direct re-arm reports as already running.
Only when `fm_progress_check` (`bin/fm-timeout-lib.sh`) proves that the holder's process tree and beacon made no progress for `FM_WATCHER_STALL_BOUND` (default three times the grace) does the re-arm take these steps:

1. It re-verifies the holder against the lock's recorded identity.
2. It retires the holder with TERM.
3. It starts in the holder's place.

A watcher wedged mid-cycle can therefore no longer refuse every replacement indefinitely.
`bin/fm-watch.sh`'s header owns the exact wording and the survives-TERM fallback.
An attached arm keeps watching a live, identity-matched holder however old its beacon is, until the same proof; a changed lock can end it sooner.
On that proof the arm reports a typed stalled-holder failure so its owner's retry can replace the holder.
`fm_watcher_stall_bound` in `bin/fm-wake-lib.sh` owns the shared derivation; `bin/fm-watch-arm.sh`'s header owns the exact attached-arm close behavior.

The auto-arm hook additionally exports its resolved `FM_GUARD_GRACE` when it forks `bin/fm-watch-arm.sh`.
The arm wrapper and the watcher it may start then judge staleness with the exact same value the hook just judged it with, whether that value came from an operator override or the poll-derived default.

## Harness integrations

Each enabled primary harness adapts its own turn-end mechanism to the shared guard.

| Harness | Turn-end hook | How it enforces the guard |
| --- | --- | --- |
| Claude | Two `Stop` hooks in `.claude/settings.json` | Blocks with exit status 2, cooperating with the Stop auto-arm |
| Codex | `Stop` hook in `.codex/hooks.json` | Blocks with exit status 2 |
| OpenCode | `session.idle` in `.opencode/plugins/fm-primary-turnend-guard.js` | Passive callback that schedules one follow-up |
| Pi | `agent_settled` in `.pi/extensions/fm-primary-turnend-guard.ts` | Passive callback that schedules one follow-up |
| omp | `session_stop` in `.omp/extensions/fm-primary-turnend-guard.ts` | Blocking hook that compels one continuation |
| dsh | Durable `turn/end` callback in `.dsh/fm-primary.mjs` | Passive shared-guard check, tracked watcher repair, and one bounded native follow-up on failure |
| Cursor | `stop` hook in `.cursor/hooks.json` | Cannot block, so it parks and returns at most one follow-up |
| Grok | `Stop` hook in `.grok/hooks/fm-primary-turnend-guard.json` | Native blocking, or one legacy `grok --resume` fallback |
| Antigravity | `Stop` hook in `.agents/hooks.json` | [Synchronous Stop-hook park by default, with an opt-in detached rewaker](#antigravity-park) |

The registrations in detail:

- Claude's supervision hooks in `.claude/settings.json` are anchored through `CLAUDE_PROJECT_DIR`: `bin/fm-turnend-guard.sh --claude`, and `bin/fm-claude-stop-autoarm.sh` with `asyncRewake: true` and `timeout: 28800`.
  The auto-arm also handles `StopFailure`, without this guard; [watcher continuity](watcher-continuity.md#claude-stop-hook) owns error-ended turn coverage.
  In a Claude secondmate home, `bin/fm-spawn.sh` writes a `.fm-busy-stop` pointer and gives the mate no `Stop` busy hook, so `--claude` is the only Stop writer of the parent home's busy record for that generation.
  It records idle when it allows the Stop and busy when its exit 2 blocks it into a continuation, because Claude runs Stop hooks in parallel and that continuation fires no `UserPromptSubmit`.
  A home whose guard predates `.fm-busy-stop` cannot close the turn, so that launch keeps the ordinary `Stop` idle hook instead.
  [Runtime backend verification](verification/runtime-backends.md#secondmate-busy-contract) owns the live evidence.
- Codex registers a `Stop` hook in `.codex/hooks.json`, anchors the executable to the hook process working directory, verifies a Firstmate-shaped hook-bearing root, and passes the original payload to the shared guard.
- OpenCode listens for `session.idle` in `.opencode/plugins/fm-primary-turnend-guard.js`, lets the watcher coordinator act first, and calls `client.session.promptAsync` once when the guard returns 2.
- Pi listens for `agent_settled` in `.pi/extensions/fm-primary-turnend-guard.ts`, runs once per logical agent run, and calls `pi.sendUserMessage(..., { deliverAs: "followUp" })` once when the guard returns 2.
- omp answers its blocking `session_stop` hook in `.omp/extensions/fm-primary-turnend-guard.ts`, passing the payload's own `stop_hook_active` to the shared guard.
  When the guard returns 2, it returns `{ continue: true, additionalContext }`, so the continuation is compelled rather than requested.
  The continuation's stop carries `stop_hook_active: true`, which bounds it to one per turn, and omp's own cap of eight consecutive continuations is the second backstop.
  `session_stop` never fires for an interrupted turn or a task session, so those boundaries are deliberately unguarded.
- Cursor registers a `stop` hook in `.cursor/hooks.json` and delegates the whole turn boundary to `bin/fm-turnend-guard-cursor.sh`, the park described below.
  Cursor also loads `<project>/.claude/settings.json`, so the tracked Claude-shaped supervision entrypoints whose events Cursor covers stand down on a Cursor-delivered payload through `bin/fm-hook-host-lib.sh`.
  That predicate reads the delivered payload's own `cursor_version`, never the environment.
  Cursor exports `CURSOR_INVOKED_AS`, `CURSOR_PROJECT_DIR`, and `CURSOR_VERSION` into every child process, so an environment guard would also disable the hooks of a Claude session started by hand from a Cursor pane, which is the hazard the `GROK_SESSION_ID` exclusion below records.
  [`.claude/settings.json`](../.claude/settings.json) owns the tracked registrations; the Claude-only [process-event tool-boundary notice](configuration.md#process-to-event-sources-stateprocevent) also stands down on Cursor payloads.
  Cursor 2026.08.11-e8db854 does not fire the Claude-shaped `Stop` entry at all, but it is guarded anyway because Cursor has no `asyncRewake`.
  If a later build did fire it, `bin/fm-claude-stop-autoarm.sh` would run synchronously inside Cursor's stop step and hold that turn open for its declared multi-hour timeout, exactly the wedge grok 1.0.0 produced.
- Grok registers a `Stop` hook in `.grok/hooks/fm-primary-turnend-guard.json` and delegates capability selection to `bin/fm-turnend-guard-grok.sh`.
  The tracked Claude Stop and StopFailure entries are inert when `GROK_AGENT` or `GROK_HOOK_EVENT` is present, so Grok's Claude-compatible settings loading cannot create a second continuation path.
  Both markers are required because Grok does not inject the same variables into every process kind.
  grok 0.2.73 set `GROK_AGENT` for child and tool processes, while grok 1.0.0 hook processes carry `GROK_HOOK_EVENT`, `GROK_HOOK_NAME`, `GROK_SESSION_ID`, and `GROK_WORKSPACE_ROOT` but no `GROK_AGENT`.
  A guard keyed on `GROK_AGENT` alone therefore stopped firing on grok 1.0.0, and the resulting Claude-only auto-arm ran synchronously under Grok.
  Grok has no `asyncRewake`, so it waited on the foregrounded watcher for the declared 28800-second timeout and the Grok turn never ended.
  Do NOT widen this guard to `GROK_SESSION_ID`: Grok injects that into every child process, so it can survive into a Claude session that Grok launched and would silently disable Claude's own continuity.
  The same marker guard carries every tracked [`.claude/settings.json`](../.claude/settings.json) entry, including the `StopFailure` auto-arm entry and the Claude-only process-event `PostToolUse` notice.
  Native registrations under `.grok/hooks/` own Grok's supervision events; the separate [dialog mirror owner](supervision-host.md#the-dialog-mirror) defines writer applicability.
  `tests/fm-turnend-guard.test.sh` pins that inventory.
- pi-code, Pi's Claude-hook compatibility extension, also loads `<project>/.claude/settings.json` and has no `asyncRewake`, so it awaits every Stop hook it delivers.
  `bin/fm-claude-stop-autoarm.sh` therefore stands down on a pi-code-delivered payload.
  Otherwise its foreground arm would run synchronously and hold Pi's turn open for the declared multi-hour timeout, exactly the wedge Cursor and grok 1.0.0 would produce (issue #3343).
  Pi's own native extensions own its supervision.
  The discriminator is the payload's own `transcript_path`, not the environment and not the shared foreign-host predicate above.
  pi-code stamps it with Pi's session file under `/.pi/`, a path component a Claude transcript never carries.
  The auto-arm stand-down fails toward running, matching the guards above, so no payload, no `jq`, or no `transcript_path` still arms.
  The Claude-only [process-event tool-boundary notice](configuration.md#process-to-event-sources-stateprocevent) also stands down on Pi compatibility payloads; the other Claude-shaped hooks pi-code delivers keep running.
- Antigravity registers a `Stop` hook in `.agents/hooks.json` with a 28800s timeout, anchoring commands safely to the project root and delegating the turn boundary to `bin/fm-turnend-guard-agy.sh`.
  In linked crewmate worktrees or foreign checkouts, the wrapper stands down immediately with `{}`.
  In primary or persistent secondmate homes, see [Antigravity park](#antigravity-park) for the turn handoff.

### DSH native passive boundary

The launch-owned TUI patch or an explicitly session-bound native Web contribution mounts `.dsh/fm-primary.mjs` through DSH's native Cordis composition; a bare frontend does not automatically load it.
Its durable `turn/end` callback invokes the same guard, and an unhealthy primary starts or attaches through the existing watcher singleton.
A failed arm produces at most one native `agent.followup` until an external user message resets that episode's budget.
Accepted watcher messages are not consumption evidence: the bridge waits for the delivered epoch/sequence rows to disappear through the ordinary acknowledgement before re-arming, so a pending row cannot spin duplicate turns.
DSH cannot veto a completed turn through this event; the bounded follow-up is its strongest equivalent, not a blocking Stop hook.
The [DSH supervision protocol](supervision-protocols/dsh.md) owns normal operation and recovery; `tests/fm-dsh-primary-live-e2e.test.sh` exercises the actual TUI callbacks and terminal lifecycle, not existing-conversation Web delivery.

### Claude and Codex blocking

Claude and Codex can block a Stop directly with exit status 2 and stderr.
Both payloads carry `stop_hook_active`.
In the default Codex mode, a true value lets the second stop finish after one forced continuation.

### Claude cooperative mode

Claude runs the guard with `--claude`, whose supervision-health policy ignores `stop_hook_active` and cooperates with the Stop-owned auto-arm.
Claude Code sets `stop_hook_active=true` on every stop after any stop-hook continuation, including `asyncRewake` rewakes.
Under the default one-shot behavior, that re-opened the 2026-07-21 blind window.

Before the Claude cooperative budget can re-block a Stop, the guard checks for a live foreign session-lock owner and takes the same safe diagnostic exit described under "Guard predicates" ([foreign session-lock owner](#foreign-session-lock-owner)).

The Claude mode waits up to `FM_CLAUDE_AUTOARM_SYNC_WAIT_MS` (default 12000 milliseconds, set from measured claim latency in [the wait's measured basis](#the-waits-measured-basis)).
It allows the stop when any of these holds:

- The watcher is healthy.
- The auto-arm's generation claim is open.
- `state/.claude-autoarm-epoch` contains a fresh actionable rewake owned by this event epoch.

#### The wait's measured basis

The wait is a floor in wall time, not a ceiling: the guard sleeps 100 milliseconds once per 100 milliseconds of the setting (120 sleeps at the default), and each check between sleeps costs more as the host load rises.
The setting is therefore chosen against the claim latency itself: the time from the guard starting to wait until the auto-arm publishes its generation claim.
Under host load that latency ranged from a median of 90 milliseconds to a stress-level maximum of 10.7 seconds, and the former 800 millisecond default expired in half of the stress trials.
[`verification/supervision.md`](verification/supervision.md#claude-stop-auto-arm-claim-latency-2026-10-10) records the method, the numbers, and the load.

The margin rule is the claim path's own bound plus the longest uncontended latency measured.
`fm_autoarm_claim_next` waits at most 10 seconds for the wake-queue lock and then gives up without claiming, so no claim is ever published later than 10 seconds plus the normal latency.
The longest normal latency under CPU load was 2.0 seconds, so the default is 10 + 2 = 12 seconds.
That covers every claim the stress level published, and a longer wait would buy nothing.
A claim that never publishes because the lock wait gave up is not fixable by any wait; it remains the existing re-block path.
`test_hook_claude_mode_default_wait_covers_measured_claim_latency` in `tests/fm-turnend-guard.test.sh` pins the default against a claim published past the former 800 millisecond default.

The guard has no hook `timeout` of its own in `.claude/settings.json`, so Claude's default of 600 seconds for command hooks applies.
A wait of 12 seconds nominal stays inside it with a wide margin even at the 9 times wall-time stretch seen under stress (about 108 seconds).

The cost lands whenever no claim is open at the end of the wait, not only when the auto-arm is absent.
Each blocked Stop waits the full 12 seconds first, so the cost is per Stop, and it adds up over the Stops of one failure episode:

- Every exit-2 decision on the Claude Stop-hook path must charge the same persisted budget, capped at three blocks per session failure episode by default.
- The fourth unsupervised Stop allows with an attended failure diagnostic and records a `warn` guard event with `cleared_by` `budget-exhausted`, even without an auto-arm failure notice, in away mode, or after the episode alarm was already recorded.
- If the budget cannot be locked or written, no bound on another block can be proved, so the guard never blocks that Stop: it allows it, prints the repair command once as a warning, and records a `warn` guard event with `cleared_by` `budget-unavailable`.
- A proven live supervisor always allows; failed episode-reset bookkeeping remains for a later retry and never changes that verdict.

Budget exhaustion never reports supervision as restored.
The diagnostic requires attended diagnosis of the automatic mechanism and episode bookkeeping before unattended supervision is trusted again.
Only a verified failure episode records the alarm marker: a failure notice plus a failed epoch, outside away mode.
That marker suppresses further automatic failure continuations, and later unsupervised Stops remain loud without restarting the exhausted budget either way.

These are nominal floors; wall time can stretch about 9 times under load.
The wait ends before the full 12 seconds only when the watcher is healthy, the auto-arm's generation claim is open, a legacy build's lock-holding claim is live, or a fresh actionable rewake is recorded.
The one failed outcome that also ends it at once is the first fresh `failed` epoch that has a failure notice and no budget file yet; that Stop counts as the automatic continuation and is allowed.
No other explicit failed outcome ends the wait early.

#### Auto-arm generation claim

The claim is the ledger entry itself.
The ledger is `state/.claude-autoarm-epoch`:

- Its epoch sequence is a monotonic claim generation.
- Line 1 records the claim and terminal outcome.
- Line 2 records the claiming process's mandatory pid-identity.

`fm_autoarm_claim_open` and `fm_autoarm_claim_next` in `bin/fm-wake-lib.sh` own the format contract.

A claim is open while all of these hold:

- Its outcome is `arming`.
- Its owner pid is alive.
- Its recorded identity successfully recomputes and matches that pid.
- It is not stuck.

Stuck means the entry and the watcher beacon are both older than the guard grace, which proves the owner hung mid-arm.
A healthy hours-long foregrounded cycle keeps the beacon beating, and every arming phase with no watcher is bounded in seconds.

The auto-arm also records the Stop payload's `session_id` on line 1 as `claude_session`, which later writes of that generation keep, and a firing from another Claude session does not find that claim open.
Claude delivers a hook's exit-2 rewake to the session that launched the hook, so a claim taken before Claude continued the conversation under a new session id, as a backgrounded session's `--fork-session` resume does, can only wake a conversation that no longer runs, even while its owner still descends from the lock-holding front end.
A claim or a payload with no session id is judged as before, and so is every check the guard itself makes, because it names no session.

Anything else lets the next Stop-owned firing take the next generation and arm.
That covers a finished outcome, a dead or identity-mismatched owner, a stuck owner, an identityless entry, an earlier session's claim, or no entry.
Taking a newer generation is the reclaim, and a steady-state predecessor is never signalled or revoked.

No mutex is held across arming or output.
`state/.claude-autoarm.lock` is the micro-mutex for ledger updates and the [re-emit delivery decision](watcher-continuity.md#who-presents-queued-wakes-between-turns).
A superseded owner goes completely silent.
Ownership is re-verified before every arm invocation, episode-state mutation, ledger write, and continuation.

#### Exit status as the commit point

The irrevocable commit point of a translation is the exit status, because the harness delivers the collected stderr banner only on exit 2.
An owned terminal commit therefore decides the exit:

- Markerless outcomes commit with the ledger write.
- The once-per-episode failure notice commits only when its marker is created after the winning failed write in the same critical section.

A generation whose required marker cannot be created is refused and exits 0 silently even after printing.
Its terminal ledger entry is superseded by a later firing, which retries the notice.

[`watcher-continuity.md`](watcher-continuity.md#who-presents-queued-wakes-between-turns) owns rewake refusal and its best-effort ledger trace.

#### Why the claim boundaries exist

Without those boundaries, two failures occurred:

- A cycle that armed, delivered one rewake, and exited left both Stop participants deferring to its leftover lock indefinitely.
  On 2026-08-14 two tasks were in flight, a beacon was 40 minutes cold, and every turn was blind until an operator intervened.
- A hook that hung mid-arm kept a live pid on the lock, so the watcher was never auto-re-armed again (2026-08-26).

Two bounded residuals are accepted intent, each costing at most one extra continuation turn absorbed by the durable idempotent wake queue:

- An owner that dies between its owned terminal write and its own process exit.
- A hung old-build owner that resumes during the one legacy upgrade window.

A legacy build's lock-holding claim (recognizable by its `autoarm` role file) still defers or reclaims under the legacy abandonment proof.
A live identity-verified stuck legacy owner is retired via TERM before its lock is removed, and an unverified pid is never signalled.
An upgrade mid-session can therefore neither double-arm nor deadlock, and a failed reclaim never adds a block beyond the block budget: once that budget is exhausted, the Stop takes the loud [attended fail-open](#attended-fail-open).

#### Failure progression and block budget

Fresh `failed` and `failed-suppressed` outcomes enter or advance the failure progression instead of acting as unconditional recovery proof.
The auto-arm's close classification and retries are owned by [`watcher-continuity.md`](watcher-continuity.md#claude-arm-failures) for direct arms and [`supervision-host.md`](supervision-host.md#failure-direction) for host closes.

The foreground arm legitimately follows a healthy watcher until its next wake.
The hook therefore catches HUP, TERM, and INT from host timeout or teardown and commits the ordinary durable failed outcome and failure-notice marker before exiting 2 for a recovery turn.
Claude drops that exit 2 when it terminated the hook at the configured timeout itself, so a park that outlives the timeout ends without a rewake (`bin/fm-claude-stop-autoarm.sh` header).

The first fresh `failed` epoch preserves its handoff without consuming a blocked-stop count.
A first fresh `failed-suppressed` epoch has no handoff to preserve, so the Stop it blocks is charged.
Later fresh failed epochs advance the same monotonic progression instead of resetting it.
When none of those proofs appears, the guard re-blocks up to `FM_CLAUDE_TURNEND_BLOCK_BUDGET` times (default 3).
This is the guard's own block budget for the Claude Stop-hook path, not a wall-clock bound or evidence of when Claude Code itself overrides a hook.
[Compatibility limits](#compatibility-limits) names the other harnesses' bound.
In Claude mode, positive watcher recovery allows the stop and clears the block budget, failure notice, and attended alarm together under the existing budget lock; a contended or failed clear leaves that bookkeeping for a later retry and never blocks the supervised stop.
At the recovery checks, an idle verdict allows the stop and clears nothing, because only a live watcher or away daemon ends a failure episode there.
At guard entry, a Stop with no supervision need clears the block budget when no failure notice exists and keeps everything when a notice exists.

The block budget is charged by two rules:

- Each epoch identity is charged at most once per Stop under the budget lock.
- A re-block against an epoch the auto-arm did not advance past the previous re-block is charged as well.

That second rule still bounds an inert auto-arm when a hook never fires or fails before its generation claim and therefore leaves the ledger frozen at its last outcome.
Charging only epoch changes let the count freeze with that ledger, so the remaining inert-hook cases could re-block without limit and make the attended fail-open unreachable.
`budget_account_current_epoch` in `bin/fm-turnend-guard.sh` owns the rule.
A verified live foreign session-lock owner takes the earlier diagnostic safe exit instead and never reaches this budget path.
Whenever both coordination locks are needed, positive auto-arm recovery and the terminal check acquire the auto-arm owner lock before the budget lock.

#### Attended fail-open

On the Claude Stop-hook path, the loud attended fail-open applies when both of these hold:

- The block budget is exhausted.
- A final check finds neither a healthy watcher nor an automatic continuation.

It needs no recorded auto-arm failure or consumed notice, and it applies in away mode too.
Every such Stop allows with the same loud diagnostic, records a `warn` guard event with `cleared_by` `budget-exhausted`, and never restarts the exhausted budget.

The first such Stop of a verified failure episode records the attended alarm.
A verified episode has a failure notice and a `failed` or `failed-suppressed` epoch, outside away mode.
After that alarm, the Stop auto-arm suppresses further exit-2 continuations until positive watcher recovery.
An unverified exhausted budget records no alarm, so the auto-arm still delivers a later wake.
A positively verified healthy watcher or away daemon clears the failure notice, alarm, and block budget for a future independent episode.
A Claude failure notice describes the automatic mechanism as broken and does not direct a routine manual background arm.

### Passive adapters

OpenCode, Pi, and pi-signed expose passive callbacks for this purpose.
Their adapters fail open at the hook boundary to protect the user session.
When the predicate blocks, they schedule one bounded follow-up.
omp is the exception among the Pi-derived harnesses: its `session_stop` hook blocks like Codex's `Stop` hook, so no passive latch is needed and the `stop_hook_active` loop guard applies unchanged.

The generated prompts use the canonical `turn-end-guard` kind after the U+2063 `FIRSTMATE_OP: ` prefix, so Ahoy does not treat them as captain messages.
Each passive adapter owns a loop latch:

- Pi keeps the latch across internal tool turns and clears it only when the generated follow-up settles or delivery fails.
- OpenCode's forced follow-up is supported for persistent TUI sessions and remains fail-open in headless `opencode run`.

### Grok capability selection

Grok makes exactly one typed capability decision from each running Stop payload:

- A boolean `stopHookActive` selects native blocking, including both false on the initial stop and true on the bounded continuation.
- The camel-case field has precedence when both spellings appear.
- When it is absent, a boolean `stop_hook_active` selects the same native path for compatibility.
- When both capability spellings are absent, the adapter preserves one pre-native `grok --resume` fallback guarded by `GROK_TURNEND_GUARD_ACTIVE` and intentionally omits `--permission-mode`.
- Malformed JSON, a selected field with a non-boolean type, missing `jq`, missing hook prerequisites, or an already-active legacy guard allows the stop without starting either continuation path.

The native path returns the shared guard's status and stderr to the same Grok process and never starts `grok --resume`.
Grok's project hook requires the checkout to be trusted with `/hooks-trust` or launch-time `--trust`.
Genuine pre-native builds can run the same tracked hook from an isolated global hook directory.

### Cursor park

Cursor cannot block a turn end at all.
Its blocked-response mapper returns an empty object for the `stop` step, so exit 2 is a silent no-op, verified both statically and live.
`bin/fm-turnend-guard-cursor.sh` therefore never exits 2 and never writes a banner expecting it to be read.
Every path exits 0, and its only channel is at most one `followup_message` on stdout.
Cursor runs that hook synchronously and awaits it, so one script owns both halves of the boundary.

While supervision is needed it PARKS:

1. It runs `bin/fm-watch-arm.sh` as its own tracked child.
2. It holds the boundary open until the watcher closes.
3. It returns an actionable close as one `watcher`-kind follow-up.

It spends no model tokens while parked.
This is the same between-turns shape as Claude's Stop auto-arm, so `fm_supervision_model` classifies Cursor as `autoarm`; the mid-turn pull guard still requires the [shared strict liveness verdict](#pull-warning-verdict-by-supervision-model).

#### Cursor park under a Pi host

The park stands down without arming when `PI_CODING_AGENT=true` and neither `CURSOR_AGENT` nor `CURSOR_INVOKED_AS` is set.
Pi-with-Cursor-provider sessions (pi-cursor-sdk) load project `.cursor/hooks.json` into the Pi process.
A Cursor park there would race Pi's extension-owned `fm_watch_arm_pi` continuity, resurface rearm wakes, and abort in-flight asks.
`fm-spawn`'s cursor launch clears `PI_CODING_AGENT`.
A hand-started cursor-agent may still inherit it.
When either Cursor identity marker is present, the park still runs despite a leaked `PI_CODING_AGENT`.

#### Cursor repair nag and loop bounds

When the park cannot establish a cycle it asks this shared guard with `--cursor` and renders a returned exit 2 as one bounded `turn-end-guard` follow-up.
Those nags are capped by `FM_CURSOR_TURNEND_BLOCK_BUDGET` (default 3) consecutive unproductive nags per session.
A delivered wake resets that budget because it is productive work.

The follow-up loop is bounded TWICE, because either bound alone is insufficient:

- `loop_limit` in `.cursor/hooks.json` is Cursor's own ceiling and the only one that still holds if the adapter is broken or replaced.
  Once `loop_count` reaches it Cursor stops invoking the hook, verified live.
- `FM_CURSOR_TURNEND_LOOP_CEILING` (default 180) bounds the payload's `loop_count` from inside and sits deliberately BELOW the registered `loop_limit`.
  Firstmate's bound therefore bites first and emits one final loud notice instead of supervision going silently dark at Cursor's ceiling.

`loop_count` is Cursor's richer analogue of `stop_hook_active`.
Its behavior was verified live:

- It is 0 on the first stop after a real user message.
- It increases by +1 per follow-up-driven stop.
- The next real user message resets it to 0.

### Captain messages during a Cursor park

A captain message typed while the hook is parked is accepted and runs its turn immediately, and Cursor does NOT terminate the parked hook.
The older park remains the recorded owner until that captain turn ends and the next `stop` hook claims the baton.
An actionable watcher close in that window can therefore still be delivered by the older park as one follow-up.
That delivery is bounded and safe.
Only one park exists before the next `stop` claim, so it is a real wake and never a stale duplicate of another park's wake, while the durable wake queue makes handling idempotent.

Each invocation publishes its sequence in `state/.cursor-park-owner` under the short publication and commit lock `state/.cursor-park-owner.lock`.
The same bounded critical section covers the final owner and away-mode checks, follow-up output, and repair-budget commit.
The next `stop` claim therefore makes an older park that is still running stand down without emitting or changing shared state.
The lock is never held while the arm is sleeping, while the hook is polling, or while output is prepared.

The park revalidates session ownership while polling and again inside the final commit section.
It deliberately does not hold the fleet session lock across output, because an awaited hook must not block home-wide session acquisition.
The remaining microsecond takeover window can produce at most one harmless wake that drains the durable queue.
Without those records an older park still running after the next `stop` could leak one process and one stale duplicate wake.

Cursor's `beforeSubmitPrompt` step fires once on a real captain message and does not fire for hook-driven follow-ups, so invalidating the park baton there would close the pre-claim window exactly.
The step is now registered only for the [dialog mirror](supervision-host.md#the-dialog-mirror); it does not invalidate the park baton.
Baton invalidation and the `preCompact` surface remain deferred.

### Antigravity park

Antigravity runs Stop hooks synchronously.
By default, `bin/fm-turnend-guard-agy.sh` parks the Stop hook on a tracked child (`bin/fm-watch-arm.sh`, or `bin/fm-supervision-host.sh park` on a home that runs the supervision host) under the 28800s hook timeout, following the [Cursor park](#cursor-park).
Captain messages during that park do not behave as they do under Cursor; the [Antigravity supervision protocol](supervision-protocols/agy.md) owns that behavior.
`fm_supervision_model` classifies agy as `autoarm`.
When a home opts in with `config/agy-async` (see [`docs/configuration.md`](configuration.md#harness-restrictions-and-credentials)), `bin/fm-turnend-guard-agy.sh` returns promptly by handing watcher ownership to `bin/fm-agy-rewake.sh`, which delivers actionable wakes back into the same conversation through Antigravity's local agent API.
Because only tool commands receive the API credentials, channel registration requires one tool command in the lock-owning conversation, stored under `state/` with mode 0600.
Arm-failure notices share the park's bounded repair budget across rewaker restarts, and a successful handoff to the rewaker does not reset it; a verified healthy watcher does, including one verified while the arm is still running.
`bin/fm-watch-arm.sh` verifies a healthy watcher and resets the budget in one locked step, and does not report that watcher as healthy when the step fails.
Resets that observe live state evaluate it while holding the budget lock that charges use.
A reset driven by buffered arm output (a `watcher: started` or `watcher: attached` line reporting a healthy beacon, never a `stale beacon` attachment, or an actionable close) applies only when no charge landed since that arm launched.
The rewaker gives up `state/.agy-rewake.pid` before each send attempt so the handling turn's Stop hook starts the next cycle immediately on success.
Failed or timed-out sends retry with bounded backoff while keeping the wake durable in `state/.wake-queue`; if retries are exhausted while the session is still owned, the rewaker queues a durable `agy-rewake-delivery` check wake, records a one-shot notice for the next Stop hook, and clears the channel and ask marker so the next turn end re-prompts registration with the failure visible.
In a home that runs the supervision host, the detached host has no agy process ancestry, so the rewaker hands it the lock owner pid and identity the Stop hook verified plus the per-registration secret from that 0600 channel file; `fm_session_lock_agy_delegate` in `bin/fm-session-lock-lib.sh` owns that check and grants nothing without `config/agy-async` or for the discoverable pid and identity alone.
The Stop hook's header owns its lock checks, turn bounds, and synchronous park behavior.
See the [Antigravity supervision protocol](supervision-protocols/agy.md) for handling the next turn.

### Adapter failures in the pull guard

If a passive adapter cannot invoke its SDK, or the Grok legacy fallback cannot find `grok` or a session id, the next pull-based `fm-guard.sh` call reports the problem.
That warning uses `bin/fm-supervision-instructions.sh --repair-line`, so it always points to the active harness protocol rather than embedding another repair command.

## Compatibility limits

- Child crewmate and scout worktrees are outside scope.
- A valid secondmate home is in scope.
  An idle secondmate endpoint with no Relay poll remains healthy because it has no supervision need.
- The blocking and bounded-follow-up mechanisms are limited to the primary integrations listed above.
- The three-per-episode [block budget](#failure-progression-and-block-budget) covers the Claude Stop-hook path only.
  The other harnesses keep their loop suppression of one forced continuation per turn and have no per-episode budget, and the Cursor park adds its separate [nag cap](#cursor-repair-nag-and-loop-bounds).
- OpenCode headless mode and untrusted Grok project hooks remain fail-open at the host boundary.
- Cursor's `stop` step does not fire in headless `cursor-agent -p`, the same class of limit as OpenCode headless; firstmate primaries run interactive.
- A Cursor primary must be launched with `--trust`, or its project hooks never load and the whole integration is inert.
- Cursor's `preCompact` step is deliberately unregistered.
  Its response can return only `user_message` and it is absent from Cursor's `additional_context` step set, so a post-compaction re-emit needs its own design and is deferred to a follow-up ([`sessionstart-nudge.md`](sessionstart-nudge.md) owns that uncovered surface).
- Kimi Code CLI 0.29.1 exposes only global `[[hooks]]` configuration in `~/.kimi-code/config.toml`, including a `Stop` event with snake_case payload fields `hook_event_name`, `session_id`, `cwd`, and `stop_hook_active`.
- Kimi has no project-level hook configuration and remains outside the primary guard integrations above.
- Captain-approved Kimi crew wake support uses `bin/fm-kimi-turnend-hook.sh` to edit only one marker-delimited Firstmate region in that global config and install a silent always-zero hook.
- The hook remains inert unless the payload `cwd` contains a per-task token pointer that resolves through Firstmate's private registry to one `state/<id>.turn-ended` marker.
- Installation refuses before writing unless `python3` with `tomllib` and `jq` are available.
- If `jq` is removed after installation, the hook remains silent and exits 0, turn-end wakes stop, and Kimi crews fall back to idle detection.
- Unreadable hook input remains fail-open.
- No harness adapter uses a shell ampersand to manufacture supervision.

## Regression coverage

`tests/fm-turnend-guard.test.sh` covers:

- The predicate.
- Main and secondmate primary scope.
- Child-worktree exclusion.
- `FM_HOME` and `FM_STATE_OVERRIDE` precedence.
- The live-lock and fresh-beacon guard predicate.
- The cooperative `--claude` open-generation claim wait.
- Monotonic failed-epoch progression.
- Bounded attended fail-open on the Claude Stop-hook path.
- The attended alarm limited to a verified failure episode, including the away-mode exclusion.
- An idle verdict at the wait-loop and terminal recovery checks leaving the failure episode open.
- A `warn` guard event on each Stop past the block budget.
- The same bound against a ledger frozen by an inert auto-arm with and without a verified failure episode.
- Post-alarm continuation suppression.
- Positive recovery reset.
- Generation and legacy claim cases that must block or clear instead of allowing a blind stop.
- Away-mode daemon ownership between watcher cycles and over a watcher lock left behind by an exited watcher, plus its dead, pid-reused, absent, stale-beacon, and away-mode-off negatives.
- The away-mode beacon's poll-derived grace widening for a live daemon still mid-cycle and its bound against a dead daemon, a beacon older than that wider grace, and a daemon lock with away mode off.
- Pi logical-run latching.
- Missing-`jq` behavior.
- All five primary registrations.
- Tracked Claude shell and JavaScript hook execution in primary and task checkouts, including modern and legacy Grok exclusion, also under a Stop payload larger than the stdin pipe buffer.
- Helper-tool exclusion and both authoritative Bash protections.
- Grok native and legacy selection.
- Typed field precedence.
- Malformed input.
- Exactly-one-path safety.

`tests/fm-turnend-foreign-owner-arm-fix.test.sh` runs the extracted isolated executable reproduction against real auto-arm and turn-end guard scripts.
It proves that a live foreign owner still prevents arming while repeated non-owner Stops receive a diagnostic and exit safely.

`tests/fm-guard-stale-banner.test.sh` covers the pull-guard predicate for each supervision model:

- Persistent, auto-arm, and extension primaries warning and turn-end guard agreeing on healthy, hand-off, missing-lock, stale-beacon, wrong-identity, and away-daemon cases.
- Fresh leftover beacons, X-mode polling, auto-arm rewake ledgers, open claims, and extension hand-offs without a live watcher, each still alarming.
- Legacy auto-arm and extension signals never replacing a live watcher, held-lock failures, the queued-wake warning, and Pi and pi-signed harness routing to the same strict verdict.

It also covers true-reason banner wording and reason-keyed episode dedup surviving a beacon mtime change.

`tests/fm-supervision-liveness.test.sh` covers the one verdict across every reader:

- The away daemon between watcher cycles accepted by both guards, inbox readiness, and the watchdog, and each of them alarming for a dead daemon, a stale beacon, and away mode off.
- A long-poll holder (`FM_POLL=300`, beacon 330 seconds old) accepted by both guards and inbox readiness, attached to by the arm, and reported running by the watcher, with a dead holder, a beacon past its grace, and the 300-second floor still alarming.
- A new owner added as one table row.

`tests/fm-cursor-primary.test.sh` covers the Cursor park end to end over real processes with no harness installed:

- Each tracked Claude-shaped entrypoint standing down on a Cursor payload.
- Both follow-up sources.
- The bounded repair nag and its reset.
- The nested loop bounds.
- Supersession.
- Away-mode and lock-ownership inertness.
- Pi-host stand-down without Cursor identity and continued parking when `PI_CODING_AGENT` leaks alongside `CURSOR_AGENT` or `CURSOR_INVOKED_AS`.
- Child-worktree exclusion.
- That the adapter never exits 2.

`tests/fm-kimi-harness.test.sh` covers the separate Kimi crew hook's format preservation, idempotence, refusal cases, token guard, spawn registration, and teardown cleanup.
`tests/fm-supervision-instructions.test.sh` covers recovery-line ownership and pi-signed's identity-preserving reuse of Pi's protocol.
`tests/fm-omp-harness-extensions.test.sh` covers the omp extension pair over a fake omp API (forced continuation on exit 2, the `stop_hook_active` bound, the seatbelt block, the ownership proof).

The opt-in live tests are:

- `FM_CURSOR_PRIMARY_LIVE_E2E=1 tests/fm-cursor-primary-live-e2e.test.sh` is the opt-in guard that proves the Cursor park behavior covered by `tests/fm-cursor-primary.test.sh` against the installed cursor-agent and fails naming the harness and version.
- `FM_PI_LIVE_E2E=1 tests/fm-pi-primary-live-e2e.test.sh` is the opt-in isolated Pi path.
- `FM_OMP_LIVE_E2E=1 tests/fm-omp-primary-live-e2e.test.sh` is the opt-in isolated omp path.

[`verification/supervision.md`](verification/supervision.md#turn-end-guard) records the active cross-harness empirical evidence, including the current Claude `asyncRewake` revalidation.
