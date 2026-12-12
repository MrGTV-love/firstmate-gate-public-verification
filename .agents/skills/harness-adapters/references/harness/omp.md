# omp (Oh My Pi)

The minimum supported `omp` version lives in [`bin/fm-tools.tsv`](../../../bin/fm-tools.tsv): session-proof restoration requires [`AgentSession.waitForSessionTransition()` introduced in v18.1.20](https://github.com/can1357/oh-my-pi/blob/v18.1.20/packages/coding-agent/src/session/agent-session.ts#L4368) (tag commit `1bd60c6fbd`), absent in v18.1.19 and v18.1.11.
Historical worker and runtime evidence is owned by [runtime verification](../../../docs/verification/runtime-backends.md#oh-my-pi-omp); [supervision verification](../../../docs/verification/supervision.md#omp-oh-my-pi-native-delivery-2026-09-05) owns the primary evidence.
omp is a Pi fork, so `references/harness/pi.md` is the nearest relative; every difference from Pi is stated here.
Cross-harness provider and credential identity is owned by `references/common/model-and-effort.md`.

## Operating facts

| Fact | Value |
|---|---|
| Binary | `omp`, a single Bun-compiled executable resolved from `PATH` by `../../../bin/fm-spawn.sh`; a missing binary or unsupported version refuses every worker, scout, local secondmate, and relaunch before launch; `../../../bin/fm-control.sh` checks the replacement before stopping the current agent; upgrade with `omp update`. |
| Launch | [`fm-spawn.sh --help`](../../../bin/fm-spawn.sh) owns launch flags, session posture, worker memory scope, and secondmate extension loading. |
| Busy state | `../../../bin/fm-busy-lib.sh` source `omp-ext`: the per-task extension marks busy at `agent_start`, and idle at `agent_end` only when `willContinue` is not true; `ctx.isIdle()` is deliberately not consulted because it reads false at a natural TUI `agent_end` (`session_stop` is awaited before settle). Secondmates load the parent-task busy adapter without worker guard or memory overrides. |
| Exit command | `/quit` (`/exit` and `/q` are aliases). |
| Interrupt | Single Escape, no clear key; queued follow-ups can return to the composer (see [restored-wake recovery](../../../docs/watcher-continuity.md#omp-restored-wake-recovery)). |
| Skill invocation | No separate verified form beyond normal command behavior; use natural language when the exact command is uncertain. |
| Model flag | `--model <provider>/<id>`; omp also accepts fuzzy patterns. Firstmate selection follows the [fleet model-index contract](../../../docs/configuration.md#fleet-model-index-configmodel-indexjson), and native non-entry validation is owned by [`fm-spawn.sh --help`](../../../bin/fm-spawn.sh). |
| Effort flag | `--thinking <off\|minimal\|low\|medium\|high\|xhigh\|max\|auto>`, a superset of the shared vocabulary, so every level including `max` maps straight across. |
| Model discovery | `omp models [--json]` lists built-in and auto-discovered providers only; extension-registered providers such as `claude-bridge` never appear. `omp usage` shows provider windows; `quota-axi` covers the `claude` provider when the bridge is in use. |
| Marker | None of omp's own (verified: `PI_CODING_AGENT` absent from the binary, no `PI_CODING_AGENT_DIR` or `OMP_PROFILE` in the default profile). `FM_OMP_HARNESS=omp` is Firstmate's launch marker; ancestry matches the exact process name `omp` or bun running the package's `omp` launcher. |
| Composer | [`fm-spawn.sh --help`](../../../bin/fm-spawn.sh) owns the composer posture pin; `../../../bin/fm-composer-lib.sh` owns rendered delivery-busy signals and composer shapes, including compact-box and default-band native-resume recognition and literal-draft containment (default-band consumer regressions in [`tests/fm-composer-native-band.test.sh`](../../../tests/fm-composer-native-band.test.sh)), with box-shape and overlay live-reload evidence in [omp box composer through Herdr](../../../docs/verification/runtime-backends.md#2026-10-06-omp-box-composer-through-herdr) and working-composer evidence in [omp injected text through Herdr](../../../docs/verification/runtime-backends.md#2026-10-06-omp-injected-text-through-herdr). |
| Autonomy | Approval and unattended-session posture are owned by [`fm-spawn.sh --help`](../../../bin/fm-spawn.sh). |
| Trust | No project-trust gate at all; a fresh profile shows a provider-login wizard instead, suppressed by `OMP_SKIP_SETUP=1`. |
| Resume | `-c/--continue` and `-r/--resume` exist; the [native-restoration inspection contract](../../../docs/agent-control.md#inspecting-a-bare-native-restore) owns Firstmate's refusal boundary. |

That effort row belongs to the interactive flag: a program that applies omp's thinking through its own ACP session accepts only the levels that program advertises, so take its accepted set from that program instead of copying this list ([accepted-set rule](references/common/model-and-effort.md)).
Keep the instructions as one positional argument; a second positional never surfaced as a submitted message.
The openai-codex models reach an extension-registered tool through omp's `xd://` virtual-file bridge: the model reads `xd://fm_watch_arm_omp` for the description and writes `xd://fm_watch_arm_omp` to invoke it, so a transcript or rpc stream shows a `write` to that path rather than a direct `fm_watch_arm_omp` call; both are the same invocation (verified 18.1.11).
omp cold start is roughly twenty seconds to the first agent turn, paid once per worker.

## Detection

`../../../bin/fm-harness.sh` tests `FM_OMP_HARNESS=omp` before `CLAUDECODE`, like Cursor's markers, and its ancestry walk matches the anchored identity from `../../../bin/fm-omp-process-lib.sh` (the exact process name `omp`, or `bun` whose next argument is a script named exactly `omp`) above the interpreter fallback.
The omp template in `../../../bin/fm-spawn.sh` clears every foreign marker at its own launch boundary, and `FM_OMP_HARNESS=omp` counts only under a real `omp` ancestor, so the marker inherited by any other launch is inert: an omp secondmate's workers keep their own identity and an inherited `CLAUDECODE` cannot outrank a worker that omp launched.
`../../../bin/fm-session-lock-lib.sh` uses the same `fm_omp_process_matches` identity for session-lock ownership, while `../../../bin/backends/tmux.sh` classifies only the exact name `omp` as `agent` for liveness.
omp's daemon workers (`omp __omp_worker_daemon_broker`, `omp __omp_worker_mnemopi_embed`, ...) carry the same name but are never a session: the lock library rejects them and stops its ancestry walk at one (verified 18.8.0-18.8.4).
The broker hosts the bash tool's `name`d calls and is shared by every omp in one project directory, so its parent is whichever omp started it; run `../../../bin/fm-session-start.sh` and other lock-taking scripts as ordinary bash calls without `name`.
The optional claude-bridge extension runs a nested executable literally named `claude` as a sibling of tool execution, never an ancestor of it, so omp's own tool calls detect as omp; that subtree is never walked by a Firstmate script.

## Launch posture

[`fm-spawn.sh --help`](../../../bin/fm-spawn.sh) owns session posture, worker-only memory scope, and the invariant that the captain's own configuration is never written.
OMP 18.6.1 natively rotates pooled credentials on `usage_limit_reached`; native rotation also applies to review processes launched with extensions disabled.
Workers enable usage-aware selection without a generic percentage reserve or reset wait, and a later per-task overlay, `state/<id>.omp-fallback.yml`, supplies only the selected rule's exact model-and-effort fallback chain.
Inspect pooled headroom through `bin/fm-dispatch-capacity.sh`, not quota-axi's single Codex account; the schema and supported cross-harness stand-ins belong to `docs/configuration.md`, while [dsh routing](references/harness/dsh.md#routing) owns the replacement of omp for DeepSeek.

## Extension loading

omp auto-discovers `<cwd>/.omp/extensions/*.ts` (top level only, cwd only, no ancestor walk, no trust dialog) and the active profile's `agent/extensions/`; `.pi/extensions/` is not a discovery root.
A file that is both auto-discovered and named with `-e` loads twice, so the per-task busy extension lives in `state/` and is the only `-e` a secondmate launch names.
The primary extensions stay auto-discovered and are not named again.
A ship or scout worker in a task copy of this repository also auto-discovers them, so both skip their home work when `FM_TASK_ID` is set (`../../../.omp/extensions/lib/fm-task-worker.ts`): the copy never receives `state/.omp-live-model`, the two `-extension-loaded` markers, or `state/extensions/omp-primary-watch`, and the worker gets no home session-start digest.
The worker keeps the watcher-arm seatbelt active, while the `session_stop` turn-end guard stands down on `FM_TASK_ID`.
`bin/fm-spawn.sh` exports `FM_TASK_ID` into every ship and scout pane and never into a primary or secondmate home.
There is no `agent_settled` event; `agent_end` plus `willContinue` replaces it.

## Primary integration

The omp primary follows the Pi extension-owned watcher model through `../../../docs/supervision-protocols/omp.md`: `.omp/extensions/fm-primary-omp-watch.ts` arms `bin/fm-watch-arm.sh --restart` through the `fm_watch_arm_omp` tool and owns every successor, and `.omp/extensions/fm-primary-turnend-guard.ts` answers omp's blocking `session_stop` hook by forcing one continuation when `../../../bin/fm-turnend-guard.sh` returns 2, bounded per turn by omp's `stop_hook_active` flag.
The same file ports the `tool_call` watcher-arm seatbelt and delivers the session-start digest through `before_agent_start` on the Run tier; omp's `session_start` carries no reason, so the source is derived (first start `startup` or `resume` from the launch line, later in-process starts `clear`, `session_compact` as `compact`).
omp has no asynchronous Stop-hook equivalent, so the Claude auto-arm model does not apply; `fm_supervision_model` classifies omp as `extension`, and `fm_omp_extension_owns_supervision` in `../../../bin/fm-wake-lib.sh` is the ownership proof that tolerates the extension's own watcher hand-off.
The Pi supervision branch does not run on omp; without the supervision host every actionable wake is delivered to main, and in a home with `config/supervision-host` and no `config/supervision-host-off` the watch extension spawns the host instead of the arm, with Claude's print mode as its headless engine ([`supervision-host.md`](../../../docs/supervision-host.md)).
Launch a primary with plain `omp` inside the home (`FM_OMP_HARNESS=omp omp` when starting from a Claude pane); `../../../bin/fm-session-start.sh` prints `OMP_WATCH_EXTENSION: not loaded` when the running session has not loaded both tracked supervision extensions.
[Watcher continuity](../../../docs/watcher-continuity.md#omp-idle-wake-delivery) owns idle wake delivery, restored-wake recovery, stranded wake text, editor normalization, draft preservation, and known limits.
`FM_OMP_LIVE_E2E=1 ../../../tests/fm-omp-primary-live-e2e.test.sh` is the opt-in live guard; `../../../tests/fm-omp-harness.test.sh`, `../../../tests/fm-omp-harness-watch.test.sh`, and `../../../tests/fm-omp-harness-extensions.test.sh` are the portable regression.
A secondmate registered with `remote=1` in `data/secondmates.md`, spawned through the ordinary `../../../bin/fm-spawn.sh <id> <home> --secondmate` path, accepts omp, as do `../../../bin/fm-remote-secondmate-control.sh launch` and `relaunch`; there is no `--remote` flag.
The host-local launch carries the model and effort exactly as a local omp launch does, and `../../../bin/fm-remote-doctor.sh` counts `omp` toward its at-least-one harness requirement.
[`tests/fm-spawn-compact-adviser-disable-remote.test.sh`](../../../tests/fm-spawn-compact-adviser-disable-remote.test.sh) is the regression for the remote route.
