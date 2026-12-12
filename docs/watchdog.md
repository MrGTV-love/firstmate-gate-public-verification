# Out-of-session watchdog

The watchdog is a macOS launchd user agent that checks one Firstmate home's supervision from outside the session.
It exists for the failure where the session's own supervision dies with the session.
The watcher and the Claude Stop-hook arm both stop, no rewake ever reaches the idle session, and nothing inside the session can notice.
The installed agent survives Firstmate session death and runs again after the user logs in following a reboot.

The watchdog adds no second supervisor.
It reads the home's existing evidence, optionally runs an operator-owned resume command, and alarms through the existing [wedge alarm](wedge-alarm.md) channels when supervision remains down.

## Components

| Component | Owner |
| --- | --- |
| The check, its verdicts, recovery order, and tunables | `bin/fm-watchdog-check.sh` header |
| Installing, inspecting, and removing the agent | `bin/fm-watchdog-install.sh` header |
| The agent definition | [`examples/fm-watchdog.plist`](examples/fm-watchdog.plist) |
| Alert channels | [`wedge-alarm.md`](wedge-alarm.md) |

## What one check does

Each run reads `state/.last-watcher-beat`, the session lock, and the Claude auto-arm ledger `state/.claude-autoarm-epoch` through the helpers in `bin/fm-wake-lib.sh`.
It reaches one verdict: `idle`, `healthy`, `session-missing`, `dead-arm-owner`, or `stale-watcher`.
A launchd job runs outside every harness, so the check derives the supervision model from the ledger: a Claude primary when the ledger exists, a persistent watcher otherwise.
`FM_SUPERVISION_MODEL` pins the model when that guess is wrong.
Pi and omp homes use the extension model and are not covered by the derivation.

The ordinary stale threshold defaults to 900 seconds (`FM_WATCHDOG_STALE_SECS`).
Without a verified live watcher, the shared supervision verdict must also accept the home under its own grace (`FM_GUARD_GRACE`, else the grace derived from `FM_POLL`), which this threshold never widens.
For a live identity-matched watcher, this is a no-progress interval, not permission to stop it merely because its beacon is old.
The check preserves a first or uncertain observation and any watcher whose process-tree CPU or beacon advances; automatic stopping requires repeated valid observations with neither form of progress, with the evidence and identity recorded in the log.
The arm rechecks the same identity and progress evidence before signalling so a replacement or resumed watcher is retained.
When no verified live watcher exists, or the verified watcher has proven no progress, a live session with a rewake ledger bound to its session lock and current recovery generation has a separate fixed limit of 3600 seconds for a legitimate handling turn.
The bound ledger must be at least as new as the beacon and have no exhausted-failure marker.
At or beyond that limit, the watchdog reports `stale-watcher` even when `FM_WATCHDOG_STALE_SECS` is larger.

## Memory probe

Before its verdict, each check runs the root home's [host memory probe](configuration.md#host-memory-admission) when it is due.
The watcher and the watchdog share the probe's one deadline, so readings, memory alarms and evidence-capture reports continue while no session or watcher runs, and the probe never runs more often than the watcher's check cadence.
The probe's result never changes the verdict.
A memory wake it queues is an unread wake, which needs a session, so the same check then reads `session-missing` and runs the resume command, and the [wedge alarm](wedge-alarm.md) fires if the session does not come back.
A secondmate home's probe does nothing.

## Recovery

The singleton records its PID and process start identity before publishing the lock.
A live PID suppresses another check only when `fm_pid_identity` matches the recorded identity; missing or mismatched identity is stale and reclaimed without signalling that PID.

The `bin/fm-watchdog-check.sh` header owns recovery ordering, retry timing, alarm escalation, and episode clearing.

### The resume command

This repository has no supported route that relaunches a dead main session, so the captain's own launch command is that route.
`config/watchdog-resume` is local and gitignored.
Its first non-empty, non-comment line is run through `sh -c` with `FM_HOME` and `FM_ROOT` identifying the home and checkout, and `FM_WATCHDOG_REASON` set to the verdict.
The command must be safe to run when the session is already alive and busy, and must do nothing then.
It must start the session the way the captain starts it and let that session's own start-up reconcile durable state.
An absent file makes the resume step a logged no-op, so the check can then only stop a hung watcher and alarm.

## Install and remove

Installing is the captain's decision, and nothing in this repository installs the agent.

```sh
bin/fm-watchdog-install.sh install --print   # render the plist, change nothing
bin/fm-watchdog-install.sh install           # write and load the agent
bin/fm-watchdog-install.sh status
bin/fm-watchdog-install.sh uninstall
```

The `bin/fm-watchdog-install.sh` header owns agent identity, scheduling, and path resolution.
The agent logs to `state/.watchdog.launchd.log`.
The check itself logs to `state/.watchdog.log`, and an open episode is recorded in `state/.watchdog-episode`.
The installer bakes the `PATH` of the shell that runs it into the agent, because launchd starts agents with a minimal one.
The rendered plist carries `FM_HOME`, `PATH` and, when set in the installing shell, `FM_CHECK_INTERVAL`, which paces the watchdog's memory probe; a home whose watcher uses a non-default `FM_CHECK_INTERVAL` must install from a shell with the same value or add it to the installed job.
A home that sets `FM_POLL` above 240 or overrides `FM_GUARD_GRACE` must add the same value to the installed job's `EnvironmentVariables`.
Otherwise the watchdog judges the beacon with the 300-second default grace.

## Limits

- The check cannot tell a long handling turn from a lapse beyond the stale threshold.
- It reads the session lock's holder, so a live process that holds the lock without being the session reads as a live session.
- It does not cover Pi or omp extension supervision, secondmate homes' own supervision, or the away-mode daemon's injection path.
- The root cause of any particular death is out of scope here.

`tests/fm-watchdog-check.test.sh` covers the fresh, idle, stale-watcher, dead-arm-owner, and missing-session verdicts, the home-scoped stop, the retry interval, the failed-recovery and no-op attempt wording, the alarm threshold, title, and rate limit, the due memory probe and its bound, and the installer, all against temporary homes.
`tests/fm-work-progress.test.sh` proves that an old beacon cannot stop a productive watcher, while a genuinely inactive holder is stopped with its evidence logged and a superseded stop proof cannot signal a replacement.
