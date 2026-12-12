---
name: crew-brief-authoring
description: Load before creating or changing a ship, scout, or secondmate brief, before spawning or promoting work from one, and before steering a worker or secondmate, answering a keyed worker decision, retrying an unconfirmed steer, or relaying a changed task request.
user-invocable: false
metadata:
  internal: true
---

# Crew brief authoring

Resolve the project's registered ship-branch prefix the same way, via `bin/fm-project-mode.sh --branch-prefix <project>`, and pass it explicitly to the brief, ship spawn, and scout promotion as `--branch-prefix` (default `fm/` needs no flag).
When the work must start from and target a branch other than the project's default, such as a named feature or release branch, pass it to the ship or scout brief and spawn as `--base-branch <branch>`; any promotion reads it from task meta.

`bin/fm-brief.sh` and its help own scaffold syntax, generated variants, status protocol, delivery-mode definitions of done, and exact safety mechanics.
Use its scaffold as the contract, then fill `## Captain's intent` (`{TASK}`) with the captain's own ask and any boundary the captain stated, plus the context needed to read it, including the substance of any report, decision, or PR the ask refers to; never widen the ask there into a general goal or an enumerated coverage list, because the task contract is written from that subsection as its request.
Fill `## Firstmate spec` (`{FIRSTMATE_SPEC}`) with only the build instructions that ask requires, naming what stays out of scope when the ask is narrow; a generalization, consistency sweep, or extra hardening the captain did not ask for is follow-up work to note, not scope to add.
When a ship task spans multiple layers or parallel subagent tracks, name the exact cross-layer boundaries in `## Firstmate spec` that must be wired end-to-end with live callers and boundary tests before pushing.
For any ship task that adds a module, crosses a system boundary, or modifies shared state, require a brief pre-code design note in `## Firstmate spec` (or the builder's first step, never cached into `define-done-and-grading`) pairing `codebase-design` (a deep module behind one small interface at a real seam, avoiding hypothetical one-adapter seams and pass-through wrappers) with architecture invariants:
- **Model the domain:** one data structure or source of truth instead of scattered conditionals or hand-synced parallel lists.
- **Boundary discipline and types:** parse and validate external or untrusted inputs once at the boundary into typed models, trust internal types, and keep core logic pure.
- **Concurrency and idempotency:** separate independent actor state before locking, make state-changing steps idempotent and crash-safe (temp-write plus rename), and migrate callers while deleting superseded internal APIs in the same wave.
Keep ship briefs concise (under 4 KB where possible) and require builders to grep all callers and tests for changed contracts and run `bin/fm-prepush-check.sh` plus touched unit tests only before pushing.
When a ship ask or scope amendment depends on an unproved concurrency, scheduling, capacity, or external-transport assumption, require in `## Firstmate spec` - and in the `fm-send` steer that relays a mid-task amendment to an active worker - that the builder's first step exercise that assumption through the real entry point with safe fake dependencies before building the broader feature or test suite, and append `blocked:` with the measured result if it fails.
When a task introduces a live-model transport or budget guard or a paid evaluation sweep, keep operational transport and budget guards outside immutable evaluation oracle seals (such as `SHA256SUMS`), and require a single-item live smoke test against the real target model under a small spend cap before locking any guard or launching a full sweep.
Resolve the scaffold's `Egress needs` from the task's stated needs before dispatch, following [Tool coverage and outbound calls](../../../docs/configuration.md#tool-coverage-and-outbound-calls).
List any excluded work in the nested `### Out of scope` list, because the contract's scope line points at it as the task's stated boundary.
Before spawning a ship or scout, write its acceptance contract with the `define-done-and-grading` skill at the path the scaffold's `contract=` line names (by default `data/<id>/contract.md`, where the scaffold leaves a template; it must stay under the home's data directory), with the brief's `## Captain's intent` as REQUEST and the rest of the brief as CONTEXT, and finish its contract review, because a fresh spawn refuses a contract it cannot consume (`bin/fm-dod-lib.sh` owns which facts it reads) and pins the accepted file's sha256 in the task record.
Never write acceptance criteria into the brief by hand; the contract is where the task's Definition Of Done and grading live.
Scaffold a scout brief that assigns an independent review with `--review-of <task-id>`, which writes the reviewed record's absolute path as a `Reviewed task record:` line, because a reviewer works from a worktree and an id without that path is a gap it reports; the reviewed task's brief must exist, and a ship brief refuses the flag because a review delivers a report, not a PR.
The reviewer grades against the contract that brief names (for a task promoted from a scout its `# Current ship Firstmate spec` governs where they conflict), so put the review's own deliverable in the review brief's own contract, never a copy of the reviewed criteria.
For work with no task record, such as an external pull request or a document, scaffold with `--review-of none` and put the criteria in the review brief's own contract.
A brief that does neither leaves the reviewer with nothing to grade against, and a fresh spawn refuses a `Reviewed task record:` line whose file cannot be read.
`bin/fm-dod-lib.sh` owns intent authoring without added speaker labels or direct address, its provenance markers, and the direct-PR pre-push and PR-opening contract.
Keep additions task-specific rather than repeating lifecycle instructions, and alter generated sections only when the task genuinely differs from the standard shape.
For work that adds or changes hooks, guards, or automated tests, give the builder a readable pointer to the [contract validation guide](../firstmate-coding-guidelines/SKILL.md#contract-validation) in the Firstmate spec.
For those changes and for validators, write the contract's criteria two-sided: each names the behavior that must pass and the regression that must fail, without expanding the captain's intent.
When a ship or scout task builds, changes, or runs an evaluation suite, benchmark, dataset, rubric, or scorer that informs a model, prompt, skill, or system decision, require the worker in `## Firstmate spec` to load `eval-design` (or read `~/.agents/skills/eval-design/SKILL.md` when it does not load by name) and calibrate every scorer on red and green witnesses before trusting candidate scores.
For a Strict-tier evaluation in `eval-design`'s table, scaffold the ship brief with `--eval-design` (or pass `--eval-design-scope strict` to `bin/fm-spawn.sh`), freeze `eval-plan.json` and `eval-plan.sha256` before code with supervisor `bin/fm-guard-readiness.py run-pre-code-check`, keep held-out corpora and calibration witnesses in kernel-denied `config/eval-custody/<eval_id>/`, run candidates through supervisor `bin/fm-guard-readiness.py run-eval` (`state/<id>.eval-runner-receipt.json`), and pass protected `check_evidence.py` verification (`bin/fm-guard-readiness.py` resolves it without `--eval-checker`, `FM_EVAL_CHECK_EVIDENCE`, or `$HOME`).

Load `secondmate-provisioning` before creating or using a charter brief and preserve its idle-by-default and marked-return-channel contracts.
Status appends are sparse supervisor-actionable events, not routine progress; `bin/fm-status-decision-lib.sh` owns keyed open and resolved semantics.
The scaffold is a safety contract, not a suggestion.
If a ship task touches firstmate's shared tracked material, explicitly require `firstmate-coding-guidelines` before editing.
If a ship task adds or changes a guard, workflow or merge gate, consequential hook or hook registration, or workflow machinery that can block, mutate, or recover shared operations, scaffold with `--guard-design [strict|standard|exempt-p12]` and/or `--hook-design [strict|standard]` on `bin/fm-brief.sh` (and pass `--guard-design-scope` / `--hook-design-scope` if spawning manually; `bin/fm-spawn.sh` refuses undeclared Row 1-3 ship spawns and automatically persists `*_design_scope=` plus `pre_code_seal=required` before `pr=`).
Keep read-only audits of existing hooks or guards on `--scout` with `guard-design` and `hook-audit`, never passing `--guard-design`, `--eval-design`, or `--hook-design` on `--scout` or `--secondmate` (only `data/<id>/report.md` is produced, with no `ship-landing` or `readiness.json`).
For Row 1 (`guard-design`) and Row 3 (`hook-design`) strict ship tasks (outside P12 unless P12's owner opts in), include the harm record (path and line) in `## Firstmate spec`, and label any route, caller, or state list the brief gives as known so far.
In that spec, require the worker to load `guard-design`, and also `hook-design` when the task adds or changes a hook (or read `~/.agents/skills/<name>/SKILL.md` when one does not load by name).
Before the first code, configuration, or hook-registration change, the worker saves `case-plan.md`, its structured inventory `case-plan.json` (`schema: "fm-case-plan.v1"`, including `hook_surface` for Row 3 tasks), and `case-plan.sha256` (the SHA-256 of the exact `case-plan.json` bytes) with a pre-code real-entry-point probe.
That `case-plan.json` also lists non-empty `callers`, `routes`, and `states` beside `contract_criteria`, `required_cases`, and `decision_points`.
While the branch still has `0` commits and a clean worktree (`--untracked-files=all --ignored=matching`), the supervisor runs `bin/fm-guard-readiness.py run-pre-code-check` to produce `pre-code-check.md` (allowing an append-only Round `1/2` -> `2/2` update before code) and the authenticated kernel-denied `state/<id>.pre-code-seal.json` + child `state/<id>.pre-code-session-r<round>.jsonl` receipt.
When `late_plan` is false, `pre-code-check.md` and `state/<id>.pre-code-seal.json` predate the first implementation commit (`seal_kind: "pre-code"`).
Late plans are admitted only via explicit supervisor `bin/fm-guard-readiness.py run-pre-code-check --allow-late --late-reason ...` (`seal_kind: "late-plan"`) with `readiness.json` setting `late_plan: true` + `late_reason` and `case-plan.json` setting `late_plan_disclosed: true`.
Before opening a PR, publishing a change, or appending its first `done:` report, the worker saves `readiness.json` and passes `bin/fm-guard-readiness.py check` (enforced by `bin/fm-prepush-check.sh` and `bin/fm-pr-auto-review.py` across review, `#709` carryover, existing-PASS, and clean-base carry).
Because `readiness.json` binds to the exact `head_sha` and `base_sha`, the worker refreshes it whenever the PR head or merge-base moves (such as after pipeline fix commits or base merges) before review or merge verification.
Also require that a worker who can read neither copy of a required design skill appends `blocked:` and stops before running live-home searches or making any code, configuration, or hook-registration change.
For P12 ship tasks that touch a Row 1 guard or machinery without an opt-in, pass `--guard-design exempt-p12` (or `--guard-design-scope exempt-p12`) at intake so `guard_design_scope=exempt-p12` is recorded in `state/<task>.meta` before `pr=` and the Row 1 pre-review readiness gate stays out of P12's path while any touched Row 2 (`eval-design`) or Row 3 (`hook-design`) surface still requires its own declaration and readiness.
If a task will drive Herdr lifecycle behavior, scaffold with `--herdr-lab`; if that need appears after an unguarded scaffold, stop and regenerate rather than adding commands by hand.
The generated Herdr contract must use a named non-`default` isolated lab and its guarded helper for every lifecycle action.

## Intake classification and delivery contract

Classify the deliverable:

- **Ship** is the default and produces a project change through the selected delivery mode; once implementation is authorized, dispatch a ship and keep any remaining bounded research inside it unless unresolved uncertainty could materially change whether or what to build.
- When a feature slice spans multiple architectural seams or tracks (for example schema or migration, backend or workflow, agents or eval, and UI or API), default to splitting it into stacked, single-seam ship tasks using `--base-branch <parent-branch>` instead of one monolithic PR, unless an atomic cross-layer invariant makes splitting unsafe (state that invariant in the brief when keeping tracks combined).
- Add `Stage: after-merge` to a mandatory Definition Of Done item whose evidence can exist only after merge, install or release, such as a live check; the independent review may grade only such an item Planned, so an unmarked one holds the PR for a contract fix.
- **Scout** produces knowledge in `data/<id>/report.md`, never a PR, and is appropriate for investigation, diagnosis, planning, reproduction, or audit work when the captain explicitly requests a separate knowledge or design deliverable or unresolved uncertainty could materially change whether or what to build.

- If established evidence already answers an informational question, relay it without a design-only scout; when implementation intent is unclear, answer and ask one concise implementation question when useful rather than dispatching speculative design work.
- Never both present a likely-enough solution and launch a parallel design exercise that is not expected to change it.

Pass the mode explicitly to the brief, and pass both values explicitly to the spawn and any scout promotion; each command refuses to guess the values it consumes.
For a ship task whose project is this firstmate repository, pass the project directory to the brief as `--project` and record any captain-approved one-task contribution consent as `--upstream-consent <host>/<owner>/<repo>` on the brief, spawn, and promotion; `bin/fm-spawn.sh` refuses a publishing contract this home's role does not authorize.
All remote-backed ship tasks default to `direct-PR` unless an explicit captain instruction sets another mode; dispatch independent slices in parallel worktrees rather than serializing them behind one PR's CI timer.
Record the resulting mode, `yolo` merge posture, and the one-line reason for any deviation in the backlog item note.

## Worker steering and mid-task changes

Steer a worker with ordinary text through fail-closed `fm-send`: the message becomes a durable record in the task's steering inbox (multi-line text is legal, local and remote alike) and the worker's terminal receives only a doorbell line, with the watcher re-ringing an unacknowledged local message and escalating a stuck one (`bin/fm-task-inbox-lib.sh`; `bin/fm-send.sh` owns the typed-plane carve-outs).
A remote secondmate steer rides the same durable-inbox model through the remote transport; after an unconfirmed delivery, only the exact `FM_PENDING_REPLY_EXISTING_CORR=<id>` resend command printed by `fm-send` is safe because it preserves the request body for remote enqueue deduplication (`bin/fm-send.sh` header).
When a steer answers an open keyed decision or blocker, pass `fm-send`'s `--resolve-key` so the answer itself closes that decision record at answer time, identically for local and remote workers (`bin/fm-send.sh` header).
A text steer to a task that has open keyed decisions must state its choice, `--resolve-key <key>` or `--answers-none`, or `fm-send` refuses and lists the open keys (`bin/fm-send.sh` header, "Decision closure").
For the parent-owned correlation, recovery, and escalation contract on marked secondmate requests, see `bin/fm-pending-reply-lib.sh`.
When the captain adds or changes an ask mid-task, append the captain's words without added speaker labels or direct address to that brief's `## Captain's intent` and relay those words to the worker; Firstmate build constraints stay in `## Firstmate spec` or the steer.
