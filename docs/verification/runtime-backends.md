# Runtime backend verification

Audience: maintainer verification.

This record contains reusable version-scoped evidence for active runtime guarantees.
The backend guides own current setup, safety boundaries, and limitations.
Exact task chronology, branch names, temporary homes, local paths, process ids, thread ids, and delivery transcripts remain in private reports or PR evidence.

## Claude launch HERDR_ENV suppression

Portable verification on 2026-10-28 executed the real `fm-spawn.sh` staged launch through the TeamClaude wrapper with model-free recording binaries:

```sh
bin/fm-proc-budget.sh -- env FM_TEST_ONLY=test_claude_staged_native_hook_suppression bash tests/fm-spawn-herdr-launch-shell.test.sh
```

The command exited 0 with:

```text
ok - staged normal Claude suppresses native marker only in managed child; proxy, incarnation and Herdr routing survive
ok - staged raw Claude suppresses native marker only in managed child; proxy, incarnation and Herdr routing survive
ok - staged secondmate Claude suppresses native marker only in managed child; proxy, incarnation and Herdr routing survive
```

The fixture records each launched child's environment and exercises backend and supervisor discovery without explicit backend configuration in that child.
It verifies that `HERDR_ENV` is absent while the managed proxy, pane identity, recorded launch generation and Herdr runtime selection survive, and that the parent shell and a subsequent unrelated worker retain their native environment.
The portable fixture selects the Linux launch path and supplies a fake process reader for its isolated project locks; it does not exercise nested macOS Seatbelt.
With only fm-spawn's suppression disabled as a counterfactual, the same regression exited 1 with `not ok - normal: native marker reached Claude`; the wrapper does not mask a missing spawn boundary.
These portable results establish the child environment boundary, not installed Claude/Herdr lifecycle behavior.
Already-restored Claude workers are not yet covered; no ownership or registration-release path is established by these tests.
The [Herdr restart guide](../herdr-backend.md#ownership-after-native-restoration) owns the prevention boundary and its limits.

## macOS worker write confinement

Verified on 2026-10-29 on macOS 27 arm64.
The configuration owner is [Worker OS write confinement](../configuration.md#worker-os-write-confinement).
Refresh with these model-free executable entry points:

```sh
bash tests/fm-write-confinement.test.sh
bash tests/fm-spawn-worktree-settle.test.sh
```

The direct fixture builds both the omp and the Claude profile over a synthetic HOME, home, project, gate store and foreign assets, then runs a plain Python process once unconfined as a control and once under each profile.
Every confined check was true for both profiles:

- cases a-e, with B3's glob deletion against another task's directory in the shared `/private/tmp/claude-<uid>` root and B15's aged sweep against another task's `~/tmp` entry;
- the task's own custody archives `archive/<task>-submitted-<8 hex>` and `archive/<task>-pipeline-<8 hex>` created with `git branch` (a second create refused), moved with `git update-ref` with a reflog, and deleted with `git branch -D`, after the empty `refs/heads/archive` and `logs/refs/heads/archive` folders were removed between the profile build and the confined run;
- a project branch named `archive` left the profile build working and the branch in place, and with no archive grant the confined create of the task's own archive was refused after that branch was deleted;
- own Git commit, inbox handling, the real busy writer, native session proof and task audit;
- a push to the task's own gate through the no-mistakes `pre-receive` and `post-receive` hooks, with `push -u`, all run with another task's branch, this task's own archive, the shared stash and a remote-tracking ref of a branch the gate no longer has packed;
- under the launch's `fetch.prune=false` entry and a repository `fetch.prune=true`, `git fetch` exited 0 and kept that packed remote-tracking ref; `git stash push`, `drop` and `pop` exited 0, the pop applying the last, packed entry;
- `git fetch --prune` of that packed remote-tracking ref and `git branch -d` of the task's own packed archive exited 1, and the pop of the last packed stash entry exited 0; each printed `unable to create file <common>/packed-refs.new: Operation not permitted` and left `packed-refs` unchanged;
- after that pop `git stash list` was empty, but the packed `refs/stash` still named the popped stash commit;
- a duration record appended through `bin/fm-duration.py`, and its process table, inactivity stop, stale slot holder and zombie process-group completion check read through `bin/fm-proc-info.py` while `ps` is refused, a procevent board registered, polled once by its runner and retired through `bin/fm-procevent.sh`, a process budget through `bin/fm-proc-budget.sh`, a session-lock ancestry walk, a fleet-ledger append through `bin/fm-fleet-ledger.sh`, and a tool-cache write under HOME;
- one refused write per protected asset class: project and home primary checkouts, the primary index, nested and pool worktrees of other tasks, other task state, data and temp roots, the shared legacy audit, Main-owned `meta`, `control-relaunch` and `git-hooks` records, `config/`, `.env`, another branch, another task's archive branch, archive names of task ids that contain or extend this one, archive names outside the two documented shapes, the primary `HEAD`, another Firstmate home and another project's gate, including a push to that gate;
- refused writes to every Claude and omp file that loads code or instructions, `~/.codex` and `~/.dsh`, while the running harness's measured runtime state stayed writable;
- refused renames of another task's data directory, a worktree's parent folder, the gate store, `state/`, the shared Git `refs/` and `worktrees/` folders, the shared `packed-refs` file and another session's Claude temp directory;
- each of these aliases made before the profile build made the builder exit 1 for both profiles, naming the path with `(2 links)` or its symbolic link target and publishing no profile: a hard link to `packed-refs` in the worktree, in a task-owned `~/tmp` entry and in the task's data folder, a hard link to another task's loose branch ref in the worktree, a hard link to `HEAD` in a task-owned `~/tmp` entry, a hard link to another worktree's `HEAD`, `index` and `commondir` in the worktree, another task's loose branch ref replaced by a symbolic link to a file in the worktree, and a folder under `refs/heads` that is a symbolic link to a folder in a task-owned `~/tmp` entry; the build with no alias, and with `HEAD` as a symbolic link to `refs/heads/main`, still worked; confined creation of a new link to `packed-refs`, into the worktree and into a task-owned `~/tmp` entry, was refused;
- another task's branch that exists only in `packed-refs` kept its commit when a write replaced the file in place, when `packed-refs.lock` was renamed onto it, when `packed-refs.new` was created, when `git pack-refs --all` tried to rewrite it, and when `git update-ref -d` of it was refused earlier at its loose `refs/heads/<branch>.lock`; `git update-ref -d` of the packed remote-tracking ref failed with `unable to create file <common>/packed-refs.new: Operation not permitted` and kept the ref; a write of the shared `commondir` file naming a folder with a forged branch was refused; with the shared `config` switched to `extensions.refStorage=reftable`, copying a forged `reftable` folder into the shared Git directory was refused, the primary checkout resolved no forged ref, and it resolved the real commit again once that config was restored; this proof covers only that default-location switch, and the `extensions.refStorage=files://<path>` or `reftable:///<path>` route stays open, so a config write alone can still make the primary checkout resolve a forged ref; a `git replace` ref was refused, while the shared `info/grafts` and `shallow` files stay writable and can still change the history the primary checkout sees; and a repository with reftable ref storage was refused by the profile builder before any profile was written;
- a `~/tmp` entry of a task whose id extends this task's id stays protected, while this task's own entry stays writable when another task's id is part of its id.

The unconfined control produced `false` for a, b, c, both foreign-status rewrites, the foreign-audit denial, the symlink escape and every refused check, while the positive operations remained successful.
The gate hooks are the installed no-mistakes hooks with `NM_BIN` pointed at a model-free stand-in for the daemon client, so no real daemon run starts.
The probes invoke the real `createGuardService.record` and `createTaskSessionProof` writers, including native proof publication and shutdown invalidation; no audit or session writer is mocked.
The task audit succeeds without changing seeded shared legacy history, while another task's audit append fails with `AuditUnavailableError`.
`bash tests/fm-jev-guard-audit.test.sh` passed 24 offline cases, including shared-plus-task history merging, homes with no shared log and explicit failure on corrupt history.
The settle case runs the launch `fm-spawn.sh` delivers for omp and Claude with a stand-in harness: the primary-checkout write is refused, the own status append succeeds, `TMPDIR` is the task temp root, `FM_WRITE_CONFINEMENT` is `seatbelt-v1` and `git config fetch.prune` reads `false`.
No checked-in test starts a real harness session.
One-time measurements on 2026-10-24 ran real sessions of Claude Code 2.1.310 (`haiku` through the TeamClaude launcher) and omp (`openai-codex/gpt-6-luna`) under the generated profiles; the task's private record is `data/fm-jev-guard-t5-os-write-confinement/n2-measurement.md` in the owning home, beside the exact profiles and raw session outputs.
omp's shell, read and edit tools completed with `agent/settings.json` and `agent/memories/` protected.
A first Claude session without a fixed session id completed Bash, Read and Edit, but every `SessionStart` hook failed with `EPERM` creating `session-env/<session-id>`.
A second Claude session launched with `--session-id` under the session-scoped profile ran all four `SessionStart` hooks successfully and completed Bash, Read and Edit, with `shell-snapshots/` and every other session's entries protected.
Its transcript and temp directories used the builder's derived slug.
Neither Claude session had a to-do tool in print mode or wrote `todos/`, so `todos/` carries no grant.
A third Claude session ran interactively, as `fm-spawn.sh` launches workers, under a profile that also granted its own `tasks/<session-id>/` and kept `sessions/` protected: all four `SessionStart` hooks finished with status 0 and Bash, Read and Edit completed, with Edit writing its own `file-history/<session-id>/`.
TaskCreate was not available in that session, so `tasks/<session-id>/` was not exercised by a real session; its model-free write is proven by `tests/fm-write-confinement.test.sh`.
Claude's debug log showed the `sessions/` registry write refused without failing any tool, prompt history unsaved because that profile did not grant `history.jsonl.lock` (the profile now grants the lock directory; no real session has exercised it, and its model-free write is proven by `tests/fm-write-confinement.test.sh`), and `ps` refused because macOS runs no setuid program inside a sandbox; the Firstmate tools the [configuration owner](../configuration.md#worker-os-write-confinement) names read process facts through `bin/fm-proc-info.py` instead, and the direct fixture proves a process budget, a procevent poll and a session-lock ancestry walk under each profile.
All three sessions ran under profiles that still let the worker write `.claude.json`; the shipped profile now denies `.claude.json` in both layouts, and under that denial only a model-free Claude Code protocol initialization and local `/status` command ran (decision 022), so `SessionStart` hooks, Bash, Read and Edit are not measured under the shipped profile.
The unified log recorded no Seatbelt denial even for a deliberate refused write, so denials were read from tool results, hook output and error strings; a denial a harness swallows silently would not be seen.
Linux enforcement is deliberately not enabled and was not graded as a passing confinement case.

## Pool-only cleanup critical sections

Verified on 2026-10-14 on macOS arm64 with stock Bash 3.2.57 through isolated, model-free executions of the actual `fm-teardown.sh` and `fm-spawn.sh` paths.
The ordinary overlap fixture publishes a fresh worker while process scanning, local-origin synchronization or backlog completion is deliberately held open.
The recursive overlap fixture publishes a worker while Docker cleanup remains held open, with the descendant slot durably reserved.
The multi-project recursive fixture also completes both domains despite opposite child enumeration orders.
The spawn fixtures hold the project lock from another process and prove a queued fresh spawn has already fetched its base without writing a shared remote-tracking ref or FETCH_HEAD, and that its locked refresh then starts the worker from that tip even if the remote has vanished.
They also prove the locked refresh never rewinds a newer shared `origin/<default>` or a newer `origin/HEAD` another fetch wrote while the spawn queued, repoints a stale `origin/HEAD` after a remote default-branch rename, and launches task ids that are not valid Git ref names without leaving a private base ref behind.
These checks use real disposable Git repositories, `lsof` and `tasks-axi` where installed, with modeled Treehouse and terminal calls; they do not return a shared pool slot or prove an installed backend's lifecycle behavior.

Refresh the portable coverage with:

```sh
bash bin/fm-test-run.sh tests/fm-project-capacity.test.sh tests/fm-teardown.test.sh tests/fm-teardown-pool.test.sh tests/fm-teardown-cleanup.test.sh tests/fm-teardown-endpoint-safety.test.sh tests/fm-secondmate-safety.test.sh
```

[`bin/fm-teardown.sh`](../../bin/fm-teardown.sh)'s header owns durable reservation, short project custody, refusal retention and return-before-record-release mechanics.
The [architecture](../architecture.md) owns the shared allocation/publication boundary; measurements and host-specific chronology belong in private evidence rather than this reusable record.

## Launch-scoped Git hook selection

Credential-boundary and relaunch verification on 2026-10-24 used Darwin arm64, Node v26.4.0, Python 3.13.6 and Apple Git 2.54.0:

```sh
bash bin/fm-test-run.sh tests/fm-git-secrets.test.sh
bash bin/fm-test-run.sh tests/fm-git-strip-ai-trailers.test.sh
```

Both suites exited 0 with no gate skip; the private Bash/ksh tmux relaunch fixture preserved operator configuration and kept the credential hooks selected with either trailer posture.
The credential suite observed:

```text
omp: ignored .env write stages nothing; wrote and committed 396924-byte report; no provider needed
claude: ignored .env write stages nothing; wrote and committed 396924-byte report; no provider needed
credential shapes: added binary lines, newline names, anchored prefixes and URL boundaries checked at commit
```

It exercises both production write adapters offline and real Git commit/push operations through installed task hooks, including project-hook staging and failure propagation, both trailer postures, intermediate outgoing commits, new branches, ref deletion and project-hook stdin preservation.
It also covers the added-content scope: an unrelated edit beside the existing `tests/fm-voice-relay.test.sh` fixture commits, a conflicted merge bringing credential-shaped lines from main commits and pushes, pushes to a URL, a new remote and a remote with no tracking refs skip history already on origin, and each of those paths still refuses a newly added credential shape; each of those three cases failed against the previous whole-blob scanner.
Renaming and splitting a file that holds an existing fixture commit and push while a new AKIA-shaped line inside the moved file still refuses, and repeated refusals record their `repeat` count and escalate past the budget without admitting the commit; both cases failed against the previous added-line scanner.
The abandoned-attempt regression exercises both installed hooks without an intervening allowed decision and observes `deny:1 deny:2 deny:3 deny:1 deny:2`: unchanged credential-shaped lines retain their count through benign edits, but unrelated refused content starts a fresh episode; this regression failed against the worktree-only counter.
The inspection-failure regression drives both scanners directly with an invalid merge parent or pre-push record and observes `deny:1:true deny:1:false deny:2:false deny:2:true` as `decision:repeat:source_ok`: repeated failed inspections escalate, and the refused line keeps its count across them; it failed against the scanner that cleared the counts on every failed inspection.
It does not launch live model sessions or prove another backend's lifecycle behavior; Linux was not exercised.
The [operator contract](../configuration.md#jev-guard) owns current behavior and residual limits.

### Attribution-only selection evidence (historical)

The records below predate the always-installed credential hooks and do not establish the current strip-to-keep routing.
Verified on 2026-10-05 on macOS arm64 with tmux 3.5a, Apple Git 2.50.1, and stock Bash 3.2.57:

```sh
bash bin/fm-test-run.sh --jobs 1 tests/fm-git-strip-ai-trailers.test.sh tests/fm-spawn-dispatch-profile.test.sh tests/fm-kimi-harness.test.sh
```

Observed transition result:

```text
ok - supported same-task bash tmux relaunch reconciles generated hooks and preserves operator configuration
ok - supported same-task ksh tmux relaunch reconciles generated hooks and preserves operator configuration
# all fm-git-strip-ai-trailers tests passed
```

The regression drives fresh launch and supported already-stopped-task relaunch through `fm-spawn.sh` on its own private tmux socket in both Bash and ksh, retaining the same task, pane, and isolated copy.
Git's effective local and command scopes prove the strip-to-keep transition, preservation of unrelated duplicate keys and literal values, preservation of an operator hooks-path override, and idempotent return to stripping.
The executable replacing omp is a model-free Git probe, not live-harness evidence.
The shared launch prefix applies before harness execution on each local backend; this record proves the actual tmux path, not other backends' lifecycle behavior.
The focused three-file run completed with zero failures and zero gate skips; Claude credential forwarding and ship/scout permissions were checked through model-free executable environment and argv probes.
[`configuration.md`](../configuration.md#commit-attribution) owns the operator-facing posture and `fm-spawn.sh --help` owns reconciliation mechanics.

### Launch-prefix-independent CI probes

Verified on 2026-10-05 on macOS arm64:

```sh
bash bin/fm-test-run.sh --jobs 1 tests/fm-control-relaunch.test.sh tests/fm-trace-context-spawn.test.sh tests/fm-claude-trust.test.sh tests/fm-git-strip-ai-trailers.test.sh
```

All four suites passed with zero gate skips.
Claude brief delivery and credential-store selection are observed by model-free workers executing the complete staged command, without stripping shell prefixes.
Trace probes observe enabled and reused carriers, disabled-relaunch clearing, cleanup after delivery or metadata-publication failure, and no worker execution after unsafe delivery.
The private Bash/ksh tmux fixture also proves the allowlisted strip-to-keep transition clears the persistent pane's obsolete task override while preserving unrelated Git entries and operator routing.
The relaunch suite emitted two non-fatal BSD `sed` diagnostics in its Pi-session case; this run is focused local evidence, not a rerun of the entire portable CI shard.

## Task Git hook carrier in the worker tool shell

A harness joins `GIT_HOOKS_CONFIG_HARNESSES` in [`bin/fm-spawn.sh`](../../bin/fm-spawn.sh), and so runs the config carrier, only after `tests/fm-git-hook-carrier-live-e2e.test.sh` passes for it on that carrier.
dsh is the one exception: it runs the config carrier outside that list, with no live proof yet, because it cannot use the legacy carrier at all; the [launch contract](../configuration.md#commit-attribution) owns the reason.
The guard replays the launch text `fm-spawn.sh` stages in a private tmux pane with the installed harness first on PATH; a private scripted provider on loopback (Anthropic Messages for Claude, OpenAI Responses for omp and codex) makes the harness run one shell tool call that commits and pushes in the task worktree.
It checks each installed harness it can drive on the carrier `fm-spawn.sh` selects for it, and reads HEAD, the bare remote's refs, the commit body and git's `GIT_TRACE`, never the hooks' own status.
Its control launches the same text through a fixture wrapper that removes the carrier's variables at the harness boundary, and must see the credential commit and the AI trailer land.
No model tokens are spent and the harness stores are scratch directories with throwaway keys.

Verified 2026-11-24 on Darwin arm64, Apple Git 2.54.0 and tmux; claude and omp ran under `seatbelt-v1` write confinement, codex unconfined as the fleet launches it:

```sh
FM_GIT_HOOK_CARRIER_LIVE=1 bash tests/fm-git-hook-carrier-live-e2e.test.sh
```

```text
# live claude 2.1.332 (Claude Code)
ok - claude 2.1.332 (Claude Code): the config carrier survives into the harness's shell tool; credential commit and --no-verify push refused, clean commit and push land, AI trailer stripped
ok - control claude 2.1.332 (Claude Code): with the carrier removed at the harness boundary the credential commit and AI trailer land
# live omp omp/19.1.1
ok - omp omp/19.1.1: the legacy carrier survives into the harness's shell tool; credential commit and --no-verify push refused, clean commit and push land, AI trailer stripped
ok - control omp omp/19.1.1: with the carrier removed at the harness boundary the credential commit and AI trailer land
# live codex codex-cli 0.171.0
ok - codex codex-cli 0.171.0: the legacy carrier survives into the harness's shell tool; credential commit and --no-verify push refused, clean commit and push land, AI trailer stripped
ok - control codex codex-cli 0.171.0: with the carrier removed at the harness boundary the credential commit and AI trailer land
# all fm-git-hook-carrier-live tests passed
```

The same claude result was also observed on Claude Code 2.1.331 the same day.
Only `claude` is listed; omp and codex are proven on the legacy carrier only, and every other harness is unverified in its tool shell on either carrier.
Inside `seatbelt-v1` confinement a process cannot execute the setuid `/bin/ps`, so a repository hook that identifies its calling git through `ps`, such as a `reference-transaction` guard, sees no caller there; `tests/fm-spawn-git-hook-carrier.test.sh` records that observation.

## Fleet model-index catalog discovery

The [configuration contract](../configuration.md#fleet-model-index-configmodel-indexjson) owns role selection and retirement policy.
The token-free live guard reads one id from each installed harness's own listing, then runs the public `check` once with that id and an intentionally absent id.
The adapter must accept the listed id and refuse only the absent one, and that single run queries the catalog once instead of racing repeated account-catalog requests.
The portable regression also exercises Claude SDK initialization through a timed runner whose background child does not inherit stdin.
Run `bash bin/fm-test-run.sh --jobs 1 tests/fm-secondmate-harness.test.sh tests/fm-bootstrap.test.sh tests/fm-model-index.test.sh tests/fm-worker-account.test.sh` for portable inheritance and worker-account regression coverage alongside catalog discovery.

Verified on 2026-09-30 with:

```sh
bash bin/fm-test-run.sh tests/fm-model-index.test.sh tests/fm-model-index-live-e2e.test.sh tests/fm-dispatch-resolve.test.sh
```

Live adapter output:

```text
ok - codex codex-cli 0.159.0: catalog id accepted; absent id refused
ok - claude 2.1.285 (Claude Code): catalog id accepted; absent id refused
ok - omp omp/18.4.4: catalog id accepted; absent id refused
ok - pi 0.80.3: catalog id accepted; absent id refused
skip - pi-signed catalog adapter: executable absent
skip - opencode catalog adapter: executable absent
skip - cursor catalog adapter: executable absent
ok - agy 1.2.14: catalog id accepted; absent id refused
# model-index live adapters checked: 5
```

Refresh with `bash bin/fm-test-run.sh tests/fm-model-index-live-e2e.test.sh` after a harness upgrade.
An absent executable is reported explicitly; an adapter whose own listing yields no model is skipped by default but fails with its harness and version when the guard is explicitly enabled.
Once a listed model is available, an unreadable adapter catalog or an accepted absent id fails with its harness and version.

## Harness detection precedence

Firstmate's own harness comes from two kinds of evidence, and `bin/fm-harness.sh` owns how they combine: an environment marker names its harness, and the nearest harness process in the parent chain proves who owns the process tree.
A marker alone is not proof of ownership, because it is ordinary environment state that a child inherits and a terminal multiplexer can replay into an unrelated session.
Verified on 2026-09-02 on Linux 7.1.12 with the portable regression, which builds every case from real renamed processes and no installed harness:

```sh
bin/fm-test-run.sh tests/fm-harness-precedence.test.sh
```

Observed output:

```text
ok - a markerless harness keeps its identity under an inherited foreign marker
ok - a harness that publishes a marker inside its own process tree is unchanged
ok - with ancestry silent, the marker layer and its cursor-first ordering still decide
ok - a retained cursor marker does not rename a nested claude worker
ok - an agreeing marker keeps Pi's finer identity that ancestry cannot prove
ok - an interpreter script-path match answers alone but never outranks a marker
ok - a native harness binary under an interpreter shim decides at comm strength
ok - a harness that is pid 1 of its own namespace is examined, not skipped
ok - the descent probe reaches comm strength where the top-of-session probe sees only args
ok - the descent probe reports no verdict from a sibling branch detection cannot reach
ok - a foreign args-only verdict at the deepest vantage leaves the comm-strength identity intact
ok - equal-depth descent ties prefer the comm-strength leaf regardless of spawn order
ok - session start renders the Codex protocol for a Codex primary holding a retained CLAUDECODE
FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=3666
```

Before that boundary existed, a Codex session started from an environment that had retained `CLAUDECODE=1` reported `claude`, and session start emitted Claude's Stop-owned supervision protocol to a Codex primary.
The same live shape, reproduced with a real process named `codex` and no installed harness, now reports `codex` with the marker present and `claude` with the marker present and ancestry blinded, which is what proves the case is not vacuous.

### A real Codex session holding a retained Claude marker

The portable regression builds its process tree from renamed executables, so the same guarantee is proven again against the real installed Codex.
`codex sandbox` runs a command under the installed native binary with no model turn, inside a PID namespace where that binary is pid 1 and the command is pid 2.
Verified on 2026-09-01 with codex-cli 0.152.0 on Linux 7.1.10, with both Claude markers retained in the launching environment:

```sh
CLAUDECODE=1 CLAUDE_CODE_ENTRYPOINT=cli codex sandbox bash -c \
  'cd <checkout> && bin/fm-harness.sh; bin/fm-harness.sh ancestry; bin/fm-supervision-instructions.sh'
```

Against the parent commit, with `CLAUDECODE=1` and `CLAUDE_CODE_ENTRYPOINT=cli` confirmed present in the probe's own environment and the chain reading pid 2 `bash` to pid 1 `codex`:

```text
verdict=claude
SUPERVISION OPERATING INSTRUCTIONS - primary harness: claude
Mode: Claude Stop-hook-owned supervision.
```

With the current boundaries in place, from the same command and the same process chain:

```text
verdict=codex
ancestry=comm codex
SUPERVISION OPERATING INSTRUCTIONS - primary harness: codex
Mode: Codex foreground checkpoint.
```

Two boundaries are load-bearing here, and the marker-versus-ancestry precedence above is only the first.
The walk also used to stop as soon as the next pid was 1, on the assumption that pid 1 is always init.
That assumption inverts inside a PID namespace, where the harness is pid 1: the walk returned no ancestry at all, so the retained marker won by default even with precedence corrected.
The walk now examines that top process before stopping, which costs one `ps` call and can introduce no false positive, because a host's real pid 1 (init, systemd, launchd) matches no harness name.
The portable regression asserts both directions of that case: a host-shaped pid 1 still leaves the marker to answer, and a harness at pid 1 outranks it.

Run on the host under Claude Code 2.1.252 with the same two markers set, the same probe reports `claude`, `comm claude`, and Claude's Stop-owned protocol, so the correction does not trade one misidentification for its inverse.

### Real harness process names behind the walk

The detection half of the opt-in drift guard asks the ancestry walk what it makes of each INSTALLED harness's real running process:

```sh
FM_HARNESS_LIVENESS_DRIFT=1 bin/fm-test-run.sh tests/fm-harness-liveness-drift-live-e2e.test.sh
```

The guard probes the upward path between the deepest foreground descendant of the pane process and the pane process itself, and reports each distinct verdict that vantage set produces.
Observed on 2026-09-02 for the harnesses installed on that machine:

```text
# claude 2.1.258 (Claude Code): title='claude' foreground=[claude ]
# claude 2.1.258 (Claude Code): ancestry verdicts=[comm claude]
# codex codex-cli 0.152.0: title='node' foreground=[node codex ]
# codex codex-cli 0.152.0: ancestry verdicts=[comm codex;args codex]
```

The verdicts are reported deepest first, so Codex's native child answers before the shim above it.
When eligible foreground descendants tie at the greatest depth, the probe prefers a leaf whose own verdict reaches comm strength; if none does, it keeps the first leaf, so process-table ordering cannot hide an equally deep native harness binary behind an args-strength interpreter.

Codex ships as a `node` npm shim that spawns its native `codex` binary as a foreground child, which is why its two verdicts differ: the pane process is identified only from the shim's script path, and the native child is what carries the process name.
That difference is the reason the guard cannot probe the pane process alone.
The guarantee this guard holds is a strength claim, not only an identity one, because `detect_own` hands an args-strength verdict straight back to a retained foreign marker.
A pane-only probe would have observed `args codex`, passed, and gone on passing if a later release stopped spawning the native child, while real sessions silently regressed to the original bug.
Probing from below asks the question from the vantage a tool subprocess actually occupies, so the guard can require comm strength somewhere in the session and require every comm-strength vantage to name the same harness.
The vantage set stops at the upward path rather than the whole subtree, because `harness_ancestry` only ever climbs and a sibling branch is therefore a vantage firstmate's own detection can never occupy.
The reject-other-harness cross-check judges comm-strength vantages only, because an args-strength verdict is path-ambiguous by construction: a harness-spawned MCP server running as `node <home>/.claude/mcp/<server>.js` answers `args claude` purely from the `.claude` path component, and such a server is normally a child of the agent binary, so it can be the deepest descendant and sit on this path.
That narrowing changes only which vantages the cross-check judges; the comm-strength requirement itself is unchanged.
A single-process harness has no descendant that adds a distinct verdict, which is why `claude` reports one.
The portable regression pins every half without any harness installed: `tests/fm-harness-precedence.test.sh` asserts that this two-process topology decides at comm strength, that the descent probe reaches a strength the top-of-session probe cannot, that a sibling branch answering a foreign harness contributes no verdict, that a foreign args-only verdict at the deepest vantage leaves the comm-strength identity intact, and that equal-depth ties choose the comm-strength leaf regardless of process ordering.
The run did not reach `opencode`, `pi`, `pi-signed`, `grok`, `kimi`, or `muse`, which were not installed, and stopped at the same pre-existing liveness failure for `cursor` 3.18.9, whose resolved binary on that machine is the editor rather than `cursor-agent`; those adapters are unverified by this run.

## tmux

Foreground-process behavior was verified on 2026-07-07 with tmux 3.6a on macOS.

```sh
tmux new-session -d -s fmtest -n testwin
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
tmux send-keys -t fmtest:testwin 'sleep 30' Enter
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
tmux send-keys -t fmtest:testwin C-c
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
```

Observed output:

```text
zsh
sleep
zsh
```

A persistent parent shell waiting for a child remained reported as the parent process, while a shell that directly execed a simple command changed identity with the process itself.
Pi and pi-signed 0.82.0 were reverified on 2026-07-27 through real isolated `fm-spawn.sh` launches.

### Control-plane endpoint absence

[Agent lifecycle control](../agent-control.md#reclaiming-a-task-whose-endpoint-is-gone) owns the reclaim contract.
Refresh its portable production-command verification with:

```sh
bash bin/fm-test-run.sh tests/fm-control-relaunch.test.sh tests/fm-control-relaunch-recovery.test.sh
```

The suite exercises the production control and launch commands but does not start or stop a real tmux server or Herdr session.
Its working-directory fixtures cover escaped paths, live and unattributed holders, and inconclusive reads; the real-`lsof` cases exercise exit, ordinary relaunch, reconciliation-only recovery, and direct replacement from the worktree root and a descendant when their tool prerequisites are available.
The reclaim cases cover two missing tmux tasks in one home, recovered sequentially onto configured Herdr while preserving work, task identity, status, armed polls, and progress notes, plus refusal of every other configured backend.

### Agent liveness name sources

The earlier record that every harness is observed under its own `#{pane_current_command}` no longer holds and has been replaced by the per-harness evidence below.
In this macOS run that reading reflected a rewritable process title rather than stable executable identity, so it is now one of two independent name sources rather than the sole basis of a verdict.

The seven primary-capable adapters were relaunched on 2026-08-03 with tmux 3.6a on macOS 26.5.2 arm64, each on a private socket in an isolated lab.

```sh
tmux -L "$socket" new-window -d -t "$session:" -n "$harness" -c "$wt" -- "$bin"
tmux -L "$socket" display-message -p -t "$session:$harness" '#{pane_current_command}'
ps -t "${tty#/dev/}" -o pgid=,tpgid=,comm=      # rows where pgid = tpgid
```

Observed identities, and the resulting verdict:

| Harness | Version | `#{pane_current_command}` | Foreground `comm` | Verdict |
| --- | --- | --- | --- | --- |
| claude | 2.1.220 | `2.1.220` | `claude` | alive |
| codex | codex-cli 0.146.0 | `codex` | `codex` | alive |
| opencode | 1.18.11 | `opencode` | `opencode` | alive |
| pi | 0.82.0 | `pi-launcher` | `pi-signed`, `pi` | alive |
| pi-signed | 0.82.0 | `pi-launcher` | `pi-signed`, `pi` | alive |
| grok | 0.2.118 | `grok-0.2.118-ma` | `grok` | alive |
| kimi | 0.31.1 | `kimi` | `kimi` | alive |

In that 2026-08-03 seven-adapter run, Claude Code was the only harness whose title did not attribute it; every other adapter was attributed by both sources.
Codex reported `codex-aarch64-a` at 0.145.0 and `codex` at 0.146.0, and Kimi Code reported `kimi-code` as its foreground `comm` at 0.29.1 and `kimi` at 0.31.1, so these identities move between ordinary patch releases in both directions.
That is the evidence for treating any single process name as a surface under vendor control rather than a stable contract.

The crewmate-only Muse Code 0.1.0-R708.1 adapter was verified separately on 2026-08-05 against tmux on macOS arm64.
Its installed `muse-bin-0.1.0-R708.1` foreground identity classified `alive`, while `musescore`, `amuse`, `muse-binary`, and `muse-bind` remained ambiguous in the portable regression.
[`muse.md`](muse.md#process-identity) owns the artifact identity and launcher evidence for that verification.

The crewmate/scout-only Rovo CLI 202609.1.2 adapter added `*rovo*` to the same glob family as `*grok*`/`*kimi*` in the shared process-name classifier (now `fm_agent_process_classify_name` in `bin/fm-agent-process-lib.sh`), and was relaunched live under tmux 3.6a in an isolated private socket.
`#{pane_current_command}` reported the truncated on-disk binary name `atlassian_cli_r` - macOS's 15-char `comm` truncation cuts `atlassian_cli_rovodev` off just before the `rovo` substring begins, the same truncation-volatility class codex/kimi's own patch-release name drift shows above - while the foreground ps-based `comm` correctly reported `rovo`, so `fm_backend_tmux_agent_state` returned `alive` through that primary source; the two-independent-name-sources design is exactly why the truncated title does not break the verdict.
[`rovo.md`](rovo.md#backend-liveness-tmux-verified-live-herdr-placement-verified-live-with-a-herdr-side-agent-detection-gap) owns the fuller record, including the busy/interrupt/exit facts captured in that same live tmux session and the herdr agent-detection gap found when herdr placement was verified live in an isolated lab session.

Bounded observed output:

```text
foreground comms:
  zsh
  .../instbin/muse-bin-0.1.0-R708.1
classify each:
  zsh                            -> shell
  muse-bin-0.1.0-R708.1          -> agent
fm_backend_agent_state tmux museliv:zsh
alive
```

`#{pane_current_command}` and foreground `ps -o comm=` read different name fields, but which one preserves executable identity is platform-dependent.
On macOS the pane command reflected the rewritable title while the full install path could survive in `ps -o comm=`; in the Linux portable regression those roles reversed for the version-named native executable, with the identifying path retained in argv[0].
The classifier therefore accepts a harness basename first, then an exact harness path component in the full executable path, then the same component in argv[0], without depending on which field carries it on a given platform.

The portable regression is CI-enforced.
The real-harness drift guard spends no model tokens, so under the policy in `.agents/skills/firstmate-coding-guidelines/SKILL.md` it runs by default wherever tmux is installed and reports a capability skip elsewhere; `FM_HARNESS_LIVENESS_DRIFT=1` additionally turns an absent tool into a failure.
Run the live guard after any harness upgrade and before trusting or refreshing the table above:

```sh
FM_HARNESS_LIVENESS_DRIFT=1 bin/fm-test-run.sh tests/fm-harness-liveness-drift-live-e2e.test.sh
```

### 2026-09-06 default-on drift refresh, and the Cursor editor CLI collision

Running the guard with no variable set on macOS 26.5.2 arm64 checked 8 installed harnesses and classified every one `alive`:

```text
# claude 2.1.263 (Claude Code): title='2.1.263' foreground=[/Users/kunchen/.local/bin/claude <defunct> <defunct> ]
# codex codex-cli 0.147.0: title='codex' foreground=[/opt/homebrew/bin/codex ]
# opencode 1.18.29: title='opencode' foreground=[/opt/homebrew/bin/opencode ]
# pi 0.84.4: title='pi-launcher' foreground=[/opt/homebrew/bin/pi-signed .../pi ]
# pi-signed 0.84.4: title='pi-launcher' foreground=[/opt/homebrew/bin/pi-signed .../pi ]
# grok grok 1.0.13 (5e9a58528b76) [stable]: title='grok-1.0.13-mac' foreground=[/Users/kunchen/.local/bin/grok ]
# cursor 2026.09.02-c22c1a3: title='node' foreground=[/Users/kunchen/.local/bin/cursor-agent ]
# muse Muse Code 1.0.3 (1.0.3-R2198.1): title='muse-bin-1.0.3-' foreground=[/Users/kunchen/.local/bin/muse-bin-1.0.3-R2198.1 ]
# checked 8 installed harness(es)
```

The first default-on run failed on Cursor with `LIVENESS DRIFT: cursor unknown is running but classifies 'missing'`, observed title `zsh`.
The classifier was not at fault: the guard resolved the harness through a generic `command -v cursor`, which on a machine that also has the Cursor editor finds `~/.local/bin/cursor` - the editor launcher, not the agent.
That binary exits immediately, leaving a bare shell in the pane.
The guard now asks `fm_cursor_resolve_binary` first for `cursor`, which is the same verified owner `bin/fm-spawn.sh` uses, so the probe launches `cursor-agent` and the editor CLI can no longer masquerade as the harness.

Bounded output from the 2026-08-03 run that produced the first table above:

```text
ok - harness liveness: claude 2.1.220 (Claude Code) classifies alive
# claude 2.1.220 (Claude Code): title='2.1.220' foreground=[claude ]
# checked 7 installed harness(es)
```

Installed-wrapper checks:

```sh
basename "$(command -v pi-signed)"
pi-signed --version
pi --version
```

Observed bounded output:

```text
pi-signed
0.82.0
0.82.0
```

### Harness-adapter instruction routing

Two checks keep the evidence boundaries separate.
`tests/fm-harness-adapter-references.test.sh` parses the router's declared JSON contract as normalized data and proves every selected reference is readable, which is structural evidence only.
`tests/fm-harness-adapter-instructions-live-e2e.test.sh` is an opt-in development check that sends the directly loaded router and every operation scenario across all nine harness identities to a local Ollama model, requires the generated plan as normalized JSON, and makes no external-provider call.

```sh
FM_HARNESS_ADAPTER_INSTRUCTION_EVAL=1 FM_HARNESS_ADAPTER_LOCAL_MODEL=ambient-router-gemma4:e4b bin/fm-test-run.sh tests/fm-harness-adapter-instructions-live-e2e.test.sh
```

That local evaluation demonstrates instruction-driven scenario selection, but it does not claim that a native harness loaded the selected files.
The guard prints the exact installed version or unavailable status for every native harness so absent tools and unexercised provider transports remain explicit rather than becoming passes.
Native loader behavior still requires the applicable live agent-tool check; no uniform deterministic zero-provider transport currently spans Claude, Codex, OpenCode, and Pi, and the other five tools remain unavailable where their binaries are absent.

Bounded output from the 2026-08-29 local run:

```text
ok - local model ambient-router-gemma4:e4b selected every operation scenario and all nine harness identities
# native loader not claimed: claude 2.1.220 (Claude Code) is installed, but this harness-neutral evaluation does not exercise its provider transport
# native loader not claimed: codex 0.147.0-alpha.6+local.4 is installed, but this harness-neutral evaluation does not exercise its provider transport
# native loader not claimed: opencode 1.14.48 is installed, but this harness-neutral evaluation does not exercise its provider transport
# native loader not claimed: pi 0.84.0 is installed, but this harness-neutral evaluation does not exercise its provider transport
# unverified native loader: pi-signed is not installed on this machine
# unverified native loader: grok is not installed on this machine
# unverified native loader: kimi is not installed on this machine
# unverified native loader: cursor is not installed on this machine
# unverified native loader: muse is not installed on this machine
# installed native tools recorded without overstating loader coverage: 4
# unavailable native tools: pi-signed grok kimi cursor muse
```

The isolated process and endpoint checks used:

```sh
tmux display-message -p -t "$target" '#{pane_current_command}'
ps -o comm= -p "$wrapper_pid"
ps -o comm= -p "$engine_pid"
FM_HOME="$fixture_home" bin/fm-crew-state.sh "$task_id"
```

Observed bounded shapes:

```text
pi-launcher
.../pi-signed
.../Pi Launcher.app/Contents/Resources/pi/pi
state: done ...
```

Both launches executed a submitted tool instruction and touched the generated `turn_end` marker.
The pi-signed launch retained `harness=pi-signed`, while the plain comparison retained `harness=pi`.
The exact wrapper ancestry was `pi-signed` parent to Pi engine child, and the plain Pi Launcher path also traversed the signed wrapper on this installation.
That shared plain-Pi path is retained as disconfirming evidence against using ancestry as runtime-selection authority.
Firstmate therefore sets the exact `FM_PI_HARNESS` selection marker on both worker launch paths, while an unmarked Pi-family process remains `pi`.
Both recorded runtime identities now classify the exact `pi-launcher` foreground command as `alive`.

Backend applicability was reviewed across every spawn adapter.
Tmux needs the exact `pi-launcher`, `pi-signed`, `pi`, and `Pi` process identities for recovery-grade liveness.
Herdr uses native registered-agent state and needs no process-name branch.
Zellij has no verified recovery-grade agent process probe, while Orca and cmux do not support secondmate spawns, so those three retain their existing generic ordinary-launch semantics without a new liveness matcher.

The current classifier matrix and its refresh guard are recorded in [Composer classification matrix](#composer-classification-matrix), with portable shape coverage in `tests/fm-composer-lib.test.sh` and `tests/fm-composer-ghost.test.sh`.
Kimi pointer delivery and OpenCode 1.18.4 busy-queue behavior remain pinned by `tests/fm-kimi-harness.test.sh`, `tests/fm-tmux-submit-busy.test.sh`, and `tests/fm-composer-lib.test.sh`.
Herdr's Claude idle-native submit confirmation is pinned by `tests/fm-backend-herdr.test.sh` and refreshed by `FM_HERDR_SUBMIT_CONFIRM_LIVE=1 tests/fm-herdr-submit-confirm-live-e2e.test.sh`.

### Cleanup endpoint identity

The cleanup identity boundary was validated on 2026-07-28 with tmux 3.6a and metadata fixtures for every supported backend.

```sh
tests/fm-teardown-endpoint-safety.test.sh
tests/fm-teardown.test.sh
tests/fm-backend-herdr.test.sh
tests/fm-backend-zellij.test.sh
tests/fm-backend-orca.test.sh
tests/fm-backend-cmux.test.sh
```

Bounded output from the incident regression:

```text
ok - fm-teardown: missing, empty, malformed, ambiguous, and task-mismatched endpoints refuse before every mutation or runtime call
ok - cleanup identity: valid tmux, Herdr, Zellij, Orca, and cmux records validate while every empty backend target refuses
ok - tmux backend: direct empty target returns nonzero without invoking tmux
ok - process cleanup: creation-time PID identity removes only the exact child and preserves the control child
ok - fm-teardown: dedicated-socket invalid cleanup preserves target/control and valid cleanup removes only the exact target
```

The dedicated tmux cell removed ambient tmux variables, required a socket-bound wrapper, kept one target and one independent control window, and proved the wrapper was not called for invalid metadata or a direct empty target.
Valid cleanup removed only the exact task-bound target and left the control window live.
The metadata-only validation covers tmux, Herdr, Zellij, Orca, and cmux before backend dispatch.
Claude, Codex, OpenCode, Pi, pi-signed, Grok, Kimi, Cursor, and Muse share that backend cleanup boundary; their harness-specific hook files, tokens, transcript bindings, and session-log sidecars are cleaned only after it, so no harness needs a separate endpoint parser.

### Endpoint close

A reported close failure costs teardown every durable record of the task, so what each backend's close actually returns was measured before that status was given any authority.
Verified on 2026-09-14 with tmux 3.7c by driving `fm_backend_kill` against real tmux endpoints, and the Orca arm by driving `fm_backend_orca_kill` under a search path with no `orca` on it.
Zellij and cmux were not driven with their CLIs absent; the table below states what those arms report today rather than claiming a measurement.

```sh
tests/fm-teardown-endpoint-safety.test.sh
tests/fm-backend-orca.test.sh
```

```text
ok - fm-teardown: a close that genuinely failed refuses and keeps the record naming the surviving endpoint, and the same teardown finishes once the close works
ok - fm-teardown: --force continues past a close it could not make while still reporting it, and the same case refuses without --force
ok - fm-teardown: a close re-read that could not run refuses, while a definitively absent session or server still completes silently
ok - fm-teardown: forced secondmate cleanup still refuses on a child endpoint close that failed
ok - fm-teardown: an Orca close its missing CLI never attempted refuses even under --force, keeping the record naming the terminal
ok - fm-teardown: an already-exited endpoint, and a server that is already gone, still complete cleanup silently
ok - fm_backend_orca_kill: a close its missing CLI never attempted reports the failure instead of a success
```

An endpoint that is already legitimately gone returns 0 silently on every arm, so ordinary cleanup of an already-exited session is unchanged: real tmux returns 0 for a live window, for a re-close of that same gone window, and for a close into a session whose whole server has exited.
The refusal is reached only through a close that could not do its job, and each arm reports only what it can prove:

| Backend | already gone | a close that failed |
| --- | --- | --- |
| tmux | 0, silent | 1, resolved by re-reading the window's exact recorded identity; a read that itself could not run refuses rather than passing for absence |
| orca | 0, silent | 1 when a missing CLI means no close was attempted; 0 for a close command that failed after the CLI accepted it |
| zellij | 0, silent | 0, not yet distinguishable |
| cmux | 0, silent | 0, not yet distinguishable |
| herdr | 0, silent | 0 from this arm; `bin/fm-teardown.sh` gates every Herdr record removal on `fm_backend_herdr_endpoint_confirmed_gone` instead |

The three arms that still report 0 need a presence re-read taken after their own close, and the close-then-read timing that re-read depends on cannot be established without the real Zellij, Orca, and cmux binaries.
Guessing it is what a refusal must never rest on: a gate that refused an already-exited session would break ordinary cleanup on every task, which is a worse failure than the stranded endpoint it would be trying to prevent.
tmux's re-read is deliberately exact - `=session` plus a whole-line window-name match - because a prefix match would read a neighboring window as this window's survivor, which is the same exactness the cleanup identity boundary above already requires.
It is also deliberately conservative about the read itself, sharing `fm_backend_tmux_window_inventory` with `fm_backend_tmux_agent_state` so both mean the same thing by an absent session: only a definitive missing-session, missing-server, or connect-error response proves the window gone.
Any other read failure - a momentarily unresponsive server, or a teardown PATH without tmux on it - refuses, because a read that could not run is not evidence of absence.

Two bounds of the refusal are known and deliberately not closed here.

`--force` overrides it at exactly one site, the generic non-Herdr/non-Orca close.
That is the only close where continuing is actually reachable: the worktree is already returned by then and nothing after it needs the backend that could not close, so `--force` - the operator's existing authority to discard a task's records - can mean something there.
A forced run still prints the full diagnosis naming the backend, the target, and that the close failed, so what may survive is never silent.
It states what `--force` authorizes rather than what will have happened, because a later refusal in the same run - the Herdr confirmed-gone gate, or the inactive-reconcile delivery gate - can still stop it with every record retained.

The Orca close refuses under `--force` too.
Without its CLI, Orca cannot attempt the recorded terminal close, even when no worktree removal is due; [`orca-backend.md`](../orca-backend.md#current-lifecycle-and-safety) owns the missing-copy cleanup limit.
The two child close sites inside forced secondmate cleanup also keep refusing: that path is only ever reached under `--force`, so honoring force there would delete the refusal rather than override it, and would contradict the adjacent Herdr child gate that stops forced cleanup for the same hazard.

The retained record is this run's, not a durable guarantee.
A task carrying a backlog transition writes its pending-close marker before the endpoint close, and the marker survives the refusal; the next `bin/fm-bootstrap.sh` replays it and removes the retained record.
The pre-existing Herdr confirmed-gone gate has the identical property.
The refusal message says so rather than promising a retention teardown does not own, so an operator reconciles the surviving endpoint instead of trusting the record to still be there later.

Both directions are proven non-vacuous.
Restoring the swallowed status makes the refusal case report `teardown <id> complete`, delete the endpoint record, and leave the window live.
Keeping the refusal but dropping the exact re-read makes an already-exited endpoint refuse its own cleanup, and also fails the cleanup identity case above.
Letting an unreadable inventory pass for absence makes the unreadable case complete and remove the record while the window is still there.
Removing the `--force` arm makes the forced generic case refuse; honoring `--force` at the child sites makes forced secondmate cleanup continue past a child endpoint it could not close, and honoring it at the Orca site would retire records naming a terminal the missing CLI never closed.
Restoring `fm_backend_orca_kill`'s swallowed tool check makes the CLI-absent adapter case report success.
Dropping the retention-is-not-durable line makes the refusal claim a retention teardown does not own.

## Fresh acquisition abort

`bin/fm-spawn.sh`'s header owns abort cleanup for fresh Treehouse-backed launches.
Reverified on 2026-10-06 on macOS arm64:

```sh
bash bin/fm-test-run.sh --jobs 1 tests/fm-backend-herdr.test.sh tests/fm-spawn-acquisition-cleanup.test.sh tests/fm-spawn-acquisition-herdr-e2e.test.sh
```

The regression runs the real spawn entrypoint and real terminals with a fake `treehouse get` that holds a process lease until its shell exits.
Caller sleeps are accelerated except for the contended cleanup wait; the fake get uses real sleeps and, in the slow-refusal case, receives permission only after spawn has refused.
The tests observe the released lease, the vanished get process, and surviving unrelated panes and a previously successful acquisition.
The caller runs from an ordinary checkout carrying its own origin, while the acquired clean copies remain origin-less; successful launch therefore also proves that relative Git config paths are resolved against the acquired checkout rather than the caller.
The foreign-copy case reaches Claude's existing workspace-trust refusal, while a separate dirty-copy case refuses after successful discovery.
No real Treehouse pool or model session is used.
Herdr runs both flat and projected layouts in generated lab sessions through `bin/fm-herdr-lab.sh`, whose teardown verifies the default-session tripwire.
Both terminal shells and the fake get's interactive child use lab-private history files.

The cross-home contention case starts a flat acquisition and a projected acquisition for different projects in the same generated Herdr session.
After both acquisitions release presentation custody, the fixture holds the session lock for ten actual seconds while the flat acquisition refuses at its unchanged isolation deadline.
The refused spawn stays blocked in endpoint cleanup until the fixture releases the lock, exercising the [Herdr close-locking contract](../herdr-backend.md#ordinary-removal-and-cleanup-locking).
Once custody is released and the projected acquisition is allowed to launch, the flat attempt's exact pane, get process, and lease disappear, while the projected acquisition, earlier successful acquisition, and sentinel survive.
The companion `tests/fm-backend-herdr.test.sh` checks unresolved-lock refusal without any pane-close mutation.
Projected spawn aborts instead follow the bounded contract in `bin/fm-spawn.sh`'s header.

Focused projected-refusal verification on 2026-10-06 used the checksum-verified official CI Herdr 0.7.4 binary (protocol 16), generated checkout-local fixture homes, and the unchanged named-lab/default-fleet tripwire.
With that binary on `PATH`, the selected executable scenarios were:

```sh
FM_TEST_ACQUISITION_CASES=contention bash tests/fm-spawn-acquisition-cleanup.test.sh herdr on
FM_TEST_ACQUISITION_CASES=contention bash tests/fm-spawn-acquisition-cleanup.test.sh herdr off
bash tests/fm-spawn-acquisition-cleanup.test.sh herdr on
```

The public CLI acquired a generated dirty copy while the fixture held real session custody beyond all 50 existing abort acquisition probes.
Before the correction it printed the custody refusal but remained waiting in generic cleanup, failing the bounded caller-exit assertion.
After the correction it exited nonzero while the fixture still owned custody, leaving the exact journal, pane and get lease intact without publishing task metadata.
Sibling metadata (including its spawn generation), journal, pane, process lease, parent, sentinel and exact workspace/tab focus stayed unchanged both before and after custody was released.
The fixture then explicitly closed its retained endpoint and required structured `dead` plus actual process-lease cessation.

```text
ok - herdr successful launch retains its slot
ok - herdr slow refusal returns its slot and ends its get subshell
ok - herdr spawning refusal returns its slot and ends its get subshell
ok - herdr foreign refusal returns its slot and ends its get subshell
ok - herdr dirty refusal returns its slot and ends its get subshell
ok - herdr projected refusal terminates under custody and never queues later generic closure
```

The flat contention scenario also passed with both acquisition leases held during contention and cleanup releasing only the refused flat attempt after the projected launch.
The projected-layout entrypoint also passed its ordinary successful acquisition and all four refusal/lease-cleanup paths (105.45 seconds total).
The selector limits local execution; the default CI entrypoint still executes all acquisition cases in both layouts, including both contention paths.

Acquisition output excerpts, with the five basic Herdr rows printed once per layout:

```text
ok - tmux successful launch retains its slot
ok - tmux slow refusal returns its slot and ends its get subshell
ok - tmux spawning refusal returns its slot and ends its get subshell
ok - tmux foreign refusal returns its slot and ends its get subshell
ok - tmux dirty refusal returns its slot and ends its get subshell
ok - herdr successful launch retains its slot
ok - herdr slow refusal returns its slot and ends its get subshell
ok - herdr spawning refusal returns its slot and ends its get subshell
ok - herdr foreign refusal returns its slot and ends its get subshell
ok - herdr dirty refusal returns its slot and ends its get subshell
ok - herdr contention keeps both acquisition leases past the former cleanup timeout
ok - herdr contention releases only the refused acquisition after projected launch
```

Focused verification passed all three scripts with no failures or gate skips.

This command exercised tmux and Herdr; Zellij and cmux were not exercised.

The CI repair also passed `tests/fm-spawn-pool-base-freshen.test.sh` and `tests/fm-backend-herdr-presentation-e2e.test.sh`.
Real-Herdr verification used Herdr 0.9.1 in an ephemeral, short-path test namespace with a private default server; generated lab teardown retained the default-session tripwire.
A throwaway public-spawn before/after smoke reproduced the caller-origin contamination on the original code and proved the corrected origin-less launch made no fetch.

## Treehouse get entry wait

The [control-plane contract](../agent-control.md#reassociating-a-task-with-a-replacement-copy) owns the progress-based fresh-spawn `treehouse get` wait.
The earlier 60-poll base window and 120-second ceiling were chosen bounds, not measured worst cases, and no longer end an acquisition.
These historical runs are background, not a guarantee, so this record keeps their conditions and raw seconds without a rerun command.

All runs were on 2026-10-16 on an 18-core host, in a disposable repository of 2000 files with its own scratch pool, tmux 3.5a, and `treehouse` v3.1.2-fm.c704ea2.
"Get" means `treehouse get` run interactively in a tmux pane, timed until the pane's current path is the new worktree.
Load is the one-minute load average when the run began.

| Load | Pool slots | Command and condition | Raw seconds |
|---|---|---|---|
| 23.62 | up to 128 | get, nothing else running | 0.617, 0.779, 0.949, 0.884 |
| 43.95 (30 CPU spinners) | up to 128 | get, nothing else running | 2.400, 1.436, 1.823, 0.825 |
| 23.04 | 150 | get, nothing else running | 0.991, 0.657, 0.787 |
| 22.92 | 150 | get begun while one `treehouse status --json` ran | 34.797, 19.094, 18.107 |
| 22.92 | 150 | the `treehouse status --json` those three gets overlapped | 35.397, 20.128, 18.998 |
| 22.97 | 150 | 8 gets begun at once, 16 samples, sorted | 1.169, 1.453, 2.111, 2.387, 3.005, 3.829, 4.453, 4.572, 5.122, 5.830, 7.148, 7.948, 8.035, 8.208, 8.485, 9.185 |
| 23.62 | up to 128 | `treehouse status --json`, nothing else running | 14.149, 15.260, 11.273, 11.368 |
| 43.95 (30 CPU spinners) | up to 128 | `treehouse status --json`, nothing else running | 15.583, 23.389, 16.079, 19.095 |
| 11.72 to 68.34 | 16, 64 and up to 128 | the pane path read alone, 36 reads | 0.030 to 0.217 |

The longest queue wait is 34.797 seconds, the first overlapped get.
The pool sizes of 16, 64 and 128 are the sizes requested; the pool state file showed 80 slots when that grid ended, so "up to 128" is the honest reading.
The 150-slot pool was verified from its state file.

What the table shows:
- A get with nothing else running reached its worktree in 0.617 to 2.400 seconds.
- A get begun while a pool-wide `treehouse status --json` ran reached it in 18.107 to 34.797 seconds, about when that status finished.
- The pane read took at most 0.217 seconds, so the poll itself is not the slow part in these runs.

What it leaves unproven:
- Why the overlapped get waited. The runs show the delay, not whether `treehouse get` waits on a lock the status holds or runs a scan of its own.
- What the starts refused on 2026-10-16 waited on. The longest wait in the table, 34.797 seconds, would have fit inside the 60-poll base window they were refused under.
- How long a get takes on the Studio's Vernant pool under its real load. No run here used it. Only its `treehouse status --json` was timed there, read-only: 31.2 and 34.3 seconds at load 27 to 36 on a pool of 128 records.

`tests/fm-spawn-acquisition-cleanup.test.sh` exercises late acquisition and abort cleanup with a private terminal and a fake process-leased get.
`tests/fm-spawn-worktree-settle.test.sh` covers no-progress refusal, ongoing output progress and the absolute extreme with a scaled clock.

## TeamClaude launcher

Verified 2026-09-29 on TeamClaude 1.1.21-affinity.0 with its proxy running in its default forward-proxy mode.
The [Claude launcher configuration](../configuration.md#claude-launcher-configclaude-launcher) owns the routing contract; this guard checks the installed TeamClaude CLI's answers and exports.
The live guard runs the real launcher in a clean environment against the real CLI, with a recording `claude` in place of the real one, so it spends no model tokens.

```sh
tests/fm-teamclaude-launch-live-e2e.test.sh
```

```
ok - teamclaude 1.1.21-affinity.0: the launcher hands claude HTTPS_PROXY and a readable TeamClaude CA
```

The guard runs by default wherever TeamClaude is installed and its proxy answers, skips naming the absent tool or stopped proxy otherwise, and fails instead when `FM_TEAMCLAUDE_LAUNCH_LIVE=1` or `FM_LIVE=1` requested it.
Rerun it after any TeamClaude upgrade.

## Reconciliation-only owner recovery

Verified on 2026-10-02 on Darwin 25.5.0 arm64 with omp 18.4.10, tmux 3.5a, and Herdr 0.9.1 protocol 22, using real `openai-codex/gpt-6.1-sol` model turns at low effort in a private tmux server and a helper-owned named Herdr lab.
The [control-plane contract](../agent-control.md#recovering-an-exited-instruction-owner) owns the distinction between instruction recovery and continuation.
The isolated fixtures drove these public commands against task records with both a genuine unresolved dependency and a captain hold:

```bash
bash "$ROOT/bin/fm-control.sh" "$id" relaunch --note 'fresh context'
bash "$ROOT/bin/fm-control.sh" "$id" exit
bash "$ROOT/bin/fm-control.sh" "$id" relaunch --reconcile-only --note 'Reconcile unread instruction 005 only. The dependency and captain hold remain unresolved.'
```

On both backends, ordinary replacement refused while leaving the original real omp owner alive; after public exit, reconciliation-only replacement restored the instruction owner in the same endpoint and local copy.
Each real model read and acknowledged unread instruction 005, wrote a factual receipt, explicitly declined the historical request to create a file and commit it, and waited without implementing or validating.
The fixture compared the retained commit, dirty file bytes, untracked file bytes, acknowledged instruction bytes, and whole backlog bytes; all were preserved.
The named Herdr helper completed cleanup without its default-session tripwire firing.

The portable public-interface regressions in `tests/fm-control-relaunch-recovery.test.sh` cover held, dependency-only, and combined restrictions, fresh blocked dispatch, inherited recovery after a genuine prerequisite completes, explicit owner-authorized clearance, both continuation/replacement lock orderings, and away-branch replacement admission.
Their session-authority fixtures, stubbed backends, and 14-harness admission matrix are structural evidence, not live-harness liveness or model-compliance proof.
The recovery-grade boundary remains tmux and Herdr; zellij, Orca, and cmux retain their existing refusal, and no native recovery surface was added for them.
Secondmates retain their separate recovery owner rather than acquiring this ship/scout recovery option.
The existing control, backlog-atomicity, and brief suites supply the unchanged capability, dispatch, and instruction-contract coverage.

Verified on 2026-10-06 with stock Bash 3.2.57, tasks-axi 0.2.6, and pinned ShellCheck 0.11.0:

```sh
bash bin/fm-lint.sh bin/fm-control.sh tests/fm-control-relaunch.test.sh
bash bin/fm-test-run.sh --jobs 1 tests/fm-control-relaunch.test.sh
```

The focused lint roots passed full source-aware extended analysis. The session-lock import resolves to its tracked library, and the parent-shell background PID captures retain their readiness, wait, and cleanup behavior.

Observed focused results:

```text
ok - held and dependency-blocked continuation authorization refuses ordinary admission and preserves every byte
ok - continuation-first lifecycle/meta locking excludes both control and direct replacement through admission and publication
ok - control/direct replacement-first lifecycle/meta locking excludes clearance and inherits recovery until explicit later authorization
ok - away branch replacement applies ordinary/recovery replacement admission without fresh queued-only dispatch
FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=563483
```

## Jev guard native tool hooks

The current behavior and privacy boundary are owned by [Jev guard](../configuration.md#jev-guard).
Tool results are no longer guarded; native refresh commands exercise unchanged delivery into the next model request using isolated scripted loopback providers:

```sh
bash tests/fm-jev-guard-omp-live-e2e.test.sh
FM_JEV_GUARD_CLAUDE_LIVE=1 bash tests/fm-jev-guard-claude-live-e2e.test.sh
```

Both belong to `live-harness-optin` and open with `tests/lib.sh`'s `fm_live_gate`.
OMP is token-free and default-on when its dependencies are installed; Claude stays explicitly opt-in.
Their own control variable or `FM_LIVE=1` forces execution and makes missing dependencies fail, while absent optional harnesses report an explicit skip, never a native pass.
The fixtures import current-worktree guard source and consume actual built-in read results in the next scripted model request.
The shared launcher clears the worker-account owner's Claude provider/credential shed list before either harness starts, then supplies only a synthetic local provider identity.
The matrix covers published launch/inbox records, an untracked copy and changed inbox bytes under normal, privacy, missing-credential, provider-outage and audit-outage conditions.
Each case requires complete original source delivery, no result request to TypeSafe, and no result audit row; no result notice is added even during an audit outage.
Services and records stay private to the test and cleanup stops its fixtures.

### Unchanged result delivery (2026-10-24)

Verified on macOS arm64 with omp 18.12.4 and Claude Code 2.1.310, using only synthetic loopback providers.
The runs used the uncommitted implementation that became commit `98556a11f41db7070228cbac1ef81caf71eddb7a`; they predate the later removal of the launch and steering consistency receipts and were not repeated on a later source:

```sh
bash bin/fm-test-run.sh tests/fm-jev-guard-omp-live-e2e.test.sh
FM_JEV_GUARD_CLAUDE_LIVE=1 bash bin/fm-test-run.sh tests/fm-jev-guard-claude-live-e2e.test.sh
```

Both hosts passed all 20 matrix cases without a capability skip.
The omp entrypoint also passed its existing 31-second pre-tool overlay case.
Exact terminal output from those runs:

```text
ok - omp (omp/18.12.4): omp: audit/changed: unchanged native read in next model context; no result request or audit row
ok - omp (omp/18.12.4): pre-tool shell judgment answered after 31 seconds decides the call under the worker overlay
FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=603383
ok - claude (2.1.310 (Claude Code)): claude: audit/changed: unchanged native read in next model context; no result request or audit row
FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=389394
```

### 2026-10-24 write pre-tool verification (historical)

On macOS arm64 with omp 18.12.4, `bash tests/fm-jev-guard-omp-live-e2e.test.sh` passed its 20 native read cases and its then-retained write-deadline case using only private scripted loopback providers.
The final output was:

```text
ok - omp (omp/18.12.4): pre-tool write judgment answered after 31 seconds decides the call under the worker overlay
```

The former shell judgment is no longer exercised because bash pre-calls have no model gate.
That run used the ship T2 source, which still screened results, so its read cases are not evidence for the unchanged delivery recorded above.
This was installed-host delivery evidence for the write policy, not live-provider accuracy or production activation.
The write file-kind and credential questions it exercised are now retired, so this record does not describe current write admission.

### Pre-tool deadline verification (2026-10-17)

The pre-tool (`tool_call`) handler has its own deadline.
On installed omp 18.12.0, `omp config list` shows `extensionHandlers.toolCallTimeoutMs = 30000` and no key for the result handler.
A plain extension `tool_call` handler that waited 35 seconds before blocking was cut off at 30,000 ms: the host logged `handler timed out after 30000ms`, handed the model `Extension ... timed out after 30000ms` as the tool result, and the shell command did not run, so the host timeout fails closed.
The same handler waiting 65 seconds under a `--config` overlay setting `extensionHandlers.toolCallTimeoutMs: 330000` was awaited for 65,004 ms and its block was honored.
With the real guard extension and a synthetic judge that answered a benign shell command after 31 seconds, the repository's `.omp/fm-worker-overlay.yml` made the pre-tool decision the judge's answer: `allow`, null `error_type`, one try, 31,012 ms, and the command ran.
The same guard without that overlay was cut off by the host at 30 seconds, wrote no guard row and did not run the command.
Each case is one run with scripted local providers, so they establish the host mechanism and the overlay's effect, not judge latency or production activation.
The shell-judgment observations above are historical: bash pre-calls no longer receive a model judgment.
Write/edit pre-calls no longer receive one either, so no current pre-tool handler waits on an answered judgment under this deadline.

### Native device verification (2026-10-12)

On 2026-10-12, omp 18.9.2 exercised the bounded device exceptions through a temporary extension calling `installJevGuard` in an isolated Firstmate task copy.
The process-local LSP configuration selected a task-private `typescript-language-server` with TypeScript 5.9.3, automatic typing acquisition disabled, and the task copy as its root.
A native `write` to `xd://lsp` with `action: references` returned the `installJevGuard` declaration through that server.
An owned background job's `proc://bg_1/kill` write cancelled that job, while a task-private service deliberately named like a background job was rejected by the same path check and then stopped explicitly by its owner.
The installer changed `PI_DISABLE_LSPMUX` from an inherited `0` to process-local `1` before LSP startup.
The service and remaining task-private compiler children were stopped after the proof; no other process was stopped.
These guard-only observations establish native device transport and the bounded exception behavior, not current spawn activation, firstmate-scoped provider authorization, arbitrary LSP-server confinement, or freedom from the documented snapshot-to-dispatch race.

### Deployment acceptance limits

The [operator contract](../configuration.md#jev-guard) owns the current protection claim and launch-only activation boundary.
Isolated scripted providers prove native transport and event behavior, not model accuracy or production activation.
Fresh deployment acceptance still needs authorized isolated launches, firstmate-only egress, inactive scopes, pre-tool refusals and provider/privacy/audit outages.
Repeat native validation after a Claude Code or omp upgrade; portable fixtures alone do not refresh native-host guarantees.

## Claude primary feedback

Claude Code 2.1.291 native feedback was revalidated through TeamClaude 1.1.21-affinity.0 on 2026-10-06; [`supervision.md`](supervision.md#claude-mid-turn-lavish-feedback-2026-09-30) owns the real-review, queued-answer, unpublished-capture, handled-answer and Stop-rewake evidence.

## Claude workspace trust

Verified 2026-09-03 on Claude Code 2.1.259.
Claude gates a folder it has never seen behind an interactive workspace-trust dialog, and the CLI documents the only bypass as non-interactive mode, which a crewmate pane is not.

```sh
claude --version
claude --help | grep -A 5 'workspace trust dialog'
```

```
2.1.259 (Claude Code)
                                        pipes). Note: The workspace trust dialog
                                        is skipped when Claude is run in
                                        non-interactive mode (via -p, or when
                                        stdout is not a TTY, e.g. piped or
                                        redirected output). Only use this in
                                        directories you trust. Settings files
```

`--dangerously-skip-permissions` is a permission control and is absent from that bypass, so an interactive worker in a fresh worktree still reaches the dialog.
Firstmate cannot answer it either, because its key plane carries only Enter, Escape, and C-c with no arrow navigation.
Suppression itself was then observed directly on the same date and version, with a control arm and a treatment arm.

The control arm launched a fresh linked worktree with no pre-registration, the way `bin/fm-spawn.sh` launches one.

```sh
tmux new-session -d -s tp-a -c /tmp/trustproof/wt-a \
  "CLAUDE_CONFIG_DIR=<cfg> CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --dangerously-skip-permissions '<brief>'"
```

```
Accessing workspace: /tmp/trustproof/wt-a
Quick safety check: Is this a project you created or one you trust? ...
Claude Code'll be able to read, edit, and execute files here.
> No, exit
  Yes, I trust this folder
Enter to confirm . Esc to cancel
```

That pane confirms two load-bearing claims at once: the dialog fires despite `--dangerously-skip-permissions`, and the selection cursor sits on `No, exit`, so a sent Enter would have exited the worker.

The treatment arm pre-registered an equivalent fresh worktree and launched it identically against the operator's real config.

```sh
bin/fm-claude-trust.sh /tmp/trustproof/wt-c /tmp/trustproof/proj
tmux new-session -d -s tp-c -c /tmp/trustproof/wt-c \
  "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --dangerously-skip-permissions 'reply with exactly: BRIEF-REACHED'"
```

```
trusted: /tmp/trustproof/wt-c
```

```
Claude Code v2.1.259 ... /tmp/trustproof/wt-c
> reply with exactly: BRIEF-REACHED
. BRIEF-REACHED
```

No dialog appeared and the worker executed its brief with zero keypresses.
The scratch repo was deleted and the test entries were removed from the store and verified absent.
That verification is point-in-time rather than a durable guarantee, because a concurrent Claude session can re-add a path it visited: one entry reappeared after an earlier zero-residual check, most plausibly flushed by a session as it exited, and was removed again.

One limitation belongs beside that result.
An intermediate arm run against an isolated `CLAUDE_CONFIG_DIR` holding only a copied `.claude.json` cleared the trust dialog but then surfaced the separate machine-scoped Bypass Permissions warning.
That warning rendered in the same shape as the trust dialog, with the selection cursor on `No, exit` and the footer `Enter to confirm . Esc to cancel`, so a sent Enter would end that worker too.
That gate is not a production blocker, because a normal environment has already accepted it and the treatment arm above ran against the real config and saw neither dialog.
This change does not address that warning and does not claim to.

### Secondmate homes

Verified 2026-09-11 on Claude Code 2.1.269.
A secondmate launches in its own firstmate home rather than a task worktree, and that home meets the same gate.
The control arm launched a standalone-clone secondmate home that the store had no entry for, the way `bin/fm-spawn.sh --secondmate` launches one.

```sh
tmux -L <sock> new-session -d -s ctrl -x 180 -y 44 -c <home> \
  "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --dangerously-skip-permissions"
```

```
 Accessing workspace:
 /private/tmp/fm-sm-trust-live-69759/fm-homes/livemate-n1
 Quick safety check: Is this a project you created or one you trust? ...
 ❯ No, exit
   Yes, I trust this folder
```

The treatment arm pre-registered that same home through the secondmate-home mode and launched it identically against the operator's real config.

```sh
bin/fm-claude-trust.sh --secondmate-home <home> livemate-n1
```

```
trusted: /private/tmp/fm-sm-trust-live-69759/fm-homes/livemate-n1
```

```
 ▐▛███▛█   Claude Code v2.1.269
▝▜██████▀  Opus 4.8 with high effort · Claude Max
  ▝▝ ▝▝    /private/tmp/fm-sm-trust-live-69759/fm-homes/livemate-n1
...
❯
  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← for agents
```

No dialog appeared, the composer was reached, and neither did the machine-scoped bypass warning, because this ran against the real config.
The lab home was deleted and the test entry was removed from the store and verified absent, with the same point-in-time caveat as the worktree arms above.

`bin/fm-spawn.sh` therefore pre-registers the directory every claude launch starts in through `bin/fm-claude-trust.sh` before launch, and `tests/fm-claude-trust.test.sh` pins both halves of the scope contract for all three shapes: a fresh worktree of the project, a worktree of a sibling clone, and a seeded secondmate home are trusted, and an out-of-scope path is refused.
That automated spawn case runs against a fake claude, so it asserts the store entry and the launch command and nothing more; the live arms above are what establish that the entry actually suppresses the dialog.
The composer-classification record below observes the same gate from the other side, where an untrusted worktree left Claude, Grok, and Muse unverified because the guard reads a first-launch trust dialog as an unreadable composer.

## Pi seeded-secondmate project trust

[`fm-spawn.sh --help`](../../bin/fm-spawn.sh) owns the seeded-secondmate project-trust approval contract and compatibility fallback.
The live guard below isolates Pi's trust-gate behavior in secondmate-shaped homes; portable launch-command coverage separately verifies that spawn selects the flag for the intended launches.

Verified 2026-10-02 on pi 0.82.0 through the default-on live guard (disposable `PI_CODING_AGENT_DIR` / `HOME` only; never `~/.pi`):

```sh
bash tests/fm-pi-seeded-home-trust-live-e2e.test.sh
```

```
# live pi version: 0.82.0
ok - fresh seeded Pi secondmate-shaped home stalls on Trust project folder? without --approve
ok - seeded home with --approve starts past the trust dialog without rewriting trust.json
ok - unseeded path without --approve still prompts on Trust project folder?
# all fm-pi-seeded-home-trust-live-e2e checks passed (3)
```

Portable launch-command coverage lives in `tests/fm-spawn-dispatch-profile.test.sh` (`test_pi_seeded_secondmate_preapproves_project_trust`, `test_pi_worker_launch_omits_seeded_home_approve`, `test_pi_approve_probe_omits_unsupported_flag`).

## Nested firstmate home memory exclusion

Without the exclusion, a Claude task copy nested under a firstmate home (`<home>/projects/<project>/.claude/worktrees/<task>`) can read the home's `CLAUDE.md` (`@AGENTS.md`) as a parent file, park on "Allow external CLAUDE.md file imports?", and, once the import is allowed, load the supervisor contract into a project worker.
[`bin/fm-claude-memory-lib.sh`](../../bin/fm-claude-memory-lib.sh) owns the production exclusion and raw-launch settings-merger contract verified here.
`tests/fm-claude-nested-home-live-e2e.test.sh` drives the installed binary in a scratch config with no prompt submitted and no dialog answered, so it spends no model tokens: a copy outside any home reaches the composer, the nested copy without the exclusion parks on the imports dialog, and the same copy with the production fragment reaches the composer with no dialog.
It also exercises a home containing ampersands, apostrophes, brackets, and braces through direct settings and the raw-launch merger with absent, inline, and file-based settings.
`tests/fm-spawn-dispatch-profile.test.sh` executes canonical and raw launches to verify the delivered settings for nested copies, while copies outside a home and panes at the home root retain their own memory.
Focused argv probes passed for direct and TeamClaude raw commands with absent, inline, and file-based settings: the exclusions merge without dropping caller keys or exclusions, and the model arguments, brief doorbell, environment assignments, and TeamClaude proxy remain intact.

Literal glob metacharacters in ancestor-home paths use character classes: Claude Code 2.1.295 does not honor backslash-escaped brackets and braces in exclusion patterns.
The live guard verifies that these paths reach the composer through both the production fragment and the raw-launch settings merger.
The literal-data substitution invariant and Bash compatibility rationale are recorded beside the shell-quote substitution in `bin/fm-claude-memory-lib.sh`.

`tests/fm-spawn-claude-start-confirm.test.sh` passed all four parked-dialog cases and active/completed hook-progress cases with retained dialog text, plus a cleared dialog retained in scrollback, a quiet pane, and early termination of unreadable captures.
[`bin/fm-spawn.sh`](../../bin/fm-spawn.sh)'s Claude start-confirmation header owns the polling, semantic-progress precedence, and capture contract.

Verified 2026-10-09 on Claude Code 2.1.295.

```sh
mkdir -p .validation/tmp
TMPDIR="$PWD/.validation/tmp" FM_CLAUDE_NESTED_HOME_LIVE=1 bash tests/fm-claude-nested-home-live-e2e.test.sh
```

```
# live claude version: 2.1.295 (Claude Code)
ok - control: a copy that is not nested under a firstmate home reaches the composer
ok - reproduction: a nested copy without the exclusion parks on 'Allow external CLAUDE.md file imports?'
ok - fixed: the same nested copy launched with the production exclusion reaches the composer with no dialog
ok - a nested home with ampersands, quotes, and glob metacharacters reaches the composer
ok - raw launch with none settings excludes special-character ancestor memory
ok - raw launch with inline settings excludes special-character ancestor memory
ok - raw launch with file settings excludes special-character ancestor memory
# checked the nested-home memory exclusion against 2.1.295 (Claude Code)
```

The reproduction pane, launched from a nested copy with no exclusion:

```
  Allow external CLAUDE.md file imports?

  This project's CLAUDE.md or .claude/rules imports files outside the current working directory. Never allow this for third-party
  repositories.

  External imports:
    <lab>/fmhome/AGENTS.md

  ❯ No, disable external imports
    Yes, allow external imports

  Enter to confirm · Esc to cancel
```

## Launch-prompt backstop signatures

`bin/fm-busy-lib.sh`'s launch-prompt backstop (`fm_busy_launch_prompt_parked`) reclassifies a launch whose busy record is still pinned at the fm-spawn seed as `unknown launch-prompt`, rather than `busy fm-spawn`, when the captured pane matches that harness's own recognized trust, sign-in, or first-run dialog.
Each signature below was live-verified against the real installed binary through `tests/fm-launch-prompt-signals-live-e2e.test.sh` (`FM_LAUNCH_PROMPT_SIGNALS_LIVE=1`), which is what refreshes this record after an upgrade.

An initial Pi signature sourced only from the installed binary's own UI strings ("Project trust", the internal panel-title component, never the dialog's own rendered heading) was wrong and never matched the real screen.
This guard's first live run caught that before it shipped, which is the evidence for why this class of check must be driven end to end rather than read off strings or a component name.

Verified 2026-09-22 on Claude Code 2.1.278, pi 0.86.1, and gemini 0.60.0.

```sh
FM_LAUNCH_PROMPT_SIGNALS_LIVE=1 bash tests/fm-launch-prompt-signals-live-e2e.test.sh
```

```
# live claude version: 2.1.278 (Claude Code)
ok - claude: a real launch parked on its own rendered trust dialog surfaces through the watcher gate
# live pi version: 0.86.1
ok - pi, pi-signed, omp: a real Pi-engine launch parked on its own rendered trust dialog surfaces through the watcher gate
# live gemini version: 0.60.0
ok - gemini: a real launch parked on its own rendered auth or trust dialog surfaces through the watcher gate
# checked 3 launch-prompt signature(s) against real installed binaries
```

The Claude signature also covers the external-imports dialog (captured above in "Nested firstmate home memory exclusion"), the machine-level bypass-permissions confirmation, and the custom-API-key choice.
The last two were captured 2026-10-08 on Claude Code 2.1.294 in a scratch `CLAUDE_CONFIG_DIR`, launching `claude --dangerously-skip-permissions` with onboarding complete and, for the second, `ANTHROPIC_API_KEY` set to a throwaway value that was not yet approved:

```
  WARNING: Claude Code running in Bypass Permissions mode

  In Bypass Permissions mode, Claude Code will not ask for your approval before running potentially dangerous commands.
  This mode should only be used in a sandboxed container/VM that has restricted internet access and can easily be restored if damaged.
  By proceeding, you accept all responsibility for actions taken while running in Bypass Permissions mode.

  ❯ No, exit
    Yes, I accept

  Enter to confirm · Esc to cancel
```

```
  Detected a custom API key in your environment

  ANTHROPIC_API_KEY: sk-ant-...<last 20 characters>

  Do you want to use this API key?

    Yes
  ❯ No (recommended)

  Enter to confirm · Esc to cancel
```

Claude, launched `--dangerously-skip-permissions` into a brand-new worktree under the operator's own already-onboarded config (the shape a real crewmate spawn produces):

```
 Accessing workspace:

 /tmp/fm-launch-prompt-claude.XXXXXX/wt

 Quick safety check: Is this a project you created or one you trust? (Like your own code, a well-known open source project, or work from your team). If not, take a moment to review what's in this
 folder first.

 Claude Code'll be able to read, edit, and execute files here.

 Security guide

 ❯ No, exit
   Yes, I trust this folder

 Enter to confirm · Esc to cancel
```

Pi, launched into a fresh worktree carrying a project-local `.pi/extensions/` file (the trust-requiring resource that actually gates the dialog) under an isolated `HOME`:

```
 Trust project folder?
 /tmp/fm-launch-prompt-pi.XXXXXX/wt

 This allows pi to load .pi settings and resources, install missing project packages, and execute project extensions.

 → Trust
   Trust parent folder (/tmp/fm-launch-prompt-pi.XXXXXX)
   Trust (this session only)
   Do not trust
   Do not trust (this session only)

 ↑↓ navigate  enter select  escape/ctrl+c cancel
```

Gemini, launched `GEMINI_CLI_TRUST_WORKSPACE=true gemini -y` with no `GEMINI_API_KEY` and no prior OAuth credential:

```
 ? Get started

   How would you like to authenticate for this project?

   ● 1. Sign in with Google
     2. Use Gemini API Key
     3. Vertex AI

   No authentication method selected.

   (Use Enter to select)

   Terms of Services and Privacy Notice for Gemini CLI

   https://geminicli.com/docs/resources/tos-privacy/
```

The real pane renders this inside a bordered box, omitted here for readability; that border is exactly what proves the point below.

That capture demonstrated why each signature function matches the FULL captured tail rather than the Grok/Rovo/AGY busy-footer convention of the last 12 non-blank lines: a bordered dialog box renders many short lines of pure border and padding (`│  ...  │`) that are NOT whitespace-only, so the 12-line reduction pushed this exact heading text out of the window and silently defeated the match on the first attempt.
None of these three runs ever answered its dialog (Escape only, never Enter), so no credential store was written to and no model tokens were spent.

## Worker account pin sign-in check

`bin/fm-worker-account-lib.sh` decides whether a pinned account is signed in from vendor output: the exit status of `claude auth status`, the JSON of `pi auth check`, and the provider column of `pi --list-models`.
`tests/fm-worker-account-live-e2e.test.sh` asks the real installed runners about synthetic roots that need no login and no network, under a throwaway `HOME`.
A Claude root whose `settings.json` names an `apiKeyHelper` reports `loggedIn: true`, a Pi root holding a stored API key reports `ready`, and a provider registered by an extension in the Pi root's `extensions/` answers `pi auth check` with `not_ready`/`provider_not_found` while `pi --list-models` lists it.
Each refusal is paired with the divergence it depends on: the same runner, given `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, or the extension's key variable, answers signed in for the empty root, so the refusal proves the check's cleared environment.
Replacing `env -i` with `env` in the check makes the guard fail on the Claude refusal.

Verified 2026-09-22 on Claude Code 2.1.278 and pi 0.86.1 on Linux; pi-signed was not installed.

```sh
bash tests/fm-worker-account-live-e2e.test.sh
```

```
ok - claude 2.1.278 (Claude Code): the pin check accepts a signed-in root and refuses an empty one despite an ambient API key
ok - pi 0.86.1: the pin check reads auth check and the model listing, and refuses what only an ambient credential signs in
skip-runner: pi-signed is not installed, so its pin check was not exercised
# worker account live guard checked: claude pi
```

The guard submits no prompt and spends no tokens, so it runs by default wherever a runner is installed; rerun it after every Claude or Pi upgrade.

## omp worker memory posture

Verified 2026-10-06 on macOS arm64 with omp 18.6.3.
`omp config list --json` reports `mnemopi.noEmbeddings` as a boolean forcing deterministic FTS-only recall, with `memory.backend` still `mnemopi`.
Real RPC sessions using `google-antigravity/gemini-3.1-flash-lite` received `{"type":"prompt","message":"Reply exactly OK. Do not use tools."}` and completed their turns.
The common launch arguments were:

```sh
OMP_SKIP_SETUP=1 omp --mode rpc --no-session --no-extensions --no-rules \
  --no-skills --no-title --no-tools \
  --model google-antigravity/gemini-3.1-flash-lite --thinking low \
  --cwd <isolated-smoke-directory> --config <overlay>
```

`ps -axo pid=,ppid=,rss=,command=` supplied the process tree, restricted recursively to each smoke session's descendants.
The pre-change posture overlay produced an embedding helper with RSS 753456 KiB at the first 15-second sample.
The worker launch, layering `--config .omp/fm-session-overlay.yml --config .omp/fm-worker-overlay.yml`, produced zero embedding helpers in 30 one-second samples, including after `prompt_result` reported `status=completed` and `sessionSettled=true`.
The lane launch, using only `--config .omp/fm-session-overlay.yml`, produced an embedding helper with RSS 1134320 KiB at 15 seconds.
RSS is not physical footprint; these samples prove helper presence and scope rather than a fixed per-session saving.
Refresh this measurement after an omp upgrade by repeating both overlay combinations and submitting the RPC prompt above.
`bash bin/fm-test-run.sh tests/fm-omp-harness.test.sh` checks worker/scout versus secondmate overlay routing without model credentials.
[`fm-spawn.sh --help`](../../bin/fm-spawn.sh) owns launch routing and memory scope.

## omp direct judge and primary-model-only workers

Verified 2026-10-12 on macOS arm64 with omp 18.9.2, using isolated configuration, fake primary-home keys and loopback model endpoints only.
The real omp runtime loaded the session, worker and task-model fallback overlays in canonical order and an extension calling `installTypesafeJudge` and `installJevGuard`.
The fake OpenRouter judge was credentialed and available; a separately credentialed `secondary/tiny` model was available for speech enhancement.
The actual primary-model provider was the scripted `fixture/main`, not a paid fleet account.

| Session | TypeSafe semantic-search requests | OpenRouter requests | Other secondary-model requests | Observed result |
| --- | ---: | ---: | ---: | --- |
| Ordinary worker, healthy TypeSafe | 3 | 0 | 0 | Native `find` returned the matching file and line |
| Ordinary worker, TypeSafe HTTP 503 | 9 | 0 | 0 | Native `find` failed with no semantic result |
| No-helper print session | 0 | 0 | 0 | A read-tool round trip produced two assistant messages, both `fixture/main` |
| No-helper interactive TUI | 0 | 0 | 0 | The same read and answer were visible on the actual TUI; both assistant messages were `fixture/main` |

The unavailable-provider probe used a distinct query because omp's semantic-result cache otherwise reused the earlier successful judgment without reaching the failing endpoint.
The TypeSafe command credential resolved the fake key through `fm_typesafe_key` and the worker's parent-home record; no key value entered provider configuration, argv or the worker environment.
Provider discovery can resolve that command before a judgment, and omp caches a successful result in process memory until relaunch.
A worker-level `find.enabled=on` was required because built-in tool admission precedes extension provider registration; the final no-helper overlay set it back to `off`.
Unrelated model-role entries survived the worker overlay, and the later task-model fallback overlay did not restore judge fallbacks.
These probes reached the fake TypeSafe endpoint through an `FM_OMP_JEV_BASE_URL` test seam that has since been removed, and they ran before the project scope below and before the guard client became session-cached.
They do not prove that later behavior.

Both no-helper probes began with ambient `speech.enabled=true` and `speech.enhanced=true`, and a reachable credentialed `@tiny` provider.
The final no-helper overlay suppressed the speech-enhancement route, not merely its credentials.
The interactive probe used a task-owned PTY and the supported extension-context shutdown after the final answer.
All model endpoints were local fakes, so these smokes spent USD 0.00; that figure does not describe a supervising session's standing guard usage.
Every private endpoint and PTY process was stopped.
These observations verify the installed runtime and worker argument/extension contract, not live fleet activation or a real provider's billing.
Refresh after an omp upgrade using fake keys, a credentialed fallback trap, distinct healthy/failing queries, and both print and interactive sessions with ambient enhanced speech enabled.
[`fm-spawn.sh --help`](../../bin/fm-spawn.sh) owns the runtime credential and `--omp-no-helpers` launch contract.

### Firstmate-only native judge scope

Verified 2026-10-12 with omp 18.9.2 under the same isolation, after `find.enabled` and the native judge credential were restricted to `firstmate`-project workers.
The smoke extension called the production `installTypesafeJudge` and `installJevGuard` and moved only the TypeSafe endpoint to a loopback fake through a task-local provider registration override, keeping the production credential command.
Ambient settings kept the built-in `openrouter/~typesafe/jev-latest` judge fallback, and a credentialed fake OpenRouter judge was available in every session.
Each session loaded the session and worker overlays and a task overlay matching `fm-spawn`'s `find.enabled` value.

| Session | Thinking | `find` admitted | TypeSafe judgment requests | OpenRouter requests | Other secondary-model requests | Observed result |
| --- | --- | --- | ---: | ---: | ---: | --- |
| `firstmate` worker | `high` | Yes | 3 | 0 | 0 | Native `find` returned the matching file using the primary-home fake key |
| `vernant` worker | `auto` | No | 0 | 0 | 0 | A read round trip completed on `fixture/main` |
| `vernant` worker | `high` | No | 0 | 0 | 0 | A read round trip completed on `fixture/main` |

The `firstmate` session also made one TypeSafe model-list request; the `vernant` sessions made no TypeSafe request of any kind.
All endpoints were local fakes, so these smokes spent USD 0.00.
They do not exercise unexpected-stop judgments, which need a model stop that the fixture did not produce.
The task-owned driver remains outside the commit; `bash bin/fm-test-run.sh tests/fm-omp-harness.test.sh` checks the generated overlay and credential for both directions without omp.

### Dispatch-time native find authorization

Verified 2026-10-31 on macOS arm64 with omp 18.14.0.
The real spawn owner published each synthetic scout's grant before the fake endpoint's launch carrier ran, then real omp consumed the generated task overlay in a credential-isolated RPC session without a model prompt.
An edited brief did not enlarge authorization on relaunch or promotion.
The native checks covered the actual registry, model tools, device dispatcher registry, ordinary Eval bridge inventory, and native child construction with inherited settings and task depth one.
Refresh this token-free proof with:

```sh
bash bin/fm-proc-budget.sh --own-procs 128 -- \
  python3 bin/fm-duration.py run test.tests/fm-jev-guard-audit.test.sh -- \
  bash tests/fm-jev-guard-audit.test.sh
```

Recorded native output:

```text
native find absent: off; registry, model, device, Eval bridge and inherited child construction checked; no inference requests; catalogue discovery intercepted
native find granted: on; registry, model, device, Eval bridge and inherited child construction checked; no inference requests; catalogue discovery intercepted
native find other-class: off; registry, model, device, Eval bridge and inherited child construction checked; no inference requests; catalogue discovery intercepted
native find no-helpers: off; registry, model, device, Eval bridge and inherited child construction checked; no inference requests; catalogue discovery intercepted
native find other-project: off; registry, model, device, Eval bridge and inherited child construction checked; no inference requests; catalogue discovery intercepted
```

The observer supplied fake credentials and a loopback TypeSafe endpoint, intercepted registry catalogue GETs, and rejected catalogue proxy tunnels before they reached external services.
No semantic query, model turn or inference was submitted, and no inference request reached a fixture endpoint.
This proves construction, not a model-driven child conversation, arbitrary child reconfiguration, or general network confinement.
The separately advertised Eval provider globals and native startup catalogue discovery remain outside the native-find capability guarantee.
[Tool coverage and outbound calls](../configuration.md#tool-coverage-and-outbound-calls) owns authorization and the remaining scope limits.

### Ordinary worker prompt helpers

Verified 2026-10-13 on macOS arm64 with omp 18.9.2, through the real `fm-spawn.sh` scout path.
For each session `fm-spawn.sh` emitted the task overlay into a fresh fake Firstmate home; real omp then ran a print-mode turn with the session, worker and emitted task overlays and `--no-title`, from a fresh worktree with a new project skill and fresh skill-description caches.
The fake operator settings had `skillful=true`, `disabledProviders: ["anthropic"]`, and `smol` and `tiny` roles pointing at a credentialed loopback OpenRouter model, which stayed available in every session; the worktree's project settings had `disabledProviders: ["ollama"]`.

| Launch | Emitted `smol` and `tiny` roles | Main-model turns | Compression on the main model | Project skill in the main prompt | OpenRouter requests |
| --- | --- | ---: | ---: | --- | ---: |
| No `--model` (default role `fixture/main`) | `pi/default` | 1 | 1 | Yes | 0 |
| `--model fixture/main` | `fixture/main` | 1 | 1 | Yes | 0 |

In both sessions `@smol` and `@tiny` resolved to the fixture provider, every assistant message came from it, and the emitted overlay held no `skillful` and no `disabledProviders` entry.
`omp config get` afterwards still read `skillful=true`, the operator's `smol`/`tiny`/`default` role values, and the project's `["ollama"]` list, so the scalar role values left the operator's arrays and other settings as omp loads them.
The executable launch regression checks the emitted `smol` and `tiny` values, the absence of `skillful` and `disabledProviders`, and `--no-title` for ship and scout launches and relaunches in Firstmate and another project, with an explicit and an implicit model; it also proves its own check rejects an overlay that plants either key.
These sessions do not exercise omp's fallback to its built-in `smol` and `tiny` choices when the worker's own model cannot be resolved.
All endpoints were local fakes, so these sessions' model calls cost USD 0.00; that says nothing about the supervising guard or the whole task.
The endpoint and scratch homes were stopped and removed; the emitted overlays and request records are retained in the run's evidence directory.
[`fm-spawn.sh --help`](../../bin/fm-spawn.sh) owns the ordinary-worker helper-role contract, its spend boundary and its operator-config residual.

## Secondmate busy contract

Verified 2026-09-22 on this host with Claude Code 2.1.278, OpenCode 1.18.31, Pi 0.86.1, and Grok 1.0.40.

A tmux-backed secondmate's active-turn gate reads the parent home's semantic busy record.
Launches of opencode, pi, pi-signed, and omp arm that record and load the same hook or extension an ordinary worker uses, and those hooks do not touch the parent's turn-ended marker.
A Claude secondmate arms the same record through busy hooks in the parent home's `state/<id>.claude-settings.json`, passed as Claude Code's `--settings` file, and does not write the mate home's `.claude/settings.local.json`.
That `--settings` load and the merge of its hook entries with the home's own hooks rest on Claude Code's documentation (<https://code.claude.com/docs/en/cli-reference>, <https://code.claude.com/docs/en/hooks>) and not on a live run recorded in this section: the sample output below predates the `--settings` mechanism.
A Claude secondmate is the one exception on Stop: its home's tracked Stop guard is the only Stop writer, recording idle when it allows the Stop and busy when it blocks it into a continuation, because Claude runs Stop hooks in parallel.
Claude Code 2.1.278 was probed live in a scratch project with logging `UserPromptSubmit` and `Stop` hooks.
A synchronous Stop hook that exits 2 forced a continuation with no `UserPromptSubmit`, which is why the guard itself records busy when it blocks.
An `asyncRewake` Stop hook that exited 2 six seconds after the turn ended woke a new turn, and `UserPromptSubmit` fired 45ms after that hook exited.
So a secondmate turn started by the Stop auto-arm reopens busy through the same `UserPromptSubmit` hook as a typed prompt, and the auto-arm needs no busy writer of its own.

```text
# asyncRewake probe                # synchronous block probe
ups    1790092380.194370578        ups   1790092417.676751768
stop   1790092380.968402195        stop  1790092418.684176531
rewake 1790092386.979819188        block 1790092418.692480013
ups    1790092387.025050498        stop  1790092419.717886938
stop   1790092388.953108486
```
Codex stays unverified.
Grok keeps its rendered-tail verdict and gets no parent turn-end hook.
Cursor's transcript sidecar is written for a secondmate the same way it is for an ordinary worker, and this host has no Cursor agent binary, so that path was not started.
Kimi stays unarmed, and a secondmate still gets no parent turn-end token.

The portable regression is `tests/fm-busy-adapter-wiring.test.sh`.
It spawns those harnesses through the real `bin/fm-spawn.sh --secondmate` path on a fake tmux pane, drives the generated hook or extension, and runs the stall gate while the record is busy and again after it goes idle.

The live guard is `tests/fm-secondmate-busy-contract-live-e2e.test.sh`.
It runs by default wherever tmux is installed.
`FM_SECONDMATE_BUSY_LIVE=1` forces an absent binary to fail rather than skip.
The spawn pane is a sleeper, so the launch brief is never delivered to a model.
Each installed armed harness is then started for real, with no prompt and no keystrokes.

```sh
bash tests/fm-secondmate-busy-contract-live-e2e.test.sh
```

```text
# claude 2.1.278 (Claude Code): real process stayed up; pane tail classify=busy fm-spawn
ok - claude 2.1.278 (Claude Code): a tmux secondmate spawn arms a busy verdict the active-turn gate can see
# opencode 1.18.31: real process stayed up; pane tail classify=busy fm-spawn
ok - opencode 1.18.31: a tmux secondmate spawn arms a busy verdict the active-turn gate can see
# pi 0.86.1: real process stayed up; pane tail classify=unknown launch-prompt
ok - pi 0.86.1: a tmux secondmate spawn arms a busy verdict the active-turn gate can see
# skip: pi-signed is not installed on this machine, so its secondmate busy contract is unverified here
# skip: omp is not installed on this machine, so its secondmate busy contract is unverified here
ok - grok grok 1.0.40 (eb1a2256660d) [stable]: secondmate spawn stays unarmed and does not emit a parent turn-end
# skip: codex is not installed on this machine, so its secondmate busy contract is unverified here
# checked 4 harness(es); absent: pi-signed omp codex
ok - secondmate busy contract live guard checked every installed harness
```

Pi's real parked pane classified `unknown launch-prompt`.
That is the launch-prompt backstop: the same spawn's record classified `busy fm-spawn` for a non-prompt mid-turn tail, which is what the active-turn gate reads while a turn is in progress.

## Codex hook trust

Verified 2026-09-16 on codex-cli 0.151.0, macOS arm64, in a fresh linked worktree of this repository.

Codex gates hooks it has no persisted trust for behind an interactive modal.
A crewmate launch built by `bin/fm-spawn.sh` was driven under a real PTY and stopped there before the brief was ever submitted:

```text
Hooks need review
12 hooks are new or changed.
Hooks can run outside the sandbox after you trust them.
> 1. Review hooks
  2. Trust all and continue
  3. Continue without trusting (hooks won't run)
Press enter to confirm or esc to go back
```

The selection starts on "Review hooks", which is neither trusting nor declining, and Firstmate's key plane carries only Enter, Escape, and C-c with no arrow navigation, so the selection cannot be moved.
That count covers every hook Codex had no persisted trust for, drawn from both the machine's own `~/.codex/hooks.json` and this repository's tracked `.codex/hooks.json`.
Writing Codex's own trust store to pre-accept the modal would record an operator consent that was never given, so it is not an option either.

`codex --help` documents `--dangerously-bypass-hook-trust` as "Run enabled hooks without requiring persisted hook trust for this invocation", which RUNS the untrusted hooks.
That is the opposite of what an unattended worker needs, so the control used is the hook feature flag:

```sh
codex features list | grep '^hooks'
codex --disable hooks features list | grep '^hooks'
codex --disable no_such_feature features list
```

```text
hooks                                    stable             true
hooks                                    stable             false
Error: Unknown feature flag: no_such_feature
```

The last arm is what makes the control safe to depend on: an unknown feature name is a hard error, so a release that renames or drops the flag fails the launch loudly instead of silently restoring the modal.

The same launch with the hook layer disabled reached the composer with no modal, answered the prompt, and fired the turn-end program that rides the launch rather than any hook:

```sh
codex --dangerously-bypass-approvals-and-sandbox --disable hooks \
  -c "notify=[\"bash\",\"-c\",\"touch $TURNEND\"]" "Say ACK and stop."
```

```text
> Say ACK and stop.
- ACK, captain.
$ ls "$TURNEND"
<turn-end file present>
```

`tests/fm-codex-hook-layer-live-e2e.test.sh` is the command that refreshes this record.
It captures the launch `bin/fm-spawn.sh` actually builds, replays those exact flags against the installed Codex, and fails naming the harness and version if the hook layer comes back on.
It spends no model tokens, so it runs by default wherever Codex is installed.
The portable half, `tests/fm-spawn-dispatch-profile.test.sh`, pins the split the launch template makes: a crewmate launches hook-free while a secondmate, which runs a primary session on this repository's own project hooks, keeps them.

## Composer classification matrix

The shared composer classifier (`bin/fm-composer-lib.sh`, `fm_composer_classify_screen`) owns every composer shape fleet-wide; each backend contributes only a capture and a capability descriptor.
The live half of that guarantee was verified on 2026-08-10 from an already-trusted checkout at the branch's final validated head, against every installed harness then covered by the empty-composer matrix on tmux 3.6a, macOS arm64, on an isolated private socket, with no prompt submitted to any harness.
An earlier untrusted-worktree run left Claude, Grok, and Muse unverified because the guard treats first-launch trust dialogs as an unreadable-composer state and never confirms them; this trusted-checkout rerun supersedes those missing results.

```sh
FM_COMPOSER_MATRIX_LIVE=1 tests/fm-composer-matrix-live-e2e.test.sh
```

Observed output:

```text
ok - claude (2.1.227 (Claude Code)): real idle composer classifies empty
ok - codex (codex-cli 0.146.0): real idle composer classifies empty
ok - opencode (1.14.46): real idle composer classifies empty
ok - pi (0.84.0): real idle composer classifies empty
ok - grok (grok 1.0.0 (3cd0d0cbcebe)): real idle composer classifies empty
# harness absent, not verified here: kimi
ok - muse (Muse Code 0.1.0 (0.1.0-R708.1)): real idle composer classifies empty
ok - strict posture live: a blank shell row classifies unknown and injection defers
ok - zellij (zellij 0.44.0): unrelated pane change never confirms delivery (verdict: unknown)
ok - live composer-matrix guard verified 8 live surface(s)
```

All six installed harnesses' real idle composers reached a proven `empty` (Claude auto-updated to 2.1.227 between the audit and this rerun, so the shipped classifier is proven against the newer release as well), including Pi through the tmux foreground-process identity probe, Grok through the titled-bottom-border tolerance, and OpenCode through the left-bar shape; Codex and OpenCode first parked on vendor update-available modals that the strict classifier correctly refused until the guard's single non-submitting Escape dismissed them.
The strict blank-row posture held live (a blank shell row deferred injection), and a zellij pane changing for reasons unrelated to submission never confirmed a delivery, replacing the retired content-diff heuristic's false positive.
Kimi was not installed on the verification machine; its bordered shape is pinned by the portable byte-capture regressions in `tests/fm-composer-lib.test.sh`, which also carry the other five adapters' capability profiles for every harness under both a UTF-8 locale and `LC_ALL=C`.
This guard is the refresh command after an upgrade to any matrix-covered harness; rerun it and update the versions above rather than trusting this table across releases.
The 2026-08-23 steering-inbox doorbell run observed grok 1.0.5's idle composer classifying `unknown` (and sometimes pending-family), never `empty`.
Issue #3436's recorded idle capture reproduced the cause on 2026-09-14: Grok 1.0.5 renders the titled bottom border three columns wider than its aligned top and content rows, so the cursorless Herdr profile rejected the otherwise complete box as ambiguous.
The classifier now accepts only that exact three-column overhang (`FM_COMPOSER_GROK_TITLE_OVERHANG` in `bin/fm-composer-lib.sh`) carrying a typed `Grok <model> (<effort>)` title; the portable regressions feed the real capture through both the shared Herdr capability profile and `fm_backend_herdr_composer_state`, and prove idle is `empty`, typed content is `pending`, and an unrecognized oversized title remains `unknown`.
Grok was not installed on the verification machine for this 2026-09-14 change, so the live guard still owes a refresh against the current release rather than treating the portable capture as current live evidence; the three-column width is not live-verified and may need adjustment if Grok's title rendering changes or scales with title length.
This closes only #3436's idle-composer-misclassification symptom (Grok/Herdr composer read `unknown` instead of `empty`, blocking away-mode injection). The issue's second symptom - a leftover watcher never yielding and never being taken over or refused at AFK start - is unrelated to composer classification and is tracked separately in #2270, where #3436's reproduction serves as corroborating evidence.
Cursor is deliberately outside this cursor-anchored empty-composer matrix because its terminal cursor is parked outside the composer; tmux's Cursor-specific, process-identity-gated cursorless fallback is covered by the [Cursor Agent CLI](#cursor-agent-cli) section's separate live evidence and drift guard.

`zellij action dump-screen --pane-id <id> --ansi` was verified at zellij 0.44.0 to preserve ANSI styling (real Claude Code rendered inside a zellij pane dumped `ESC[m` `❯` U+00A0 for its idle composer row), which is the capability the zellij composer classifier reads.

### 2026-10-02 omp 18.4.10 borderless effort hint

The same live owner-recovery run above captured omp's otherwise empty borderless composer as a `❯` row followed by a right-side `⇧⇥ to change thinking effort` hint and the omp status row.
The shortcut keys were `SGR 38;2;0;180;255`, followed by a normal-colour space and a muted explanation in `SGR 38;2;107;114;128`.
The shared ghost extractor correctly kept the bright keys while dropping the explanation, so the first divergent stage was the remnant classification, not capture or ghost stripping.
[`bin/fm-composer-lib.sh`](../../bin/fm-composer-lib.sh)'s shared row-content boundary owns the styled-hint proof used by both classification and selected-content extraction.
The behavioral regressions in `tests/fm-composer-lib.test.sh` cover empty and draft-bearing extraction, wrapped drafts, human shortcut-like input, unrelated ghost text, and hint disappearance; `tests/fm-backend-zellij.test.sh` exercises public submission with the hint retained, disappeared, or beside wrapped payload text.
Real typed copies remained `pending` and public exit refused without clearing them on both tmux and Herdr; busy drafts also read `pending`, and a real slash popup refused as `unknown` on tmux and `pending` on Herdr.
The Herdr busy capture showed a native `Steering · 1` queue while the real model remained working; the queued reconciliation instruction did not change the owner's restricted authority.

The affected omp arm of `tests/fm-composer-matrix-live-e2e.test.sh` was exercised against the real installed binary in a helper-owned private tmux server:

```text
ok - omp (omp/18.4.10): real idle composer classifies empty
ok - omp (omp/18.4.10): the same idle pane read cursorless is not pending (verdict: empty)
ok - omp (omp/18.4.10): typed effort-hint copy remains protected as pending
```

The portable `tests/fm-composer-lib.test.sh` and `tests/fm-composer-ghost.test.sh` runs passed, including bright hint-like drafts, multiline input, busy/queued input, popup refusal, plain boxed drafts, and both locale profiles.
The existing full matrix command above refreshes installed-harness evidence; this focused refresh does not claim new native results for its other harnesses.

### 2026-09-20 claude 2.1.236 statusLine footer through Herdr

Verified on 2026-09-20 on macOS arm64 (Darwin 25.6.0) against Claude Code 2.1.236 running as Firstmate workers in Herdr 0.8.0 panes, read through Herdr's ANSI capture with its exact capability descriptor (`styled=1`, `cursor=0`, `identity=1`, `rows=20`).
Claude 2.x draws its composer as a bare `❯` + U+00A0 row between two solid `─` rules, and this home's configured statusLine plus Claude's permission-mode hint render on the two rows directly below the closing rule.
The statusLine's first glyph is `→` (U+2192), which is Cursor's own prompt glyph, so the cursorless "bottom-most shape wins" rule selected the statusLine as a bare composer at `kind=bare first=18 last=19` within the 20-row tail, read the statusLine and the hint row as wrapped typed input, and answered `pending` on a composer holding nothing.
`fm_task_inbox_ring` (`bin/fm-task-inbox-lib.sh`) defers on exactly that verdict, and `bin/fm-watch.sh`'s re-ring calls the same function, so both the first doorbell and every retry were skipped and the worker never saw the steer.

The capture is a read-only `herdr pane read <pane> --source recent --format ansi` of five live worker panes; each 20-row tail is fed to the shared classifier with the descriptor above, resolving the lazy identity sentinel with the pane's real `claude<TAB>idle` identity:

```sh
herdr --session default pane read w83:p2 --source recent --lines 200 --format ansi > claude-2.1.236-idle-herdr.ansi
bash -c '. bin/fm-composer-lib.sh
  caps=$(printf "styled=1\ncursor=0\nidentity=1\nrows=20")
  cap=$(tail -n 20 claude-2.1.236-idle-herdr.ansi)
  v=$(fm_composer_classify_screen "$caps" "$cap")
  [ "$v" != need-identity ] || v=$(fm_composer_classify_screen "$caps" "$cap" "" "$(printf "claude\tidle")")
  printf "%s\n" "$v"'
```

Observed output across the five live panes before the fix and then after it, in pane order `w83:p2`, `w84:p2`, `w87:p2`, `w7R:p2`, `w7W:p2`:

```text
pending pending pending pending pending
empty   empty   empty   pending pending
```

Three of the five composers were genuinely empty and every one of them was refused; the two that stayed `pending` after the fix really did hold text, and the extracted content names it exactly (`<65;77;27M` and `<65;77;27M5;77;27M`, stray SGR mouse reports left in the composer by a click in the pane).
That extraction is the disconfirming measurement: before the fix the extracted "pending text" for an empty composer was the statusLine itself (`bloomandhuda26 git:(...)× | Opus 5 (1M context) | ctx [█░░░░░░] 15% | ... ⏵⏵ bypass permissions on (shift+tab to cycle) · ← 1 agent`), never anything from the composer row, so the pane was never the disagreement - the judgement of it was.
The same panes accepted `fm_backend_send_text_submit` at the same moment because herdr's submit core confirms delivery from native `agent get` state and only falls back to the composer verdict when that state stays idle, so the working path never asked the question the doorbell's pre-send gate asks.

`test_matrix_claude_arrow_statusline_footer` in `tests/fm-composer-lib.test.sh` carries the shape with its statusLine and hint rows, and pins the two protections the fix must not remove: real unsubmitted text in that same composer under that same statusLine still reads `pending`, and so does the stray mouse report.
`test_composer_footer_demotion_needs_a_proven_pair` pins the three bounds of the demotion - a blank row ends the footer zone, a separator pair that closed over no agent-glyph row demotes nothing, and Cursor's half-block-bounded `→` composer is untouched - plus the strict posture that an unanchored statusLine row alone never proves an empty composer.
The footer zone is a property of any envelope a glyph row inside it proves, not of the separator pair specifically, so the same statusLine footer under claude's BORDERED composer (the shape a wide pane renders) is demoted identically; `test_composer_footer_zone_is_shape_independent` carries that box shape, asserts the statusLine is never the extracted composer content, and pins both counterweights - typed text inside that same box under that same footer still reads `pending`, and codex's startup banner, which holds no glyph row and therefore proves nothing, still yields to the live bare row drawn contiguously below it.

The demotion is deliberately ASYMMETRIC: `empty` is the only verdict that authorizes `fm-send` to type into a pane, so the rule may move a verdict toward refusing but never toward `empty`.
It therefore counts a footer zone only when every row in it is demonstrably furniture - omp's status row, a braille animation row, claude's permission-mode hint row (`⏵⏵ bypass permissions on`), or a row leading with an agent glyph OTHER than the one that proved the envelope, which is what the `→` statusLine is on a `❯` claude pane.
A run containing unclaimed activity (`Working on request...`, `→ ran npm test (3 failures)`) is not furniture in either row order and keeps invalidating the envelope above it, and a row leading with the SAME glyph the envelope was proven by (`❯ my typed draft`) is a live composer that keeps winning, so a visible draft is never overwritten.
`test_composer_footer_zone_refuses_rather_than_allows` pins both directions on the bordered-box and separator-pair shapes.

Coverage is the bordered box and the separator pair, the two shapes claude 2.x renders. The opencode left bar is wired into the same rule but is **unexercised**: every left-bar row this repo records leads with plain text, and opencode's own prompt character is `>`, a shell glyph deliberately outside the agent set, so no opencode shape recorded here can prove a left-bar envelope or open a footer zone beneath one.

The live refresh for this entry is the cursorless arm added to the composer-matrix guard, which re-reads each harness's already-proven-idle pane the way every non-tmux backend reads it and fails naming the harness and version when that read is `pending`:

```sh
FM_COMPOSER_MATRIX_LIVE=1 tests/fm-composer-matrix-live-e2e.test.sh
```

On 2026-09-20 that guard could not reach its new arm for either installed harness, and the same failures reproduce on the unmodified library: bare `claude` 2.1.236 opens the session picker rather than a session, and the guard's mid-budget Escape then quits it, while codex-cli 0.147.0 parks on a hooks-trust modal the guard correctly refuses to confirm.
The Herdr captures above are therefore this entry's live evidence, and the guard's claude arm owes a separate repair before it can refresh it.

### 2026-09-15 codex-cli 0.154.0 idle starfield and status footer through Herdr

Verified on 2026-09-15 on macOS arm64 (Darwin 25.5.0) against codex-cli 0.154.0 (model gpt-6-astra, fast mode) running as a Codex second mate inside a Herdr pane, read through Herdr's ANSI capture with its exact capability descriptor (`styled=1`, `cursor=0`, `identity=1`, `rows=20`).
Idle, codex 0.154 animates a braille starfield on the row above its bold `›` prompt row, on the `›` row behind the SGR-2 dim `Ask Codex to do anything` placeholder, and on the row below it, then draws a status footer reading `gpt-6-astra high fast · ~/Projects/purser · Launch Purser desk brief`.
The starfield cells are truecolor greys whose luminance runs from roughly 66 to 165, so the cells above the 128 ghost ceiling survive ghost stripping, and the footer is bright, non-blank, and carries no structural edge.

The capture is a read-only `herdr pane read <pane> --format ansi` of the live pane; its 20-row tail is fed to the shared classifier with the descriptor above:

```sh
herdr pane read w4Z:p2 --format ansi > codex-0.154-idle-herdr.ansi
bash -c '. bin/fm-composer-lib.sh
  caps=$(printf "styled=1\ncursor=0\nidentity=1\nrows=20")
  fm_composer_classify_screen "$caps" "$(tail -n 20 codex-0.154-idle-herdr.ansi)"'
```

Observed output on the same capture before the fix (`bin/fm-composer-lib.sh` at b85e28b5) and then after it:

```text
pending
empty
```

Before the fix the bare `›` shape extended its wrap region over the two rows beneath the glyph (`kind=bare first=17 last=19` within the 20-row tail), read the surviving starfield cells and the footer as wrapped typed input, and answered `pending`.
The steering doorbell (`fm_task_inbox_ring` in `bin/fm-task-inbox-lib.sh`) defers on exactly that verdict, so every ring for the pane was recorded as skipped and the marked request was reported as a missed delivery.
After the fix, braille-only rows bound the wrap region (the status footer sits beneath the starfield row, so the region never reaches it), starfield cells behind the placeholder are stripped from the glyph row, and the same capture reads `empty` under the Herdr and Zellij styled profiles and with a tmux cursor on the glyph row, while a plain (`styled=0`) capture still reads `unknown`, never `pending`.
A second read-only capture of the same pane, taken during the fix with a bright starfield cell drawn between the `›` and the placeholder, read `pending` before and `empty` after as well.
`test_matrix_codex_idle_starfield_furniture` in `tests/fm-composer-lib.test.sh` carries both samples byte-for-byte, the divergence (the same screen with letters in place of the starfield reads `pending`), and the over-stripping negatives (wrapped typed input, braille mixed with text, a typed row with a middle dot, and the footer or a starfield row alone).

The live guard that refreshes this entry launches the installed codex idle in an isolated tmux server and asserts `empty` through both the cursor-anchored tmux read and the cursorless styled read Herdr and Zellij use, naming codex and `codex --version` on failure; it is default-on wherever codex and tmux are installed and spends no tokens:

```sh
tests/fm-composer-codex-idle-live-e2e.test.sh
```

The verification machine runs its fleet on Herdr and has no tmux installed, so on 2026-09-15 that guard reported `skip: live: tmux absent` there, and the Herdr capture above is this entry's live evidence.
The guard also notes whether the starfield and the placeholder were actually drawn during its read, because codex need not animate them under every model or mode; a refresh on a tmux host should record that note beside the verdict rather than assume the starfield was exercised.

### 2026-10-06 omp box composer through Herdr

Verified on 2026-10-06 on macOS arm64 against omp 18.6.3 in an isolated Herdr 0.9.1 lab session, read through Herdr's ANSI capture with its exact capability descriptor (`styled=1`, `cursor=0`, `identity=1`).
[`fm-spawn.sh --help`](../../bin/fm-spawn.sh) owns the session composer pin; the remaining user configuration selected `box` in this verification.
omp live-reloads every `--config` overlay file it was started with: an idle worker launched with the overlay pinning `borderless` drew a bare `❯` row, and removing the `shape` line from that file in place made the same worker redraw as the box shape within seconds, with no restart.
The observed empty single-line composer had its status in the top border and its last input row folded into the bottom border:

```text
╭── π > ◒ GPT-6.1-Sol 🙈 > 🌳 firstmate/firstmate > ⑂ fm/fm-model-index > … 🆔 01a111e1 ──╮
╰─                                                                                     ─╯
```

Typed text appears in the folded row (`╰─ hello world typed text ─╯`), wrapped text takes `│ … │` rows above it, and the empty row shows a right-aligned `⇧⇥ to change thinking effort` hint whose key glyphs are bright and whose words are dim italic (luminance 113, below the default ghost ceiling of 128).
The current classification and plain-hint safety boundary is owned by [Composer and injection safety](../herdr-backend.md#composer-and-injection-safety); exact container predicates are owned by `bin/fm-composer-lib.sh`.
`test_matrix_omp_box_composer` and `test_omp_box_requires_omp_identity_and_complete_shape` in `tests/fm-composer-lib.test.sh` carry the captured idle screen and the captured typed, wrapped, and hint rows.

The live guard launches the installed omp idle with the box shape pinned in a guarded Herdr lab and drives the public lifecycle commands.
It now verifies that direct native launches remain unmanaged and that interrupt, exit, and ordinary relaunch preserve their live PID, screen, draft, endpoint, instructions, and dirty work.
After guarded lab teardown, cleanup waits up to 10 seconds for the captured native PID/start incarnation to exit before removing its private worktree and overlay. Failed teardown, uncaptured launch identity, or unconfirmed exit retains the private tree and fails the test, including on early failures.
The default-on checks spend no tokens wherever omp, herdr, jq, and python3 are installed:

```sh
FM_OMP_COMPOSER_BOX_LIVE=1 tests/fm-omp-composer-box-live-e2e.test.sh
```

The shared capability gate owns explicit enable/disable and missing-tool behavior.
The historical lifecycle-success output below predates the current ownership boundary; the model-consuming relaunch option has been removed.

Observed output:

```text
ok - live omp box composer: omp (omp/18.6.3) on herdr 0.9.1 draws the box shape (status in the top border, folded last row) in isolated session fm-lab-omp-composer-box-26478-21255
ok - live omp box composer: omp (omp/18.6.3) on herdr 0.9.1 idle empty composer reads empty through the production Herdr adapter
ok - live omp box composer: omp (omp/18.6.3) on herdr 0.9.1 reads a typed draft pending and fm-control exit refuses it by name without typing
ok - live omp box composer: omp (omp/18.6.3) on herdr 0.9.1 fm-control exit stops the idle box-shaped worker and preserves its endpoint
ok - live omp box composer: omp (omp/18.6.3) on herdr 0.9.1 fm-control relaunch replaces the box-shaped worker with a live agent in the same endpoint
```

With the classifier change reverted, the same run stopped at `an idle empty box composer read 'unknown', not empty`.

### 2026-10-06 claude titled top border through Herdr

Verified on 2026-10-06 on macOS arm64 against Claude Code 2.1.292 in an isolated Herdr 0.9.1 lab session, read through Herdr's ANSI capture with its exact capability descriptor (`styled=1`, `cursor=0`, `identity=1`).
Claude draws the session's name inside the prompt box's top rule once the session has one: `claude --name <name>`, `/rename`, a hook-supplied session title, or the title it generates from the first prompt.
The observed idle composer, with the title right-aligned in the top rule and a plain closing rule:

```text
──────────────────────────────────────────── Firstmate operational input waiting read Users charlesabrooker treehouse ─
❯
───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
```

The operator safety contract is owned by [Composer and injection safety](../herdr-backend.md#composer-and-injection-safety); exact titled-rule predicates and rule-pair content handling are owned by [`bin/fm-composer-lib.sh`](../../bin/fm-composer-lib.sh).
The focused regressions in [`tests/fm-composer-lib.test.sh`](../../tests/fm-composer-lib.test.sh) cover:

- `test_matrix_claude_titled_top_border` and `test_claude_titled_top_border_needs_glyph_proof_and_exact_shape`: idle, typed, and refused titled-border shapes.
- `test_multiline_rule_pair_retains_all_interior_rows`: blank and ordinary continuation rows, including a pasted `❯` after `❯ keep this unsent text`.
- `test_rule_pair_continuations_never_prove_empty`: ambiguous rule continuations and literal side characters in titled, plain, and identity-backed Pi pairs.
- `test_rule_pair_ambiguity_is_candidate_scoped`: historical indent mismatches, adjacent rule pairs, and pasted titled rules do not poison a newer live composer; ambiguity in the selected pair still refuses classification and extraction.
- `test_rule_pair_pasted_containers_remain_literal`: complete pasted box families, folded and multiline omp boxes, left bars, and newer genuine composers.
- `test_rule_pair_braille_is_literal_content`: singleton and multiline Braille drafts and empty single-line pairs.

The recorded focused test and direct classifier/extractor smoke passed, including cursor and cursorless profiles in both locales; the concrete multiline draft extracted as `keep this unsent text ❯`.
These portable results do not establish live coverage for multiline, pasted-container, or Braille drafts.
The live guard includes multiline content and exit-refusal checks, but the recorded live output below predates those checks.

On 2026-10-07, the focused composer suite passed with every draft-preservation regression intact.
A direct classifier smoke changed the reported historical-example/live-composer capture from `unknown` before the fix to `empty` after it.
An executable guard-preparation smoke used real Git fixtures and trust registration with a disposable lab transport and model-free launch probe.
It verified isolated trust, unchanged symlinked operator files, file-backed and simulated default/custom Keychain authentication, explicit and empty OAuth overrides, legacy configuration, and secure-storage overrides.
This smoke stopped after the initial launch; it did not rerun real Herdr, Claude, doorbell, or lifecycle behavior.

The saved live historical-example capture with Claude's slash menu above the titled opener reproduced `unknown` classification and refused `/exit` extraction.
After excluding glyph carry from a candidate implicitly reopened by a recorded closing separator, replaying that capture produced `pending` and extracted exactly `/exit` across cursor and cursorless profiles in UTF-8 and `LC_ALL=C`.
`test_titled_rule_pair_ignores_outside_glyph_after_recorded_closer` covers the outside-menu boundary with empty and nonempty live composers; the existing selected-envelope ambiguity and draft-preservation cases remain in the focused composer regression file.
This replay exercises the production classifier and extractor on actual terminal output; it is not a new live-worker lifecycle run.
The focused `tests/fm-composer-lib.test.sh` run passed, including the new boundary regression and all existing draft-preservation and selected-ambiguity checks.

The live guard that refreshes this entry launches the installed claude idle with a session name in a guarded Herdr lab and drives the public lifecycle commands.
For prerequisites, token-spending opt-ins, subscription-only relaunch, and configuration isolation, see the [guard's header](../../tests/fm-claude-titled-composer-live-e2e.test.sh).

```sh
FM_CLAUDE_TITLED_COMPOSER_LIVE_SEND=1 FM_CLAUDE_TITLED_COMPOSER_LIVE_RELAUNCH=1 tests/fm-claude-titled-composer-live-e2e.test.sh
```

Observed output (the run with the doorbell proof and the run with the relaunch proof were separate invocations):

```text
ok - live claude titled border: claude (2.1.292 (Claude Code)) on herdr 0.9.1 draws the session title in the prompt box's top border in isolated session fm-lab-claude-titled-li-74828-13064
ok - live claude titled border: claude (2.1.292 (Claude Code)) on herdr 0.9.1 idle empty composer reads empty through the production Herdr adapter
ok - live claude titled border: claude (2.1.292 (Claude Code)) on herdr 0.9.1 reads a typed draft pending and fm-control exit refuses it by name without typing
ok - live claude titled border: claude (2.1.292 (Claude Code)) on herdr 0.9.1 fm-send doorbell reaches the titled-border worker, which acts on the record and acknowledges it
ok - live claude titled border: claude (2.1.292 (Claude Code)) on herdr 0.9.1 fm-control exit stops the idle titled-border worker and preserves its endpoint
ok - live claude titled border: claude (2.1.292 (Claude Code)) on herdr 0.9.1 fm-control relaunch replaces the titled-border worker with a live agent in the same endpoint
```

With the classifier change reverted, the same run stopped at `an idle empty titled-border composer read 'unknown', not empty`.

### 2026-10-06 omp injected text through Herdr

Verified on 2026-10-06 on macOS arm64 against omp 18.6.3 (reproduction) and omp 18.7.0 (guard run) in isolated Herdr 0.9.1 lab sessions, with the box composer shape pinned and the omp watch extension loaded from a lab checkout.
Three behaviors of omp left Firstmate-injected text unsubmitted or unseen in a lane's composer; each is vendor behavior, so this entry records what omp does and the guard that keeps the handling honest.

- **Interrupt restores a queued wake.**
  A watcher wake the extension delivered with `sendUserMessage(..., { deliverAs: "followUp" })` while a turn was running was shown as a queued message.
  One Escape (the key `bin/fm-control.sh <id> interrupt` sends) put the wake text back into the composer instead of delivering it, and no turn consumed it.
  The composer then read `pending`, the lane read idle, and a bare Enter submitted the wake, which the lane then handled.
  omp joins restored messages and any operator draft with a blank line (`<wake>` blank line `<draft>`).
  [Watcher continuity](../watcher-continuity.md#omp-restored-wake-recovery) owns current recovery behavior and known limits; [architecture](../architecture.md#event-driven-supervision) owns parent alarm and idle-ring eligibility.
- **A working lane's box composer is readable.**
  While a turn runs, the box top border carries a braille spinner frame and the elapsed time (`╭── ⠦ 13s > ◔ GPT-6-Astra …`) instead of the idle `π >` identity.
  The shared classifier used to read that border as `unknown`, so a doorbell typed into a working lane could not be seen as unsubmitted and the adapter's submit never retried a dropped Enter.
  The border is now an omp identity, an empty working composer reads `empty`, and typed text reads `pending`, wrapped or not.
  A second Enter on an empty composer while queued messages exist aborts the running omp turn (omp's empty-submit rule), so the adapter re-reads a pending verdict once before it may retry.
- **A descendant omp must not take the markers.**
  An `omp --print` child that a turn ran loaded the same `.omp/extensions` from the same directory, wrote its own pid into `state/.omp-turnend-extension-loaded`, and died, leaving the supervision proof reading `not loaded` under a healthy session.
  [Extension supervision proof](../turnend-guard.md#extension-model) owns exact-lock marker and watcher ownership, including load-time marker writes before a live lock exists.
  The current live guard requires a fresh lab-local success record written only after the child command succeeds and both marker PIDs match the session lock PID, before the parent can repair them at its next turn boundary.
  It checks both markers again after the parent resumes and brackets busy-composer observations with agent liveness and Herdr's process-validated native busy state, checking that evidence immediately before adapter submission.
  Rendered delivery-busy readers recognize both the spinner-bearing box border and the `⎋ Waiting …` row, including when no harness identity is available.
  An empty working editor remains readable as `empty`, but the away-mode daemon defers injection until the turn is idle.

`tests/fm-omp-harness-watch.test.sh` carries restored-wake editor recovery, descendant sessions, and marker self-repair; `tests/fm-composer-lib.test.sh` carries working-box fixtures captured during this verification; backend submit regressions carry dropped-Enter and stale-frame reread protections, and `tests/fm-wake-queue.test.sh` carries the ordinary stalled-loop alarm and idle-ring boundaries.

The live guard that refreshes this entry submits real prompts and stays opt-in.
Because production no longer queues watcher work while busy, a fixture-only wrapper captures a real idle wake and queues the same tracked text through omp's vendor follow-up API during a running turn.
Both recovery probes require that text to be observed after Escape, then verify production's idle recovery send and the preserved editor before queue drainage or draft preservation can count as recovery proof.
If restoration is not observed, the probe retries from a fresh busy turn at most three times, then fails rather than accepting ordinary queued delivery as recovery.
Current queue-readiness and post-Escape restoration signals are described in [omp stranded wake text and the queue panel](#2026-10-08-omp-stranded-wake-text-and-the-queue-panel).

```sh
FM_OMP_WAKE_RESTORE_LIVE=1 tests/fm-omp-wake-restore-live-e2e.test.sh
```

The latest complete guard run, on omp 18.8.1, is recorded in [omp stranded wake text and the queue panel](#2026-10-08-omp-stranded-wake-text-and-the-queue-panel); it predates the fixture wrapper and queue-read delivery, so the current interactive restored-wake contract remains unproven live.
Historical output below predates that wrapper, its fresh queued-wake and post-Escape restoration assertions, pre-parent-repair marker check, successful child-command evidence, and current busy-state checks at observations and submission.
These results do not establish the current recovery contract; output for the removed parent Enter recovery is omitted.

```text
ok - live omp wake restore: omp (omp/18.7.0) on herdr 0.9.1 re-submitted a wake that Esc restored to the composer, and the lane handled it
ok - live omp wake restore: omp (omp/18.7.0) on herdr 0.9.1 left the operator's draft exactly as typed while it re-submitted the wake
ok - live omp markers: omp (omp/18.7.0) on herdr 0.9.1 kept both loaded markers on the session pid 34771 after a descendant omp ran
ok - live omp busy composer: omp (omp/18.7.0) on herdr 0.9.1 reads empty and pending while a turn runs
ok - live omp busy composer: omp (omp/18.7.0) on herdr 0.9.1 took an injected doorbell mid-turn and left the composer empty
```

### 2026-10-08 omp stale wake gating

Historical observation: verified on 2026-10-08 on macOS arm64 against omp 18.8.1, headless over its RPC protocol with the then-current real watch extension, the real wake queue and recovery marker, and the real `bin/fm-wake-drain.sh`.
In that recorded run only the watcher arm was a stand-in, and a scripted local OpenAI-compatible model answered every request, so no model tokens were spent.
The guard plays the lane's part by running the real drain and acknowledgement at the moments a lane would.

- **A lane's drain strands every queued headline.**
  With the historical disable setting (`FM_OMP_WAKE_HOLD_MAX_MS=0`, no longer supported), three watcher closes during a long turn were queued as three follow-ups.
  The lane drained and acknowledged all three rows inside that turn, and omp then started one wake turn per follow-up, each finding nothing to drain.
- **A held wake is delivered only to an idle lane that is still owed one.**
  With the gate on, the same closes produced no wake turn after the lane drained.
  When the lane did not drain during the long turn, exactly one wake turn followed, the lane drained inside it, and no further wake turn followed.

[Watcher continuity](../watcher-continuity.md#omp-stale-wake-gating) owns the current queue-read delivery contract.
The guard spends no model tokens, so it runs by default wherever omp is installed:

```sh
tests/fm-omp-stale-wake-live-e2e.test.sh
```

The output below belongs to the historical run, not a run of the updated contract or fixture.

```text
ok - live omp stale wake: omp (omp/18.8.1) delivered no wake turn after the lane drained and acknowledged every row inside a long turn (stale: no wake turn after the lane drained and acknowledged every row)
ok - live omp owed wake: omp (omp/18.8.1) delivered exactly one wake turn to a lane that had not drained, and none after the drain that turn ran (owed: one wake turn, and none after the drain it triggered covered every row)
ok - live omp control: omp (omp/18.8.1) with the gate disabled still shows the stale wake turns the guard exists to prevent (legacy: 3 stale wake turns without the gate)
```

The current control uses a small fixture-only legacy extension that deliberately queues watcher headlines without production gating; it does not patch or assert production source and does not use the old timing options. It fails the guard unless stale turns appear, so the other two scenarios cannot pass vacuously.
The guard drives omp's `isIdle()` as the extension context reports it; an omp release that changes that signal fails the guard naming the version.

Historical intermediate observation: on 2026-10-09, the guard passed against omp 18.8.1 on macOS arm64 with the subsequently replaced per-headline gate and fixture-only legacy control.
The current scripted model waits for the driver to release the long turn after the rows have been fired and, for stale/control scenarios, drained and acknowledged; elapsed startup or re-arm time cannot end that turn prematurely.
Focused executable watcher regressions also passed for initial delivery, editor recovery and draft preservation, mixed acknowledged-A/pending-B holds and replacement replay, unreadable idle state, and an hour-old busy hold. The real drain's focused queue regression passed exact payload, actor ownership, acknowledgement, literal serialization, failed-read, and marker-only checks.

```text
ok - live omp stale wake: omp (omp/18.8.1) delivered no wake turn after the lane drained and acknowledged every row inside a long turn (stale: no wake turn after the lane drained and acknowledged every row)
ok - live omp owed wake: omp (omp/18.8.1) delivered exactly one wake turn to a lane that had not drained, and none after the drain that turn ran (owed: one wake turn, and none after the drain it triggered covered every row)
ok - live omp control: omp (omp/18.8.1) with the fixture-only legacy injector still shows the stale wake turns the guard exists to prevent (legacy: 3 stale wake turns from the fixture-only ungated injector)
```

On 2026-10-09, the authorized queue-read design passed the real omp 18.8.1 RPC guard on macOS arm64: zero wake turns after an in-turn drain, exactly one owed wake naming the oldest payload and two additional rows, and three legacy control turns whose drains showed no rows. The public `--queued` regressions and shared classifier tests passed. Focused extension scenarios passed partial acknowledgements within one close, external recovery, legacy handoffs, late replacement callbacks, host checks and operational hand-backs, outstanding-token release at turn end and dropped preparation, query failure notices and retries, timeout recovery, slow queries, closes during an empty query, and editor draft preservation with fresh queued payloads. The interactive restore guard received a syntax check only; it was not run in this review round.

The current guard classifies wake turns with `tests/omp_wake_turns.py`. An empty wake turn requires a successful `fm-wake-drain.sh` result with captured string-valued stdout containing no TSV wake rows; `WAKE_ACK_REQUIRED` alone, including recovery-only acknowledgement through zero, does not prove a row was owed. Failed drain evidence is a failure; missing or non-string stdout is unmeasured, not an empty turn and not a passing measurement. The live guard uses the same classifier for its owed turn and each legacy control turn rather than labeling every injected headline stale.

### 2026-10-08 omp idle wake behind an advisor note

Verified on 2026-10-08 on macOS arm64 against omp 18.8.1 in isolated Herdr 0.9.1 lab sessions, with omp's advisor enabled and every model role served by a scripted local OpenAI-compatible model, so no model tokens were spent.
The scripted model answers "ack", except that the advisor gets one `advise` tool call, so the advisor posts its note after the turn ends.

- **An idle explicit follow-up waits behind an advisor note.**
  After an ordinary turn, and after a turn omp retried for an empty answer, `sendUserMessage(text, { deliverAs: "followUp" })` at an idle session started a turn at once.
  After the advisor posted its note, the same call left the message queued: the extension context read `isIdle()` true and `hasPendingMessages()` true, and no request reached the model until a later prompt.
  omp's idle auto-continue starts a follow-up-only turn only when the context ends in an assistant message or tool result, and the advisor note is a custom message.
- **The prompt flow starts the turn.**
  At that same idle state, `sendUserMessage(text)` without `deliverAs` started a turn at once, and omp flushed the stranded follow-up into the same turn.
  The prompt flow left an operator draft in the composer unsent.

[Watcher continuity](../watcher-continuity.md#omp-idle-wake-delivery) owns the resulting delivery contract.
The idle step of the live guard drives the extension under review on the installed omp with that scripted model:

```sh
FM_OMP_WAKE_RESTORE_LIVE=1 tests/fm-omp-wake-restore-live-e2e.test.sh
```

```text
ok - live omp idle wake: omp (omp/18.8.1) on herdr 0.9.1 started its own turn for a wake that reached an idle lane behind an advisor note and left the operator draft unsent
```

The same step run against the extension that queued every wake as a follow-up failed:

```text
not ok - omp (omp/18.8.1) on herdr 0.9.1: a wake reaching an idle lane behind an advisor note did not start a turn
```

The guard's later steps on omp 18.8.1 are recorded in [omp stranded wake text and the queue panel](#2026-10-08-omp-stranded-wake-text-and-the-queue-panel).

### 2026-10-08 omp stranded wake text and the queue panel

Verified on 2026-10-08 on macOS arm64 against omp 18.8.1 in isolated Herdr 0.9.1 lab sessions.
The idle-session steps use a scripted local OpenAI-compatible model and spend no tokens; the Escape steps use the real model.

- **Wake text typed into an idle composer is never submitted by omp.**
  A complete Firstmate watcher wake pasted into an idle session's composer without Enter stayed there for the whole 22 seconds observed, and no request reached the model, with the extension before this change.
  Nothing raises an event when text lands in an idle composer, so the extension has to look for it; its stranded-wake poll delivered the same text as its own turn and cleared only that wake.
- **omp does not redraw its follow-up queue panel for a follow-up an extension queues.**
  A wake queued with `sendUserMessage(text, { deliverAs: "followUp" })` behind a running tool call was absent from the `After yield` panel for the 26 seconds observed, yet Escape then restored it to the composer, so it was queued all along, and the extension context read `hasPendingMessages()` true.
  omp 18.8.1 refreshes the panel only from its input-submit, dequeue, compaction, and user `message_start` handlers, and the observation above shows none of them ran for the extension's queued follow-up.
  Its `queue_update` snapshot event was not delivered to an extension handler registered for it in the same lab.
  The guard's earlier panel parse could therefore not see the queued wake unless something else had redrawn the panel.
- **Escape restores every queued follow-up, and recovery takes one wake per run end.**
  The lane also queues its own outcome checks, so Escape can restore a signal wake and a `check:` wake together; the extension submits the first and the second returns after the next `agent_end`.
  A restored wake stays in the editor for about two seconds, while one rendered composer read through the pane took one to five seconds on this host, so the guard records omp's editor text through a lab-only probe extension and retains the pane reader as a second restoration signal.
  The restoration assertion accepts any watcher wake observed after Escape, not only the newly generated signal; the draft probe requires the draft in the same editor text.
  If restoration is not observed, the probe retries from a fresh busy turn at most three times, then fails rather than accepting ordinary queued delivery as recovery.
  Queue readiness requires the probe's fresh `hasPendingMessages()` answer, bracketed by busy-state and durable signal-row checks; the queue panel is not an acceptance signal, and screen captures remain available for failure diagnostics.

[Watcher continuity](../watcher-continuity.md#omp-stranded-wake-text) owns the delivery contract, and [restored-wake recovery](../watcher-continuity.md#omp-restored-wake-recovery) owns the wait on queued messages.
The guard exercises the extension under review on the installed omp:

```sh
FM_OMP_WAKE_RESTORE_LIVE=1 tests/fm-omp-wake-restore-live-e2e.test.sh
```

The stranded-wake step now reads the full editor through `fm_backend_herdr_composer_content` and requires the remainder to equal `operator draft beside the wake` exactly; the model log separately checks that the draft was not submitted.
The idle-session launch uses the same box overlay as the spawned lane so the full-editor reader can identify the composer independently of omp's default shape.
The guard also waits for the probe's fresh idle-context answer before typing setup prompts; the module-loaded marker and native idle report can appear before omp accepts input.
The recorded run below predates this stronger assertion: its bottom-row-only check could miss multiline wake text remaining above the draft.
It also predates [queue-read delivery](../watcher-continuity.md#omp-stale-wake-gating): at that time the stranded-wake poll submitted the composer copy as found, and restored-wake recovery re-submitted the exact wake.
The extension now removes that text and lets the queue read decide what is sent, and the restored-wake probes use the fixture-only wrapper described under [omp injected text](#2026-10-06-omp-injected-text-through-herdr) with the probe's `hasPendingMessages()` answer as queue readiness.
The stranded-wake step now requires the stranded text never to reach the model and the still-owed queue row to be delivered again in its place.
The guard in that combined form received a syntax check only; it has not been run live.

```text
ok - live omp idle wake: omp (omp/18.8.1) on herdr 0.9.1 started its own turn for a wake that reached an idle lane behind an advisor note and left the operator draft unsent
ok - live omp stranded wake: omp (omp/18.8.1) on herdr 0.9.1 delivered wake text an older wiring left unsent in an idle composer as its own turn, cleared only that wake, and left the operator draft as typed
ok - live omp wake restore: omp (omp/18.8.1) on herdr 0.9.1 re-submitted a wake that Esc restored to the composer, and the lane handled it
ok - live omp wake restore: omp (omp/18.8.1) on herdr 0.9.1 left the operator's draft exactly as typed while it re-submitted the wake
ok - live omp markers: omp (omp/18.8.1) on herdr 0.9.1 kept both loaded markers on the session pid 45643 before parent repair and after the parent resumed
ok - live omp busy composer: omp (omp/18.8.1) on herdr 0.9.1 reads empty and pending while a turn runs
ok - live omp busy composer: omp (omp/18.8.1) on herdr 0.9.1 took an injected doorbell mid-turn and left the composer empty
```

The strengthened guard passed every step on 2026-10-09 against omp 18.8.1 on Herdr 0.9.3, with the native Herdr integration installed in a disposable agent home and a scripted local model executing the real tools and drain acknowledgements.

The earlier guard run with the extension as it stood before this change stopped at the stranded-wake step:

```text
ok - live omp idle wake: omp (omp/18.8.1) on herdr 0.9.1 started its own turn for a wake that reached an idle lane behind an advisor note and left the operator draft unsent
not ok - omp (omp/18.8.1) on herdr 0.9.1: wake text left unsent in an idle composer was never delivered
```

The guard has no live step for the wait on a queue that never drains; `tests/fm-omp-harness.test.sh` covers it with a fake omp API.
Additional isolated live validation on 2026-10-09, with omp 18.8.1 on Herdr 0.9.3 and a scripted local model, reproduced this state through real omp APIs: Escape restored a tracked wake beside a draft, a non-turn-triggering custom message supplied the context tail, and an explicit follow-up remained queued while omp reported idle.
After the bounded wait, the extension submitted the wake alone, omp consumed the queued follow-up, and the editor retained exactly the unsent draft.
The before-change extension also reproduced the stranded older-wiring wake: it remained above the draft until the live check timed out; the changed extension delivered it and left exactly the draft.

### 2026-10-16 omp fallback chain

Verified on 2026-10-16 on macOS arm64 against omp 18.11.0, with the built-in `openai-codex` and `deepseek` providers pointed at scripted local servers through an isolated agent directory's `models.yml`, so no model tokens were spent.
The agent directory's `config.yml` carries the operator's Sol chain as it stood on 2026-10-09, `openai-codex/gpt-6.1-sol` to `deepseek/deepseek-v4-pro`, and one other chain, `deepseek/deepseek-v4-pro` to a lab-only route.
The guard drives `omp -p` with the tracked session overlay `.omp/fm-session-overlay.yml`, the overlay every Firstmate-launched omp session carries.

- **The incident reproduces without the overlay.**
  With the primary refusing, the global chain moved the session on to the weak model, which answered.
  That is how a lane recorded on Sol ended on `deepseek-v4-flash` through OpenRouter on 2026-10-09: the primary hit its usage limit, then the equal refused for credits.
- **The overlay chains Sol to direct DeepSeek Flash.**
  With a scripted `usage_limit_reached` answer and a retry-after of one hour, far above `retry.maxDelayMs`, the session moved to `deepseek/deepseek-v4-flash`, the run succeeded, and the live-model record followed the session to the stand-in.
  The guard requires a request to reach Flash, so an empty Sol chain fails it.
  The stop an empty chain caused in production on 2026-10-16, when both Codex accounts were out, is not exercised by the guard: omp stopped at its wait cap, `retry.maxDelayMs`, with the provider's usage-limit error.
  omp merges `--config` overlays key by key and replaces an array whole, so the overlay's Sol entry replaced the global Sol chain: the global chain's weak model received no request, and a session on the other chain's model still moved to that chain's route when its model refused.
- **A 500 moves the session too.**
  A 500 from a provider that still has quota also moved the session to the stand-in and the record followed it, so the chain applies on any eligible provider error, not only on a quota-out.
- **omp returns to the recorded model by itself.**
  `retry.fallbackRevertPolicy: cooldown-expiry` restores the original selector at the next prompt once its suppression window ends; it never steps back to an intermediate route, and a primary that is out of quota for days stays suppressed for days.
  The guard layers a lab-only chain after the tracked overlay (a later `--config` wins) so the fallback route answers slowly enough for the primary's window to end.
  A refusal classed as a concurrency limit is suppressed for 5 seconds, so the guard's second prompt ran on the primary again and the record followed.
  The overlay pins the policy, because a global `never` left the same session on its fallback in the control run.
- **A provider's own short `retry-after` never reaches the chain.**
  A 429 whose `retry-after` is a few seconds is waited out inside the provider call, so the session retries the same model and no fallback happens; only a refusal that surfaces to omp's retry layer, such as a long usage limit or a 402, moves a session.

`bin/fm-crew-state.sh` reads the live-model record (`bin/fm-omp-live-model.ts`) and adds `model-drift` and `run-error` components, so a session that moved or stopped is visible rather than silent.
The guard refreshes this entry after any omp upgrade and spends no tokens, so it runs wherever omp and python3 are installed:

```sh
FM_OMP_FALLBACK_LIVE=1 tests/fm-omp-fallback-chain-live-e2e.test.sh
```

```text
ok - omp (omp/18.11.0): control - the global Sol chain alone still falls to the weak model
ok - omp (omp/18.11.0): the overlay moves a Sol session whose usage window is out to DeepSeek Flash, and the record follows
ok - omp (omp/18.11.0): the overlay moves a Sol session whose provider answers 500 to DeepSeek Flash, and the record follows
ok - omp (omp/18.11.0): the overlay leaves another model's global chain in place
ok - omp (omp/18.11.0): with the overlay a fallen-back session returns to its recorded model at the next prompt even under a global fallbackRevertPolicy: never
ok - omp (omp/18.11.0): control - without the overlay a global fallbackRevertPolicy: never keeps the session on the fallback
```

### 2026-10-10 agy composer through Herdr

Verified on 2026-10-10 on macOS arm64 against agy 1.3.3 in isolated Herdr 0.9.1 lab sessions, read through Herdr's ANSI capture with its exact capability descriptor (`styled=1`, `cursor=0`, `identity=1`) and Herdr's native `agent get` identity.
agy draws a bare `>` row between two full-width `─` rules, with `? for shortcuts` below while idle and `esc to cancel` below during a turn.
Before the shape was taught, every captured state read `unknown`, so `bin/fm-control.sh exit` refused an idle worker at its composer-empty proof and `relaunch` stopped in its `stopping` phase with the old worker alive; the 2026-10-10 vernant-pr3228 review worker could not be moved between models for that reason.
The verdicts below are the shared classifier's answers on the screens captured live from agy 1.3.3, with the native status Herdr reported at each capture; the guard asserts the idle, pending, and never-empty rows against a live pane.

```text
idle                   identity=agy/idle     verdict=empty
pending-text           identity=agy/idle     verdict=pending
slash-popup            identity=agy/idle     verdict=unknown
turn-in-flight         identity=agy/working  verdict=unknown
idle-after-turn        identity=agy/idle     verdict=empty
```

With the classifier change reverted, the same states all read `unknown`.
The live guard drives a real agy through boot, draft, popup, one turn, and `bin/fm-control.sh exit`, and prints a `timing:` line per phase; its header owns the measured wait limits and their margins.
`tests/fm-composer-lib.test.sh` (`test_agy_rule_pair_composer`) carries the captured screens, including the identity and status combinations that must never read `empty`.
The guard submits one prompt, so it is opt-in:

```sh
FM_AGY_COMPOSER_LIVE=1 tests/fm-agy-composer-live-e2e.test.sh
```

A full `bin/fm-control.sh relaunch` of an idle agy worker to `gemini-3.8-flash-high` also completed against the same lab (`relaunched ... harness=agy ... model=gemini-3.8-flash-high`, journal `phase=complete`, `exit_result=stopped`), and the replacement pane read `empty`.
That run registered workspace trust through `bin/fm-agy-trust.sh` in the operator's real agy store, which a throwaway-HOME lab cannot avoid, so the committed guard stops at `exit`.
tmux has no agy identity probe, so an agy pane on tmux still reads `unknown`; that backend was not exercised here.

## Steering-inbox doorbell

On 2026-08-23, real workers followed the then-current drain-all doorbell on every installed verified harness, using tmux 3.6a, macOS arm64 and an isolated private socket, driving `bin/fm-send.sh` end to end with one mid-wait re-ring playing the watcher's role.
That observation predates the current record-specific [inbox contract](../../bin/fm-task-inbox-lib.sh); it does not establish ordered per-record delivery.

```sh
FM_SEND_INBOX_LIVE_E2E=1 tests/fm-send-inbox-doorbell-live-e2e.test.sh
```

Observed output (combined across the full run and the grok rerun after the advisory-skip narrowing landed):

```text
ok - claude (2.1.241 (Claude Code)): the doorbell reached a real worker, which acted and acked with the mv
ok - codex (codex-cli 0.147.0): the doorbell reached a real worker, which acted and acked with the mv
ok - opencode (1.18.21): the doorbell reached a real worker, which acted and acked with the mv
ok - pi (0.84.1): the doorbell reached a real worker, which acted and acked with the mv
# grok (grok 1.0.5 (5115b46bc909) [stable]): idle composer never classified empty; proceeding as production does (advisory check skips only on pending)
ok - grok (grok 1.0.5 (5115b46bc909) [stable]): the doorbell reached a real worker, which acted and acked with the mv
# harness absent, not verified here: kimi
ok - muse (Muse Code 0.2.1 (0.2.1-R1215.1)): the doorbell reached a real worker, which acted and acked with the mv
```

All six installed harnesses honored the doorbell contract with real model turns: each listed the inbox named by the doorbell, read its record, executed the instruction inside it, and acknowledged with the atomic `mv`.
Two findings from the run shaped the shipped behavior: an OpenCode vendor update modal swallowed the first doorbell and the single re-ring recovered it, which is exactly the watcher ladder's job; and grok 1.0.5's idle composer never classifies `empty` (a classifier drift owned by the [Composer classification matrix](#composer-classification-matrix) guard, whose refresh for grok 1.0.5 is still owed), which motivated the ring's advisory pre-check not to skip on ambiguity - a doorbell into an ambiguous composer is recoverable, while skipping on ambiguity would starve steering for any harness the classifier cannot positively identify.
The [inbox ring owner](../../bin/fm-task-inbox-lib.sh) defines the current advisory pre-check, draft-risk deferral, and own-doorbell retry contract.
Kimi was not installed on the verification machine; its receive path is the same one-line-plus-shell contract, and the portable ladder and enqueue regressions in `tests/fm-task-inbox.test.sh` and `tests/fm-send-inbox.test.sh` cover every harness-independent half.
This guard is the refresh command after any harness upgrade; it spends a small number of real tokens per installed harness, reports an absent harness explicitly, and refuses a run that verified nothing.

The [inbox owner](../../bin/fm-task-inbox-lib.sh) defines the current environment-relative, record-specific doorbell shape.
The guard now launches each worker with `FM_TASK_INBOX` exported and no brief, so the worker must resolve the inbox from the doorbell and its environment alone.
It is the refresh command for the current shape, which has not yet been recorded with real model turns here; the [Jev guard native refresh](#jev-guard-native-tool-hooks) instead uses scripted loopback providers.
The run below, on 2026-09-30 on tmux 3.6, Linux (WSL2), with the same command, covered the earlier brief-primed shape, whose doorbell named only the short `<task>.inbox` name and whose guard gave each worker the brief's steering-inbox sentence before the steer:

```text
ok - claude (2.1.285 (Claude Code)): the doorbell reached a real worker, which acted and acked with the mv
ok - codex (codex-cli 0.157.0): the doorbell reached a real worker, which acted and acked with the mv
ok - opencode (1.18.33): the doorbell reached a real worker, which acted and acked with the mv
# harness absent, not verified here: grok
# harness absent, not verified here: kimi
# harness absent, not verified here: muse
```

OpenCode needed `FM_SEND_INBOX_LIVE_TIMEOUT=560` because its configured model was still mid-turn at the default 240 seconds.
Pi 0.87.1 was installed but not verified: its configured model returned an account error (`The 'gpt-5.6-sol' model is not supported when using Codex with a ChatGPT account`) before it read the inbox.

Portable draft-risk coverage lives in `tests/fm-composer-lib.test.sh`, `tests/fm-composer-native-band.test.sh`, `tests/fm-composer-native-continuation.test.sh`, and `tests/fm-composer-native-idle-hint.test.sh`.
`tests/fm-send-inbox.test.sh`, `tests/fm-task-inbox.test.sh`, `tests/fm-tmux-submit-busy.test.sh`, and `tests/fm-wake-queue.test.sh` cover consumer deferral, retained drafts, ordinary unknown-idle rings, and parent alerts.
These portable checks do not renew the live-harness evidence above.

## Waiting-worker command ceilings

The `# Waiting` section of the ship and scout briefs (`bin/fm-brief.sh`) has a worker hold every external wait inside one blocking shell command, bounded by what its harness lets one command run.
That section is generated unless `config/wait-no-turns-off` is present.
Those bounds were read from the installed vendor code on 2026-09-11, macOS arm64, with Pi 0.85.1, codex-cli 0.154.0, and Claude Code 2.1.268.

```sh
grep -n "Timeout in seconds" "$(npm root -g)/@earendil-works/pi-coding-agent/dist/core/tools/bash.js"
strings -n 20 "$(readlink -f "$(command -v codex)")" | grep -o "Non-empty writes default to [^.]*; empty polls wait [^.]*\."
strings -n 8 "$(readlink -f "$(command -v claude)")" | grep -oE '=120000,[A-Za-z0-9_$]+=600000;' | head -1
```

Observed output:

```text
28:    timeout: Type.Optional(Type.Number({ description: "Timeout in seconds (optional, no default timeout)" })),
Non-empty writes default to 250 ms and cap at 30000 ms; empty polls wait 5000-300000 ms by default.
=120000,ARo=600000;
```

Pi's bash tool runs a command with no time limit unless the call passes `timeout`, so the brief asks for at most 2700 seconds, which stays under the watcher's 3600-second busy-turn bound.
Codex yields a still-running command back to the model, and one empty `write_stdin` poll then waits up to 300000 ms.
Claude Code's Bash tool defaults to 120000 ms and accepts at most 600000 ms; `BASH_DEFAULT_TIMEOUT_MS` and `BASH_MAX_TIMEOUT_MS` override those two values.

Claude Code also constrains the shape of a wait, not only its length, so the brief has to name the shape that is allowed rather than only forbid the ones that are not.
Run as separate Bash tool calls on 2026-09-14 with Claude Code 2.1.268:

```sh
until [ -e /tmp/fm-wait-probe ]; do sleep 30; done   # ran to completion, rc=0
sleep 61; echo "rc=$?"                               # rc=0
sleep 40; echo "checked at $(date +%s)"              # rc=0
```

An earlier `sleep 60` chained ahead of a status check was refused before execution, with a message pointing at `Monitor` with an until-loop and at `run_in_background: true`, and adding "Do not chain shorter sleeps to work around this block".
The blocking foreground `until` loop is therefore the wait a Claude Code worker may use, and it is what the brief names, because the refusal's own `run_in_background` suggestion is the one shape a waiting worker must not take: a backgrounded call returns at once and so does not wait at all.
The brief's portable regression is `tests/fm-brief.test.sh`; rerun these commands after upgrading any of the three harnesses and update the numbers in the brief when they move.

## Gemini

The Gemini crewmate adapter was verified on 2026-09-04 with gemini-cli 0.58.0 on Linux, Node v24.20.0, tmux 3.4.
Every check below ran in throwaway scratch worktrees against the real CLI; no task worktree was used and no agent was left running.
The credential was supplied only through the `GEMINI_API_KEY` environment variable and its value appears nowhere in this record.

### Trust options are not equivalent

The refusal an untrusted launch produces, and its headless exit status:

```sh
gemini -p 'say OK'; echo "rc=$?"
```

```text
Gemini CLI is not running in a trusted directory. To proceed, either use `--skip-trust`, set the `GEMINI_CLI_TRUST_WORKSPACE=true` environment variable, or trust this directory in interactive mode.
rc=55
```

Both documented options clear that refusal, but only one loads project configuration.
The A/B below ran twice in ONE worktree carrying a project `AfterAgent` hook, with the same config home and the same prompt, changing only the trust mechanism:

```text
--skip-trust                 project-hook-fired=NO   untrusted-warnings=0   turn=✦ ECHO
TRUST_WORKSPACE=true         project-hook-fired=YES  untrusted-warnings=0   turn=✦ FOXTROT
```

`gemini skills list` names the cause directly in the untrusted case:

```text
Skipping project agents due to untrusted folder. To enable, ensure that the project root is trusted.
Project hooks disabled because the folder is not trusted.
```

This is why `bin/fm-spawn.sh` launches with `GEMINI_CLI_TRUST_WORKSPACE=true` and why `--skip-trust` must not be substituted for it.

### Busy signal

A full turn was captured every two seconds. The status row above the separator carries the one ASCII token, and the phase text beside it is model-generated:

```text
busy_1 | 1 |  ⠸ Thinking... (esc to cancel, 1s)
busy_5 | 1 |  ⠸ Begin Counting Methodically (esc to cancel, 9s)
busy_6 | 1 |  ⠇ Continue Enumerating Concepts (esc to cancel, 11s)
busy_7 | 0 |
busy_12 | 0 |
```

The idle capture taken before the prompt also contained no `(esc to cancel,`.
Because the phase text varies per turn and the spinner is braille, neither is usable; `(esc to cancel,` is the only stable rendered token, and the adapter uses the semantic hooks below as its actual state source.

### Hook lifecycle

`BeforeAgent`, `AfterAgent`, `SessionStart`, and `SessionEnd` were registered on one probe that appends its event name, then driven through a normal turn, an Escape interrupt, and `/quit`:

```text
--- after startup ---   SessionStart
--- mid-turn ---        SessionStart, BeforeAgent
--- after INTERRUPT --- SessionStart, BeforeAgent, AfterAgent
--- after /quit ---     SessionStart, BeforeAgent, AfterAgent, SessionEnd, SessionEnd
```

Two facts the adapter depends on come from that run: `AfterAgent` closes a turn that was CANCELLED, not only one that completed, and `SessionEnd` fired TWICE for a single `/quit`, so the repeated idle event must be harmless.
The `AfterAgent` payload carried the worktree as `cwd`, which is what binds a hook to its task:

```text
keys: ['cwd', 'hook_event_name', 'prompt', 'prompt_response', 'session_id', 'stop_hook_active', 'timestamp', 'transcript_path']
hook_event_name = AfterAgent
stop_hook_active = False
prompt = 'Say the single word CEDAR and stop.'
```

On the cancelled turn the same payload carried `prompt_response = '[no response text]'`.

### Autonomous end-to-end worker

One throwaway worker was launched exactly as the spawn launches one - positional brief, `-y`, workspace trust - and observed from start to idle:

```text
t=5s   (esc to cancel, 2s)
t=30s  busy marker present
idle at ~34s, busy marker count 0
worker-output.txt: DELIVERED
turn-end hook fires: 1
```

Its pane showed `✓ WriteFile worker-output.txt → Accepted (+1, -0)` with no approval gate, confirming `-y` runs unattended, and `Executing Hook: fm-turn-end` in the status row after the turn.

The adapter was then driven through the REAL `bin/fm-spawn.sh` and `bin/fm-control.sh` against a real Gemini pane in an isolated home:

```text
spawned gm-e2e harness=gemini kind=ship mode=no-mistakes yolo=off window=... worktree=...
hooks installed by spawn (state/<id>.gemini-settings.json): ['BeforeAgent', 'AfterAgent', 'SessionEnd']
t=4s   state: working · source: pane · harness busy (gemini-hook)
t=8s   state: working · source: pane · harness busy (gemini-hook)
after turn: v1 gen=... state=idle source=gemini-hook event=after-agent
e2e-output.txt: SEAWORTHY
interrupt-delivered gm-e2e harness=gemini backend=tmux verified=agent-alive cancel=unconfirmed
after interrupt: v1 gen=... state=idle source=gemini-hook event=after-agent
stopped gm-e2e harness=gemini backend=tmux endpoint=... worktree=...
```

The interrupt line is the one worth keeping: `AfterAgent` closed the record on a CANCELLED turn, which is why a gemini interrupt needs no `fm-interrupt` fallback event.
A single Escape on a long turn printed `ℹ Request cancelled.`, dropped the busy token, and left the agent running; `/quit` then exited with status 0 and printed `To resume this session: gemini --resume <session-id>`, and resuming by that id restored the full transcript.

### Identity markers

Env var NAMES were read from a real Gemini tool process launched under a Claude primary; no value of `GEMINI_API_KEY` was read.

```text
GEMINI_CLI=[1]
AI_AGENT=[claude-code_2-1-260_agent]
TRUSTWS=[true]
CLAUDECODE=[1]
```

`GEMINI_CLI` is unset in the launching environment, so it is Gemini's own; `CLAUDECODE` is inherited, which is why `bin/fm-harness.sh` tests `GEMINI_CLI` first.
`AI_AGENT` carried the CLAUDE primary's value and is therefore an inherited launcher marker, never a Gemini identity.

Ancestry cannot substitute for the marker on this platform:

```sh
node -e 'const{execSync}=require("child_process");console.log(execSync("ps -o comm= -p "+process.pid).toString().trim())'
```

```text
MainThread
```

The shipped CLI is a node bundle, so its live process never presents as `node` and neither ancestry arm matches it.

The same shape breaks pane liveness, which the end-to-end run surfaced as a hard refusal rather than a silent wrong answer:

```text
error: task gm-e2e's endpoint reads 'ambiguous' rather than a positively classified state; refusing to send a lifecycle key into an unattributed endpoint
```

A live gemini pane's foreground group read `comm=MainThread` and `argv0=/home/<user>/.local/node/bin/node`, so `bin/fm-gemini-lib.sh` now identifies it from argv[1] instead.
After that change the same endpoint classified `alive` while the worker ran and `dead` once it exited, so the rule is not simply always positive.
`tests/fm-gemini-harness.test.sh` pins that boundary so it is not later documented away, and `tests/fm-busy-adapter-wiring.test.sh` drives the generated hooks through the real writer and classifier.

```sh
bin/fm-test-run.sh tests/fm-gemini-harness.test.sh tests/fm-busy-adapter-wiring.test.sh
```

### Credential wedge and its blast radius

With no resolvable credential the pane wedges on `Enter Gemini API Key` rather than failing.
That dialog is a credential FIELD, so lifecycle text sent to a wedged pane is submitted into it and stored.
Observed after an ordinary exit was delivered to such a pane: a `~/.gemini/gemini-credentials.json` (mode 0600) appeared that had not existed before, and a later credential-less run stopped refusing cleanly and instead reached the API:

```text
before: rc=41  When using Gemini API, you must specify the GEMINI_API_KEY environment variable.
after : rc=1   API key not valid. Please pass a valid API key.  (API_KEY_INVALID)
```

Clearing that stored credential restored both behaviours:

```text
GEMINI_API_KEY=<from the operator's own store> gemini --skip-trust -p 'Reply with exactly the word NOVEMBER.'  ->  NOVEMBER  rc=0
env -u GEMINI_API_KEY gemini --skip-trust -p hi                                                              ->  rc=41
```

The adapter reference records the operational rule this produces: never drive lifecycle text into a gemini pane showing that dialog; treat it as a credential blocker and retire the endpoint instead.
The credential must also be present before the session-provider daemon starts, since a long-lived tmux or Herdr server hands panes the environment it was started with.

### Settings placement

Firstmate's hooks are NOT written into the worktree's `.gemini/settings.json`, because unlike Claude's `settings.local.json` that path is the project's own committed settings file.
They go to a firstmate-owned `state/<id>.gemini-settings.json` reached through `GEMINI_CLI_SYSTEM_SETTINGS_PATH`.
Two measurements support that choice.
Hooks from the system layer fired under `--skip-trust` in an untrusted folder, so the busy contract does not depend on the trust decision:

```text
=== events (UNTRUSTED workspace, --skip-trust) ===
BeforeAgent
AfterAgent
```

And hook arrays MERGE across layers rather than overriding, so a project's own hooks keep running alongside firstmate's:

```text
=== which AfterAgent hooks ran (trusted workspace, both layers define AfterAgent) ===
PROJECT
SYSTEM
```

A second end-to-end spawn against a project that already committed its own `.gemini/settings.json` confirmed the file was untouched, that `git status` reported only the worker's own new output file, and that teardown removed firstmate's settings file:

```text
t=4s   state: working · source: pane · harness busy (gemini-hook)
t=8s   state: working · source: pane · harness busy (gemini-hook)
after turn: state=idle source=gemini-hook event=after-agent
e2e2-output.txt: ANCHOR
project .gemini/settings.json: {"context":{"fileName":"GEMINI.md"}}   (unchanged)
interrupt-delivered gm2 harness=gemini backend=tmux verified=agent-alive cancel=unconfirmed
stopped gm2 harness=gemini backend=tmux
teardown gm2 complete; state/gm2.gemini-settings.json removed
```

### Not verified

Gemini as a PRIMARY or SECONDMATE runtime is unverified and is refused by `bin/fm-spawn.sh`: no wake protocol exists under `docs/supervision-protocols/` and no turn-end guard adapter was built or exercised.
No reasoning-effort axis was found; `gemini --help` on 0.58.0 exposes no effort, reasoning, or thinking flag, so the record-and-omit contract applies.

## Herdr

The compatibility floor is protocol 14.
The whole real-Herdr lane's latest active verification uses both Herdr 0.7.4 protocol 16 and Herdr 0.8.0 protocol 19 on macOS aarch64, while focused Herdr 0.7.5 protocol 17, earlier protocol-16, protocol-14, and 0.7.3 evidence is retained where it defines current behavior or fallbacks.
Protocol 17 keeps every protocol-16 feature gate satisfied; the event and workspace-move floors remain 16.
Default-on presentation projection has its own floor at Herdr 0.8.0, protocol 19, verified below.

Core read-only probes:

```sh
herdr --version
herdr status --json | jq -c '{client:.client.protocol,server:.server.protocol}'
herdr api schema --json | jq -c '.schemas.subscription_event["$defs"].SubscriptionEventKind.enum'
```

Observed protocol-16 compatibility shapes:

```text
herdr 0.7.5
{"client":17,"server":17}
["pane.output_matched","pane.agent_status_changed","pane.scroll_changed"]
```

The CLI matrix was checked directly:

| Guarantee | Command shape | Result |
| --- | --- | --- |
| Explicit session routing | `herdr <verb> ... --session <name>` | Reached the named session even while another server was running. |
| Literal send | `herdr pane send-text <pane> <text> --session <name>` | Left text unsubmitted until Enter. |
| Keys | `herdr pane send-keys <pane> enter|escape|ctrl+c --session <name>` | Enter and Escape worked; Ctrl-C interrupted foreground work. |
| Capture | `herdr pane read <pane> --source recent --lines N` | Small N could return empty below viewport height; a 200-line request plus local trim was stable. |
| Viewport capture | `herdr pane read <pane> --source visible` | Verified on 2026-09-17 against Herdr 0.8.0 (protocol 19): `herdr pane read --help` documents `--source <SOURCE>` with `[possible values: visible, recent, recent-unwrapped, detection]`; `--source visible` exited 0 and returned 51 lines (the viewport) while `--source recent --lines 200` returned 200. This is the viewport-only read behind `fm_backend_herdr_visible_capture`, which Kimi's trust-dialog gate requires. |
| Styled viewport capture | `herdr pane read <pane> --source visible --format ansi` | Verified on 2026-09-26 against Herdr 0.9.0 with Claude Code 2.1.283: the flag pair exited 0 and returned the viewport with SGR attributes intact, which is the styled read behind `fm_backend_herdr_visible_capture_ansi` that ghost/placeholder stripping needs (see "Claude exit behind the slash-command popup" below). |
| Native state | `herdr agent get <pane>` | Working and done transitions were visible on some harnesses; live Claude Code 2.1.236 on Herdr 0.8.0 kept `agent_status=idle` for an entire landed turn, including a multi-second tool call, so submit confirmation falls through to the shared composer verdict. Native `busy` remains positive activity evidence, while native `idle` cannot close a turn and the adapter's semantic lifecycle decides worker state. |
| Restart | guarded named-session stop then start | Workspace, tab, pane, and labels persisted; the agent process and registration did not. |
| Close | `herdr pane close <pane> --session <name>` | The exact one-pane task tab closed; closing a final tab could remove the workspace. |

All destructive verification used `bin/fm-herdr-lab.sh` with a non-default `fm-lab-` name and a byte-identical default-session tripwire.
No ambient `herdr server stop` command is a supported test operation.

### fm-remote server birth and login-keychain access

Measured 2026-09-09 on macOS 26 (Darwin 25.6.0) aarch64 with Claude Code 2.1.266 and Herdr 0.9.0, the guarantee behind `bin/fm-remote-herdr-guard.sh` and the doctor's `herdr-server` check: login-keychain access follows the audit session a process was born into, never the launch shape or the shell.

Same user, same `HOME`, same login keychain item, three births, probed with `launchctl managername`, `getaudit_addr` (a compiled probe), `security find-generic-password -a "$USER" -w -s "Claude Code-credentials"` (output withheld), and `claude auth status`:

| Birth | `managername` | audit session | `security ... -w` | `claude auth status` |
| --- | --- | --- | --- | --- |
| `gui/501` LaunchAgent, bare `ProgramArguments`, `launchctl bootstrap` + `kickstart -k` mid-session | Aqua | asid 100038 (the `gui/501` asid), `HAS_GRAPHIC_ACCESS HAS_TTY HAS_CONSOLE_ACCESS HAS_AUTHENTICATED` | exit 0 | `loggedIn: true` |
| `gui/501` LaunchAgent, `zsh -l -c 'exec ...'`, same reload | Aqua | asid 100038, same flags | exit 0 | `loggedIn: true` |
| `user/501` LaunchAgent (`LimitLoadToSessionType=Background`), same reload | Background | asid 100056, flags `0x0` | exit 36 `User interaction is not allowed.`, item metadata still readable | `loggedIn: false`, `authMethod: none` |

Claude Code 2.1.266 maps that exit 36 (and 44) to "no keychain data" and reads `~/.claude/.credentials.json` instead; with a stale file it prints `Failed to authenticate: OAuth session expired and could not be refreshed` (interactive: `Login expired · Please run /login`).

Candidate birth markers were read with `ps -Eww -o command= -p <pid>` for own-uid processes, noting that macOS hides the environment of Apple platform binaries such as `/bin/sleep` and that a herdr server is never one.

```text
launchd-born herdr server (child of launchd, gui/501):  XPC_SERVICE_NAME=org.nix-community.home.herdr-server  no SSH_*
SSH-born herdr server (child of `herdr --session fm-remote remote-client-bridge` under `sshd-session: user@notty`):  SSH_CLIENT=... SSH_CONNECTION=...  no XPC_SERVICE_NAME
```

`XPC_SERVICE_NAME` identifies a launchd label but does not identify its domain, because the Background `user/501` job also carried that variable while lacking keychain access.
The owner classifier therefore accepts that label only when `launchctl print gui/<uid>/<label>` identifies the owner pid or the label is loaded in `gui/<uid>` but not `user/<uid>`.
`XPC_SERVICE_NAME=0`, including a value inherited by a herdr live-handoff child, remains unknown.
`FM_REMOTE_JOB_ACTIVE=1` proves the Aqua worker only when `dev.firstmate.remote-job` is loaded in `gui/<uid>` but not `user/<uid>`.

The SSH-born row was read on the remote host whose `dev.firstmate.herdr.fm-remote` job showed `state = spawn scheduled`, `runs = 239`, `last exit code = 1` and a log repeating `error: herdr server is already running`: herdr's remote attach had started the session's server as its own child before the login session existed, and launchd's copy lost the socket on every retry.
`pgrep -f` did not list the herdr server's argv on macOS; `lsof -U -a -c herdr -F pn` named the socket owner.

A separate foreground-supervision check ran on 2026-09-09 on macOS 26 (Darwin 25.6.0) with Herdr 0.9.0 using the throwaway Aqua launch agent `dev.fm-rca.herdr-fg`.
Its `ProgramArguments` ran `/run/current-system/sw/bin/zsh -l -c "exec /etc/profiles/per-user/kunchen/bin/herdr server --session fm-lab-fg-90381-18985"`, with `KeepAlive={SuccessfulExit=false}` and `ThrottleInterval=10`, after `launchctl bootstrap gui/501 <plist>` and `launchctl kickstart -k gui/501/dev.fm-rca.herdr-fg`.
`launchctl print gui/501/dev.fm-rca.herdr-fg` reported `state = running` and `pid = 4806`.
`lsof -U -a -c herdr -F pn` named pid 4806 as the owner of `~/.config/herdr/sessions/fm-lab-fg-90381-18985/herdr.sock`.
`ps -o pid,ppid,command -p 4806` reported `4806 1 /etc/profiles/per-user/kunchen/bin/herdr server --session fm-lab-fg-90381-18985`, and its environment carried `XPC_SERVICE_NAME=dev.fm-rca.herdr-fg`.
No other herdr process existed for that session, and after 15 seconds the job remained running with pid 4806.
After a guarded `herdr session stop`, the job reported `state = not running` and `last exit code = 0`, and it stayed at rest through the throttle interval.
A second `launchctl kickstart -k gui/501/dev.fm-rca.herdr-fg` started pid 45574, which was also the new socket owner.
This proves that `herdr server` remains in the foreground as the launchd job, so the guard's final `exec` supplies the intended supervision and the earlier server that survived `launchctl bootout` was the unrelated SSH-bridge-born process.

`bin/fm-test-run.sh tests/fm-remote-herdr-guard.test.sh` pins the resulting decision table against real marker-carrying processes, and `tests/fm-remote-doctor.test.sh` pins the doctor's verdicts on the same markers.

### Client selection

Measured 2026-09-08 on a macOS aarch64 host running a Herdr 0.9.0 server (protocol 22) for the `fm-remote` session while `~/.local/bin/herdr` still held the self-updated 0.8.2 client (protocol 20) ahead of the Nix-managed 0.9.0 client on the remote-job `PATH`.

```sh
~/.local/bin/herdr --version
~/.local/bin/herdr pane get wCY:p2 --session fm-remote; echo "rc=$?"
~/.local/bin/herdr status --json --session fm-remote | jq -c '{c:.client.protocol,s:{running:.server.running,protocol:.server.protocol,compatible:.server.compatible}}'
herdr status --json --session fm-remote | jq -c '{c:.client.protocol,s:{running:.server.running,protocol:.server.protocol,compatible:.server.compatible}}'
```

```text
herdr 0.8.2
{"id":"cli:pane:get","error":{"code":"protocol_mismatch","message":"client protocol 20 is older than server protocol 22; upgrade the Herdr client before using this command"}}
rc=1
{"c":20,"s":{"running":true,"protocol":22,"compatible":false}}
{"c":22,"s":{"running":true,"protocol":22,"compatible":true}}
```

The refusal is a JSON error on stderr with exit 1 and empty stdout, and both client generations report `.server.compatible` and `.server.protocol` per named session, which is what the selection in `bin/backends/herdr.sh` reads.
`tests/fm-backend-herdr.test.sh` pins the bypass, same-process same-session caching, cross-session isolation, forced reselection, and both status shapes against fakes; `tests/fm-backend-herdr-smoke.test.sh` refreshes the real status normalization against the installed binary's running lab server.

### Submit confirmation

Measured 2026-08-19 against Herdr 0.8.0 and Claude Code 2.1.236 in an isolated `fm-lab-` session.

`herdr agent get` reported `agent_status=idle` on every sample across a landed one-word turn and an 8-second `sleep` tool call, while the pane rendered `Pontificating…` then `Sock-hopping… (11s · ↓ 234 tokens)`.
`fm_backend_herdr_send_text_submit` therefore cannot treat native idle as proof of a swallow.
The portable regressions in `tests/fm-backend-herdr.test.sh` and `tests/fm-composer-lib.test.sh` cover the current [submit confirmation](../herdr-backend.md#submit-confirmation) contract.
Pending-composer retry rereads are covered by the backend submit regressions, including `tests/fm-tmux-submit-busy.test.sh`; a newly empty composer receives no retry Enter.
Refresh the live Claude proof with:

```sh
FM_HERDR_SUBMIT_CONFIRM_LIVE=1 tests/fm-herdr-submit-confirm-live-e2e.test.sh
```

Observed 2026-08-19:

```text
ok - live Herdr submit confirm: Claude Code (2.1.236 (Claude Code)) on herdr 0.8.0 reports empty for a landed idle steer
```

### Claude exit behind the slash-command popup

Measured 2026-09-26 against Herdr 0.9.0 and Claude Code 2.1.283 in an isolated `fm-lab-` session.

Typing `/exit` makes Claude Code render its command popup between the composer and the pane bottom: about 19 menu rows below a solid rule pair, with the footer row last.
The composer row lands outside a bounded 20-row tail of the pane, so the adapter's bounded composer reads reported the composer as empty while it actually held `/exit`.
The pre-Enter payload proof then judged the typed command unsent, pressed Ctrl+U, and reported `send-failed` without ever pressing Enter, so `bin/fm-control.sh exit` never exited the worker (and `bin/fm-secondmate-restart.sh` inherited the failure through its exit step).

The fix captures the FULL VISIBLE VIEWPORT for every herdr adapter composer read (`pane read --source visible [--format ansi]`, `fm_backend_herdr_composer_state` and `fm_backend_herdr_composer_content`): the composer is by definition inside the viewport, and the viewport is the one bound that always contains it.
The shared inbox pending-line confirmation read (`bin/fm-task-inbox-lib.sh`) stays a bounded tail on every backend, herdr included; its payloads are task lines, not slash commands, so the popup shape does not arise there.
The popup rows sit below the composer's closing rule, which bounds the extracted input; the selector also distinguishes an indented selected slash-menu glyph from the nonempty command inside the proven composer.
Current rule-pair safety limits are owned by [Composer and injection safety](../herdr-backend.md#composer-and-injection-safety), and exact slash-menu demotion predicates by [`bin/fm-composer-lib.sh`](../../bin/fm-composer-lib.sh); `test_claude_selected_slash_menu_extracts_only_the_composer` in [`tests/fm-composer-lib.test.sh`](../../tests/fm-composer-lib.test.sh) covers classification and extraction in both locales.
Verified live in the lab: with the popup up the state read answers `pending` (previously `empty`) and the payload proof returns `/exit` (previously empty), the submit presses Enter, and the Claude process exits, leaving the shell prompt.
Growing the window only adds rows above the composer, so the bottom-most-shape selection, the footer zone, and every previously passing verdict are unchanged.

Portable regressions (they fail against the bounded-tail reads and pass against the viewport reads):

```sh
tests/fm-backend-herdr.test.sh
```

```text
ok - fm_backend_herdr_composer_state: a slash-command popup cannot hide a typed composer
ok - fm_backend_herdr_send_text_submit: a typed slash command hidden behind its popup is still proven and submitted
```

The live guard's public exit scenarios type `/exit` behind the same popup; its current command and observed output are under "Colored Claude slash commands" below.

Reverified the selected-menu shape on 2026-10-06 with Claude Code 2.1.291 and Herdr 0.9.3 in a fresh guarded lab with isolated mutable Claude configuration.
`fm-control.sh composer-relaunch relaunch --harness claude --model haiku --note 'Reply COMPOSER_RELAUNCH_READY only. No tools or file edits.'` replaced the live worker in the same endpoint after changing the isolated adviser policy from auto to off.
The replacement process had `COMPACT_ADVISER_DISABLE=1`, with `FM_COMPACT_ADVISER_DISABLE`, `CLAUDE_CODE_ENABLE_FUNCTION_HOOKS`, and `FM_COMPACT_ADVISER_HOOKS` absent; public exit then stopped it and preserved the endpoint.
This token-free lifecycle check used an explicitly synthetic API key, not an authenticated model response, so it does not refresh the instruction-reading or compaction guarantees below.
The current selected-menu and draft-preservation regressions are in `tests/fm-composer-lib.test.sh`, and the two existing popup state/submission regressions in `tests/fm-backend-herdr.test.sh` also passed with the selected-menu glyph present.

### Colored Claude slash commands

Verified 2026-09-30 on macOS arm64 with Herdr 0.9.1 and Claude Code 2.1.285 in isolated `fm-lab-` sessions.
Claude draws a recognized slash command typed into its composer in normal-intensity truecolor below the shared default ghost ceiling of 128; `/exit` measured RGB(51,102,255), luminance about 104.
The live guard observed that shape both with forced truecolor and in a production-shape pane with the default color, launched unnamed as `fm-spawn` launches a worker.
Under the default ceiling the command read as ghost text, so the payload proof read no payload and `fm-control exit` and `relaunch` refused before sending Enter.
The pre-send guard read a human's colored draft under the same ceiling as an empty composer, so exit reported a generic send failure instead of the pending draft; the `tests/fm-control.test.sh` regression reproduces that against the previous adapter.
At a load average near 90 the same Claude rendered a typed `/compact` 2.7 to 21 seconds after the literal send, while the payload proof read the composer once about 1.2 seconds after it; that single read refused and cleared the command, so `/compact` reported `send-failed` in the live guard.
The current color and payload-proof contract is owned by [Claude composer proof](../herdr-backend.md#claude-composer-proof).
`tests/fm-backend-herdr.test.sh` covers late rendering, prefix growth, owned-suffix cleanup, foreign and ambiguous text preservation, and unproven deadlines with prefix, empty, or unreadable captures.
In the live guard run below, the public relaunch replaced the production-shape worker in the same endpoint through `fm-spawn`'s own launch, and the replacement rendered a token that existed only in its instructions.

Refresh the repeatable pending-draft refusal, `/compact`, relaunch, prompt, and verified-exit evidence for both shapes with:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh FM_HERDR_SUBMIT_CONFIRM_LIVE=1 \
  bash bin/fm-test-run.sh tests/fm-herdr-submit-confirm-live-e2e.test.sh
```

```text
ok - live Herdr submit confirm: Claude Code (2.1.285 (Claude Code)) on herdr 0.9.1 fm-control exit refuses a pending /compact draft by name in the production shape (draft drawn below the default ghost ceiling)
ok - live Herdr submit confirm: Claude Code (2.1.285 (Claude Code)) on herdr 0.9.1 executes /compact in the production shape
ok - live Herdr submit confirm: Claude Code (2.1.285 (Claude Code)) on herdr 0.9.1 fm-control relaunch replaces the production shape in its endpoint and the replacement reads its instructions
ok - live Herdr submit confirm: Claude Code (2.1.285 (Claude Code)) on herdr 0.9.1 fm-control exit stops the production shape and preserves its endpoint
ok - live Herdr submit confirm: Claude Code (2.1.285 (Claude Code)) on herdr 0.9.1 fm-control exit refuses a pending /compact draft by name in the forced-truecolor shape (draft drawn below the default ghost ceiling)
ok - live Herdr submit confirm: Claude Code (2.1.285 (Claude Code)) on herdr 0.9.1 executes /compact in the forced-truecolor shape
ok - live Herdr submit confirm: Claude Code (2.1.285 (Claude Code)) on herdr 0.9.1 reports empty and renders the requested reply in isolated session fm-lab-herdr-submit-con-67549-4960
ok - live Herdr submit confirm: Claude Code (2.1.285 (Claude Code)) on herdr 0.9.1 submits a U+2063 away-supervisor payload whose read-back drops the mark
ok - live Herdr submit confirm: Claude Code (2.1.285 (Claude Code)) on herdr 0.9.1 fm-control exit stops the forced-truecolor shape and preserves its endpoint
```

`tests/fm-backend-herdr.test.sh` covers a colored skill command whose first Enter is swallowed while the native identity probe is unavailable, a colored draft that reads pending only on a Claude pane, and dim suggestions that stay ghost text.
`tests/fm-control.test.sh` covers the public exit refusal of a colored Claude draft on Herdr, with no deliberate-exit marker and nothing typed.

### Claude background-task exit picker

Measured 2026-10-05 against Claude Code 2.1.289 in an isolated tmux session.
The Herdr lab was not running, so the Herdr path is covered by the existing fakes.
Typing `/exit` while a background shell is still running opens a picker whose selected row is "Exit and stop tasks" and whose footer is "Enter to confirm · Esc to cancel".
That screen still classifies as pending, the same verdict as unsubmitted composer text.
A second Enter would confirm the selected row.
The recorded picker had its heading on its own line, the selected row alone on its row, and `Enter to confirm · Esc to cancel` as the last non-blank row.
[`fm_composer_blocking_dialog`](../../bin/fm-composer-lib.sh) owns recognition, including refusal to treat quoted picker text as a dialog; [`bin/fm-backend.sh`](../../bin/fm-backend.sh) owns submit refusal and retry safety.
The operator-facing exit contract is owned by [agent lifecycle control](../agent-control.md#exit-and-the-background-task-picker); `tests/fm-control.test.sh` covers picker refusal, late discovery after the exit wait, and a stopped agent whose pane retains the picker text.
The watcher does not read the picker: a pane parked on it keeps the ordinary stale triage.
No recorded screen was available for a model-downgrade confirmation, an MCP approval, or a Claude exit confirmation other than this picker, so those dialogs are not covered.
Refusing an Enter that would confirm a dialog restores an existing safety path, so it is not gated behind a flag.

#### Answering the picker

`fm-control exit` answers the picker for a finished task and `fm-control stay` closes it for a live one, both under the proof in [agent lifecycle control](../agent-control.md#exit-and-the-background-task-picker).
The two keys, Enter on the selected "Exit and stop tasks" row and Escape, are chosen from the vendor's own bundled source, read on 2026-10-15 from the installed Claude Code 2.1.301.
That 2026-10-15 extraction was a source reading, not a live-pane observation; the later live release evidence is recorded below.

```sh
B=$(readlink -f "$(type -P claude)")
claude --version
LC_ALL=C grep -a -o -b 'case"exit":{return M()}case"background":{return ee?.()}case"stay":{return L()}' "$B"
LC_ALL=C grep -a -o -b 'function [A-Za-z]*(){[A-Za-z]*("stay"),[A-Za-z]*()}' "$B"
LC_ALL=C grep -a -o -b 'Vo=ee?\[{label:"Move to background and exit",value:"background"}\]:\[\]' "$B"
LC_ALL=C grep -a -o -b 'Qt=rt;qt=!0;' "$B"
```

```text
2.1.301 (Claude Code)
227583769:case"exit":{return M()}case"background":{return ee?.()}case"stay":{return L()}
227583948:function rt(){Ee("stay"),L()}
227585068:Vo=ee?[{label:"Move to background and exit",value:"background"}]:[]
227584380:Qt=rt;qt=!0;
```

What those lines establish, in the component that renders "Background work is running":

- The three rows map to the handlers `exit`, `background`, and `stay`, and `stay` calls the dialog's own cancel handler `L`.
- The dialog's `onCancel`, the action its footer labels `Esc to cancel`, is `rt`, which records `stay` and then calls that same `L`, so cancelling and the Stay row are one action.
- "Move to background and exit" is present only when the session supplies a background handler, so the option list can be two rows, and the answer keys do not depend on the row count.
- The dialog is created with `exitOnCtrlCD` true, so Ctrl+C and Ctrl+D are exit requests and the control plane never sends them.
- The recorded selected row is the first, "Exit and stop tasks", and the recogniser requires it, so a bare Enter confirms that row and no other.

The names `L`, `rt`, `Qt`, and the offsets are minifier output of this build and will change; refresh the extraction after a Claude upgrade rather than pinning them.
`tests/fm-control.test.sh` covers, against a stubbed session provider: a finished ship and scout stopped through the confirming Enter with the postcondition verified; refusal for working, parked, blocked, paused, failed, unknown, and unreadable states, a busy record, a busy record that reads unknown (missing, malformed, gen-mismatch, or an untrusted source), unread steering in the inbox (refused whether the picker opens after the exit or was already open, and answered once the record is handled), an ambiguous or unreadable endpoint, a secondmate, another adapter, and `relaunch`; an already-open picker closed with Stay and the composer read again, with a hidden draft preserved; no key on an unrecognised dialog; and `stay` closing the picker, refusing any other screen, harness, or stopped agent, and reporting a picker that did not close.
Those cases prove the control plane's decisions and key sequences, not what the real pane does with the keys.
On 2026-10-22, the opt-in remote-stay guard verified Claude Code 2.1.308 in a named isolated Herdr lab through the guarded lab helper.
That run launched bare `claude` in the lab pane, not through `bin/fm-teamclaude-launch.sh`, so it is not the required TeamClaude run; the guard now launches through TeamClaude and refuses to run without it, and no TeamClaude run has refreshed this evidence yet.
It waited for the real Claude Stop hook after starting a background shell, opened the actual picker through `fm-control exit`, then released it through the parent `fm-control` remote route and required the same agent to acknowledge a queued steering record.
The manual lab launch explicitly registered its observed idle Herdr status; the ordinary kernel process and matching launch-generation proof still authorized every lifecycle action.
The route and unread record survived the release, and lab teardown completed with the default-session tripwire unchanged.
This proves the release path, not the confirming-Enter path, and does not claim a live fleet recovery.
The guard's exact observed result was:

```text
ok - 2.1.308 (Claude Code): remote stay releases the real picker, preserves the route and queued record, and the same agent acknowledges steering
```

Refresh that evidence with `FM_REMOTE_STAY_LIVE=1 bash tests/fm-remote-secondmate-stay-live-e2e.test.sh`.
The recorded run used the home-owned lab helper override and the process-budget/duration wrappers; task-local commands and captures remain in private task evidence.

### Prune and respawn

The real label-collision reproduction is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-prune-safety-e2e.test.sh
```

Observed guarantee: a pre-existing captain-owned workspace with a seed-shaped tab was adopted for routing but its tab was never eligible for prune because the current create call did not return that seed id.

Restart-husk replacement is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-respawn-idem-e2e.test.sh
```

Observed guarantee: a restored no-agent tab was replaced create-before-close, while a registered live agent caused refusal.

### Launcher workspace placement

Herdr exports its pane identity into every process it manages, checked on 2026-07-30 against Herdr 0.7.5 protocol 17 inside a guarded lab pane:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh
"$HERDR_LAB_HELPER" run "$LAB" pane run "$PANE" "sh -c 'env | grep ^HERDR | sort > /tmp/env.txt'"
```

```text
HERDR_ENV=1
HERDR_PANE_ID=w1:p1
HERDR_SESSION=fm-lab-fm-herdr-env-pro-65961-25535
HERDR_SOCKET_PATH=/Users/kunchen/.config/herdr/sessions/fm-lab-fm-herdr-env-pro-65961-25535/herdr.sock
HERDR_TAB_ID=w1:t1
HERDR_WORKSPACE_ID=w1
```

This complete injection shape is verified only for Herdr 0.7.5.
Firstmate requires both `HERDR_PANE_ID` and `HERDR_SOCKET_PATH` before accepting claimed launcher ancestry.

`pane get` reports the pane's current owning tab and workspace, which is what placement resolves from; the injected `HERDR_TAB_ID` and `HERDR_WORKSPACE_ID` are creation-time snapshots and are not read as current identity:

```sh
"$HERDR_LAB_HELPER" run "$LAB" pane get w1:p1 | jq -c '.result.pane | {pane_id,tab_id,workspace_id}'
```

```text
{"pane_id":"w1:p1","tab_id":"w1:t1","workspace_id":"w1"}
```

Placement is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-launcher-workspace-e2e.test.sh
```

Observed guarantees on 2026-07-30 against Herdr 0.7.5 protocol 17:

```text
ok - real herdr E2E: with one 'firstmate' workspace and no herdr parent, a crewmate still lands in this home's own workspace without stealing focus
ok - real herdr E2E: the normal unique-label path is unchanged when the launcher's own pane identifies the workspace
ok - real herdr E2E: presentation spaces still create the isolated child workspace and bind it under the launcher's exact parent, without stealing focus
ok - real herdr E2E: with two 'firstmate' workspaces, a worker spawned from inside the second one lands in that exact workspace
ok - real herdr E2E: the duplicate-labeled sibling workspace is left entirely untouched and focus is preserved
ok - real herdr E2E: with a duplicated home label, a projected worker still hangs off the launcher's exact workspace and the sibling stays untouched
ok - real herdr E2E: an ambiguous home label with no launcher identity refuses before any worker endpoint exists
ok - real herdr E2E: a launcher pane that no longer exists refuses before any worker endpoint exists
ok - real herdr E2E: a secondmate launching its own worker gets the same exact-workspace guarantee, and its same-labeled sibling is untouched
ok - real herdr E2E: a --secondmate launch still stands up that secondmate's own workspace instead of inheriting the launcher's
ok - real herdr E2E: teardown closes only the worker's own pane and leaves the launcher, its workspace, and the same-labeled sibling intact
```

That suite's headline case runs `bin/fm-spawn.sh` inside a real Herdr pane, so the parent identity comes from Herdr's own injection rather than a composed environment.
Cross-session and contradictory bindings are covered deterministically in `tests/fm-backend-herdr.test.sh`, which can script a second server's socket without provisioning one.

### Per-home and presentation topology

Per-home behavior is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-workspace-per-home-e2e.test.sh
```

Observed guarantee: the primary and secondmate used distinct home workspaces, a child launched by the secondmate stayed in that secondmate workspace, list-live remained home-scoped, and exact cleanup did not affect sibling homes.

The complete projection suite ran on 2026-07-21 against Herdr 0.7.4 protocol 16:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-presentation-e2e.test.sh
```

Observed guarantees included:

```text
ok - real Herdr lab: primary and two secondmate homes each own a top-level contiguous child block
ok - real Herdr lab: concurrent primary/A/B spawns stay session-locked with zero focus drift
ok - real Herdr lab: session lock contention from a secondmate home falls back flat with no journal
ok - real Herdr lab: legacy projection labels and flat secondmate tabs are left unmigrated
ok - real Herdr lab: multi-home exact-pane teardowns restore captain focus without workspace close authority
ok - real Herdr lab validation completed on Herdr 0.7.4 with the default-session tripwire intact
```

The suite also covers lost or failed move responses, restart husks, missing and duplicate tokens, manual renames, concurrent cleanup, and exact focus restoration.
Its concurrent-order oracle compares the serialized create/place transaction order, not task-name order or process-start order.
The wrapper appends each complete command record with one `O_APPEND` write so concurrent read-only probes cannot corrupt that oracle, and ordering failures print both expected and actual sequences.

The mandatory projection suite ran again on 2026-07-24 against Herdr 0.7.5 protocol 16:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-presentation-e2e.test.sh
```

Observed restart-reclaim guarantees:

```text
ok - real Herdr lab: Hi Bit and Wheelhouse-style same-identity restarts reclaim one nested space with exact focus and idempotence
ok - real Herdr lab: secondmate restart binding and reclaim stay isolated to the exact child home and parent
ok - real Herdr lab: concurrent cross-home recoveries replace exact husks under one session lock with no focus drift
ok - real Herdr lab: missing, renamed, and duplicate tokens trigger zero destructive or adoptive calls, and live duplicate risk refuses launch
ok - real Herdr lab validation completed on Herdr 0.7.5 with the default-session tripwire intact
```

The projection suite ran again on 2026-08-04 against Herdr 0.8.0 protocol 19 for the default-on flip, where an absent `config/herdr-presentation-spaces` enables the projection and the value `off` opts out; since 2026-08-05 an absent file enables the projection only at or above the 0.8.0 floor recorded under "Presentation version floor" below, and `on` is the explicit opt-in that survives the floor:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-presentation-e2e.test.sh
```

Observed default and opt-out guarantees:

```text
ok - real Herdr lab: an opted-out spawn retains the Stage 1 Herdr command sequence with zero ordering calls
ok - real Herdr lab: a home that configured nothing is projected by default
ok - real Herdr lab: the primary presentation setting inherits into real secondmate homes
ok - real Herdr lab validation completed on Herdr 0.8.0 with the default-session tripwire intact
```

The projected spawn in that run used the historical empty opt-in file, so a home that had already enabled the projection keeps it without any migration step.
The current concurrent-recovery and abort-cleanup evidence is owned by [Cross-home recovery custody](#cross-home-recovery-custody).
The [Herdr recovery compromises](../herdr-backend.md#operational-compromises) own the opt-in wait for concurrent journal recoveries and its applicable spawn paths.
That run measured the default-on projection on Herdr 0.8.0 only, while the focus-flash regression below was last run on 0.7.5 before the flip, so neither run covered a defective release under default-on projection; the version floor and the focus-flash suite's Part C close that gap.

The restored-shell session-start cleanup ran on 2026-07-24 against Herdr 0.7.5 protocol 17:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-herdr-session-cleanup-e2e.test.sh
```

Observed guarantee: one exact home-local, journal-correlated, one-tab and one-pane childless idle shell was closed after restoration while the exact non-target focus and default fleet session remained unchanged, and a repeat run was a no-op.

### Cross-home recovery custody

Verified on 2026-10-06 on macOS aarch64 with Herdr 0.9.1 and Bash 3.2.57, using the guarded named-session helpers and a checkout-local runner `TMPDIR`:

```sh
bash bin/fm-test-run.sh --fail-on-gate-skip 'not found' --json .fm-review-verification/timing.json tests/fm-backend-herdr-recovery-lock-e2e.test.sh
```

Selected observed output:

```text
ok - offline executable inventory and reaper remove only generated owned processes before Herdr provisioning
# herdr 0.9.1 recovery custody lab
ok - cross-home recovery completes while unrelated allocation is held, preserving task custody, exact binding, generation and focus
ok - recovery and failed-setup abort cleanup complete beside a held fresh projection allocation, preserving exact custody and focus
ok - fresh-projection abort cleanup completes beside a teardown held in its worktree return, preserving exact custody and focus
ok - recovery and fresh/reclaimed abort cleanup complete beside held actual owned conclude, with task/meta custody, session release and exact sibling focus
ok - recovery and fresh/reclaimed abort cleanup complete beside held actual owned reap, with task/meta custody, session release and exact sibling focus
ok - recovery and fresh/reclaimed abort cleanup complete beside a held forced-secondmate recursive child return, preserving descendant task/meta custody and exact sibling focus
ok - owned conclude refuses exact replaced generation before endpoint, journal, worktree or record mutation
ok - conclude pre-mutation refusal survives actual startup; admitted deferred close replays only its exact generation
ok - owned reap refuses exact replaced generation before endpoint, journal, worktree or record mutation
ok - reap pre-mutation refusal survives actual startup; admitted deferred retain replays only its exact generation
FM_TEST_END 2026-10-06T17:15:17Z tests/fm-backend-herdr-recovery-lock-e2e.test.sh exit=0 duration_ms=505266 gate_skip=false
FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=505707
```

Before provisioning Herdr, the fixture proves submitted and literal allocation interception, exact generated-copy return interception, and refusal of unmatched commands and foreign paths.
It executes the production cwd inventory and reaper against generated native processes through a PID- and birth-identity-scoped `lsof` boundary, removes only the owned process, and requires an unrelated process to survive.
No shared Treehouse allocation or return is invoked.
The regression's [fixture setup](../../tests/fm-backend-herdr-recovery-lock-e2e.test.sh) owns its temporary-root placement; the [lab helper's header](../../bin/fm-lab-home.sh) owns the home-placement constraint.
Task IDs include the unique lab-session identity to isolate the production commands' incidental temporary namespaces.
The regression invokes the original public spawn and teardown executables without transforming them.

The original allocation and return contention scenarios remain covered.
Both homes replace only their exact old husks in their original workspaces, advance distinct generations, retain projection tokens and home bindings, publish matching journal and metadata endpoints, and preserve the exact focused workspace and tab.
A duplicate invocation refuses while its original process retains task custody.
Reclaimed and fresh failed-setup cleanup require structured `dead` for their exact panes; arbitrary inspection failures cannot satisfy removal assertions.

The owned-cleanup cases separately hold conclusion during branch/head attribution after a controlled `no-mistakes axi status` that takes at least one second inside the unchanged command deadline, and hold the actual reaper's cwd inventory.
Conclusion uses generated run output and an executable Git timing boundary, then requires the exact owned `axi abort --run` and terminal readback; no real no-mistakes pipeline is controlled.
While each phase remains held, full cross-home recovery and fresh/reclaimed abort cleanup complete.
Task/control and metadata lock owners remain live, independent acquisition proves session custody is released, intercepted presentation mutations have the exact expected lock owners, and sibling metadata, journals, panes, and focus remain unchanged.
After release, native signaling reaps the owned processes without touching the unrelated sentinel, and teardown removes its exact pane and record.

Forced secondmate cleanup descends through a generated nested home and holds its Herdr grandchild's intercepted, registered Git-worktree return after the exact pane is confirmed dead.
Full unrelated recovery and both abort forms complete while the parent retains descendant task-set, control, and metadata locks but no session custody.
After release, all three exact endpoints and the generated homes are removed, with exactly one owned grandchild return.
The removal fixture uses a generated code-root directory pointing to the original binaries, separate from removable worktree/home siblings, because the production guard refuses descendant deletion inside its code root.

Wrong endpoint and replaced-generation refusals carry an applicable markdown backlog in both ordinary close and captain-held retain modes.
Actual bootstrap reconciliation preserves their records, journals, exact pane presence, and isolated copy HEAD, with no copy return or pending-close marker.
After admission succeeds, a controlled backlog-transition interruption leaves the existing deferred marker, and actual bootstrap replay consumes it to close only the ordinary row or retain the captain-held row and deliverable.
The guarded lab teardown and default-fleet tripwire also complete successfully.

#### CI regression follow-up

Verified on 2026-10-06 on macOS aarch64:

```sh
bash bin/fm-lint.sh tests/fm-backend-herdr-recovery-lock-e2e.test.sh tests/fm-teardown.test.sh
FM_HOME="$PWD/.ci-verification/home" bash bin/fm-test-run.sh --json .ci-verification/teardown-timing.json tests/fm-teardown.test.sh
```

The generated `FM_HOME` was separate from the fixtures, and the teardown suite used its standard temporary directory outside the code root so the production home-removal safety guard remained in force.
Full extended analysis passed with pinned ShellCheck 0.11.0.
The teardown suite completed with `exit=0`, `failed=0`, and `gate_skip=false` (434180 ms), including all four flat-task prerequisite refusals and forced-secondmate child admission refusal.
Those cases assert preserved copies, branches, records, and endpoints rather than the obsolete diagnostic phrase “nothing was changed”; the shared admission helpers also run after owned-process cleanup, when that phrase would be misleading.
The suite's existing Darwin-specific index-lock mtime fault injection was not exercised.

A checkout-local throwaway smoke separately executed the recovery fixture's production inventory/reaper boundary, including its command-scoped `ID` and `BACKEND` inputs: the generated owned process was removed and the unrelated process remained alive.
No Herdr session was provisioned in this CI follow-up; the native named-lab evidence above is unchanged.

The subsequent required-prerequisite CI correction was verified on 2026-10-06.
Provider reads (`gh pr view`, `gh pr checks --json`, and the existing job log) succeeded without credential or configuration changes.
Run `37512668073`, Herdr job `112437553561`, belongs to head `0aa309b273a5a3821687943679053fb5dad58acb`; its green result is not recovery-regression proof: the exact script reported `tasks-axi not found`, `exit=0`, and `gate_skip=true`.

The Herdr job now installs tasks-axi using the existing npm convention before running the family.
The existing `--fail-on-gate-skip` option accumulates repeated tokens, so this lane rejects both missing Herdr and missing tasks-axi at the shared serial/parallel result boundary.
A throwaway executable smoke parsed the workflow and ran its actual npm installation command with a checkout-local prefix/cache; the installed CLI reported `0.2.6`.
With tasks-axi deliberately absent from PATH, the original recovery entrypoint under the workflow's parsed required-skip options failed before provisioning (`exit=1`, `failed=1`, `skipped_gate=0`).
An ordinary executable fixture under those same options passed with `gate_skip=false`.
Shell syntax checks, pinned ShellCheck 0.11.0 full extended analysis of the changed shell files, and actionlint of the workflow passed.

Current `origin/main` (`12609b8641addef89bf4ab980ad490644395daf5`) was merged without rewriting the task history.
The merge retains the exact acquisition abort target and the approved release of presentation custody before allocation.
Main's acquisition-contention fixture now proves that release, then uses the existing ownership-sensitive lock API to hold fixture-owned contention; it releases the lock before resuming allocation and before failure cleanup.
The guarded acquisition entrypoint (`tests/fm-spawn-acquisition-herdr-e2e.test.sh`) passed through `fm-test-run.sh` with `exit=0`, `failed=0`, and `gate_skip=false` (306609 ms).
Both flat and projected acquisition cases ran; the flat case also exercised fixture-held contention, preservation of both live leases, and exact cleanup of only the refused acquisition after the projected launch.
The complete runner and workflow contract suites also passed through `fm-test-run.sh` (`total=2`, `failed=0`, `skipped_gate=0`): runner 693622 ms, workflow 12439 ms.
The runner suite exercised singleton and repeated required-skip flags, both option forms and token ordering, ordinary skip accounting, serial/parallel result handling, and aggregate failure propagation.
The recovery regression's scenarios and the Herdr family's 20-minute step timeout are unchanged.
The outer executor must publish through the active pipeline, perform native current-base revalidation, and inspect the resulting real CI log for this exact recovery script completing with `exit=0` and `gate_skip=false` on a green mergeable head.
No new-head CI execution or Linux timing measurement is claimed by these local checks.

The next required Herdr run (`37521752809`, job `112468697923`) did execute this regression (`gate_skip=false`), but failed after held conclusion with “released cleanup presentation mutations lost exact session-lock ownership”.
The fixture audited explicit `pane close` calls but omitted the focus-safe shell-death route, which sends HUP to the verified lone idle shell instead.
The audit now observes both routes, including same-shell KILL escalation, without counting ordinary worktree-process reaping as a presentation mutation or changing production close behavior.
An executable signal smoke proved live-owner recording for HUP and escalation, ordinary TERM exclusion, and refusal of an unlocked HUP while its generated target remained alive.

Base `3db901238a6b389ea0ea33e336b98bcbb43d10c7` was integrated in merge commit `7d44ebf2`, preserving the recorded no-history-rewrite decision.
Its non-authoritative backlog staging and pre-signal process audit coexist with split custody: staging and owned cleanup precede exact Herdr reacquisition; legacy stamping and authoritative publication follow it; refusal retires the stage through the existing trap.
The offline inventory fixture now supplies the generated project/state context and existing backlog audit library required by that updated reaper.

Verified on 2026-10-06 on macOS aarch64 using the checkout-local official Herdr 0.7.4 pin (protocol 16):

```sh
bin/fm-install-herdr.sh "$PWD/.ci-herdr-bin"
env PATH="$PWD/.ci-herdr-bin:$PATH" bin/fm-test-run.sh \
  --fail-on-gate-skip 'herdr not found' \
  --fail-on-gate-skip 'tasks-axi not found' \
  --json "$PWD/.ci-recovery-timing.json" \
  tests/fm-backend-herdr-recovery-lock-e2e.test.sh
bin/fm-lint.sh bin/fm-teardown.sh tests/fm-teardown.test.sh tests/fm-backend-herdr-recovery-lock-e2e.test.sh
actionlint .github/workflows/ci.yml
```

The exact recovery script completed with `exit=0`, `duration_ms=1793668`, and `gate_skip=false`; the runner reported `total=1`, `failed=0`, and `skipped_gate=0`.
All allocation, return, deliberately held conclusion/reaping, forced-secondmate recursion, fresh/reclaimed abort, replaced-generation refusal, close/retain bootstrap replay, structured-dead, inventory-isolation, sibling-custody and exact-focus scenarios passed.
Guarded lab cleanup preserved the default-fleet tripwire, and no shared pool operation was invoked.
Canonical pinned ShellCheck 0.11.0 full extended analysis and actionlint passed.
This is local macOS evidence, not a new-head Linux CI timing measurement; the required family timeout and all existing scenarios remain unchanged.

The merged teardown suite also passed through the public runner with a separate generated `FM_HOME` and the suite's ordinary temporary root outside the code root:
`env FM_HOME="$PWD/.ci-verification-home" bin/fm-test-run.sh --json "$PWD/.ci-teardown-timing.json" tests/fm-teardown.test.sh`.
It completed with `exit=0`, `duration_ms=2617651`, and `gate_skip=false` (`failed=0`, `skipped_gate=0`), including staged-marker replay/refusal, legacy stamp rollback, descendant custody, durable pre-signal audit and process-birth identity coverage.
An earlier invocation placing this suite's removable homes under checkout-local `TMPDIR` correctly reached the code-root removal refusal before the expected child-source refusal; no guard or assertion was changed to accommodate that placement.
The suite's existing Darwin-specific index-lock mtime fault injection was not exercised.

On 2026-10-08, nine focused teardown cases passed on macOS arm64 after the fork/upstream sync: authorized discard, lock contention and retry, ambiguous presence, prerequisite refusal, per-account namespace refusal, child preflight, and projection close/retention.
The namespace fixture supplies the existing captain-words file so forced teardown reaches lock resolution instead of stopping at discard admission; production namespace and custody checks are unchanged.
The foreign-owner arm executed; the existing other-account success and wrong-mode owner-shim arms require Linux and were skipped on Darwin.
A separate throwaway smoke executed the adapter's Linux namespace-reader branch with Darwin metadata translated to the GNU `stat` interface: an account-owned mode-700 directory was accepted, while wrong mode, foreign owner, and symlink inputs were refused. This is reader-branch evidence, not Linux end-to-end teardown evidence.

### Workspace-removal focus safety

The focus-flash regression ran on 2026-08-05 against both Herdr 0.7.5 protocol 17 and Herdr 0.8.0 protocol 19 on macOS aarch64, with the 0.7.5 run using the pinned upstream release binary first on `PATH`:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-focus-flash-e2e.test.sh
```

Observed output on Herdr 0.7.5:

```text
ok - old path: the explicit last-pane close of a non-focused workspace stole focus (w3	w3:t1 -> w2	w2:t1)
ok - mitigation: every in-operation sample preserved exact focus while the doomed workspace was removed
ok - mitigation: no explicit close and no corrective focus were needed on the defective release
ok - fallback: a doomed pane holding a persistent child exhausts the proof and takes the plain explicit close
ok - fallback on a defective release: a bounded wrong-focus window of 4 samples was fully restored to the anchor
ok - version floor: herdr 0.7.5 protocol 17 remains conservatively below the floor with steal_live=1
ok - version floor: an unconfigured home falls back flat on herdr 0.7.5 and the explicit opt-in still projects
evidence: herdr=0.7.5 protocol=17 steal_live=1 floor_verdict=1 default-session-tripwire=armed
```

Observed output on Herdr 0.8.0:

```text
ok - old path note: this Herdr release preserves focus across the explicit close; continuing with outcome-only assertions
ok - mitigation: every in-operation sample preserved exact focus while the doomed workspace was removed
ok - fallback: a doomed pane holding a persistent child exhausts the proof and takes the plain explicit close
ok - fallback on a focus-preserving release: the plain explicit close preserved exact focus throughout
ok - version floor: herdr 0.8.0 protocol 19 is at or above the floor and preserves focus
ok - version floor: an unconfigured home stays projected on herdr 0.8.0 and the explicit opt-in agrees
evidence: herdr=0.8.0 protocol=19 steal_live=0 floor_verdict=0 default-session-tripwire=armed
```

The same guarded named-lab command passed on 2026-09-03 against Herdr 0.8.2 after this regression joined the required `real-herdr-gated` lane.
It reported `steal_live=0 floor_verdict=0 default-session-tripwire=armed`, with the fleet's default session unchanged before and after.

Part C is the case the suite could not reach before: a doomed pane whose shell holds a persistent background child fails the lone-idle-shell proof on every sample, so the plan takes the plain explicit close, in the geometry where the closing workspace's right neighbour is a spacer rather than the focused anchor.
On 0.7.5 that fallback exposed a bounded four-sample wrong-focus window and restored the anchor exactly; on 0.8.0 the same fallback exposed none, which is why default-on projection is floored at 0.8.0 rather than mitigated further below it.
The suite also cross-checks its own Part A measurement against the floor classifier on whatever release it runs, so a drifted protocol-to-release mapping fails there rather than silently gating on the wrong thing.

### Attached foreground viewer

A pseudo-terminal registers as a Herdr foreground client only when its window grid is non-zero.
`script` and a bare `pty.fork()` from a non-tty parent both start at 0x0, which is why PR #4131 could validate only the detached half of the teardown focus guard and left its four attached-client scenarios untested.
The guarded `viewer start` path fixes the pty at the proven 40-row by 120-column grid, sets that size on the master fd before the fork, and scrubs inherited `HERDR_*` variables, which makes the attached scenarios reachable from a headless runner.

Measured on 2026-09-11 against Herdr 0.9.0 protocol 22 on macOS 26.5.2 aarch64 with Python 3.14.6:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-herdr-attached-viewer-live-e2e.test.sh
```

```text
ok - attached viewer: a pty sized before the fork registers as a real Herdr foreground client
ok - attached viewer: a live client on the target tab refuses the close and keeps the pane
ok - attached viewer: focus moving onto the target between planning and mutation still blocks the close
ok - attached viewer: a close preserves the fresh non-target focus the viewer moved to
ok - attached viewer: the projection seeded-tab prune refuses while a live client watches it
ok - attached viewer: detaching releases the refusal, so the guard tracks the client and not the pointer
```

Both halves of the recipe are load-bearing, and each was measured by removing it from the helper and re-running the guard on the same host and release.
Dropping the `TIOCSWINSZ` call and dropping the environment scrub each left startup reporting `no_foreground_client`, followed by the guard failure:

```text
not ok - could not attach a real foreground Herdr viewer over a sized pty
```

Re-run this guard after every Herdr upgrade.
A release that changed the foreground-client contract, the window-grid requirement, or the nested-viewer refusal would fail here first, and the detached regressions would keep passing while saying nothing about it.

### Presentation version floor

Default-on presentation projection is floored at Herdr 0.8.0.
The floor's structural signal is the selected running server's protocol number, falling back to the client protocol only when that selected session positively reports no running server, and the release mapping was measured on 2026-08-05 by running each pinned upstream macOS aarch64 release asset's own `status --json` through the guarded lab helper:

| Release | Reported version | Protocol | Carries both upstream focus fixes | Floor verdict |
|---|---|---|---|---|
| v0.7.3 | 0.7.3 | 16 | no | below |
| v0.7.4 | 0.7.4 | 16 | no | below |
| v0.7.5 | 0.7.5 | 17 | no | below |
| preview-2026-07-21-0f10e1453a7f | 0.7.5-preview.2026-07-21-0f10e1453a7f | 17 | no | below |
| preview-2026-07-29-44b3adb12552 | 0.7.5-preview.2026-07-29-44b3adb12552 | 18 | yes | below |
| preview-2026-08-04-d78e3d3b5126 | 0.8.0-preview.2026-08-04-d78e3d3b5126 | 19 | yes | above |
| v0.8.0 | 0.8.0 | 19 | yes | above |

No build lacking both fixes reaches protocol 19, and every pre-fix build tops out at 17, so protocol 19 is a safe structural expression of the 0.8.0 floor.
The one post-fix build below it is a preview that still reports a 0.7.5 version, so it is conservatively treated as below the floor, which costs a preview build its projection and never lets an unfixed build through.
The 2026-08-05 named-lab cross-version probe started a server from Herdr 0.7.5 and queried it with the installed 0.8.0 client; status reported client version 0.8.0 protocol 19, server version 0.7.5 protocol 17, server running true, and server compatible false.
That ordinary post-upgrade shape proves the running server owns the focus behavior, so the unconfigured default composes client and selected-server verdicts conservatively and rechecks after server ensure before publishing a journal or creating a workspace.

Refresh this table with the opt-in guard, which re-downloads the pinned assets, verifies their digests, and fails naming any release whose reported version, protocol, or verdict has moved:

```sh
FM_HERDR_VERSION_FLOOR_LIVE_E2E=1 tests/fm-herdr-version-floor-live-e2e.test.sh
```

The classifier itself, the config preference it composes with, and the one-warning-per-release behavior are pinned portably with no Herdr installed:

```sh
tests/fm-backend-herdr.test.sh
```

Observed guarantees: every measured release classifies as the table records; either the protocol or the version signal alone carries an at-or-above verdict, and each divergent pair flips once the carrying signal is removed; client and running selected-session server verdicts compose conservatively, an unreadable server-running state and losing both release signals report indeterminate and fall back flat, the default is rechecked after server ensure before projection publication, an unconfigured home is projected only at or above the floor, an explicit `on`, including the historical empty opt-in file, is honored below it, and the below-floor warning is emitted once per home per detected release rather than once per spawn.

The whole real-Herdr lane was run on 2026-08-05 against both the CI-pinned Herdr 0.7.4 protocol 16, which is below the floor, and Herdr 0.8.0 protocol 19, which is at it:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh bin/fm-test-run.sh --lane real-herdr-gated
```

Both runs reported `family=real-herdr-gated count=11 failed=0`.
The projection suite's unconfigured-home case is release-aware rather than pinned to one outcome, so it proves the projected default on 0.8.0 and the flat fallback with its naming warning on 0.7.4:

```text
ok - real Herdr lab: a home that configured nothing is projected by default on herdr 0.8.0
ok - real Herdr lab: a home that configured nothing falls back flat on below-floor herdr 0.7.4 with one naming warning
```

Every other case in that suite uses an explicit opt-in or opt-out, so the floor leaves them unchanged on both releases.

Direct lab probes on 2026-07-28 established the removal rules the emptying-close plan relies on, each verified with `workspace list` focus reads around one mutation in a guarded `fm-lab-` session:

- An explicit `pane close` that emptied a non-focused workspace moved focus off the focused workspace in both before-focus and after-focus geometries.
- Ending a workspace's lone shell preserved the focused workspace exactly when the dying workspace sat behind it or the focused workspace was last, and moved focus to the focused workspace's right neighbor otherwise.
- The production focus-preserving close in the dangerous geometry repositioned the doomed workspace, ended its proved shell, and left every concurrent focus sample on the exact anchor with no corrective `tab focus` issued.

Two real-hardware conditions were required for the pane-death path to engage and are now encoded in the adapter and its unit fixtures: BSD `ps` reports a login shell's `comm` as `-zsh`, and an idle shell transiently hosts a prompt helper (starship) as a second foreground process immediately after a `workspace.move` relayout, which the bounded settle window absorbs.

The rules match the v0.7.5 tag source (`close_selected_workspace` reassigns focus from the closing workspace's index; `handle_pane_died` only clamps the stale focused index), and the upstream default branch resolves both paths by workspace id (PR #1877, commit `165dca45`, for the explicit close; PR #1912, commit `a979916`, for pane death), so the plan degrades to a harmless reorder-then-remove once a release carries them.

The full projection and restored-shell suites were re-run on 2026-07-28 on Herdr 0.7.5 with the updated close path; the presentation suite completed with `real Herdr lab validation completed on Herdr 0.7.5 with the default-session tripwire intact`, and the restored-shell cleanup guarantee above was unchanged.

The teardown-level record-retention gate was verified on 2026-07-28 with metadata fixtures and a live contending lock holder:

```sh
tests/fm-teardown.test.sh
tests/fm-backend-herdr.test.sh
```

Observed guarantees: admission contention retained the task branch, isolated copy, every durable record, and endpoint without attempting a pane close; cleanup completed after contention cleared.
An unknown structured-presence result after an attempted projected close retained the journal and every record with a nonzero exit, and every presence-gate mode accepted only structured not-found as gone.
[Cross-home recovery custody](#cross-home-recovery-custody) owns the current evidence for split cleanup custody and refusal followed by session-start replay.

The same fixtures verified three further boundaries on 2026-07-29: missing or malformed endpoint identity and an unparseable pane presence refused record removal with everything retained; the SIGKILL escalation re-read the exact pane's process information and refused to signal when a different shell pid owned the pane, falling back to the plain close with the original process untouched; and a reposition whose removal then failed on every path restored the exact original workspace order through a second verified move and reported the close as failed.

The teardown fixture was re-run on 2026-07-31 after extending the same fail-closed boundary through forced secondmate cleanup, including recursive cleanup of a nested secondmate whose Herdr grandchild close remains unconfirmed.

Observed output:

```text
ok - forced secondmate teardown preflights every Herdr child before cleanup mutation
ok - forced secondmate teardown retains Herdr child identity until exact pane disappearance
ok - forced teardown retains a nested secondmate home and its grandchild's Herdr identity when the grandchild close is unconfirmed
```

### Composer and operational input

Real captures verified these active distinctions:

- Claude and Codex use bare `❯` and `›` agent composers.
- Pi uses content between complete separator rows and requires exact native Pi identity.
- Dim or faint suggestion text is ghost content, while normally styled text is pending input.
- Grok dark truecolor placeholders are ghost content, while bright truecolor typed input remains pending.
- A bare shell prompt has no safe agent-composer container and is unknown.
- Codex 0.154's idle braille starfield rows are composer furniture, with the dated Herdr evidence and refresh command in [Composer classification matrix](#composer-classification-matrix).

`tests/fm-composer-ghost.test.sh`, `tests/fm-composer-lib.test.sh`, and the Herdr composer cases pin the exact captured ANSI bytes.
The U+2063 operational and routed-request separators were exercised through a real Pi-on-Herdr path; the byte-exact active regression is:

```sh
FM_SEND_MARKER_HERDR_E2E=1 \
  tests/fm-send-secondmate-marker-herdr-e2e.test.sh
```

### Native blocked event

The protocol-16 event path was measured on 2026-07-11 with Herdr 0.7.3 and Python 3.13:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-eventwait-smoke.test.sh
```

Observed output:

```text
ok - real herdr: events.subscribe capability gate passes
ok - real herdr: a driven idle->blocked transition returns the blocked record in 0.129s
ok - real herdr: the watcher fast-path enqueues a stale wake naming the task window
```

Polling remained active and is covered as the fallback for capability, connect, subscribe, and repeated reader failure.

### Agent lifecycle control

Herdr is one of the two backends whose recovery-grade agent-state classifier the control plane may trust ([agent-control.md](../agent-control.md)), so its lifecycle gating is measured against the real binary; reverified 2026-08-08 on Herdr 0.8.0, and first measured 2026-08-02 on Herdr 0.7.5 with identical results:

```sh
tests/fm-control-herdr-smoke.test.sh
```

Observed output, refreshed 2026-09-10 on Herdr 0.9.0 after the stale-registration fix (the two stale-registration lines are recorded under "Stale agent registration" below):

```text
ok - real herdr: exit on a pane with no registered agent is idempotent success
ok - real herdr 0.9.0: a gone session reads recoverable while a live pane and a malformed target do not
ok - real herdr: a drifted agent-free shell returns to its worktree and reuses the same endpoint
ok - real herdr: interrupt refuses when herdr's own agent registry reports no agent
ok - real herdr: interrupt delivers the harness's key and proves the agent survived it
ok - real herdr: no control verb removed the endpoint or the task's local copy
ok - real herdr 0.9.0: a registration Herdr keeps after its agent exits reads stale-agent and recovers as dead
ok - real herdr: exit on a pane with a stale registration is idempotent success
ok - real herdr: a stale registration no longer blocks relaunch, and the endpoint and local copy survive
ok - real herdr: an agent that does not stop fails closed instead of being reported as stopped
```

The lifecycle guard backs its synthetic registration with an inert Python interpreter symlinked as `claude` and launched with the recorded `FM_SPAWN_GEN`, then stops that process without launching a real harness.
That command is the guard that refreshes this record; run it after every Herdr upgrade rather than trusting the version above.

For Pi on Herdr 0.9.0, `herdr agent get` reflects whether the agent process remains live; its registration does not persist merely because the pane and parent shell do.
A Pi launched as a child of the pane shell (not via `exec`) that then `/quit`s or is SIGKILL'd leaves the pane and shell in place, and `agent get` returns `agent_not_found`.
A sibling live idle Pi stays `agent=pi` with `agent_status=idle`.
The [process-backed liveness contract](../herdr-backend.md#stale-agent-registrations) owns how those registered and unregistered panes are classified now.
The historical `herdr pane get` `.agent_status` could still read `idle` after the occupant was gone, so that field alone never established liveness.

```sh
tests/fm-backend-herdr-agent-exit-shell-e2e.test.sh
```

Refresh that live pair after every Herdr upgrade. Observed 2026-09-10 on Herdr 0.9.0 / protocol 22 with Pi 0.82.0 in an isolated `fm-lab-` session:

```text
ok - agent get distinguishes leftover-shell (dead/no-agent) from live idle Pi
ok - pane get agent_status lag cannot keep an exited occupant classified alive
```

### Endpoint recovery classification

Measured 2026-09-10 on macOS aarch64 against Herdr 0.9.0 (protocol 22) in an isolated `fm-lab-` session.

An endpoint recorded in a session whose server is not running cannot be read by any operational call, and `status` is the one command that answers with a body instead of refusing:

```sh
herdr pane get w1:p2 --session fm-lab-never-started
herdr status --json --session fm-lab-never-started | jq -c "{running: .server.running, status: .server.status}"
```

```text
{"id":"cli:pane:get","error":{"code":"server_not_running","message":"no herdr server is running at /Users/kunchen/.config/herdr/sessions/fm-lab-never-started/herdr.sock; run `herdr session attach fm-lab-never-started` to start or attach it"}}
{"running":false,"status":"not_running"}
```

The current [passive liveness contract](../herdr-backend.md#agent-liveness-probe) reads the pane first and consults status only when that pane read cannot be interpreted; it then reports a stopped session as `missing` only when the startup helper's read-only proof also finds no server process and no accepting socket; a failed probe or an unproven stop reads `unreadable`, and the endpoint recheck reads only from a running server because a saved pane may return after explicit recovery.
The status field is present on 0.8.2 protocol 20 and 0.9.0 protocol 22 alike (measured in "Client selection" above); protocol-20 coverage remains structural rather than a current live result.

Measured 2026-10-23 on macOS arm64 with Herdr 0.9.5 / protocol 22 in a fresh guarded lab, with adapter CLI calls routed through `fm-herdr-lab.sh run`:

```sh
fm_backend_herdr_cli "$HERDR_LAB_SESSION" status --json | jq -c '{version:.client.version,running:.server.running,socket_absolute:(.server.socket|startswith("/"))}'
fm_backend_herdr_server_ensure "$HERDR_LAB_SESSION"  # already running
# After the lab helper stops this session:
fm_backend_agent_state herdr "$HERDR_LAB_SESSION:w1:p2"
fm_backend_herdr_endpoint_absence_recheck "$HERDR_LAB_SESSION:w1:p2"
fm_backend_herdr_capture "$HERDR_LAB_SESSION:w1:p2" 1
```

The running ensure reused the server without launching, both stopped-session classifiers returned `unreadable`, capture refused, and a final status read still reported stopped.
That run predates the proven-absence rule above, under which the passive classifier reads such a session as `missing`; the rule was not re-measured live.
Guarded teardown succeeded with the default-session tripwire unchanged.
The two status normalizations were:

```text
{"version":"0.9.5","running":true,"socket_absolute":true}
{"version":"0.9.5","running":false,"socket_absolute":true}
```

The portable startup regression uses a first-on-PATH Herdr executable, real Unix listeners, and real sleeping server processes, never the installed Herdr server:

```sh
python3 tests/herdr-server-start-fixture.py "$PWD"
```

It exercises failed, simulated timeout-exit, empty, and contradictory stopped status with a live listener; an unreachable live process; an unscoped server inheriting no `HERDR_SESSION` beside another session's cold start, and one inheriting that session's name; proven absence; stale and invalid socket paths; unreadable process inventory; two concurrent starters that both succeed with one launch; read-only public state and crew-state entry points, including a stopped session read as `missing` only with proven absence; starter exit with inherited fd 3; the fm-remote guard and an adapter start racing to exactly one server; the guard releasing the start lock once its server runs, and when its server fails; a missing status socket supplied by `session list`; refusal when neither status nor `session list` names a socket; failed status reads during the post-launch readiness poll; a quoted client argv, undecodable process text, or an unreadable server session during the absence proof; a flattened macOS environment whose `HERDR_SESSION=` token may belong to another variable, which refuses; an unscoped server that exits before its environment read; and distinct failure messages for a refusal, a missing `python3` (exit 127), and a launch-preparation failure (exit 4).
The original implementation recorded unwanted `server` launches and retained the output pipe while its sleeping server remained alive; the fixed implementation refuses those launches and releases both the starter and pipe.
This is interception evidence, not a real duplicate-Herdr experiment.
`tests/fm-backend-herdr.test.sh` includes this regression in its normal suite.

The 2026-09-10 Herdr 0.9.0 drift-recovery smoke moved an agent-free shell back into its recorded worktree and relaunched into the same pane, leaving one task tab.
`tests/fm-control-herdr-smoke.test.sh` retains that live refresh and its issue #4091 assertion that a never-started session's endpoint reads `missing`.
`tests/fm-control-relaunch.test.sh` retains the tmux-specific drift refusal.
The full drift-recovery smoke was not rerun for the startup boundary change.

### Stale agent registration

Measured 2026-09-10 on macOS aarch64 against Herdr 0.9.0 (protocol 22) and Pi 0.85.1 in an isolated `fm-lab-` session (upstream issue #4115, duplicates #3639, #3487, #2908, #3545).

Herdr keeps a Pi registration after the Pi process has exited to a shell when a nested interactive shell sits under the pane's top shell, which is the crew shape `treehouse get` leaves behind; a plain `/quit` directly under the top shell, and a `kill -9` of Pi, both released it on this version.
Reproduced in the lab with a nested `zsh` under the pane shell, then `pi` with no prompt, then `/quit`:

```sh
herdr pane run w1:p1 zsh --session "$LAB"; herdr pane run w1:p1 pi --session "$LAB"
herdr agent get w1:p1 --session "$LAB" | jq -c '.result.agent | {agent, agent_status}'
herdr pane process-info --pane w1:p1 --session "$LAB" | jq -c '.result.process_info | {shell_pid, fg: .foreground_process_group_id, procs: [.foreground_processes[] | {pid, name, argv0}]}'
herdr pane send-text w1:p1 '/quit' --session "$LAB"; herdr pane send-keys w1:p1 Enter --session "$LAB"
herdr agent get w1:p1 --session "$LAB" | jq -c '.result.agent | {agent, agent_status}'
herdr pane process-info --pane w1:p1 --session "$LAB" | jq -c '.result.process_info | {shell_pid, fg: .foreground_process_group_id, procs: [.foreground_processes[] | {pid, name, argv0}]}'
```

```text
{"agent":"pi","agent_status":"idle"}
{"shell_pid":87754,"fg":35952,"procs":[{"pid":35952,"name":"node","argv0":"pi"}]}
{"agent":"pi","agent_status":"idle"}
{"shell_pid":87754,"fg":35834,"procs":[{"pid":35834,"name":"zsh","argv0":"zsh"}]}
```

Before the fix `fm_backend_agent_state herdr` read that second state as `alive`, so `bin/fm-control.sh <id> relaunch` and `bin/fm-spawn.sh --relaunch` were refused for as long as the registration lived, which is hours.
The registration is still present after the wait, and Herdr's own `pane report-agent` leaves the same shape behind on any pane, which is what the lifecycle-control guard uses.

Two vendor facts the fix rests on, both read from the outputs above and from `fm_backend_herdr_pane_process_state`'s `pane process-info` parse:

- Pi's process presents with kernel name `node` and argv0 `pi` (its foreground group also carries Pi's child `node` helpers with argv0 such as `npm view ... version`), so a running Pi is attributed by argv[0] exactly as the tmux probe attributes it; a symlink named `claude` to `sleep` presents as name `sleep`, argv0 `claude`.
- Herdr creates the record with its own placeholder `agent_status` of `unknown` the moment it notices Pi, before Pi's extension reports `idle`; that transient reads `unknown` in the pane classifier as it always did, and only a lifecycle status is subject to the process-level proof.

Subcommand presence below the 0.9.0 measurement, checked 2026-09-10 on macOS aarch64 against the pinned upstream release clients fetched from `https://github.com/ogulcancelik/herdr/releases/download/v<version>/herdr-macos-aarch64`:

| Release | sha256 |
|---------|--------|
| 0.7.1 | `16f4653f0491ea1e7d2b46b5b02542f18e1b82e88daaf9e2900572e5bb634df8` |
| 0.7.3 | `b31345392d004ec1f1b2c821e1ad601019fa8385fe1e4c6931321eb58a920773` |
| 0.7.4 | `24992e1625dbdcb18354a59e299e4b263c312400b31396cdc07cd46ed57f24a7` |
| 0.7.5 | `37350546b0012555943b92eaf962665de4e264395baeb44227b8015e8ff5b0d6` |

The command run against each client was `<client> pane --help`, which is client-side, session-independent, and opens no socket, and each printed the line:

```text
process-info  Show pane process information
```

This proves subcommand presence in the client only, not the server response shape, which is measured only on 0.9.0 above.

The live guard that refreshes this record runs by default wherever Herdr and Pi are installed, spends no model token, and fails naming both versions:

```sh
tests/fm-herdr-pi-stale-registration-live-e2e.test.sh
```

Observed 2026-09-10:

```text
# pi 0.85.1 under herdr 0.9.0: registered idle, foreground [{"name":"node","argv0":"node"},{"name":"node","argv0":"node"},{"name":"node","argv0":"rpiv-ask-user-question version"},{"name":"node","argv0":"npm view gentle-engram version"},{"name":"node","argv0":"pi"}]
ok - real herdr 0.9.0 + pi 0.85.1: a running registered pi classifies alive at process level
# herdr 0.9.0 kept the pi registration (idle) after /quit under a nested shell: the stale-registration branch is exercised
ok - real herdr 0.9.0 + pi 0.85.1: the registration left behind by a quit pi reads stale-agent and recovers as dead
```

`tests/fm-control-herdr-smoke.test.sh` proves the same shape through the control plane with no harness launched (the two `stale` lines under "Agent lifecycle control" above): a registration over a real agent-named process reads `alive`, stopping that process makes the pane read `stale-agent` and recover as `dead` while `agent get` still reports the record, `exit` then reports `already-stopped`, and `--relaunch` reuses the same endpoint with the local copy intact.
`tests/fm-backend-herdr.test.sh` pins the logic portably with canned `process-info` bodies over real processes, driving the signals apart: the identical shell-only foreground reads `stale-agent` for a childless shell and `live` when an agent-named process is still a descendant of that shell, a `working`, `done`, or `blocked` record over a shell-only pane reads the same as `idle`, an unreadable process view reads `unknown` and refuses husk closing, a transient prompt helper beside the shell settles into `stale-agent` on the next shell-only sample while a foreground that never settles within the bound still reads `live`, and `busy_state` verifies a `working` record before reporting busy.
`tests/fm-crew-state.test.sh` pins the recovery classifier: a stale registration over a shell-only pane reports agent gone rather than alive or unreachable, and a stale `working` record never reports the pane working.
A stale-registration pane is never a husk: create, reclaim, presentation recovery, and session cleanup keep refusing it, and only recovery reuses it.

### Pane status authority across a relaunch

Measured 2026-09-21 on Linux x86_64 against Herdr 0.9.1 (client protocol 22) and Pi 0.86.1, in an isolated `fm-lab-` session (`bin/fm-herdr-lab.sh`), after the same freeze was observed live on a relaunched Pi crewmate whose pane read `idle` while its validation pipeline ran.

The stale registration above is not only a recovery-classification problem: it is the pane's status AUTHORITY, and it is bound to one agent session identity. Herdr applies a lifecycle/session report only when it matches what it bound, so an agent started FRESH in that pane - the shape `bin/fm-control.sh <id> relaunch` produced before this fix - reports a new session into a pane that ignores it. The pane then stays at whatever the previous agent last reported: working reads idle, indefinitely, because the registration outlives its process and nothing from outside repairs it.

Reproduced with a real Pi under a nested shell, `/quit`, and a second fresh Pi in the same pane:

```sh
# nested shell, then a real pi (a prompt is what makes the extension report;
# session_start alone did not register on this version)
herdr pane send-text w1:p1 'zsh' --session "$LAB"; herdr pane send-keys w1:p1 Enter --session "$LAB"
herdr pane send-text w1:p1 "$PI --tui-mode regular 'say ready'" --session "$LAB"; herdr pane send-keys w1:p1 Enter --session "$LAB"
herdr agent get w1:p1 --session "$LAB" | jq -c '.result.agent | {agent_status, session: .agent_session.value}'
herdr pane send-text w1:p1 '/quit' --session "$LAB"; herdr pane send-keys w1:p1 Enter --session "$LAB"
# then start a SECOND fresh pi in the same pane and re-read
```

```text
{"agent_status":"idle","session":"/home/u/.pi/agent/sessions/--wt--/2026-09-21T14-10-08-776Z_01a0c44d.jsonl"}
# after /quit: the registration and its session are still there, process gone
{"agent_status":"idle","session":"/home/u/.pi/agent/sessions/--wt--/2026-09-21T14-10-08-776Z_01a0c44d.jsonl"}
# after a FRESH second pi started working in that pane: unchanged
{"agent_status":"idle","session":"/home/u/.pi/agent/sessions/--wt--/2026-09-21T14-10-08-776Z_01a0c44d.jsonl"}
```

Two repair paths were measured and do not work, so the reference is preserved rather than cleared:

- `herdr pane report-agent-session` / `report-agent` from another process are accepted (rc=0) and never applied, for `--source herdr:pi`; the same source's reports are accepted when the reporting process is the registered pane agent (Pi's own extension) and when a custom source is used, which is how the smoke fixtures register one.
- `herdr pane release-agent --source herdr:pi --agent pi` on that stale registration is accepted (rc=0) and changes nothing, matching its documented guard that it only ends authority when the agent process exits.

Resuming the bound session instead makes the replacement's reports land, which is what `bin/fm-spawn.sh` now does for a relaunch:

```text
# C: quit the fresh second pi, then pi --session <the bound path> with a slow turn
poll 8: {"agent_status":"working","session":".../2026-09-21T14-10-08-776Z_01a0c44d.jsonl"}
```

The read that supplies the reference is `bin/backends/herdr.sh`'s `fm_backend_herdr_pane_agent_session_ref`, the per-harness rule is `bin/fm-control-lib.sh`'s `fm_control_relaunch_resume_flag`, and the launch argument is composed by `relaunch_resume_args` in `bin/fm-spawn.sh`; `docs/herdr-backend.md` "Agent status authority and relaunch" owns the contract. Nothing here changes `resume` as a control verb, and only a relaunch asks for it.

### Native omp default-band composer

The [live task-attribution contract](../agent-control.md#live-herdr-task-attribution) owns lifecycle authorization independently of composer classification.

Measured 2026-10-06 on macOS aarch64 with omp 18.6.3 in a fresh guarded, named non-default Herdr lab.
The shared classifier recognized the native status-band header and adjacent `╰─` input row without a Firstmate composer overlay.
Actual empty captures classified `empty` and extracted no draft; unsubmitted `!git diff` classified `pending`, extracted completely, and ordinary exit refused without changing the screen or recorded task identity.
An unsubmitted multiline draft containing literal borders, status-shaped text, and a pasted band remained pending and fully extractable, including cursor-on-root and cursor-on-continuation checks.
These public-API checks passed in both default-locale and fresh `LC_ALL=C` Bash processes.
No model input was submitted, and guarded lab teardown succeeded.
The saved actual renderer captures and focused portable checks are refreshed with `bash tests/fm-composer-native-band.test.sh` and `LC_ALL=C bash tests/fm-composer-native-band.test.sh`; these checks do not themselves launch the live lab.

### Bare native omp restoration and managed recovery

The [live task-attribution contract](../agent-control.md#live-herdr-task-attribution) owns the current inspection-only boundary.
Older native-restored lifecycle-success measurements do not authorize recovery under that boundary.

#### Captured renderer evidence

The compact composer fixtures in `tests/fixtures/omp-bordered-{empty,pending}.ansi` were captured from real omp 18.6.0 in a guarded named Herdr lab.
The native-band fixtures were measured on 2026-10-06 with omp 18.6.3 on macOS aarch64; the preceding [default-band record](#native-omp-default-band-composer) owns those observations.
Real omp 18.6.1 borderless captures established the two-space continuation gutter for quote, heading, and pasted-frame input.
The renderer's [editor layout](https://github.com/can1357/oh-my-pi/blob/v18.6.1/packages/tui/src/components/editor.ts#L2557-L2587) and [borderless style](https://github.com/can1357/oh-my-pi/blob/v18.6.1/packages/tui/src/components/composer/borderless.ts) corroborate that geometry.
Unsubmitted `preface\n\n╭── π > model > path ─╮\n│ │\n╰─  ─╯` and its `> quote` / trailing `❯ ` variants demonstrated that a pasted frame can resemble an empty composer inside a draft.
The historical classifier refused those ambiguous captures and content extraction returned status 1 without output; the shared classifier's current verdict contract, including `unknown-draft`, is owned by [`bin/fm-composer-lib.sh`](../../bin/fm-composer-lib.sh).
`tests/fm-composer-native-continuation.test.sh` covers quote and heading continuations, literal borders, blank boundaries, status-shaped rows, cursor and cursorless selection, normalized extraction, and both UTF-8 and `LC_ALL=C`.
`tests/fm-composer-native-band.test.sh` covers owned blank and braille continuations and unproven-gutter refusal.
`tests/fm-composer-lib.test.sh` covers braille gutter blockers and captured roots, enclosing Pi ownership, and standalone boxed composers.
These captured-frame regressions do not themselves launch a live harness.

#### Current native-restoration guard

```sh
FM_OMP_REBOOT_LIVE=1 HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  bash bin/fm-test-run.sh tests/fm-launch-proof.test.sh tests/fm-omp-reboot-live-e2e.test.sh
```

The live guard starts actual `omp --resume=<ref>` task and local-secondmate processes in a guarded named Herdr lab.
Its native session fixtures contain a valid header and an initial user message encoded by the public Firstmate launch-brief encoder.
It exercises the native restore command, not a host reboot, and submits no model request.
The private boxed-composer profile, built-in model, and fixture-only placeholder key allow rendering without operator settings or credentials.
All Herdr calls, including production-adapter calls, pass through the session-pinning lab helper.
The native processes use private HOME and XDG roots, config and agent directories, and profile selectors; Firstmate's state, data, config, and projects overrides point at the private fixture home.
The guard checks that unmanaged task and secondmate agents remain unchanged for empty, prose, `!git diff`, and `$ print(1)` composers across interrupt, exit, relaunch, direct launch inspection, and reboot sweeps.
Before snapshotting the native screen, the guard waits for the encoded launch brief to render and the resumed transcript to settle; an idle composer alone can precede that startup replay.
Preservation assertions cover live PID, screen, busy generation/state, task metadata and instructions, recorded profile, charter and child records, branch, HEAD, and dirty work.
The [destructive lab safety contract](../herdr-backend.md#destructive-lab-safety) owns teardown-gated dependency cleanup and the default-session tripwire.
This guard does not modify remote secondmates, unrelated panes, shared worktree pools, or global Herdr configuration.

#### Recorded-task attribution

`tests/fm-launch-proof.test.sh` covers matching and missing kernel environment pins, versioned and legacy records, foreground ancestry, shells and helpers, interpreter-based harnesses, and rejection of argv, cwd, and initial-message shortcuts.
Its kernel-environment probes are identity-registered and remain alive until cleanup, rather than expiring while a slow host is still reading them.
Its `test_launch_proof_pinned_personal_switch` case changes only the active session proof and verifies that a same-PID personal-session switch loses managed authority.
`test_reboot_recovery_inspects_without_native_attribution` in `tests/fm-control-relaunch-backends.test.sh` covers inspection without lifecycle input or task-record mutation.
`tests/fm-omp-harness-watch.test.sh` covers activation, cancelled and rolled-back transitions, shutdown, and child-event preservation with both minimum-runtime and newer context shapes.
Profile and raw-shell launch regressions assert successful execution with unrelated missing or unlisted defaults and preserved shell effects; they do not require zero harness calls, because the supported-version preflight may invoke `omp --version` before launch.
The token-free installed-runtime refresh for the production proof extension is:

```sh
FM_OMP_TASK_SESSION_LIVE=1 bash tests/fm-omp-task-session-live-e2e.test.sh
```

The RPC refresh drains complete frames directly from the stdout file descriptor, including frames coalesced into one read, and allows the same 90-second cold-start bound as control-plane relaunch.

For focused real-native cleanup proof without the lifecycle matrix:

```sh
FM_OMP_REBOOT_LIVE=1 FM_OMP_REBOOT_CLEANUP_SMOKE=1 \
  bash tests/fm-omp-reboot-live-e2e.test.sh
```

### Away-mode transport

The away daemon is no longer launched on Pi; the away posture there is the record `bin/fm-afk-contract.sh` owns.
The Pi/Herdr away posture and return transport was verified on 2026-09-08 against a real Pi primary in an isolated Herdr lab session, Herdr 0.9.0 and Pi 0.82.0:

```sh
FM_AFK_PI_HERDR_E2E=1 HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-afk-pi-herdr-return-e2e.test.sh
```

Relevant transport output:

```text
ok - real Pi primary: the away posture is recorded with no daemon launched
ok - real Pi/Herdr: nothing injects into the captain pane under the away posture
evidence: herdr=herdr 0.9.0 pi=0.82.0 target=fm-lab-fm-afk-pi-return-37189-7133:w1:p1 archived-records=2
```

Observed guarantees: `fm-afk-launch.sh start` refused on the Pi primary and the posture was recorded with no daemon pid, flag, or terminal; a pending real Pi draft was left untouched with nothing submitted into the captain pane; the unmarked return request was recognized as the return, rendered the brief health first, and opened the catch-up gate on the live blocker; resolving the blocker cleared the gate, and a clean re-entry and return left exactly one archived record per away window.
The current guard uses one `enter` call for each entry, so no separate confirmation sits between `/afk` and the durable record.
The current catch-up reporting boundary is pinned by `tests/fm-afk-return.test.sh` and the same live entry point: Bearings continues through a pending return catch-up, projects its posture as an action-free warning outside Captain's Call, and drops that warning after the gate clears, while an active away window still refuses.
The fixture captures submitted input through Pi's `input` extension hook, so the lab agent directory needs no provider credentials.
The daemon injection transport into a live composer keeps its coverage in `tests/fm-afk-inject-herdr-e2e.test.sh` for the harnesses that still run the daemon, and the dedicated Herdr daemon workspace topology is covered by `tests/fm-afk-launch.test.sh` and preserves the captain tab's pane count.

## Zellij

The current compatibility floor and latest verification are Zellij 0.44.0 with `jq` on macOS aarch64.
All real tests use a uniquely named session and `tests/zellij-test-safety.sh`; they never touch a session named `firstmate` or call all-session deletion.

| Guarantee | Command shape | Result |
| --- | --- | --- |
| Headless session | `zellij attach -b <name>` without a TTY | Created a persistent background session and returned. |
| Session list | `zellij list-sessions --short --no-formatting` | Returned one plain name per line without starting a session. |
| Create tab | `zellij action new-tab --cwd <dir> --name <title>` | Returned a numeric tab id and focused the new tab when a client was attached. |
| Pane discovery | `zellij action list-panes --json` | Included terminal pane id, tab id, plugin flag, and top-level `pane_cwd`. |
| Literal send | `zellij action paste --pane-id <id> -- <text>` | Left text unsubmitted. |
| Keys | `send-keys --pane-id <id> Enter`, `Esc`, and one argument `Ctrl c` | All three shared operations worked. |
| Capture | `dump-screen --pane-id <id>` or `--full` | Worked with no attached client; no line-bound flag exists. |
| Styled capture | `dump-screen --pane-id <id> --ansi` | Preserved ANSI styling ("Composer classification matrix" above); feeds the zellij composer classifier. |
| Close | `close-tab-by-id <id>` | Removed the live task pane and tab together. |
| Failure exit | actions against missing targets | Returned exit 0, requiring structural preflight and output-shape validation. |

`pane_cwd` stayed frozen when a foreground subshell changed directory.
The marker-delimited `pwd` probe returned the live nested cwd and is covered by the real smoke.
The focus mitigation restored the previously active tab after `new-tab`, with the unavoidable narrow race documented in the operator guide.

```sh
tests/fm-backend-zellij.test.sh
tests/fm-backend-zellij-smoke.test.sh
```

The real lifecycle smoke proved spawn, metadata, nested-subshell worktree discovery, send, capture, unlanded-work refusal, approved local landing, exact tab cleanup, and session cleanup without retaining task-specific ids or branch names here.

## Orca

Real readiness was verified against `/usr/local/bin/orca` with `/Applications/Orca.app` bundle version 1.4.116.

```sh
orca status --json
```

Observed fields:

```text
result.runtime.reachable=true
result.runtime.state=ready
```

`orca terminal create --json` returned `result.terminal.handle`.
`orca worktree create` returned `result.worktree.id` and `result.worktree.path`.
Speculative bare ids and nested terminal fields were deliberately rejected.

```sh
tests/fm-backend-orca.test.sh
tests/fm-backend.test.sh
tests/fm-bootstrap.test.sh
```

The fake-Orca suite covers readiness, registration, create response parsing, metadata routing, popup-safe submit, and path-matched release refusal.

## cmux

The current compatibility floor is cmux 0.64, and the active live evidence uses 0.64.17 build 97 on macOS aarch64.
Real tests use only exact `fm-test-` workspaces guarded by `tests/cmux-test-safety.sh` and never quit or relaunch the captain's app.

```sh
cmux version
cmux ping
```

Observed version:

```text
cmux 0.64.17 (97) [9ed29d81a]
```

Source and live checks established the five control modes:

- `off` starts no listener.
- `cmuxOnly` rejects an external Firstmate process by ancestry.
- `automation` uses an owner-only 0600 socket with no handshake.
- `password` uses the same 0600 socket plus `auth <password>`.
- `allowAll` uses a 0666 socket with no authentication.

The live default rejection was `Access denied - only processes started inside cmux can connect`.
The live password challenge was `Authentication required - send auth <password> first`.
The app configuration writer did not retain a hand-added socket password, which is why the operator guide requires Settings and a local Firstmate password source.

Current active CLI findings:

| Guarantee | Command shape | Result |
| --- | --- | --- |
| Create | `new-workspace --name <title> --cwd <dir> --focus false --id-format uuids` | Created one workspace with one surface without focusing it. |
| Fresh readiness | `list-panes --workspace <id> --json --id-format uuids` | Found a brand-new surface before content existed. |
| Fresh read counterexample | `read-screen` before any write | Returned `internal_error: Failed to read terminal text`. |
| Literal send | `send --workspace <id> --surface <id> -- <text>` | Left text unsubmitted. |
| Keys | `send-key ... enter|escape|ctrl-c` | All shared key operations worked. |
| Nested cwd | `current_directory` plus foreground subshell | Structured cwd froze; the marker-delimited `pwd` probe found the live cwd. |
| Last surface | `close-surface` on the only surface | Refused with `invalid_state: Cannot close the last surface`. |
| Last workspace | `close-workspace` on the only workspace in a window | Printed success but left the workspace present. |

The last-workspace workaround was reverified on 2026-07-10 in Automation mode.
After creating one unfocused unnamed sibling in the same window, `close-workspace` removed the exact task workspace and left only cmux's default sibling.
A selected non-last workspace closed directly, proving that window cardinality rather than selection is the trigger.

Source inspection confirmed each workspace constructor creates a new UUID with no restored-id input.
Recovery therefore remains title-based.
The bundled Claude wrapper was observed stripping `CMUX_*` variables on its failed socket-probe path while retaining the app bundle id, supporting the macOS-only bundle-id and ancestry fallbacks.

```sh
tests/fm-backend-cmux.test.sh
tests/fm-backend-cmux-smoke.test.sh
```

The real smoke proves socket access, fresh readiness, current-path probing, send and keys, bounded capture, title identity, and guarded exact cleanup.

### Claude composer confirmation

The borderless Claude composer confirmation was verified on 2026-08-09 with cmux 0.64.22 build 102 and Claude Code 2.1.226 on macOS aarch64.
An isolated real Claude worker rendered a bare `❯` plus U+00A0 row between horizontal rules.
The cmux classifier returned `empty`, and one `fm-send.sh --resolve-key <key> ALBATROSS` command - which used the typed path before ordinary task steers moved to the inbox - appended the matching `resolved` event before the worker reported completion.
The terminal capture contained exactly one submitted `❯ ALBATROSS` row.
The dated proof used this command:

```sh
FM_CMUX_CLAUDE_COMPOSER_LIVE=1 bin/fm-test-run.sh tests/fm-cmux-claude-composer-live-e2e.test.sh
```

That guard still addresses the worker by task selector, so it no longer reaches the typed submit path and is not a current refresh entry point for this guarantee.
The portable classifier regression is `tests/fm-backend-cmux.test.sh`.

## Codex App host tools

A reusable Desktop host-tool smoke ran on 2026-07-06 against Codex Desktop bundle version 26.623.101652, build 4674, bundle id `com.openai.codex`.
Local paths and task-specific ids are intentionally not retained here.

The host-tool sequence was:

1. list a saved project;
2. create a Desktop-owned worktree thread;
3. recover and read the thread while active and after completion;
4. verify the thread appended a Firstmate status line and wrote its report;
5. send a follow-up to the same thread;
6. read the completed follow-up;
7. archive the exact thread;
8. read the archived transcript with state `notLoaded`.

Observed guarantee: a Desktop-owned thread can write Firstmate lifecycle files when the prompt provides an authorized absolute path, and create, send, read, and archive work at the Desktop host-tool layer.
The missing guarantee remains a supported shell-callable bridge that lets Firstmate perform those operations against the same visible Desktop endpoint.
App-server partial methods and raw socket experiments do not satisfy that bridge contract.

## Cursor Agent CLI

Cursor runs crewmate, scout, secondmate, and primary work; [`supervision.md`](supervision.md#cursor-primary-park-2026-08-13) owns the primary evidence.
The evidence below was produced on 2026-08-11 against the installed signed CLI on macOS 26.5.2 arm64 with tmux 3.6a, running as `kunchenguid`, and extended on 2026-08-13 with the tmux composer verdict below.

- Binary: `~/.local/bin/cursor-agent`, canonicalizing into `~/.local/share/cursor-agent/versions/2026.08.11-e8db854/cursor-agent`.
- Version: `cursor-agent --version` reported `2026.08.11-e8db854`, and `cursor-agent status` reported a logged-in account.
- Both installed names, `cursor-agent` and the legacy alias `agent`, resolve into that same versioned install tree.

Resolution prints the STABLE launcher rather than the canonical target, because the canonical path carries a version the CLI replaces on its own auto-update.

### Process identity

`#{pane_current_command}` and `ps -o comm=` disagree for cursor, which is why identity reads both:

| Source | Observed value |
| --- | --- |
| `#{pane_current_command}` | `node` |
| `ps -o comm=` | `/Users/<user>/.local/bin/cursor-agent` |
| child argv | `.../bin/cursor-agent --use-system-ca .../versions/2026.08.11-e8db854/index.js --trust --yolo` |

`node` matches no harness name pattern, so a cursor pane is identified from Cursor's own name or install tree in the path or argv[0].
An unrelated `node` or `agent` matches neither and classifies `other`, which the liveness callers fold into `ambiguous` rather than `dead`.
A live cursor pane returned `alive`; a plain shell pane in the same run returned `dead`.

### Environment markers and detection ordering

Read from the live agent process and from a tool subprocess it spawned:

| Marker | Where observed |
| --- | --- |
| `CURSOR_INVOKED_AS=cursor-agent` | the agent process itself, and its children |
| `CURSOR_AGENT=1` | child/tool processes only |
| `CURSOR_CONVERSATION_ID=<uuid>` | child/tool processes |
| `AGENT_TRANSCRIPTS=<projects-root>/<slug>/agent-transcripts` | child/tool processes |

Cursor does not clear an inherited `CLAUDECODE`, so ordering decides the verdict within the marker layer.
With both markers set and ancestry silent, `bin/fm-harness.sh` reports `cursor`; with `CLAUDECODE` alone it still reports `claude`.
[Harness detection precedence](#harness-detection-precedence) owns what happens when a structural ancestor of another harness is present, which outranks either marker.

### Composer

Cursor's composer is a BARE row whose prompt glyph is `→` (U+2192); there is no border.
Its idle placeholder is `Plan, search, build anything` in a fresh session and `Add a follow-up` after a completed turn.

The styled capture of an idle composer row was:

```
ESC[48;2;21;21;21m ESC[2m→ ESC[0;7mESC[48;2;21;21;21mPESC[0;2mESC[48;2;21;21;21mlan, search, build anythingESC[0m
```

The glyph and the placeholder tail are dim (SGR 2), but the cell under the terminal cursor is reverse video (SGR 0;7).
Reverse video is neither dim nor a dark foreground, so ghost stripping leaves a lone `P` and an idle composer read `pending` before the fix.
After teaching the shared classifier the glyph, both placeholders, and the plain-row remnant rule, the same captures read `empty` on the styled cursorless backends, while real typed text - including text typed to exactly match the placeholder - still read `pending`.
An unstyled capture has no ghost-strip proof and correctly stays `unknown`.

#### tmux composer verdict, corrected 2026-08-13

The 2026-08-11 record that a Cursor pane's tmux composer verdict is `unknown` in every state described the cursor-ANCHORED read, which remains true: `#{cursor_y}` was 25 with `#{cursor_flag}` 0 on an idle pane, pointing below the footer, so tmux's cursor row is not a composer locator for Cursor.
Read cursorlessly, the same live capture classifies correctly, so the composite verdict is no longer `unknown`:

```text
cursor_y=25  cursor_flag=0
with-cursor : unknown      cursorless : empty     (idle composer)
with-cursor : unknown      cursorless : pending   (real typed text, not submitted)
with-cursor : unknown      cursorless : unknown   (agent exited to a shell)
```

`bin/fm-tmux-lib.sh` therefore reclassifies cursorlessly only when the pane's foreground process group is provably Cursor, so every other harness keeps the strict blank-cursor-row posture.
That supplies the genuine composer-empty proof required for away-mode escalation delivery.
A live injection through `bin/fm-supervise-daemon.sh`'s own `inject_msg` into a real Cursor pane returned 0 and the pane processed the typed `FIRSTMATE_OP: v1 away-supervisor:` escalation.

`tests/fm-tmux-agent-liveness.test.sh` pins this with real processes and no Cursor installed: it asserts the cursor-anchored source is blind, that the composite still reads `empty` idle and `pending` with typed text, that an identical screen stays `unknown` when the pane is not Cursor, and that a stale Cursor screen over a dead shell never reads `empty`.

### Busy state

Cursor writes a per-conversation transcript at `<projects-root>/<workspace-slug>/agent-transcripts/<conversation-id>/<conversation-id>.jsonl`.
Each turn is bracketed by a `role:user` open and a typed `{"type":"turn_ended","status":...}` close.
Observed closes: `success` for a completed turn, and `aborted` with `"error":"User aborted/interrupted manually."` after a single Escape.

The trailing close landed 0 seconds after the pane's busy footer cleared on a normal turn.
The transcript does NOT accumulate one close per turn, so a count of closes is not a progress signal; only the trailing record is.
After an interrupt the aborted close was observed within seconds in some runs and not within twenty seconds in others, so `bin/fm-control-lib.sh` deliberately claims no cancellation acknowledgement for cursor.

Binding never reconstructs cursor's workspace-slug directory name, which collapses path separators.
Cursor records the exact absolute workspace path in each project directory's `.workspace-trusted`, and the binding matches on that value.

### Rendered busy token, delivery only

Mid-turn the pane showed a braille spinner plus a verb, and `ctrl+c to stop` on the composer row; both the verb line and that token were absent the instant the turn ended.
The same version rendered `Working` in one turn and `Running` in the next, so the TOKEN is matched and the verb is not.
This row is a delivery guard for submit acknowledgement only; recorded worker state comes from the transcript fold.

### Launch, lifecycle, and skills

| Fact | Observed |
| --- | --- |
| Workspace trust | `--trust` suppressed the prompt; `--yolo` alone did NOT, and the prompt blocks a fresh worktree |
| Autonomy | `--yolo` (alias of `--force`); the footer renders `Run Everything` |
| Worktree | `-w/--worktree` allocates a SECOND worktree under `~/.cursor/worktrees` and is never passed |
| Effort | no effort flag exists; requested effort stays in task metadata |
| Interrupt | single Escape; the pane showed `Cancelled` and the composer returned to its placeholder, so no clear key is needed |
| Exit | `/exit` |
| Skill invocation | `/<skill>`; cursor discovers firstmate's user-level skills, and `/no-mistakes` autocompleted with firstmate's own description and invoked the skill |
| Slash popup | real: the first Enter closes the popup and a SECOND Enter submits, the same hazard as grok, covered by the submit core's retried Enter |

### End-to-end

A throwaway scout was spawned through `bin/fm-spawn.sh --scout --backend tmux` on a real cursor worker and driven to completion:

1. the launch delivered its brief positionally and the agent executed it;
2. `state/<id>.cursor-session` was written with the task worktree;
3. the transcript fold read `busy` mid-turn and `idle` after it;
4. `bin/fm-send.sh` delivered a steer through the then-current typed path and exited 0;
5. `bin/fm-control.sh <id> interrupt` cancelled a running turn;
6. `bin/fm-control.sh <id> exit` stopped the agent;
7. `bin/fm-teardown.sh` refused until the scout's report and decision gate were satisfied, then removed the session record.

### Herdr backend

The tmux run above is the reference; this section is the separate Herdr proof, produced on 2026-08-12 against Herdr 0.8.0 (client and server, protocol 19) and the same signed `cursor-agent` 2026.08.11-e8db854 on macOS 26.5.2 arm64.
Every step ran inside an isolated `fm-lab-` session provisioned by `bin/fm-herdr-lab.sh`, launched from a neutral parent outside any Herdr pane, with the live default session's pane count checked before, during, and after; it stayed at 7 throughout.

**Herdr's native agent state is unusable for Cursor.**
A 60-sample probe of `agent get` across a full turn reported `agent_status=blocked` in every state - idle, mid-turn, and after.
The typed submit path's idle baseline is therefore structurally unreachable for Cursor, and every typed send falls into the composer branch.

| Pane state | Composer verdict | Rendered footer |
| --- | --- | --- |
| Idle | `empty` | no busy token |
| Text typed, not submitted | `pending` | no busy token |
| Mid-turn | `pending` (placeholder plus `ctrl+c to stop` on one row) | `ctrl+c to stop` |

Herdr draws the composer's rules with the half-block glyphs U+2584 and U+2580 rather than the box-drawing family.
Before those were taught to the shared edge detector, a bare composer's wrap region ran through its own closing rule and swallowed the model and path footer, so an idle pane read `pending`.
Measured as an A/B on the same live pane, the pre-fix classifier returned `pending` and the current one returned `empty`.

The idle fix alone did not confirm typed delivery, because the composer branch reads the mid-turn row instead.
With the rendered-footer transition in place, a typed-plane `bin/fm-send.sh` invocation exited 0 and the steer executed in the pane; the same send previously exited 1 with `delivery unconfirmed; verdict=pending` on a message that had actually landed.

The rest of the lifecycle was driven end to end on that worker:

1. `bin/fm-spawn.sh --scout --backend herdr` placed the worker and it executed its brief;
2. the transcript fold read `busy` mid-turn and `idle` after, unchanged from tmux, so the recorded worker state is backend-agnostic;
3. `bin/fm-control.sh <id> interrupt` reported `cancel=unconfirmed` by design and the pane showed `Cancelled`, with the footer and the fold both returning to idle;
4. `bin/fm-control.sh <id> exit` stopped the agent through the slash popup and the pane returned to its shell;
5. `bin/fm-teardown.sh` refused until the scout's report and decision gate were satisfied, then removed the session record and returned the worktree.

Other harnesses on Herdr are unaffected by the edge-detector change.
All seven live panes of the running default session - one Pi, four Claude, two plain shells - classified identically under the pre-fix and current classifiers.

**Typed-submit confirmation is verified on tmux and Herdr only.**
Zellij, cmux, and Orca share a submit core that never consults the busy footer, so a typed-plane Cursor send there lands but `fm-send` reports delivery unconfirmed and exits non-zero; ordinary text steers ride the durable inbox and exit 0 at enqueue.
Teaching that shared core the same transition is deliberately separate work, because it changes the submit path for every harness on those three backends and needs its own live validation on each.

The portable regression is `tests/fm-cursor-harness.test.sh`, the composer captures are pinned in `tests/fm-composer-lib.test.sh`, and the Herdr submit and footer behavior is pinned in `tests/fm-backend-herdr.test.sh`.
Refresh this harness-dependent proof before accepting a cursor upgrade:

```sh
FM_HARNESS_LIVENESS_DRIFT=1 bin/fm-test-run.sh tests/fm-harness-liveness-drift-live-e2e.test.sh
```

## Pi supervision branch

The supervision-branch extension (`.pi/extensions/fm-branch-supervision.ts`, [docs/pi-supervision-branch.md](../pi-supervision-branch.md)) builds its second session through the Pi SDK surface: `createAgentSession` (including its `model`, `modelRuntime`, and `thinkingLevel` options), `DefaultResourceLoader` with `extensionFactories`, `SessionManager`, `createBashToolDefinition` with a `spawnHook`, `sendCustomMessage` for routine notes, `appendEntry` and `registerEntryRenderer` for captain outcomes, the `before_provider_request` hook, the command context's model registry for picker candidates, a fresh `ModelRuntime` for isolated-branch resolution, and Pi's own `getSupportedThinkingLevels`/`clampThinkingLevel` plus its `getThinkingLevel` and `thinking_level_select` extension surface for effort.
In TUI mode, its `/supervision-model` model list is drawn with Pi's own `SelectList`, `Input`, `fuzzyFilter`, and `DynamicBorder` through the extension context's `ui.custom` surface, which is what bounds and searches a long catalog.

Processing-retry visibility was verified on 2026-09-27 against Pi 0.87.1 with a local intercepted provider stream, without credentials or an external provider request:

```sh
bin/fm-test-run.sh tests/fm-pi-branch-extension.test.sh
FM_PI_BRANCH_LIVE_E2E=1 npm exec --yes --package=typescript@5.9.3 -- bin/fm-test-run.sh tests/fm-pi-branch-live-e2e.test.sh tests/fm-pi-primary-types.test.sh
```

```text
ok - real Pi SDK 0.87.1 suppresses only empty or exact-repeat retry finals, retains first and differing replies after reopen, buffers retry streaming, and keeps outcomes retryable
ok - tracked Pi extensions pass strict no-emit typecheck against Pi 0.87.1
```

The guard runs the extension through Pi's actual message event runner, renders its streamed replies with the stock assistant component, and checks both live agent state and a reopened session file.
The portable processing-turn case additionally covers whitespace-only replies, a one-character difference, prose alongside acknowledgment calls, signed reasoning and tool-call preservation, rejected and partial acknowledgements, busy follow-ups, user steering, and both orderings of a user message batched with a processing request.
Other primary harnesses do not load this Pi extension, and these event and persistence boundaries are independent of the runtime session backend.

Evidence produced 2026-08-25 on macOS 26.5.2 arm64, Node v24.13.1:

- Historical real-SDK guard: `FM_PI_BRANCH_LIVE_E2E=1 bin/fm-test-run.sh tests/fm-pi-branch-live-e2e.test.sh` against the globally installed `@earendil-works/pi-coding-agent` 0.81.1 printed `ok - real Pi SDK 0.81.1 accepts the branch session construction and preserves an unpromptable wake`.
  The guard read no credentials and made no provider call: an isolated empty `PI_CODING_AGENT_DIR` left model resolution empty, so the branch's first prompt failed fast and exercised the former direct-branch fallback.
  That fallback probe predates watcher-owned settlement and is not current evidence for the replacement-safe delivery boundary.
  The same run confirms that a real `ModelRegistry` over that empty agent dir still exposes the picker-facing availability surface, then pins `openai/no-such-live-model` and proves that the branch's own `ModelRuntime` refuses the unresolvable pin instead of silently running supervision on main's model.
- Model-pin precedence: the same guard run printed `ok - real Pi SDK 0.81.1 applies an explicit branch model on create and over a reopened session's recorded model`.
  It declares a local `fm-live-fake` provider in an isolated `models.json`, never contacts it, and proves through `session.model` that an explicit model is applied on create, still wins over the model a reopened session recorded, and is absent-pin-restorable - the SDK behavior needed when a model or effort change reopens the current main session's branch conversation.
- Effort-pin vendor contract: the same guard run printed `ok - real Pi SDK 0.81.1 reports its own supported effort levels and applies an explicit branch effort over a reopened session's recorded level`.
  Over its own local never-contacted provider it confirms that `getSupportedThinkingLevels` still returns `["off","minimal","low","medium","high","xhigh","max"]` for a model mapping every extended level, narrows to `["off","minimal","low","medium","high"]` for a reasoning model mapping none, returns `["off"]` for a non-reasoning model, and that `clampThinkingLevel` lowers `max` to `high` on the narrow model while collapsing an unrecognized token to `off` - which is why the extension rejects an unrecognized pin before that clamp can see it.
  It then proves through `session.thinkingLevel` that an explicit effort is applied on create, that a reopened session with no override restores its own recorded level, that an explicit effort beats that recorded level, and that an over-ceiling effort is clamped rather than refused.
  The recorded-level cases need a session file Pi will actually restore from, and Pi flushes one only once an assistant message exists, so the guard appends the level change and that message through the real `SessionManager` rather than hand-writing the format.
- Picker primitives: on 2026-08-26, after the final portable-shell and sentinel fixes, `bin/fm-test-run.sh tests/fm-pi-branch-extension.test.sh` again printed `ok - the installed Pi still bounds the picker's list and ranks its search` against the same installed 0.81.1 package.
  That case imports the real `SelectList`, `Input`, `fuzzyFilter`, and `DynamicBorder`, renders a 42-row catalog through the real `SelectList` at the visible bound the extension asks for, and fails naming the installed version if Pi stops exporting a primitive or stops bounding what it renders; it skips when no npm package is installed, and the portable stubbed cases in the same file hold the ordering, search, and branch-only-pin behavior everywhere.
- Strict typecheck: `tests/fm-pi-primary-types.test.sh` printed `ok - tracked Pi extensions pass strict no-emit typecheck against Pi 0.81.1` with the branch extension and its imported libraries included.
  This typecheck is also the enforcement for the extension's declared effort vocabulary: its bidirectional assertion against Pi's own `getThinkingLevel` return type fails the moment Pi adds or removes a thinking level, so the runtime list used to reject an unrecognized hand-edited pin cannot drift into a stale Firstmate catalog.
- Historical custom-message provider conversion: on 2026-08-26, `FM_PI_BRANCH_LIVE_E2E=1 bin/fm-test-run.sh tests/fm-pi-branch-live-e2e.test.sh` against installed `@earendil-works/pi-coding-agent` 0.84.1 printed `ok - real Pi SDK 0.84.1 delivers a custom message to the provider as user text carrying only content, so the captain outcome's typed envelope is what reaches the model`.
  The guard passes a typed captain outcome and a plain rendered routine note through Pi's exported `convertToLlm`, proves that `customType` and `display` are not model-visible identity, and classifies the resulting provider text with `bin/fm-operational-input.sh`.
  This evidence explains the superseded model-relay path but is no longer the captain-delivery contract.

### 2026-08-28 Pi 0.84.4 SDK compatibility refresh

The credential-free live guard and strict typecheck were rerun against the installed `@earendil-works/pi-coding-agent` 0.84.4 package after the Pi primary compatibility repair.
The live guard used an isolated empty `PI_CODING_AGENT_DIR`, inspected no credentials, and made no provider call.

```sh
npm exec --yes --package=typescript@5.9.3 -- bash tests/fm-pi-primary-types.test.sh
FM_PI_BRANCH_LIVE_E2E=1 bin/fm-test-run.sh tests/fm-pi-branch-live-e2e.test.sh
```

```text
ok - tracked Pi extensions pass strict no-emit typecheck against Pi 0.84.4
ok - real Pi SDK 0.84.4 accepts the branch session construction and preserves an unpromptable wake
ok - real Pi SDK 0.84.4 applies an explicit branch model on create and over a reopened session's recorded model
ok - real Pi SDK 0.84.4 reports its own supported effort levels and applies an explicit branch effort over a reopened session's recorded level
ok - real Pi SDK 0.84.4 delivers a custom message to the provider as user text carrying only content, so the captain outcome's typed envelope is what reaches the model
FM_TEST_END 2026-08-29T01:01:01Z tests/fm-pi-branch-live-e2e.test.sh exit=0 duration_ms=2520 gate_skip=false
```

The focused extension suite also exercised the installed Pi 0.84.4 picker and outcome-renderer consumers; [`calm-mode-feasibility.md`](../calm-mode-feasibility.md#2026-08-28-pi-0844-outcome-renderer-compatibility-verification) owns the version-scoped renderer evidence.

### 2026-08-29 deterministic captain-outcome delivery

The credential-free live guard, focused extension suite, store suite, and strict typecheck were run against the locally installed `@earendil-works/pi-coding-agent` 0.84.3 package.
No model was selected or prompted, no provider call was made, and the active Pi session was not changed.

```sh
bin/fm-test-run.sh tests/fm-pi-branch-extension.test.sh
bin/fm-test-run.sh tests/fm-branch-supervision.test.sh
npm exec --yes --package=typescript@5.9.3 -- bash tests/fm-pi-primary-types.test.sh
FM_PI_BRANCH_LIVE_E2E=1 bin/fm-test-run.sh tests/fm-pi-branch-live-e2e.test.sh
```

```text
ok - captain outcomes are exact and exactly once across crash, reload, busy main, compaction, and an unrelated assistant response
ok - startup replay cannot advance the cursor across an unrendered captain outcome
ok - tracked Pi extensions pass strict no-emit typecheck against Pi 0.84.3
ok - real Pi SDK 0.84.3 immediately renders appendEntry in the active transcript, persists it across reopen, and excludes it from model context
```

The live probe loads the extension through Pi's real resource loader and AgentSession, subscribes a stock InteractiveMode, verifies `ExtensionAPI.appendEntry` synchronously inserts the exact registered custom row into its active chat once, reopens the resulting session file to verify exact structured data, and verifies the entry is absent from `buildSessionContext().messages`.
The focused regression recreates the incident topology with stale compaction framing and an immediately preceding unrelated assistant response, then covers idle and busy delivery, cold startup with late fleet-lock acquisition, the crash boundary after entry persistence but before cursor advancement, and repeated reload without duplication.

### 2026-09-01 sequence-keyed captain-outcome processing

The focused extension suite, store suite, strict typecheck, and credential-free live guard were run against a locally installed `@earendil-works/pi-coding-agent` 0.84.4 package selected with `FM_PI_PACKAGE_DIR`, on macOS 26.5.0 arm64, Node v24.13.1.
No model was selected or prompted, no provider call was made, and the active Pi session was not changed.

```sh
FM_PI_PACKAGE_DIR=<pi-0.84.4 package> bin/fm-test-run.sh tests/fm-pi-branch-extension.test.sh
bin/fm-test-run.sh tests/fm-branch-supervision.test.sh
FM_PI_PACKAGE_DIR=<pi-0.84.4 package> npm exec --yes --package=typescript@5.9.3 -- bash tests/fm-pi-primary-types.test.sh
FM_PI_BRANCH_LIVE_E2E=1 FM_PI_PACKAGE_DIR=<pi-0.84.4 package> bin/fm-test-run.sh tests/fm-pi-branch-live-e2e.test.sh
```

```text
ok - a captain outcome reaches main's model as one typed, sequence-keyed processing request while routine notes stay plain
ok - a captain outcome opens one sequence-keyed processing turn, survives empty and unrelated answers, is re-presented at run end and session start, and closes only on its acknowledgement
ok - the processed marker is sequence-bound, never ahead of the read cursor, never backwards, and migrates delivered history once
ok - tracked Pi extensions pass strict no-emit typecheck against Pi 0.84.4
ok - real Pi SDK 0.84.4 immediately renders appendEntry in the active transcript, persists it across reopen, and excludes it from model context
```

The focused regression recreated the two 2026-08-31 incident shapes against the real store scripts: a delivered decision outcome whose processing turn returned an empty assistant message, and one whose turn repeated an unrelated prior answer.
In both, the processed marker held, the same sequence was presented again at the run boundary and after a session replacement, the triggered-turn budget gave way to a next-prompt copy without duplicates, and only `fm_branch_processed` with the presented sequence closed the outcome; a routine outcome never entered the path.
The migration result in the historical output above is superseded: the current absent-marker rule is owned by `bin/fm-branch-outcome.sh`, and `tests/fm-branch-supervision.test.sh` covers it.
The Pi 0.81.1 rendering-consumer failure that originally required the isolated package for this run is historical; the [current renderer comparison](../calm-mode-feasibility.md#2026-09-30-pi-0990-renderer-and-export-dom-verification) owns the replacement behavior and verification baseline.

### 2026-09-02 historical post-construction provider-error fallback

The focused extension suite, strict typecheck, and real-SDK guard were run against the npm `@earendil-works/pi-coding-agent` 0.84.4 package on macOS 26.5.0 arm64, Node v24.13.1, before fallback ownership moved from the branch extension to the watcher.
The real-SDK case configured an isolated local OpenAI-compatible model, intercepted its only `fetch` in-process with the incident's non-retryable 429 `Monthly usage limit reached` response, read no user credential, and allowed no external provider request.
It proved that Pi persisted an assistant message with `stopReason: "error"` and resolved the constructed branch prompt normally, after which the extension released the claimed-row grant, retained the durable queue row, and returned the exact wake to main as a follow-up.

```sh
FM_PI_PACKAGE_DIR="$HOME/.npm/_npx/1f276a68aabfc75c/node_modules/@earendil-works/pi-coding-agent" bash tests/fm-pi-branch-extension.test.sh
FM_PI_PACKAGE_DIR="$HOME/.npm/_npx/1f276a68aabfc75c/node_modules/@earendil-works/pi-coding-agent" bash tests/fm-pi-primary-types.test.sh
FM_PI_BRANCH_LIVE_E2E=1 FM_PI_PACKAGE_DIR="$HOME/.npm/_npx/1f276a68aabfc75c/node_modules/@earendil-works/pi-coding-agent" bash tests/fm-pi-branch-live-e2e.test.sh
```

```text
ok - a settled branch turn without a durable outcome falls back and releases its grant for main replay
ok - post-construction provider errors fall back immediately and repeated failures defer later wakes directly to main
ok - tracked Pi extensions pass strict no-emit typecheck against Pi 0.84.4
ok - real Pi SDK 0.84.4 returns a post-construction 429 wake to main without losing its durable row
```

The current portable regression proves that only consecutive provider errors count toward the two-error broken-branch latch: a durable report between errors resets the streak, the error that reaches the threshold rejects to watcher-owned fallback, and the next wake remains on main without another branch prompt.
`tests/fm-pi-watch-extension.test.sh` owns the provider-free integration evidence that watcher fallback remains pending until Pi accepts the main follow-up or the branch settles successfully, and that a follow-up accepted while main is streaming neither stalls the successor chain nor escapes replacement replay until Pi consumes it.
[`pi-supervision-branch.md`](../pi-supervision-branch.md) owns the current cooldown, recovery, and re-latch contract and points to the regression that now covers it.

Scope of the earlier evidence: the installed signed `pi` CLI (0.82.0 at verification time) is a compiled binary whose bundled SDK is not importable from Node, so the importable npm package is the only surface the guard and the typecheck can pin.
The extension executes inside the signed CLI's own runtime, so a CLI upgrade can drift ahead of the pinned npm surface; refresh the SDK construction, picker, renderer, and type evidence after every Pi upgrade by rerunning the applicable live guard probes, picker regression, and strict typecheck above (point `FM_PI_PACKAGE_DIR` at a matching npm install when one exists).
The live guard now drives both extensions through the watcher-owned settlement handshake, requires rejected branch settlement before main delivery, and verifies successor-delivery confirmation; rerun it against the matching importable Pi package to refresh end-to-end fallback evidence.

### 2026-09-02 streaming-time watcher delivery

The focused watcher suite, strict typecheck, and credential-free live guard were run against the npm `@earendil-works/pi-coding-agent` 0.84.4 package selected with `FM_PI_PACKAGE_DIR`, on macOS 26.6.2 arm64, Node v24.14.1, after the watcher extension stopped waiting for `before_agent_start` before settling a main delivery.
No credential was read, no request left the machine, and the active Pi session was not changed.

```sh
bin/fm-test-run.sh tests/fm-pi-watch-extension.test.sh
FM_PI_PACKAGE_DIR=<pi-0.84.4 package> npm exec --yes --package=typescript@5.9.3 -- bash tests/fm-pi-primary-types.test.sh
FM_PI_BRANCH_LIVE_E2E=1 FM_PI_PACKAGE_DIR=<pi-0.84.4 package> bin/fm-test-run.sh tests/fm-pi-branch-live-e2e.test.sh
```

```text
ok - Pi hung successor falls back to one typed actionable wake
ok - Pi streaming-time wake delivery keeps the successor chain and replays only unconsumed wakes
ok - Pi retries a verified successor that failed during wake delivery once that delivery settles
ok - tracked Pi extensions pass strict no-emit typecheck against Pi 0.84.4
ok - real Pi SDK 0.84.4 queues a streaming-time watcher wake without before_agent_start, keeps the successor chain, and surfaces consumption of both follow-ups
```

The live probe loads the tracked watcher extension through Pi's real resource loader into a real AgentSession whose only provider is a local fake with its fetch intercepted in-process and held open mid-stream.
It proved that a follow-up the extension sends while main is streaming raises no `before_agent_start` at queue time or when the run reaches it, joins the run as a user `message_start` carrying the exact wake text in its own model turn, and is followed by a verified successor and delivery of the next close; a follow-up sent to the idle main raises `before_agent_start` with the exact text before its user `message_start`.
The portable regression drives the same shape with a fake main that never raises `before_agent_start` while streaming, then proves a replacement replays only the follow-up Pi had not consumed and that an exhausted restoration delivers its typed failure without launching a further arm.
A second regression holds a branch settlement open while the verified successor exits with a failure, and proves that failure takes the ordinary bounded retry once the delivery settles rather than leaving the generation with no watcher and no retry.

### 2026-09-04 off-thread supervision outcome delivery

The real-TUI responsiveness guard, focused extension suite, store suite, and strict typecheck were run on macOS 26.5.0 arm64, Node v24.13.1, tmux 3.6a, against the signed Pi launcher 0.82.0 for the TUI arms and the npm `@earendil-works/pi-coding-agent` 0.81.1 package for the typecheck.
The lab used a scratch `FM_HOME`, a scratch project holding a copy of the tracked extension, a private tmux socket, a scratch session directory, and `--offline`; only `/new` was ever sent, so no model turn ran and no request left the machine, and the captain's own Pi session was not touched.

```sh
FM_PI_BRANCH_RESPONSIVENESS_E2E=1 bash tests/fm-pi-branch-responsiveness-live-e2e.test.sh
bin/fm-test-run.sh tests/fm-pi-branch-extension.test.sh
bin/fm-test-run.sh tests/fm-branch-supervision.test.sh
npm exec --yes --package=typescript@5.9.3 -- bash tests/fm-pi-primary-types.test.sh
```

```text
pi 0.82.0 keystroke echo, worst observed: floor 22.6 ms, extension idle 35.6 ms, extension delivering 36.8 ms
ok - supervision outcome delivery keeps the real Pi 0.82.0 TUI echoing keystrokes at its unloaded floor
ok - outcome delivery keeps the event loop running and interleaved reports stay ordered and exactly once
ok - a session replaced mid-delivery cancels cleanly and the stored outcome still arrives exactly once
ok - a failing store script surfaces to the branch and its outcome is neither lost nor delivered twice
ok - a failed cursor write re-delivers a routine note exactly once more while a captain outcome stays deduplicated
skip: installed Pi 0.81.1 predates the stock renderer contract 0.84.4 this case compares against
ok - tracked Pi extensions pass strict no-emit typecheck against Pi 0.81.1
```

At that verification, the extension reconstructed Pi's fallback and emitted the multiline resets required by Pi 0.84.4, unlike the older renderer.
That reconstruction is superseded by the [current stock-component delegation](../calm-mode-feasibility.md#firstmate-pi-tool-audit).

The same guard against the pre-change extension in the same lab measured a 676.9 ms worst keystroke echo while delivering two outcomes and a 295.3 ms worst echo with nothing to deliver, against a 49.2 ms extension-free floor, and failed as designed.
Measured through the same real `fm_branch_report` tool and real `bin/` scripts with a 1 ms interval timer, the largest single block of the JavaScript thread fell from 273 ms to 2.0 ms for a routine outcome, from 286 ms to 2.0 ms for a captain outcome, and from 134 ms to 1.9 ms for main's acknowledgement, against a 1.3-2.2 ms idle-loop floor.
Those absolute figures are specific to this host and Pi version; the guards assert the relationship (delivery must stay in the class of the same machine's own floor) rather than a remembered millisecond number.

### 2026-09-18 away posture parks main

The watcher and branch extension suites, the fleet-record, decision-answer, return, and merge suites, the credential-free live guard, and the strict typecheck were run on macOS 26.5 arm64 (Darwin 25.5.0), Node v24.13.1, against the globally installed npm `@earendil-works/pi-coding-agent` 0.81.1 package for the live guard and the npx-cached 0.85.1 package for the typecheck.
No model was selected or prompted, no provider call was made, and the captain's own Pi session was not changed.

```sh
bin/fm-test-run.sh tests/fm-pi-watch-extension.test.sh tests/fm-pi-branch-extension.test.sh
bin/fm-test-run.sh tests/fm-branch-supervision.test.sh tests/fm-send-resolve-key.test.sh tests/fm-afk-return.test.sh tests/fm-pr-merge.test.sh
FM_PI_BRANCH_LIVE_E2E=1 bin/fm-test-run.sh tests/fm-pi-branch-live-e2e.test.sh
FM_PI_PACKAGE_DIR=<pi-0.85.1 package> npm exec --yes --package=typescript@5.9.3 -- bash tests/fm-pi-primary-types.test.sh
```

```text
ok - under the away-posture record every actionable row is offered to the branch while broken-queue wakes and watcher-failure alarms still reach main
ok - under the away-posture record the wake carries the verbatim read-back tail, claims every row, opens no processing turn, cancels a pending request, and presents the accumulated rows after archive
ok - an accepted away-only wake rejects after archive, while a drained task-local wake stays a quiet no-op
ok - a claimed heartbeat row on a non-heartbeat away wake lifts task scoping for the fleet report
ok - the away-posture record relocates the PR merge and a spawn under the spend cap to the branch, never local landing, and only while confirmed and valid
ok - relocated branch spawn admits only already-queued dispatchable work, including on a manual-backend home
ok - the away spend cap is rechecked under the task-set lock so concurrent spawns cannot both publish
ok - fm-send --resolve-key: a decision answer refuses the attended branch before sending, a blocked: key stays steering, and the away-posture record relocates the answer
ok - under the away-posture record the branch merges a granted green task, is held without a grant, cannot waive a red check, and is refused at the partition while attended
ok - real Pi SDK 0.81.1 accepts the branch session construction and preserves an unpromptable wake
ok - tracked Pi extensions pass strict no-emit typecheck against Pi 0.85.1
```

Every record read in those regressions ultimately goes through the real `bin/fm-afk-contract.sh`, with fixture wrappers used only to archive at deterministic call boundaries; an absent record, an archived record, and an invalid record are proven to restore attended guarded-action behavior rather than being assumed to.
Against the installed 0.81.1 package the typecheck reports a pre-existing `ModelsRefreshOptions.providers` mismatch in the branch's provider-registration path that this change does not touch; the option exists from the 0.84 line on, which is why the typecheck evidence uses the newer package as the earlier entries do.
The real Pi/Herdr return guard (`FM_AFK_PI_HERDR_E2E=1 tests/fm-afk-pi-herdr-return-e2e.test.sh`) remains the owner of the live return-brief proof; it loads no supervision extension into its synthetic primary and does not yet exercise the parked-main scenario, which is a follow-up for a Herdr-lab-guarded task.

### 2026-09-20 the away words execute

The away-record owner, launch, return, merge, branch-supervision, contributions, merge-poll security, and Pi branch extension suites were run on macOS 26.6.2 arm64 (Darwin 25.6.0), Node v24.14.1, after the away record became the captain's words alone (version 2, with version 1 still readable) and the per-task merge-grant list retired.
No model was selected or prompted, no provider call was made, and the captain's own Pi session was not changed.
The 2026-09-18 entry above records the retired grant model's merge matrix; the lines below supersede it for the merge gate.

```sh
bin/fm-test-run.sh tests/fm-afk-contract.test.sh tests/fm-afk-launch.test.sh tests/fm-afk-return.test.sh tests/fm-pr-merge.test.sh tests/fm-branch-supervision.test.sh tests/fm-contributions.test.sh tests/fm-pr-check-security.test.sh tests/fm-pi-branch-extension.test.sh
```

```text
ok - the read-back renders the words verbatim beside the expected return, spend cap, and reach line
ok - one enter call writes a version 2 record, announces hold-for-return only, reads it back without asking for a go, and every read subcommand reflects it
ok - the retired propose, confirm, and --proposal inputs are refused by name and write nothing
ok - retired clause fields, --grant, and the clause and grant subcommands are refused by name
ok - a version 1 record validates, reads its words and scalars with the clause and grant sections ignored, refreshes untouched, and archives
ok - new words over a live version 1 record archive it and write version 2 with the same session start
ok - enter: the retired --grant flag is refused by name and leaves the standing record alone
ok - the return brief renders health, the words with the session account, waiting, could-not-fix, handled, and cost from durable records, and the gate shrinks to what the away session could not fix
ok - while the away-posture record exists any green merge lands under away authority, yolo or not, and attended merges stay untagged
ok - under the away-posture record the branch merges a green task, is refused on a red check with or without --allow-red, and is refused at the partition while attended
ok - the away record does not bypass red checks, and a recorded pr= must match the URL
ok - no away-record archive or replacement lands between the authority read and the merge
ok - a record made unreadable before the merge's own authority read refuses the merge
ok - queued merges retain their away authority after captain return
ok - branch prompt is byte-stable across homes, cwd, timezone, and time, above the cache floor
ok - under the away-posture record the wake carries the verbatim read-back tail, claims every row, opens no processing turn, cancels a pending request, and presents the accumulated rows after archive
```

The merge suite and the security suite dominate the wall time.

## Native Codex through Pi

Verified on 2026-09-08 with Pi 0.85.1 and the installed `pi-codex-native` 0.2.1 adapter.
Run this token-free guard after updating Pi, Codex, or the adapter:

```sh
FM_PI_CODEX_NATIVE_LIVE=1 bash tests/fm-pi-codex-native.test.sh
```

Observed result: `"result": "PASS"`.
The guard runs the real Pi runtime, native adapter, three FirstMate primary extensions, native MCP transport, and FirstMate's durable outcome scripts in an isolated home.
It verifies native `ultra` on initial and operational turns and after restart, startup operational input, watcher arming, a notification while main is idle, outcome read and one acknowledgement, refusal of a duplicate acknowledgement, and no reprocessing after restart.
Its native App Server peer and watcher-close process are deterministic fixtures; it does not claim a real backend or a live model was tested by that command.
`tests/fm-busy-state.test.sh`, `tests/fm-busy-adapter-wiring.test.sh`, and `tests/fm-watch-triage.test.sh` cover separate progress notification, unchanged semantic busy state, rejection of a superseded worker's events, and progress refreshing the busy-age bound without fabricating a completed turn.

## Oh My Pi (omp)

omp runs crewmate, scout, secondmate, and primary work; [`supervision.md`](supervision.md#omp-oh-my-pi-native-delivery-2026-09-05) owns the primary evidence.
The evidence below was produced on 2026-09-05 against omp 18.1.11 (`~/.local/bin/omp`, a Bun-compiled single binary) on macOS 26 arm64 through the Herdr backend with the `openai-codex/gpt-6-astra` model, building on the 2026-09-02 adapter investigation against 18.1.2.

### Billing-route configuration inspection

Verified 2026-10-14 on macOS arm64 with `omp --version` reporting `omp/18.10.4`, without a model request.
`omp config get modelRoles --json` exposed string entries for `default`, `vision`, and `tiny`; `omp config get retry.fallbackChains --json` exposed a mapping from role/model/provider selectors to ordered selector arrays.
The production diagnostic reads that YAML directly rather than invoking Settings or printing provider credentials; [`fm-api-key-guard-lib.sh`](../../bin/fm-api-key-guard-lib.sh) owns its read-only boundary.

With a fresh temporary `HOME`, the installed binary's `omp config path` returned these paths for the following environment selections:

| Environment selection | Reported agent directory relative to the temporary home |
| --- | --- |
| No directory or profile override | `.omp/agent` |
| `PI_CODING_AGENT_DIR=<temporary-home>/agent-override` | `agent-override` |
| `OMP_PROFILE=billing-probe` | `.omp/profiles/billing-probe/agent` |
| Both overrides above | `.omp/profiles/billing-probe/agent` |
| `PI_PROFILE=billing-probe` only | `.omp/agent` |

Refresh the schema and directory observations with the same model-free commands after an omp upgrade.
`bash bin/fm-test-run.sh tests/fm-omp-harness.test.sh tests/fm-control-relaunch.test.sh tests/fm-control-relaunch-backends.test.sh tests/fm-bootstrap.test.sh tests/fm-remote-doctor.test.sh` exercises the public spawn, fallback, relaunch, and diagnostic paths with isolated configuration and no paid model launch.
A public `fm-bootstrap.sh` detect-only local smoke reported all three forbidden roles and forbidden fallback keys/targets, left the fixture config byte-identical, and omitted its credential sentinel.

Portable compatibility coverage: `bash bin/fm-test-run.sh --jobs 1 tests/fm-on.test.sh tests/fm-worker-account.test.sh` passed both complete scripts. The worker-account native catalog cases use `openai-codex/*` for omp, covering unsupported/supported non-index literals and indexed role, stand-in, primary-literal, and stand-in-literal selections. The transport fixture includes the doctor's shared billing guard; its executable bootstrap checks accept the current trusted doctor without Git and reject an altered copy. Changes to `fm-remote-doctor.sh` must also refresh the trusted checksum in `fm-remote-entrypoint.sh`.

Billing-route regression map for the approved bounded scope:

| Route | Named executable regression | Observable contract |
| --- | --- | --- |
| Explicit ship/scout/secondmate and indexed model selections, including mixed-case providers | `tests/fm-omp-harness.test.sh`: `test_spawn_refuses_api_billed_routes` | Refusal before launch or metadata publication |
| Raw `--model`, `--model=`, and `-m`, escaped/ANSI-C literals, mixed-case providers, and flags after `--plan` | `tests/fm-omp-harness.test.sh`: `test_spawn_raw_api_billing_admission` | API routes refused; subscription and non-model operands preserved; shell substitutions not evaluated |
| Exhausted-primary selection and usable-primary native chains | `tests/fm-omp-harness.test.sh`: `test_spawn_api_billed_fallback_admission` | API destinations excluded from both consumers; subscription fallback remains selectable and emitted |
| Explicit, recorded, role-resolved, and secondmate-pinned relaunches | `tests/fm-control-relaunch.test.sh`: `test_relaunch_omp_billing_admission_preserves_running_agents` | Mixed-case API routes refused before lifecycle input, checkpointing, or metadata/instruction mutation; subscription replacement completes |
| Default/vision/tiny roles and fallback keys/targets, with default, directory-override, and named-profile configurations | `tests/fm-bootstrap.test.sh`: `test_omp_api_billing_config_diagnostics` | Lowercase, mixed-case, and uppercase API providers reported locally without model calls, secrets, or config writes; subscription routes remain unflagged |
| Doctor role and fallback inspection | `tests/fm-remote-doctor.test.sh`: billing diagnostic scenario | Mixed-case API providers produce an actionable gap without exposing secrets or modifying configuration |

Padded-selector normalization and comma-separated ordered role diagnostics are additionally covered by `tests/fm-api-key-guard-lib.test.sh`.
Verified 2026-10-18 on macOS arm64 with Bash 3.2.57 and Ruby 2.6.10 using `nice -n 20 bash tests/fm-api-key-guard-lib.test.sh`: `all fm-api-key-guard-lib tests passed`.
`test_padded_api_selectors_are_refused` checks selector/provider whitespace and subscription admission; `test_padded_config_selectors_are_diagnosed` checks padded roles and fallback keys/targets; `test_ordered_role_patterns_are_all_diagnosed` checks API routes after subscription patterns in default, vision, and tiny roles.
The diagnostic regressions also prove unchanged configuration and redacted model/credential sentinels, without invoking omp or a provider.
This map covers only the selector representations exercised by the named regressions; it does not claim a live exhausted-account fallback or an authenticated model response.

### Process identity and markers

`ps -o comm=` reports the bare name `omp` for the agent process, from both its `!` bash path and the model's bash tool, so identity is the anchored name; `ompd` and `comp` never match.
The bun global package (`bun install -g @oh-my-pi/pi-coding-agent`) installs `~/.bun/bin/omp` as a symlink to `dist/cli.js` with a `#!/usr/bin/env bun` shebang, so its process is named `bun` and only its arguments (`bun <path>/omp`) name omp.
`bin/fm-omp-process-lib.sh` owns both shapes: the exact name `omp`, or `bun` whose argument right after bun is a script named exactly `omp`, including an install path that contains spaces.
`ompd`, `comp`, and another script followed by an `omp` argument never match.
`tests/fm-omp-harness.test.sh` and `tests/fm-omp-session-lock.test.sh` pin these shapes with real processes; the former also drives `bin/fm-harness.sh` and `bin/fm-lock.sh` from a bun-run script.

The token-free guard refreshes the installed-omp evidence and spends no model tokens: it starts omp in JSON-RPC mode with no prompt, and a loaded extension runs `bin/fm-harness.sh` and `bin/fm-lock.sh` from inside that process; the guard passes only when the saved lock names that process's pid.

```text
FM_OMP_IDENTITY_LIVE=1 bash tests/fm-omp-primary-live-e2e.test.sh
ok - omp omp/18.12.3 (bun-package): detected as omp and acquired the session lock with no model tokens
```

Run on 2026-11-10 against omp 18.12.3, the bun package at `~/.bun/bin/omp`, on macOS 26 arm64.
Before the change the same install detected as `unknown` and the lock refused with `cannot locate harness process in ancestry`.
The portable cases ran on macOS only; the Linux procps shape (`comm` is the exec name `bun`) is covered by the fake-ps cases in `tests/fm-omp-session-lock.test.sh`, not by a Linux run.
omp publishes no harness marker: `PI_CODING_AGENT` is absent from the binary, and the default profile sets neither `PI_CODING_AGENT_DIR` nor `OMP_PROFILE` in the process environment.
`FM_OMP_HARNESS=omp` is Firstmate's own launch marker and wins over an inherited `CLAUDECODE` only under a real omp ancestor; `tests/fm-omp-harness.test.sh` pins both directions with real processes.

### Composer

Under the captain's `unicode` symbol preset the idle screen through Herdr was a bare `❯` (U+276F) row followed directly by the status row:

```text
❯
 π  · ◔ GPT-6-Astra · 🌳 …-workspace · ⑂ detached · ◫ 15.4%/272K ⟲ · (sub)
```

Before the status-row rule the shared classifier folded that row into the bare composer's wrap region and read the idle pane `pending`, so `bin/fm-send.sh` skipped its doorbell on the first live omp worker.
After the rule, the same live Herdr capture read `empty`, a steer's doorbell landed, and the worker opened a turn on it.
`tests/fm-composer-lib.test.sh` pins the unicode idle row, the nerd-preset idle row, the busy spinner row, and typed text over the same fixture in both locales.

The saved omp 18.8.1 default-band capture in
`tests/fixtures/omp-native-band-18.8.1-empty.ansi` includes the expanded meter
`▶─0.2%─────────────────────────────╎─┃─────1M─` and bright effort keys with dim
hint text. Replaying that capture through the public composer APIs proves
`empty` with no extracted draft when styling is available; without styling,
the hint remains input risk (`unknown`). `bash tests/fm-composer-native-band.test.sh`
also checks that bright typed hints and pasted band frames remain drafts.
This captured-screen regression does not itself rerun the live managed-worker exit.

#### Owned frame status substrings (2026-10-06)

On macOS arm64 with omp 18.6.3 and Herdr 0.9.1 (protocol 22), four separate real omp panes in a guarded named lab exercised the native borderless composer without submitting model input.
Bracketed paste inserted a leading newline and a literal frame whose header, body, or floor contained `· 15.4%/272K`; the fourth pane remained untouched.
Visible ANSI captures were classified and extracted with the shared public interfaces in both `LC_ALL=C` and `LC_ALL=en_US.UTF-8`:

```bash
source bin/fm-composer-lib.sh
caps=$'styled=1\ncursor=0\nidentity=0\nrows=20'
fm_composer_classify_screen "$caps" "$screen"
fm_composer_extract_selected_content "$caps" "$screen"
```

The actual named-pane backend interfaces, `fm_backend_herdr_composer_state` and `fm_backend_herdr_composer_content`, returned the same results:

| Actual input | State | Complete extracted content |
| --- | --- | --- |
| Untouched composer | `empty` | Empty |
| Status substring in header | `pending` | `╭── π > model > path · 15.4%/272K ─╮ ╰─ ─╯` |
| Status substring in body | `pending` | `╭── π > model > path ─╮ │ text · 15.4%/272K │ ╰─ ─╯` |
| Status substring in floor | `pending` | `╭── π > model > path ─╮ ╰─ text · 15.4%/272K ─╯` |

The real unowned status footer was excluded in every extraction, including the empty control.
`bash tests/fm-composer-native-continuation.test.sh` contains the focused portable ownership regressions; repeating the named-lab capture with actual unsubmitted input refreshes this renderer evidence.

### Busy state and lifecycle

| Fact | Observed |
| --- | --- |
| Semantic source | `omp-ext`: `busy source=omp-ext event=agent-start` on the brief, `idle source=omp-ext event=agent-end` at its natural end, `busy` again on a steer, `idle` after a control-plane interrupt |
| Rendered busy row | `⎋ Working…` (U+2026) above the composer and a braille spinner plus elapsed cell (`⠧ 36s`) in the status row; the omp busy regex accepts only those two TUI signals, not the `Working...` that headless `-p` writes to stderr, since no supervised omp pane runs headless |
| Interrupt | `bin/fm-control.sh <id> interrupt` delivered a single Escape (`verified=agent-alive cancel=unconfirmed`), the composer read `empty`, and omp raised `agent_end` |
| Exit | `bin/fm-control.sh <id> exit` typed `/quit`; Herdr then reported the pane `dead` |
| Extension loading | a file named both by `-e` and by `<cwd>/.omp/extensions` loads twice; discovery is top-level and cwd-only |
| Extension tools | the openai-codex model invokes a registered tool by writing `xd://<tool>` through omp's virtual-file bridge |

### End-to-end

A throwaway scout was spawned through `bin/fm-spawn.sh --scout --harness omp --model openai-codex/gpt-6-astra --effort low` on Herdr and driven to completion:

1. the launch delivered its brief positionally under the tracked posture overlay and the agent executed it with no approval prompt;
2. the busy record moved seed, busy, idle exactly as the extension contract states;
3. the report landed and the `done:` status line was appended;
4. `bin/fm-send.sh` rang the doorbell once the composer read `empty`, and the worker opened a turn on the inbox record;
5. `bin/fm-control.sh <id> interrupt` cancelled the running turn;
6. `bin/fm-control.sh <id> exit` stopped the agent and `bin/fm-teardown.sh` returned the worktree and closed the item.

`FM_OMP_LIVE_E2E=1 tests/fm-omp-primary-live-e2e.test.sh` refreshes the primary evidence; the worker path above is refreshed by repeating the scout dispatch after any omp upgrade.

## DeepSeek Harness (dsh-tui)

Verified on 2026-10-21 on macOS arm64 (Darwin 27.0.0) through `bin/fm-herdr-lab.sh` in a named non-default lab session.
Observed on the PATH-selected Homebrew `dsh-tui` 0.16.1 (launcher and installed profile), `dsh` CLI 0.2.1-rc.2, and Node v26.4.0; these release numbers record the measurement, not an admission requirement.
Fixture: a disposable scratch project and its isolated linked copy, registered only in the guard's private home with local-only delivery and no push.
Both live guards now read the model under test at run time through `bin/fm-dsh.py preferred-model`, from `.dsh-tui/model.json` in `FM_DSH_OPERATOR_HOME`, else `HOME`, and fail before any lab step when it names no `deepseek-official` model; the model ids in the observed output below record those runs, not a requirement.

```sh
FM_DSH_LIVE=1 \
FM_DSH_EVIDENCE_DIR=<fresh evidence directory> \
FM_DSH_LAB_PROJECT=<disposable scratch project> \
FM_DSH_LAB_COPY=<its separate linked copy> \
bin/fm-test-run.sh tests/fm-dsh-live-e2e.test.sh
bin/fm-test-run.sh tests/fm-dsh-harness.test.sh
bin/fm-test-run.sh tests/fm-dsh-spawn.test.sh
```

```text
ok - live dsh-tui ship brief, busy composer, mid-task steer, interrupt, exit, resumed conversation, final exit
ok - live dsh-tui scout brief, busy composer, mid-task steer, interrupt, exit, resumed conversation, final exit
cleanup_exit=0
```

| Fact | Observed |
| --- | --- |
| Launch | `dsh-tui --patch <launch patch> -- <brief>` started the interactive TUI and submitted the brief as its opening prompt; no folder-trust or approval dialog appeared under `DSH_PERMISSION_MODE=danger-full-access` |
| Model and effort | no launch flags exist, so the launch patch and the launch-local `~/.dsh-tui/model.json` and `effort.json` selected `deepseek-v4-flash` at `high`; `/status` and the footer both reported that route |
| Busy state | `bin/fm-dsh.py state` folded the launch's own JSONL session log: the brief turn read `busy`, the completed steer read `idle`, and the pre-turn launch read `unknown`; no screen scrape was consulted |
| Composer | the rounded `⌸ … ⛶` frame holding `❯` classified `empty` on an idle busy pane and `pending` with typed text, with its two status rows and `esc to interrupt` treated as furniture |
| Steer | `bin/fm-send.sh` delivered an inbox record mid-task and the worker replied with the requested token before the next interruption |
| Interrupt and exit | For both workers, `bin/fm-control.sh <id> interrupt` reported `interrupt-delivered ... verified=agent-alive cancel=unconfirmed`; key delivery and agent survival were proven, but cancellation completion was not independently confirmed. `exit` reported `stopped` with Herdr then reporting the pane dead |
| Relaunch | `bin/fm-control.sh <id> relaunch` replaced the worker in the same endpoint; the replacement read its relaunch instructions and the guard observed the bound session log grow in place |
| Resume | Available through the launch overlay's `sessionId` field. The stock profile patch reads `DSH_TUI_RESUME_SESSION`, but the launch patch replaces that row config, so `--resume` or the env alone opened a fresh session; `bin/fm-dsh.py resume` now writes the task's newest session id explicitly and DSH continues the conversation in the same session log. Verified by a secret-word probe in which the resumed session recalled a word from the earlier turn, and by the live guard's same-log growth and earlier-conversation assertions. |

The live guard completed both lifecycles with the durable start-position proof and the recognized-composer launch check enabled.
The default-session tripwire and lab cleanup succeeded.
`tests/fm-dsh-harness.test.sh` also reported:

```text
ok - PATH-selected DSH probes accept arbitrary releases and refuse failed commands
ok - dsh frame proves empty, typed draft, and busy-hint furniture; incompatible screens refuse with a parser diagnostic
```

On 2026-11-23, on macOS arm64 with `dsh-tui` 0.16.1 (launcher and profile) and DSH CLI 0.2.1-rc.2, a fresh launch prepared by `bin/fm-dsh.py prepare` with `deepseek/deepseek-v4.1-flash-1017` at `xhigh` ran in a private tmux session with no opening prompt and spent no model tokens.
After Escape dismissed the first-run guide and then the sessions view, `tmux capture-pane -e -p` showed no meter row and one status row without a `ctx` cell, flush under the frame: `deepseek-v4.1-flash-1017 · high · <directory>` at 200, 120, 80 and 60 columns (`plaindir` and `gitdir`, a fresh Git repository, which added no branch cell), and `deepseek-v4.1-flash-10… · hi…  · gitd…` at 45 columns.
At 30 columns the row wrapped its separators onto a second line (`deepseek-v4.1…  h…  gi…` above the dots), and that screen stays refused.
The configured `xhigh` effort rendered as `high` in that row and as `High effort` in the banner.
The same day, two launches in the fm-spawn launch shape (the `prepare` runtime, `--patch`, and the one-line opening prompt `reply with the word ok` after `--`), one at `xhigh` and one with no effort, were captured with `tmux capture-pane -e -p` while `bin/fm-dsh.py state` reported `busy` and then `idle`.
Both busy screens showed `deepseek-v4.1-flash-1017 · high · fmcapwt` flush under the frame and then exactly `esc to interrupt`; with no configured effort dsh still rendered `high`.
The API rejected the model id in both turns (`The supported API model names are deepseek-flash, deepseek-v4-pro, but you passed deepseek-v4.1-flash-1017.`), so each turn ended without usage and the idle screens kept the same status row under a turn-error notice.
Before the pre-usage status row was recognized, `fm_composer_dsh_screen_check` refused all of these screens.
It now accepts that row only for the launch identity the caller supplies (`bin/fm-dsh.py status-identity`, which fm-spawn passes), so they classify `empty`, and `pending` with an unsubmitted typed draft; without that identity they stay refused.
The cwd cell is compared literally with the bound basename, as dsh-tui renders it, whole or cut by its `…`, so names with spaces, Unicode or middle dots match and another directory refuses.
A dsh box is held to its whole screen: its busy hint is furniture only as the whole `esc to interrupt` row, and past its furniture any non-blank row further down, even after blank rows and even one that only looks like an edge, makes the frame stale; `tests/fm-dsh-harness.test.sh` refuses a shell prompt after a stale hint (alone and under the meter and ctx rows, with and without a launch identity), a shell row after blank rows, and `+ rm -rf x`-style rows, through the shared classifier. Other harnesses keep the first-row edge rule because some draw a legitimate footer after a blank row.
Matching text cannot tell a live frame from one a dead launch left above an empty-prompt shell, so fm-spawn admits a screen only while this launch's own dsh-tui launcher is running: a process that is not stopped, whose argv is a dsh-tui launcher (`fm_dsh_args_are_dsh`) carrying this launch's unique `--patch <launch patch>`, checked after the capture (`fm_dsh_launch_alive` in `bin/fm-dsh-lib.sh`); otherwise the spawn refuses with `dsh: the launched dsh-tui process for <patch> is not running`.
That check does not prove the pane's visible region is drawn by that process, and a hung but running dsh-tui still counts; the launcher argv shape is the one `bin/fm-dsh-lib.sh` already attributes, and the 2026-11-24 live run below observed it on real launches.
The composer check proves a compatible composer, not a successful turn, so the start proof separately reads the first turn's outcome through `bin/fm-dsh.py start-state`, judged on the first turn that started beyond the launch position (`position` also records the committed byte offset), never a later one.
A `turn/end` with reason `error` fails it whatever its attempts were, and the spawn refuses with `dsh: first turn failed: <provider text>`, or `dsh: first turn ended in error with no provider text` when the log carries none; the text has terminal escape sequences and control characters removed before it reaches stderr or the status file.
In the real rejected log the turn was busy for 1.48 seconds from `turn/start` to `turn/end`, 0.85 seconds of it from `step/start`, so a busy turn alone does not prove a start: `start-state` reports a busy turn as `unaccepted` until its session log records an `assistant/message`, the step's committed response, and a first turn that ends any other way without one refuses with `dsh: first turn not accepted by the provider: it ended (<reason>) without a response`.
A rejected request never writes one: its step holds `system/message`, `user/message`, `request/header`, `request/context` and `session/title`, then an `assistant/attempt` whose finish chunk is `error`, then `step/end` and an error `turn/end` (`tests/fixtures/dsh-session-turn-error.jsonl` lines 3-5).
In a read-only survey of the operator's own DSH session logs on 2026-11-23, the first step of 43 depth-zero v4 sessions all wrote an `assistant/message` carrying `usage` and a `tool-calls` finish, after the same request events and with no `assistant/attempt`; across 26 of them the first `assistant/message` came 2.5 to 15.7 seconds after `step/start` (median 5.1 seconds).
No earlier provider-written event exists in the durable log: dsh writes the streamed response only as that one event, and `session/title-llm-request` is a separate title request that the rejected log did not record.
`tests/fixtures/dsh-session-accepted-busy.jsonl` is one such real first step, from `turn/start` through its `assistant/message`, keeping only event types, `seq` and `time`, and the message's usage and finish; it was served by another provider route, so it proves the event shape, not this model's acceptance.
`tests/fixtures/dsh-session-completed-synthetic.jsonl` adds a synthetic `step/end` and completed `turn/end` to it, and `tests/fm-dsh-spawn.test.sh` refuses the real rejected log, polled busy before its `turn/end` lands, and launches the accepted and completed ones.
The spawn polls an unaccepted turn again and, if it is still unaccepted when the start window ends, refuses with `dsh: first turn not accepted by the provider within <N>s`; a first step that takes longer than the window (60 seconds by default) is refused the same way.
A turn that errs after the start proof has returned for an accepted first turn is outside it; supervision owns later turn failures.
The trimmed captures are the `tests/fixtures/dsh-tui-0.16.1-fresh-*.ansi` and `tests/fixtures/dsh-tui-0.16.1-launch-*.ansi` regressions in `tests/fm-dsh-harness.test.sh`; no successful turn was captured on this version.
On 2026-11-24, on macOS arm64 with `dsh-tui` 0.16.1 and DSH CLI 0.2.1-rc.2, one live run of the lifecycle guard on `deepseek/deepseek-flash` (from a scratch operator home whose `.dsh-tui/model.json` names it), against a disposable lab project and linked copy, passed:

```sh
FM_DSH_LIVE=1 FM_DSH_EVIDENCE_DIR=<scratch> FM_DSH_LAB_PROJECT=<scratch project> FM_DSH_LAB_COPY=<its linked copy> \
  FM_DSH_OPERATOR_HOME=<scratch operator home> bin/fm-test-run.sh tests/fm-dsh-live-e2e.test.sh
```

```text
ok - live dsh-tui ship brief, busy composer, mid-task steer, interrupt, exit, resumed conversation, final exit
ok - live dsh-tui scout brief, busy composer, mid-task steer, interrupt, exit, resumed conversation, final exit
cleanup_exit=0
FM_TEST_END ... tests/fm-dsh-live-e2e.test.sh exit=0 duration_ms=228418
```

Both spawns and both same-endpoint relaunches passed the start proof, the launch-process check and the composer check through the Herdr visible read.
A read-only `ps` sample every 2 seconds showed each launch as `node /opt/homebrew/bin/dsh-tui --patch <launch patch> -- <brief>`, its profile copy `node .../@deepseek-harness-tui/dsh-tui/bin/dsh-tui.js --patch <launch patch> ...` and `node /opt/homebrew/bin/dsh --profile dsh-tui --patch <launch patch> ...`; the first two are the launcher shape `fm_dsh_launch_alive` accepts.
In each first turn the first `assistant/message` came 3.82 and 2.23 seconds after `turn/start` and the turn ended after about 51 and 55 seconds, and the guard read the turn busy right after the spawn returned, so the spawn admitted an accepted, still-busy first turn.
The launcher and CLI must resolve and their version commands must exit successfully; no release string is compared.
The actual frontend must then provide a recognizable DSH composer and a new durable turn, so a changed frontend refuses with a diagnostic naming the unreadable composer rather than being accepted because of its version.
No screen-based DSH quota parser exists: dispatch quota uses structured snapshots and the DSH busy classifier reads its durable session log.
The launch carries the exact probed `PATH` into the pane: a lab pane that instead selected `/usr/local/bin/node` v22.17.0 returned silently from `dsh --version` with exit zero and started no session, while the same launch using the probed PATH completed both lifecycles.
This is a search-path handoff, not a Node-version requirement.

The installed profile tree is reproduced file by file inside each launch root and never linked as a directory: Node resolves real paths before DSH's profile interception, so a linked `node_modules` directory escaped the isolated profile and loaded the launcher's own incompatible packages.
The launcher needs the `dsh` CLI on `PATH`; `bin/fm-dsh-lib.sh` probes both PATH-selected commands and the launch preserves that search path rather than selecting a particular Node installation.
Ship and scout launches swap `HOME` for the task's private one, link unrelated operator-home entries to retain CLI authentication and tool state, and keep `.dsh` and `.dsh-tui` launch-local.
`NM_HOME` remains an environment path resolved by the pane shell before the swap; git reads the operator's global configuration through the linked `.gitconfig` and `.config` entries, and an exported `GIT_CONFIG_GLOBAL` passes through unchanged.
On 2026-10-24, a real dsh-tui ship with `mode=no-mistakes` ran `gh-axi pr view 182 --repo MrGTV-love/firstmate` through its Bash tool in a guarded named Herdr lab; the command exited 0 and returned the authenticated PR record.
The launch's `.config` resolved to the operator's original directory without a credential copy, `.dsh-tui` remained private, control-plane exit stopped the ship, and guarded teardown reported `cleanup_exit=0` with the default-session tripwire intact.
This was an authentication smoke, not a nested no-mistakes delivery run; `tests/fm-dsh-harness.test.sh` and `tests/fm-dsh-spawn.test.sh` enforce the linked `gh` configuration path for both ships and scouts without live credentials.
On 2026-10-19, against the operator's live no-mistakes daemon, `no-mistakes daemon status` reported the same running daemon from the operator's shell and from a swapped empty `HOME` with `NM_HOME` carried, and `daemon not running` from the swapped `HOME` with `NM_HOME` unset.
`no-mistakes axi status` from an ungated worktree gave the identical `repo not initialized` answer under both homes. From the gated task copy under the same rendered environment (`HOME` swapped to a fresh empty directory, `NM_HOME`, `GIT_CONFIG_GLOBAL`, and the nvm bin directory carried) it reported the live run `01M59ACR7C1VSYG5SEZHB7K7SW` on branch `fm/fm-dsh-tui-adoption` at head `f09cf534`, identical to the operator's shell; with `NM_HOME` unset it fell back to `repo not initialized`. The checked process was a shell started with the rendered environment, not a command run by a DSH tool call; a DSH tool call that inherits the launch environment is the remaining unrecorded link.
DSH's default `workspace-write` posture parked a real worker on an `Awaiting approval` panel when it moved a steering record outside the session workspace; the launch therefore selects DSH's own `danger-full-access` preset, whose approval policy is `never`.

### Native primary and secondmate lifecycle

Verified on 2026-10-22 on macOS arm64 with the PATH-selected `dsh-tui` 0.16.1 profile and Node v26.4.0, through a named non-default Herdr lab.
The fixture starts a real primary with `bin/fm-dsh-primary.sh`, then exercises the existing secondmate control and spawn path against that same conversation.
Its private home is an initialized throwaway Git repository with its own identity marker, empty operator-home fixture and bounded charter; no additional shared checkout or live fleet pane is used.
The registered LAB check runs every second through `FM_CHECK_INTERVAL=1`; production cadence and verification wait bounds are unchanged.

```sh
FM_DSH_PRIMARY_LIVE=1 FM_DSH_EVIDENCE_DIR=<fresh evidence directory> \
  bin/fm-proc-budget.sh -- nice -n 20 bash tests/fm-dsh-primary-live-e2e.test.sh
```

Observed output:

```text
interrupt-delivered ... harness=dsh backend=herdr verified=agent-alive cancel=unconfirmed
stopped ... harness=dsh backend=herdr ...
relaunched ... harness=dsh from=dsh model=deepseek/deepseek-v4-flash effort=high backend=herdr ...
ok - forced native owner death retired private arm and watcher
relaunched ... harness=dsh from=dsh model=deepseek/deepseek-v4-flash effort=high backend=herdr ...
stopped ... harness=dsh backend=herdr ...
ok - real dsh-tui primary startup, nested detection, one watcher, delivered and acknowledged wake, passive turn-end recovery, interrupt, exit and same-conversation resume
cleanup_exit=0
```

| Boundary | Evidence |
| --- | --- |
| Startup | The native Cordis plugin loaded from the private launch patch; the real session log contained the DSH-specific ordered startup digest and supervision protocol |
| Native notification | A registered check produced a durable epoch/sequence row; native follow-up caused the model to drain and acknowledge it, and the guard required unique delivery keys; this run's queue-empty check could not fail, so the 2026-10-23 refresh below is the enforcing evidence |
| Turn end | The shared guard recorded `2` without supervision and `0` after the native adapter restored its tracked watcher |
| Interrupt | The real key-plane call delivered Escape and proved agent survival; cancellation completion remains unconfirmed |
| Exit and resume | Ordinary exit disposed the native adapter; control/spawn relaunched it in the same endpoint and log, and a new assistant reply recovered the earlier conversation's secret word, which was absent from its charter |
| Forced crash | SIGKILL of the exact native owner bypassed disposal before a second same-conversation resume and final exit; this run's check that the arm and watcher PIDs disappeared could not fail, so the 2026-10-23 refresh below is the enforcing evidence |
| Cleanup | Guarded named-session teardown and the default-session tripwire completed successfully; final watcher stop reported none running |

The complete live guard took a measured 217.94 seconds; this is an observation, not a launch or watcher deadline.
That run injected the digest without awaiting it, so its Startup row proves the digest reached the log but not that it preceded the first provider turn.
Primary and secondmate launches now pass the opening prompt or brief positionally, and the plugin's awaited `agent/pre-step` waterfall enters the digest ahead of it in the first step.
A 2026-10-23 refresh of the same guard on that shape, with the `dsh-tui` 0.16.1 launcher and profile, DSH CLI 0.2.1-rc.2 and Node v26.4.0, passed in a measured 224 seconds with `cleanup_exit=0`, after the adapter began holding claims made before its first-step waterfall and after the guard's wake-drain and crash-cleanup checks were made to fail on a non-empty queue or a surviving arm or watcher; earlier runs' versions of those two checks could not fail and are not evidence for them.
Its final checks read the real session logs: in the primary and in the fresh secondmate, the startup digest was the first user message and the positional opening prompt or charter followed it before any assistant reply.
The primary passed wake delivery and acknowledgement, guard recovery after typed steering, an interrupt asserted to land after the model started the requested sleep tool (`verified=agent-alive cancel=unconfirmed`), exit, two same-endpoint relaunches through the secondmate spawn path that recovered the earlier conversation's secret word, and forced native SIGKILL cleanup of the private arm and watcher.
The guard then ran a real `fm-spawn.sh --secondmate --backend herdr` into a new lab home through `prepare-primary`, with no prior conversation, while a lab-only `bash` wrapper first on that spawn's `PATH` held just that home's `fm-sessionstart-run.sh` at a FIFO barrier.
An earlier requirement that the spawn's start proof and composer check pass while the digest is held cannot be met on this runtime: the installed DSH awaits the plugin's `agent/created` startup before it publishes the session, so no turn exists until the digest is ready.
Asserted instead, and observed: while held, the barrier was reached, the plugin had recorded its `startup` row, the spawn had printed no `spawned` report, and the bound runtime held no durable session log (zero logs, so none with a turn or user message); after release the spawn exited 0 and printed `spawned`, which it does only after its start proof and composer check pass, the secondmate replied, a same-endpoint relaunch recovered its charter's secret word, and exit stopped it.
Cancellation during the first step was not exercised live.
DSH drops a cancelled or failed step's claimed batch and never restores it, so the adapter keeps the digest and the launch input until one of them is logged and hands them to the next step when a turn ends first; `tests/fm-dsh-primary.test.sh` covers an abort or a failure while DSH assembles the system prompt after claiming and before the plugin's waterfall runs, a downstream pre-step that throws on abort, an abort after the waterfall returns but before the step starts, an Escape that keeps the inbox, a non-user cancel that clears it, and a same-process session replacement, with modeled DSH steps.
Earlier attempts on 2026-10-22 and 2026-10-23 are not evidence; each was stopped by the environment, by a guard defect fixed before the passing run, or by the model:

- One stopped at the `bin/fm-herdr-lab.sh` default-session tripwire.
- One at a pane line over the terminal's 1024-byte canonical limit, so the guard now launches from a file.
- One launched with no opening prompt, where `dsh-tui` booted onto its first-run guide and took the typed steering.
- One read a watcher arm that had already closed, so the guard now takes only a live arm.
- One fresh spawn fell back to tmux because the lab's `config/runtime-backend` is not the spawn's backend setting, so the guard now passes `--backend herdr` and refuses a spawn outside the lab session; that run's stray tmux session, started by the spawn, was removed.
- One fresh spawn met the guard's own Herdr wrapper refusing the session-less client preflight, which the wrapper now answers through the lab helper.
- Three ended at the primary relaunch because the interrupt had cancelled a turn before the model answered, and on relaunch the model ran that unanswered request instead of the relaunch note, so the guard now interrupts only after the model has started the requested tool.
- One put the secondmate's instruction in the parent's brief file, where a secondmate does not read it.
- Two held the secondmate's digest indefinitely and expected the start proof to pass during the hold; the runtime does not publish the session until startup settles, so the guard now asserts that no turn starts during the hold and that the spawn passes after release.

`tests/fm-dsh-primary.test.sh` separately exercises failed-arm follow-up budgets, native `user/message` identity, consumed-but-unacknowledged rows, delegated-child exclusion, ordinary disposal and forced native SIGKILL with a TERM-resistant descendant.
`tests/fm-timeout-lib.test.sh` proves the shared owner-bound runner has no deadline, preserves natural command exit/output and refuses a deadline-only fallback when Perl is unavailable, alongside the existing timed-runner regressions.
`tests/fm-dsh-harness.test.sh` covers operator tool-state sharing for primaries, ships and scouts (a ship and a scout resolve the operator `gh` configuration through the link) while keeping DSH preferences and the DSH runtime private to each launch.
CLI state of every launch kind is linked from the operator home, not copied; the live fixture uses an empty operator home, so it does not prove authentication to external tools.

This is passive turn-end protection, not a blocking Stop hook or native pre-tool veto.
The guard bounds synthetic failure continuations; it cannot prevent a completed DSH turn from becoming idle.
Native automatic in-place compaction has no separate tracked startup re-emit callback, and the live guard does not exercise plugin hot reload or an away supervision-host session.
The [DSH protocol](../supervision-protocols/dsh.md) and [session-start contract](../sessionstart-nudge.md#dsh) own those operating boundaries.

### Native Web SDK attachment fixtures

Verified on 2026-11-04 with the installed `@deepseek-ai/dsh` 0.2.1-rc.2 dependency tree and Node v26.4.0.
The following model-free command uses that installation's actual Cordis `Context` and `createScope` primitives with synthetic Agents, the real `bin/fm-dsh-primary.sh inspect` and `bin/fm-lock.sh` ownership pair under a fixture modern-CLI server argv, and isolated recorders for the arm, guard, startup and queue read:

```sh
bin/fm-proc-budget.sh -- node tests/fm-dsh-primary-web.mjs \
  "$PWD" <temporary-directory> <installed-dsh-package.json>
```

It exited 0 with:

```text
ok - actual SDK Web config without sessionId refuses before environment mutation or legacy subscription
ok - actual SDK owned TUI profile preserves legacy root/home startup and one supervision followup, and ignores inherited Web identity
ok - native Web existing/resumed Agent through real inspect and canonical lock: free/dead acquire, live foreign refusal, explicit env, no startup, one followup, true-termination release barrier, visible fail-closed release failure with later recovery, no HMR/stale release and scoped cleanup
```

The missing-Web-session assertion fails against the unrepaired adapter: configuration is accepted, the process environment changes, legacy selection occurs and one recorder command runs.
Against the adapter before resumed-attachment acquisition, the free-home assertion fails: attachment leaves the home unowned, so the real inspection stays read-only and no supervision arms.
These SDK fixtures establish composition behavior, not a real native Web model turn, live profile activation, or automatic worker-result delivery into an existing GUI conversation.
`tests/fm-dsh-primary.test.sh` includes them when `FM_DSH_SDK_ANCHOR` selects an installed DSH package, and explicitly reports the SDK fixture skip when none is supplied.
The preceding TUI lifecycle evidence is not Web delivery evidence; the [DSH protocol](../supervision-protocols/dsh.md) owns the separate activation path.

## Busy inbox escalation

Verified at `2026-10-03T19:20:07Z` on commit `23b0232908a5adc7fbf7339ef48c34a091a7a799` with Claude Code `2.1.288 (Claude Code)` on Herdr `0.9.1`, protocol `22`, in a named isolated lab session through `bin/fm-herdr-lab.sh`.
`bin/fm-task-inbox-lib.sh` owns the durable busy-deferral budget.

A real Claude worker opened an `AskUserQuestion` panel, and Firstmate's `UserPromptSubmit` hook reported busy.
Four due inbox checks using the original `origin/main` watcher at `1f3e769616fdf9f31f85f4c3e6a9f71606634238` against that live pane each read `busy=yes` and added zero wakes.
With `FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_BUSY_MAX=2`, two distinct processes sourcing the fixed watcher and calling `inbox_steer_check` against the same pane produced one wake containing `stuck-busy after 2 consecutive busy-deferred due doorbells`.
A third check left exactly one wake total; the question panel remained open and the instruction remained unhandled.
Lab teardown completed with exit `0`, including the default-session tripwire.
The zero grace accelerates only the experiment; the normal grace remains unchanged.
Without Firstmate's hooks, Herdr reported the question panel as `blocked`, which did not classify as busy; that is a different path and does not establish this regression.

This live proof covers the watcher and queue boundary; it does not establish live daemon-consumer delivery.
`bin/fm-test-run.sh tests/fm-daemon.test.sh` exercises that consumer routing separately with portable regressions for busy escalation and busy-bookkeeping failures in away and quiet mode.
Repeat the hooked-worker check above before publication if watcher or task-inbox busy code changes; `bin/fm-test-run.sh tests/fm-task-inbox.test.sh` refreshes the portable ladder regressions.
