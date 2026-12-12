---
name: firstmate-coding-guidelines
description: >-
  Agent-only reference for changing firstmate's shared, tracked material per AGENTS.md section 1.
  Use before editing any of that material, whether working as firstmate directly or as a crewmate briefed on a firstmate-repo task.
  Covers the knowledge-placement decision tree, the one-owner rule for contracts, the inline-stub pattern for content moved into a skill, AGENTS.md size discipline, trigger hygiene for new skills, and repo style rules (one sentence per line, plain dash, no agent co-author, shellcheck-clean bin scripts, colocated tests, and maintainer-verification evidence).
user-invocable: false
metadata:
  internal: true
---

# firstmate-coding-guidelines

Load this before changing firstmate's shared, tracked material, as defined by `AGENTS.md` section 1.
It exists because `AGENTS.md` grew from 585 to 958 lines between its last two restructures, entirely from conditional detail added inline instead of routed to its right home.
Applying the rules below on every change is what keeps that from happening again.

Firstmate's shared instruction surface reaches running homes only after it lands on the default branch and those homes fast-forward.
Only `AGENTS.md`, `bin/`, and `.agents/skills/` are loaded by a running firstmate; public `skills/` is an installer-facing surface.

## Knowledge-placement decision tree

Before writing a new fact anywhere in this repo, ask where it belongs, in this order.

1. Does the firstmate AGENT need this on every session or every turn to operate?
   If yes: `AGENTS.md`, inline.
2. Does the agent need it only in a nameable situation - a spawn, a recovery, a specific wake type, a specific lifecycle step?
   If yes: an agent-only skill under `.agents/skills/`, whose description states its load trigger; leave a one-line inline pointer in `AGENTS.md` only when an always-loaded rule must name the skill.
3. Is it public product, setup, or user/operator reference?
   If yes: the surface classified for that audience in [`docs/documentation-audiences.md`](../../../docs/documentation-audiences.md), limited to current behavior, setup, supported limits, stable invariants, concise rationale, and current verification entry points.
4. Is it contributor/maintainer architecture?
   If yes: the classified maintainer-architecture owner for stable ownership, extension points, mechanism boundaries, and safety rationale.
5. Is it active reusable verification for a current guarantee?
   If yes: an explicitly classified maintainer-verification record may keep current dates, versions, exact commands, and exact output.
6. Is it task or incident evidence - chronology, transcripts, branches, temporary paths, failed hypotheses, or delivery proof?
   If yes: keep it in the private task report or PR evidence by default, after distilling every unique current fact into its authoritative owner.
7. Is it mechanics - exact flags, exact commands, exact paths?
   If yes: the script's own header comment plus its `--help` output, not prose in `AGENTS.md`, a skill, or a second documentation owner.

Stop at the first tier that answers yes.
Do not place a fact at a more convenient tier than the one this tree gives you.
The machine-consumed inventory in [`docs/documentation-audiences.json`](../../../docs/documentation-audiences.json) is the single classification owner for maintained prose surfaces; do not add parallel front matter or a second audience list.

## One-owner rule

Every contract - a data format, a state machine, a decision procedure - is stated in full exactly once.
Every other mention of it is a one-line cross-reference, never a restatement.
A single deliberate one-line reinforcement at a genuine risk point is allowed, for example a "don't forget X" placed exactly where forgetting X is costly.
Restating the contract's substance a second time is not allowed: the two copies will drift the moment only one is edited.
When changing a contract, revise its owner in place and migrate or retire every active consumer in the same delivery, including code, installed instructions, templates, and active handoffs.
Search from the old behavior and from the owner's callers so the delivery removes the obsolete action, not just one spelling of it.
Keep historical records as evidence, not as instructions to execute.

## Inline-stub pattern

When content moves out of `AGENTS.md` into a skill, decide what stays behind by asking one question: what must survive with no skill loaded?
That is the trigger condition for loading the skill, plus any safety-critical fact that fires on a wake the skill itself is not loaded for.
Everything else - the procedure, the mechanism, the surrounding detail - moves out completely.
Do not leave a partial restatement behind "just in case".
A partial copy is exactly the duplication the one-owner rule forbids.
The model to copy is `AGENTS.md` section 8's "Away-mode and quiet-mode stub": it keeps only the skill-invocation triggers inline and points everything else at the `/afk` and `/quiet` skills.

## Size discipline

Apply the decision tree above to every line you are about to add to `AGENTS.md`.
If an addition needs more than a few lines of conditional detail (detail that matters only in a specific situation) or reference detail (a wire format, an exact schema, historical rationale), you are almost certainly adding it to the wrong file.
`AGENTS.md`'s token cost is paid by every session of every fleet member, every time, whether or not that session ever hits the situation the new lines describe.
A skill's cost is paid only by the sessions that actually load it.
When in doubt, write the fact into the skill or doc first by patching that owner's existing language, and add only the one-line trigger to `AGENTS.md`.

## Trigger hygiene

A new skill is dead weight if nothing loads it.
Every new skill needs its load trigger declared in its description, which is the always-loaded trigger index; add an inline `AGENTS.md` pointer only in the operating section whose always-loaded rule must name it.
State the trigger as a condition ("load before X", "load on Y wake"), never as a vague pointer.
Briefs for tasks that touch firstmate's own tracked material should tell the crewmate to load this skill.
`bin/fm-brief.sh`'s `REPO` argument is a caller-supplied string, while its optional `--project` directory enables lineage-based self-repository detection for the publication gate (`bin/fm-role-lib.sh`).
The scaffold does not add this skill's load instruction; firstmate adds it to firstmate-repo briefs by hand.
`CONTRIBUTING.md`'s "Development" section carries the same instruction as a durable reminder.

## Compatibility and enforcement

Before changing shared tracked behavior, review every affected supported primary harness and runtime backend rather than checking only the adapters active in the current fleet.
Mark an axis not applicable only after inspecting its integration surface, and update the corresponding verification evidence when behavior changes.

For critical safety, routing, startup, and supervision infrastructure, prefer deterministic and idempotent enforcement over relying on agent memory alone.
Keep instructions as the authority and discovery layer, but make repeated execution converge safely and make invalid or unsafe states fail closed wherever the runtime can enforce them.

For work that adds or changes hooks, guards, validators, or tests, apply the [intent-to-test review criteria](../../../docs/review-rubric.md#intent-to-test-alignment) at the relevant behavior or scenario.

### Contract validation

Validate at the layer where the contract is defined: a check must survive changes that preserve the contract and fail when the contract is violated.
Before writing or changing a hook, guard, or automated test, record these three fields for each changed contract in the existing change or test record:

1. **Invariant:** State what must remain true, including the closest legitimate behavior that must still work.
2. **Authority:** Cite the specific requirement, approved policy, specification, or independent registry that defines the expected result.
3. **Boundary:** Name the entry point, downstream consumer, or enforcement point where the result can be checked.

Derive expectations from the authority, never from the implementation under test.
Source-analysis rows and examples apply to linters and guards whose checked input is source; automated tests still exercise behavior and never assert implementation-source bytes, as the [repo style rules](#repo-style-rules) require.
Use `hook-design` for harness lifecycle proof, `guard-design` for protection proof, `hook-audit` when assessing an existing control's operational value, and `eval-design` before building, changing, or trusting an evaluation suite, benchmark, or scorer.
This guide does not replace those proof requirements.

#### Choose the simplest faithful check

| Contract layer | Use |
| --- | --- |
| Exact text, prefix, suffix, or membership | Plain string operations or a set; match a router namespace with a prefix if that is all the policy requires. |
| Flat lexical shape | Regex on a token or a parsed field, such as a ticket ID, SemVer syntax, or a single `argv` element. |
| Structured input | The format's parser and schema for JSON, YAML, TOML, XML, HTML, CSV, or Markdown structure; express policy such as “deny X unless Y” in control flow over parsed values. |
| Code identity, syntax, or semantics | A language-aware linter or AST with the name resolution or data-flow analysis the claim needs; use a maintained rule when it fits. |
| Security enforcement | Runtime sandbox, OS permissions, or a service boundary outside the caller's control; treat shell-text scans and argv checks as defense in depth, not enforcement. |

**Regex decision:** Judge the predicate and the consequence of being wrong, not the tool.
Use the parser when a text approximation could silently miss a violation or reject valid structure.
Regex fits when surface text itself is the contract (license headers, banned strings, secret patterns, TODO markers), when a grammar is unavailable (logs, partial diffs, mixed or templated input), or when it is a tokenizer, cheap pre-filter before a real validator, or documented best-effort tripwire.
State what an approximation can miss or reject; if there is no reliable representation for a required guarantee, choose a stronger boundary rather than claiming the tripwire proves it.

#### Replace brittle assertions

| Instead of pinning | Observe or enforce |
| --- | --- |
| Absolute workspace paths | Resolve the root dynamically; keep exact repo-relative paths only where the contract requires them. |
| Volatile model or version IDs | Test wiring with an injected value and validate active config against its authoritative registry; pin an exact ID only for an approved deployment requirement. |
| Exact stdout, prose snapshots, or timestamps | Assert typed errors, exit codes, parsed fields, or time relationships; keep exact text only when the text itself is promised. |
| Private internals or incidental mock call counts | Use the public interface and observable state or effects; assert a count only when the count is the behavior promised. |
| Fixed sleeps and shared mutable fixtures | Wait on observable readiness with progress-based `fm_test_wait_until` (`tests/lib.sh`), never a fixed wall-clock deadline (`bin/fm-test-fixed-waits.py` refuses one in tests); isolate temporary state per case and exercise idempotency where relevant. |

**Code example:** For a Python source policy against `subprocess` with `shell=True`, prefer a semantic rule such as Ruff S602 or a Semgrep rule fitted to that policy.
A custom check must resolve imports, aliases, and shadowing for the claimed scope, cover non-constant and unresolved shell arguments according to policy, and refuse unparseable source if it is a blocking check.
A single-file analysis cannot prove runtime containment.

**Config example:** Test the adapter with an injected model `test-model-id` and assert the emitted request's `model` equals that fixture value.
Separately, assert that the real configured model is allowed by the authoritative registry for the selected provider, not a list generated from the active config or by the adapter under test.

#### Preflight before committing

- **Pair cases:** Show that at least one contract-preserving change passes and a real violation fails for the intended reason.
  For a semantic Python check, an unrelated callee with `shell=True` should pass, while a multiline call through a `subprocess` import alias with `shell=True` should fail.
  Include a non-constant flag case when the policy requires a provably false flag.
- **Observe the boundary:** Assert the promised effect through the real public entry point or installed hook runner and downstream consumer where applicable; a handler call or its log alone proves neither wiring nor protection.
- **Exercise failure paths:** Drive malformed input, missing policy data, and timeouts through the real runner where applicable.
  A blocking guard fails closed if it cannot establish permission; an advisory hook may proceed only as an explicit, observable choice.
- **Bound cost:** Scope the matcher, set deadlines, cap retries and output, and check that execution and late effects stay within the declared bounds.
- **Check diagnostics:** Require a stable reason code and actionable context, with file and line when attributable, and no secret payloads.

In the same record, account for every applicable preflight item and every case required by the owning proof procedure, reusing its evidence format where one exists.
For each case, identify the contract and record **Case | Expected | Observed | Evidence | Verdict**, with a reproducible command or a link to the run that shows the observation on the current change.
Use `pass` when the observation matches the expected result, `fail` when it contradicts it, and `unverified` when evidence is missing.
Record `not applicable` with a reason when a preflight item genuinely cannot affect the contract.
**Exit:** Preflight is complete only when every required case passes and every omitted item has a reason it does not apply.

### Harness-dependent checks

This section is the single owner of the rule and of how to satisfy it.

A check is harness-dependent when its verdict comes from something the vendor emits: a process name, rendered output, a spinner or keybind glyph, a banner, or a key the harness binds.
Anything in that class must be proven end to end against the real harness, because a stub or fake agent can only confirm the assumption already written into the stub.
That proof is authorized to spend tokens; the cost is small against a check that silently stops working.

Build the check on the most structural signal that answers the question, and prefer a kernel or protocol fact over anything a release note could change.
When a rendered surface is genuinely the only source, read more than one independent signal and let any of them carry a positive verdict, so no single vendor string is load-bearing.
Where a surface signal is unavoidable, back it with a guard that fails loudly naming the harness and version rather than degrading quietly.

Every such check needs two tests, because they fail for different reasons:

- A portable regression in `tests/` that pins the logic with real processes and no harness, so CI enforces the classifier everywhere it runs tmux.
  Drive the signals apart deliberately and assert the verdict survives losing one; assert the divergence itself so the case cannot go quietly vacuous.
  Confirm which signal a given construction actually blinds on each supported platform rather than assuming, because the same trick can break different sources on macOS and Linux.
- A live guard in the `live-harness-optin` family (`bin/fm-test-run.sh`) that exercises every INSTALLED harness for real and fails naming the harness and version.
  Report an absent harness explicitly rather than passing silently over it, and refuse a pass that checked nothing.
  Open it with `fm_live_gate` from `tests/lib.sh`, which is the single owner of that decision: a guard that spends no model tokens runs by default wherever its tools are installed, a guard that submits prompts stays opt-in, and its own variable or `FM_LIVE` forces it on (an absent tool then fails rather than skips) or off.
  The portable serial CI lane has no credentials and installs the public Pi package, so token-free guards exercise the available Pi surfaces while unavailable tools capability-skip; run a prompt-submitting guard after every harness upgrade and before trusting refreshed per-harness evidence.

Record the dated per-harness result in `docs/verification/runtime-backends.md`, and point at the live guard as the command that refreshes it, rather than leaving a version-scoped observation to rot into a false claim.

## Documentation change review

For every changed maintained prose surface, identify its inventory audience, authoritative owner, current-behavior relevance, destination for supporting evidence, and any unique safety fact that removal could lose.
Move or delete evidence only after the current owner and regression pointer are verified.
After all documentation, review-fix, and lint-fix commits, review the complete branch diff again against those criteria rather than reviewing only the latest commit.
Run `bin/fm-doc-audience-check.sh`; it enforces classification, README setup routing, local link targets, and owner pointers without keyword-linting legitimate evidence prose.

## Repo style rules

- Put one full sentence per line in tracked Markdown.
- Never wrap multiple sentences onto one physical line.
- Plain dash `-`, never an em dash.
- Never add an agent name as a commit co-author.
- `bin/*.sh` and `bin/backends/*.sh` must pass `shellcheck`.
- Run Firstmate production-library tests and commands that source `bin/` scripts under `bash` explicitly, never through the tool shell's default interpreter.
- Before pushing, run `bin/fm-prepush-check.sh` (which runs fast static guards and `bin/fm-lint.sh --changed-base`) plus only the touched test scripts via `bin/fm-test-run.sh`.
  `bin/fm-lint.sh` owns lint selection, analysis, and pinned versions, and CI remains the full canonical authority.
  Use these entry points rather than ad hoc full-tree ShellCheck commands or broad local test sweeps.
- When a task names a specific tool, implement the work with that tool, or explicitly flag the substitution and its new dependency footprint for review before shipping.
- Colocate tests with the existing pattern in `tests/`, name them `<subject>.test.sh`, and extend an existing script rather than inventing a new runner.
- Tests must exercise behavior through an executable or public interface and must never assert implementation-source bytes, including through parsers, regexes, snapshots, or indirect wrappers.
- A maintainer-verification record under `docs/verification/` records active empirical facts, not assumptions or task chronology.
- Include the date, version, exact commands run, and exact output needed to support the current guarantee.
- Keep incident chronology and delivery evidence in private task reports or PR evidence unless a concise rationale is required to maintain a current safety boundary.
