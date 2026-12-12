# Contributing

Thanks for wanting to contribute.
## Workflow

1. Fork or clone the repository and create a feature branch in an isolated worktree from `origin/main`.
2. Make your changes and grep all callers and tests for any changed contract, signature, or message string before pushing.
3. Run `bin/fm-prepush-check.sh` (fast static guards and changed-root lint) plus only the touched test scripts via `bin/fm-test-run.sh tests/<subject>.test.sh`.
4. Commit your changes, push your branch, and open a concise non-draft pull request (`<= 40` lines in the body) targeting `main`.
5. Wait for `CI gate` and the parallel independent cross-family review to pass; if an unrelated attempt-1 CI flake fails, rerun failed jobs once on the same SHA without pushing a new commit.

## Agent-driven contributions

Before dispatching an agent-driven contribution, follow the [Firstmate role and task-consent policy](docs/configuration.md#firstmate-role-configfirstmate-role); clone-and-run use alone grants no publication authority.

## Maintaining required checks

GitHub required checks are configured in the repository's existing main ruleset, not activated by committing workflow YAML.
When applying this CI layout, preserve its existing pull-request, merge-method, linear-history, deletion, non-fast-forward, and administrator-bypass settings.
Add required status checks with `strict_required_status_checks_policy: false`; a main update alone must not force a branch update and retest.
Bind the checks to the GitHub Actions app already producing them, rather than accepting the same context from any integration.
No new app installation or manual runner setup is needed for that setting.

Require one job context: `CI gate`.
`CI gate` needs every other `ci.yml` job, runs even when they fail, and fails when any of them failed or was cancelled, when `Plan PR gate`, `Test coverage guard` or `Repo invariants` did not succeed, when the planned lint (`Lint (PR changed)` on a narrow plan, every `Lint` partition on a full one) did not succeed, or when a test shard lane the plan named did not succeed.
Ordinary PRs run `Lint (PR changed)` and only the test shards that hold one of the PR's selected tests, each shard filtered to those tests, plus stock macOS Bash when shell files change.
Pushes to `main`, `workflow_dispatch`, and PRs that carry the `full-ci` label, touch core CI or runner files, or change a path no changed-test mapping covers run the complete suite instead.
Adding the `full-ci` label alone starts no run; push a commit or re-open the PR to apply it.
Do not require the per-lane contexts, because a lane that the chosen scope skips never reports.

Apply the approved rule change only after the corresponding workflow is green and landed, confirming exact names and the Actions integration id from real checks first.
Snapshot the current ruleset, amend that same rule with the authenticated GitHub API or settings UI, and read back both the ruleset and effective branch rules.
Verify missing or red checks prevent ordinary merging without creating a test merge; administrator override intentionally remains available.
Coordinate any workflow rollback with its required-check names so a retired check cannot leave ordinary merges waiting forever.

## Repo conventions

- This repo is a template for running a firstmate orchestrator agent.
  [`AGENTS.md`](AGENTS.md) owns the supervisor contract, role boundary, and bundled firstmate skill triggers; `CLAUDE.md` is a real `@AGENTS.md` pointer to it, and `.claude/skills` is a symlink to `.agents/skills`.
- Only shared material is tracked: `AGENTS.md`, `README.md`, `CONTRIBUTING.md`, `.tasks.toml`, `.github/workflows/`, `bin/`, `.agents/skills/`, and `skills/`.
  See the README's [Two-tier skill layout](README.md#two-tier-skill-layout) for skill audiences and installer discovery.
  `.claude/mods/` holds Claude Code mods, plugins whose behavior lives in one function-hooks module; each is reached through an `.agents/skills/<mod>` symlink because Claude Code adopts project plugins only from `.claude/skills`, carries no `SKILL.md` so every other harness's skill loader ignores that entry, and imports only files physically inside its own folder because Claude Code refuses anything else.
  A module may load through `CLAUDE_CODE_ENABLE_FUNCTION_HOOKS` or Claude Code's `tengu_plugin_hooks_modules` rollout flag, but the Calm mod activates only under the exact opt-in that [`docs/calm.md`](docs/calm.md) owns and is otherwise a complete no-op; Firstmate never sets that variable in any settings file.
  Everything personal to one captain's fleet (`.env`, `data/`, `state/`, `config/`, `projects/`) is gitignored; never commit it.
  The root `.tasks.toml` is tracked `tasks-axi` config for `data/backlog.md`; compatible `tasks-axi` is the default backend for routine backlog mutations, with the compatibility definition owned by [`docs/configuration.md`](docs/configuration.md) ("Backlog backend").
  A local `config/backlog-backend=manual` opt-out forces firstmate's routine backlog updates to hand-editing and stays gitignored; validated secondmate handoffs still delegate through `tasks-axi mv`.
  A local `config/backend` file explicitly overrides runtime auto-detection for new task endpoints and stays gitignored; spawn-supported values are `tmux`, `herdr` (which has its own required CI lane), and `zellij`, `orca`, and `cmux`, which remain experimental with no dedicated real-backend CI lane, while `codex-app` is documented only in `docs/codex-app-backend.md`.
  It does not make `data/` tracked.
- Shell helper scripts in `bin/` are plain bash.
  Each starts with a usage header comment; keep it accurate when you change behavior.
  Test scripts and helpers in `tests/` are plain bash too.
  Teardown real-process regressions in `tests/fm-teardown-cleanup.test.sh` and `tests/fm-teardown-docker.test.sh` use the suite-local fixture helpers in `tests/fm-teardown-helpers.sh`; preserve their identity-checked cleanup, replacement-readiness synchronization, audit-collection exit/live-failure controls, and exempt-retry close-replay checks when extending those cases.
  `bin/fm-lint.sh` must pass: it is the single owner of the lint definition (the shellcheck file set, config, pinned shellcheck version, pinned actionlint workflow lint, and the backend-purity check rejecting direct Beads CLI calls in core `bin/` scripts).
  CI checks its full canonical partitions on `main` and full-CI PRs, and uses `bin/fm-lint.sh --changed-base HEAD^1` for ordinary PR fast-gate runs, reusing the successful-result cache only through its explicit `FM_LINT_ALLOW_CI_CACHE=1` opt-in; `bin/fm-prepush-check.sh` runs the fast pre-push check locally.
  `docs/fm-test-portable-shards.md` owns partition verification and performance evidence.
  Its header and `--help` output own the exact local lint modes, dependency selection, cache behavior, and analysis flags.
  A malformed `.github/workflows/*.yml`, including a self-broken `ci.yml`, fails that local lint path before merge because a broken workflow cannot report its own breakage.
  ShellCheck and actionlint run only at the versions pinned in `bin/fm-tools.tsv`, the one place a pinned tool version is written; lint resolves each to a verified per-version binary through `bin/fm-tools-lib.sh`, installing it on first use, and never takes either from PATH.
  `bin/fm-tool.sh version <id>` prints a pin, `bin/fm-tool.sh path <id>` installs and prints the verified binary, `bin/fm-tool.sh latest [--format tsv]` compares registered tools with upstream GitHub and npm releases (exiting 0 when at least one tool resolves and 2 when the registry is unreadable or zero tools resolve), and `bin/fm-tool.sh verify-assets` downloads every exact-pinned tool's archives for every platform and checks both digests.
  `.github/workflows/dependency-updates.yml` runs `bin/fm-tool.sh latest --format tsv` and `bin/fm-dep-updates.py sync` weekly on Mondays (and on manual `workflow_dispatch`) against `MrGTV-love/firstmate`'s `main` branch to open, update, deduplicate, and close `github-actions[bot]` tracking issues, while `.github/dependabot.yml` checks GitHub Actions versions weekly on Mondays and CI runs `verify-assets` on any pull request that changes `bin/fm-tools.tsv`.
  To bump a tool manually, update its `tool` row in `bin/fm-tools.tsv` (for exact pins, also update all four platform `asset` rows and both digests; for `npm` pins, advance `npm-before` only when needed so it stays after every pinned npm release and already in the past), run `bin/fm-tool.sh verify-assets`, and open a direct PR.
  Maintainer intake keys dependency-bump work by the verified `github-actions[bot]` tracking issue URL (confirming bot authorship and the exact `<!-- fm-dep-update:id=<id> -->` marker) so weekly discovery and title updates on newer releases never create duplicate backlog items.
- Harness-adapter ownership spans detection in `bin/fm-harness.sh`, launch and hook mechanics in `bin/fm-spawn.sh`, spawn-time Claude workspace-trust and external-CLAUDE.md-import pre-approval in `bin/fm-claude-trust.sh`, semantic busy sources and trust gates in `bin/fm-busy-lib.sh`, delivery-only rendered guards in `bin/fm-composer-lib.sh`, cleanup in `bin/fm-teardown.sh`, and facts in the skill tree rooted at `.agents/skills/harness-adapters/SKILL.md`; the `firstmate-coding-guidelines` skill owns the validation policy for checks that depend on those harnesses.
- Changes to runtime session backends (`bin/fm-backend.sh`, `bin/backends/`, and the scripts that dispatch through them) keep current setup and limits in the relevant backend guide and active empirical evidence in [`docs/verification/runtime-backends.md`](docs/verification/runtime-backends.md).
- [`docs/documentation-audiences.md`](docs/documentation-audiences.md) and its machine-consumed inventory own prose classification; run `bin/fm-doc-audience-check.sh` after documentation changes.
- In Markdown, put each full sentence on its own line.
- `README.md` stays a concise overview plus pointers: it never carries a wall of inline detail.
  Route detail to the most specific `docs/` file (architecture, configuration, or a backend guide) and link to it instead.

## Development

Tracked changes to firstmate itself - `AGENTS.md`, `README.md`, `CONTRIBUTING.md`, `.tasks.toml`, `.github/workflows/`, `bin/`, `.agents/skills/`, and `skills/` - ship through the 4-stage `direct-PR` path on a feature branch and merge under the merge authority and boundaries in `AGENTS.md` section 7.
Before making any such change, load the agent-only `firstmate-coding-guidelines` skill (`.agents/skills/firstmate-coding-guidelines/SKILL.md`).
It has the knowledge-placement rules that keep `AGENTS.md` from regrowing after each diet pass.
Firstmate adds this skill's load line to firstmate-repo briefs by hand; the [coding-guidelines skill](.agents/skills/firstmate-coding-guidelines/SKILL.md#trigger-hygiene) owns the scaffold's detection limits.
A crewmate picking up such a brief should load the skill even if the brief predates this instruction.
When supervising live crewmates, keep firstmate's own long validation or build commands in the background so watcher wakes can still be handled.
Use `python3 bin/fm-duration.py run <stable-command-key> -- <command...>` for progress-based long commands; its header and `--help` own the host-local duration table, empirical percentiles, explicit calibration fallback, and repeated-timeout backlog ownership.
`bin/fm-lint.sh` also rejects newly introduced time-limit literals in `bin/` without an adjacent `measured:` note; use `python3 bin/fm-duration.py check-literals --report` to inventory existing limits without changing them.
Never run broad local test sweeps (`--all`, `--changed`, `--family`, `--lane`, `--proven-isolated`) outside CI; exact-head CI is the regression evidence and `bin/fm-test-run.sh` refuses local sweeps.
Never hand-commit personal fleet paths onto a feature branch; CI rejects tracked personal fleet paths.

Exercise the changed behavior before pushing using `bin/fm-prepush-check.sh` and targeted test scripts only:

```sh
/bin/bash -n bin/<changed-script>.sh
bin/fm-prepush-check.sh   # fast static guards + changed-root lint before pushing
bin/fm-test-run.sh tests/<subject>.test.sh   # one script (primary local focus path, timed)
bin/fm-test-run.sh tests/<a>.test.sh tests/<b>.test.sh   # several touched subjects at once: bounded automatic concurrency
bin/fm-test-run.sh --check-coverage   # prove portable shards + family-parallel + serial + their shards + Herdr equal the full inventory
bin/fm-test-run.sh --list-lanes   # discover exact lane names, including the current CI serial shards
bin/fm-test-isolation-proof.sh --list   # proven portable parallel candidate set
[ ! -L CLAUDE.md ] && cmp -s CLAUDE.md - <<'EOF'
<!-- Points Claude at AGENTS.md via import; edit AGENTS.md, not this file. -->
@AGENTS.md
EOF
[ "$(readlink .claude/skills)" = "../.agents/skills" ]
tmp=$(mktemp -d) && printf 'done: smoke\n' > "$tmp/smoke.status" && FM_STATE_OVERRIDE="$tmp" FM_SIGNAL_GRACE=1 FM_POLL=1 FM_HEARTBEAT=999999 bin/fm-watch-arm.sh  # watcher re-arm smoke test (prints arm status, then an actionable signal)
```

`bin/fm-test-run.sh` is the single owner of behavior-suite selection, portable CI lane composition, bounded concurrency admission, per-script timing markers, family totals, the coverage guard, and the optional JSON timing artifact.
Its header and `--help` own the flags, family labels, lanes, and changed-file map; this section only documents the entry points.
`bin/fm-test-isolation-proof.sh` remains the single owner of the portable candidate proof and reusable family proof harness; see `docs/fm-test-isolation-proof.md`.
Portable shard balance evidence lives in `docs/fm-test-portable-shards.md`.
Targeted test paths are the local path; CI owns broad regression across required portable parallel shards, the portable family-parallel and portable serial lanes' separate-runner shards, the Herdr lane's shards, lint, invariants, the coverage and test-file size guards, and stock macOS Bash compatibility in [`.github/workflows/ci.yml`](.github/workflows/ci.yml).
Pushing a new head to a pull request cancels that pull request's still-running CI so only the current head is validated; pushes to `main` coalesce so a newer push replaces a still-pending main run but never cancels the running one, and the workflow owns that contract and its rationale.
Use `bin/fm-test-run.sh --list-lanes` for exact lane names and `--help` for `--jobs` rules and required gate-skip flags when reproducing a lane locally.
Leave the `sleep 0.1` cadence in the suites' bounded condition waits alone.
Those sleeps look like recoverable overhead - `fm-watch-triage.test.sh` alone issues about 1,900 of them, each paying a flat ~100ms scheduler wake-up penalty on macOS - but they are not overhead added to the clock; they are how a test waits for a subject that only moves on `fm-watch.sh`'s own one-second `FM_POLL` cadence.
Sampling less often does not remove that wait, it only delays detection: raising the interval to 0.5s and charging each sample proportionally measured `fm-watch-triage.test.sh` at 435s and 440s against 390s and 393s for the unchanged script, back to back on 2026-09-03, because each of its ~40 poll-cycle waits and ~73 process-exit waits paid up to half a second more.
Some of those loops are also catching a transient rather than waiting for a settled condition, so a coarser sample can step over the state they assert on.
Discover tests by listing `tests/*.test.sh`: each is a self-contained bash script named `<subject>.test.sh`, and its header comment describes what it covers, so pass one to `bin/fm-test-run.sh` to focus on a subject with canonical timing output.
Aim to keep a `tests/*.test.sh` at or under 1,000 lines; `bin/fm-test-size-guard.sh` reports a touched file over that target without failing, and its header owns the policy.
Shared test helpers live in `tests/lib.sh` (reporters, temp roots, git fixtures, captured-launch execution, and Claude environment/NUL-delimited argv recording), `tests/fixtures.sh` (fake toolchain and spawn-world builders), `tests/wake-helpers.sh`, `tests/secondmate-helpers.sh`, and `tests/git-config-helpers.sh` (fixture Git isolation from the host's global and system configuration and from an inherited repository location such as `GIT_DIR`, already sourced by `tests/lib.sh` and `tests/herdr-test-safety.sh`; a suite that sources neither must source it itself before its first Git operation so a direct invocation stays isolated).
Source those instead of copying a fake toolchain into a new suite.
A test file that can run one case by name (`FM_TEST_ONLY=<test_function>` or positional test names) selects it through `fm_test_only` or `fm_test_run_cases` in `tests/lib.sh`, never a bare `"$FM_TEST_ONLY"` call.
Those helpers refuse an unknown name with `Unknown test case: <name>` and exit 2 before running anything, and the file exits with the selected case's own status.
For asynchronous assertions, use the progress-aware `fm_test_wait_until` interface documented beside its definition in `tests/lib.sh`; `tests/fm-test-wait-until.test.sh` exercises slow publishers and real stalls.
`bin/fm-lint.sh` refuses a fixed wall-clock bound on a positive outcome in a test through `bin/fm-test-fixed-waits.py`, whose header owns the detected shapes and the `# fixed-wait:` annotation for a negative assertion, the product timeout under test, or pacing.
A `BASH_ENV` fixture that wraps `[` must forward the complete argument list with `builtin [ "$@"`, including the closing `]`: Bash 3.2 can collapse a quoted argument slice under `IFS=:`, corrupting interpreter selection in shell launchers such as pyenv (regression: `tests/fm-spawn-dispatch-profile.test.sh`).
For focused inheritance fixtures, use the test-only item selection owned by `bin/fm-config-inherit-lib.sh` to avoid repeatedly transferring unrelated absent configuration while retaining every item needed by the behavioral assertions.
Keep fixture edits portable across GNU and BSD tools: write transformed metadata to a temporary file, replace it only on success, and fail the case if preparation fails rather than testing the wrong recorded harness.
Successful teardown fixtures must supply independent landing proof; an owed public reply can block cleanup, but delivering it is not proof that the ship landed.
Forced-drop replay fixtures must verify the retained captain words and drop outcome, while endpoint fixtures must expose the intended live windows and numeric supervisor pane targets through inventory as well as pane probes. Tmux fixtures must honor exact `=session` selectors and emit the requested bare window names rather than qualified `session:window` targets.
The bounded watcher in `tests/fm-pr-check-security.test.sh` unregisters the unrelated contributions observer before launch, so its wake cannot preempt the PR poll under test; `tests/fm-contributions.test.sh` owns observer behavior.
A fixture may shorten a production timeout to keep a failure path prompt, but never below what the real work inside that window costs on a loaded machine: a fork, an exec, a lock acquisition, a beacon publication, or a first-poll check.
Where a case's assertion is not about the timeout itself, give that window headroom over the measured loaded cost, and end the test's own waiting through `fm_test_wait_until` on the awaited work's death, silence, or own cycle count, never on a loop-iteration or wall-clock count.
For concurrency assertions, keep the delayed fixture open until independent progress is observed, with a bounded condition wait rather than a fixed overlap sleep; progress before the delayed callback starts is also non-blocking.
`tests/fm-supervision-host-hook.test.sh` checks both a live, recorded successor after an offer-only main handoff and a successor that naturally closes on a new decision, whether the host recorded it before it exited or logged it unrecorded, preserving that decision for main's drain rather than requiring transient liveness.
Tests that need a real optional backend or an explicit opt-in (real herdr/zellij/cmux smoke tests, the live Pi regression) skip themselves and print the tool or environment gate needed to enable them, so the portable suite remains safe on machines without those tools.
The [Herdr backend guide](docs/herdr-backend.md#destructive-lab-safety) owns the lane's isolation boundary, while [runtime backend verification](docs/verification/runtime-backends.md#herdr) owns active empirical evidence; live harness credential tests remain opt-in.

## Questions

Open an issue, or talk to me on [Discord](https://discord.gg/Wsy2NpnZDu).
