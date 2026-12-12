---
name: captain-hold-lifecycle
description: >-
  Agent-only policy for completing investigations, scout outcomes, and visual reviews without losing unresolved captain calls, for filing, holding, updating, archiving, or handing off backlog items and task notes, and for closing what the captain owns with his actual words.
  Load before treating an investigation, scout report, structured review, or Lavish review as complete, when a scout reports completion, presents a visual artifact, or is being promoted to implementation, before filing, holding, updating, archiving, or handing off backlog items or task notes, on escalated open-work receipts whose output names no captain hold, before ending a visual review that exposed a captain decision, when recording or routing the captain's answer, and on any RECORD DIVERGENCE line the wake drain prints.
user-invocable: false
metadata:
  internal: true
---

# Captain-hold lifecycle

A decision is not a separate thing: it is simply a task waiting on the captain.
The one primitive is an ordinary backlog task held for the captain through `bin/fm-captain-hold.sh hold`; its identity is the task id, and that wrapper owns the deterministic mechanics this policy relies on.
The agent performs the semantic inventory because scripts must not infer captain calls from report prose, visual-review artifacts, terminal output, or chat.

## Policy

Every unresolved question that belongs to the captain and is discovered while producing, reading, presenting, or ending an investigation or visual review must be carried by a captain-held task in the authoritative backlog of the home that owns the originating work before that work or review may be treated as complete.
For a Lavish board-backed handoff, pass the reply through `bin/fm-procevent-lavish.sh arm --agent-reply-file` before appending the status; the adapter owns version-specific acceptance ordering.
Prefer holding the work item the question gates over minting a new row; create a new task only when no work item exists to hold.
The originating investigation or review is never its own inventory entry, so hold a separate task for the call and pass `--origin <origin-id>` so `complete` can check it.
Put the question and its options in the hold reason, labeled as the [Slack decision plane](../../../docs/configuration.md#slack-decision-plane-env) four-part card contract specifies, and keep one held task per genuine gate: a multi-question review is one held task pointing at its report, not a row per question. Represent that task with exactly one board card that consolidates its questions and options; never fan one task id into duplicate same-key cards.
Register or re-hold through `bin/fm-captain-hold.sh hold`, which is idempotent per task id.
After inventorying the whole report and review surface, run `bin/fm-captain-hold.sh complete` with every captain-held task id, or with `--none` only when the reviewed surface leaves nothing waiting on the captain.
A completed investigation and an ended visual review use this same owner and completion command; a visual tool, including Lavish, never owns a parallel completion policy.
Run the command in the originating work's authoritative `FM_HOME`; secondmate-owned work registers in that secondmate home's backlog, and a question already held anywhere is never re-registered as a second row.
Do not close a captain-held task merely because the originating investigation completed, its report was archived, its visual review ended, or its task was torn down.
Holding the work item the question gates is safe for exactly that reason: cleanup keeps such a row open with the finished work's deliverable recorded and returns it to the queue, so it still reads as the captain's own call.
Only `answer` with the captain's words, an evidence-backed `reconcile close`, or a `withdraw` on a recorded captain ruling may resolve it.

A new hold is only for a real authority boundary that needs the captain's own words, with a concrete action the fleet would take if the answer were no; otherwise Main decides and proceeds without a captain wait.
`bin/fm-captain-hold.sh --help` owns the required boundary and if-no fields and the allowed boundary names.
A boundary name is an assertion by the filing agent, not proof that the boundary applies.
When the card carries a `Recommendation:`, also pass `--recommendation <exact-answer-text>`; the tool accepts a hold without it, but every filer whose card recommends an option is expected to supply it.
Its value is the exact answer value that choosing the recommended option sends: the typed words for a typed answer, or for a keyed or Slack answer the option's answer value, never its number and never its display label, and never a paraphrase or the card's reasons.
On a Slack card the answer value is the text in parentheses after the label, so `1. Approve the charge (approve)` gives `approve`: a tap or a typed `1` is converted to `approve` before intake.
An answer equal to that value after trimming surrounding whitespace records the wait as a delay mistake; a value that does not match what the captain sends records nothing.
For example: `bin/fm-captain-hold.sh hold T42 --reason $'Decision sought: approve the one-time API charge?\nRecommendation: approve, the batch cannot finish without it' --boundary spend --if-no 'skip the paid step and finish the batch without it' --recommendation approve`; its card option `1. Approve the charge (approve)` sends `approve`, so the value is `approve`, not `1` and not `Approve the charge`.
A secondmate home must also say whose words it needs with `--owner captain`.
A call the main firstmate owns is never held: the home routes it to Main as a `needs-decision` status line and keeps working where it can, and Main's answer lets the work continue.
A captain-owned hold is released only by the captain's own words, an evidence-backed `reconcile close`, or a `withdraw` on a recorded captain ruling that names it.

Never close a genuinely unanswered captain call: `bin/fm-captain-hold.sh answer` writes his exact words into the task and closes a question-shaped call, while `--release` frees a captain-gated work item to proceed.
When verified evidence establishes that all answers were already recorded elsewhere or the premise is moot, use the evidence-only reconciliation path rather than inventing new captain words.
A merge approval uses that existing release path because approval permits the merge to proceed; cleanup closes the work only after it lands and records what shipped.
Closing a held row at merge approval instead records completion before landing, so the backlog claims completion before the work actually ships.
When the answer changes what a task must build, follow `crew-brief-authoring`'s mid-task ask rule to preserve the captain's words in the brief and steer the worker.
An unresolved hold, including one filed before boundary fields existed, may be re-held without new boundary fields and retains any fields it already carries.
When the captain says "later", that is an answer too: re-hold with `bin/fm-captain-hold.sh hold <id> --reason "<reason>" --until <date>` (adding `--owner captain` in a secondmate home) so the item leaves the live Captain's Call and resurfaces on its date, instead of leaving a live-looking card or fabricating a closure.
"A keyed answer resolves its matching captain-held task" is one capability with one owner, `bin/fm-captain-hold.sh answers`, and every channel that carries a captain answer feeds it the same task id and answer; a channel never maps keys to tasks, records a decision, or resolves anything itself.
Chat already feeds it through `bin/fm-send.sh --resolve-key`, and a captured-answer source feeds it once bound with `bin/fm-captain-hold.sh bind <source-id>`; bind before arming the source, and key each structured question by the held task's id.
An unbound source and a key that names no captain-held task both simply feed nothing: the answer is still captured and firstmate is still woken, and closing falls back to the direct command above.
One answer value is reserved and closes nothing: `reconcile` means "go re-check reality", never "the captain answered", so the shared intake refuses it from every channel and creates nothing.
A bound captured source uses a separate seam: its adapter omits reconcile from keyed answers and emits the selected task id through `reconciles`, the generic runner feeds that into `reconcile-requests`, and the intake verifies the source binding and the local captain-held task before filing the durable board request.
A remote-secondmate card whose task is absent from the main backlog therefore remains announced but cannot create a main-home request; owner-aware request and mutation routing to the authoritative secondmate home is a separate follow-up.
That board-created request is yours to work off in the turn that receives it: `bin/fm-captain-hold.sh reconcile close <id> --evidence-file <path>` records the EVIDENCE and closes a moot call, while `reconcile note <id> --note-file <path>` annotates a genuinely active call and leaves it held.
Without a board request, `reconcile close` requires the explicit operator-verified outcome supported by its `--help`; a still-active note continues to require the request.
Before using that standalone close, verify every question against the recorded answer source or the facts making it moot, and supply that evidence file with an explicit attestation that no unanswered captain choice remains.
The command records this as evidence, not as a fresh captain answer, and refuses to complete unfinished worker-owned work.
A status-owned operational key with no captain-held task behind it uses the same owner's evidence-backed `reconcile close-key` path in its authoritative home, not a fabricated answer or a send to an idle worker.
That path cannot close a captain-hold parent key, a library-owned key, or a key backed by an open local captain-held task; reconcile the owning task or use the library instead.
A normal captain answer also retires any pending request because the call is settled, including close, release, and idempotent replay paths.
A retirement failure makes the command fail without reversing the already-durable answer, close, or note, and `reconcile list` keeps the surviving request visible for retry.
`reconcile list` names every request still outstanding.
Never use `answer` for an evidence-only moot call: `answer` records what the captain said, while `reconcile close` records verified evidence.
A captain-held task closed outside this owner leaves no durable answer, so the completion gate keeps failing until `answer` records the decision the captain actually gave.
Resolved findings, recommendations that need no captain choice, and prose that merely sounds decision-like do not create held tasks.
Bearings reads the resulting structured state and must never compensate by scraping historical reports, visual-review artifacts, terminal output, chat, or other prose.

A captain call can be written down twice - as the keyed status decision the fold reads, and as the backlog task held for the captain - and those two records can disagree without either surface saying so.
`bin/fm-captain-hold.sh diverged` reports that contradiction and the wake drain prints it as `RECORD DIVERGENCE`; it closes nothing, because a captain call closed wrongly leaves review entirely, which is worse than the noise.
Read such a line as "these two records disagree", never as "the captain ruled and someone forgot to file it": a call can dissolve because its premise was false, or turn out to have been a question of fact rather than the captain's to answer.
Reconcile it with what actually happened - `answer` when the captain's own words exist to record, `withdraw` when a recorded captain ruling made it moot, and a fresh `needs-decision` line re-opening the status decision when that resolution was not the captain's word.
`withdraw` needs a ruling whose own records (title, hold reason, or recorded answer) name the withdrawn task; it records the ruling and why as a non-captain resolution, never as the captain's words, and leaves unfinished work open while it closes a question-shaped row or finished work that teardown retained.
A call's delivery to a mate's parent channel is true of a genuine captain call too, so delivery never frees a hold.
A hold filed before owners were recorded has no owner on record and stays the captain's: only his recorded words or a recorded captain ruling release it.
The absence of a routed work item is not a divergence and the guard never requires one: when the decision IS the deliverable there is nothing to route.

## Operating sequence

1. Read the complete investigation result and complete the visual review before declaring either complete.
2. Inventory only genuine unresolved choices that require the captain, and find the task each one gates.
3. Hold that task - or create one captain-held task for the review's open questions - with a concise reason carrying the question and options.
4. Run `complete` with the full captain-held inventory for that review pass.
5. Relay the choices to the captain as decisions from Bearings' Captain's Call section under `AGENTS.md` section 9; do not use the word hold in captain chat.
6. Record new captain words through `answer` (or a channel that feeds `answers`), settle verified recorded-answer or moot calls through the evidence-backed reconciliation policy above, record a still-active board reconciliation through `reconcile note`, use `--until` when the captain defers it, or confirm a channel already closed it.
7. Confirm Bearings reflects the outcome: answered or reconciled-moot calls leave Captain's Call, released work resumes, active reconciliations remain held, and deferred calls sit in Charted Next with their date.

`bin/fm-captain-hold.sh --help` owns command syntax, close modes, legacy-identity compatibility, completion attestation, retry behavior, and close ordering.
`docs/captain-hold-lifecycle.md` records the mechanism and regression evidence without restating this policy.

## Scout outcome and promotion

A completed scout must leave a self-contained report before its scratch worktree can be discarded; read and relay its findings, record the report as the Done artifact, and re-evaluate the queue.
A report may recommend implementation but does not authorize it, and teardown enforces this skill's completion gate before discarding the scratch worktree.
When a scout's deliverable is a visual artifact the captain will iterate on, keep it alive and follow the crew-hosted Lavish board contract in `docs/configuration.md` rather than arming or polling the board from firstmate.
When implementation is separately authorized, promote the existing scout through `bin/fm-promote.sh` rather than creating a duplicate task.
The promoted worker must inventory scratch state, return to a clean copy of the task's base (its recorded base branch, else the default branch), carry over only intended fix changes, create the ship branch, and follow the project's selected delivery path while leaving scratch commits and debug edits behind and turning a reproduced bug into the regression test.

## Backlog ownership and maintenance

The configured `tasks-axi` backend is the durable queue (tracked default `data/backlog.md`), and `.tasks.toml`, `docs/configuration.md`, and `tasks-axi --help` own its schema, compatibility, retention, and routine CRUD syntax.
Always invoke compatible `tasks-axi` through `bin/fm-tasks-axi.sh` so the call reaches this home's backlog from any directory, and keep only the configured recent Done entries.
It tracks work items only, never agents; persistent secondmates never appear as backlog items, and work routed to a secondmate is recorded in that secondmate home's own backlog (`secondmate-provisioning` and `bin/fm-backlog-handoff.sh` own cross-home handoff safety).
When a main-side thread such as a pending captain decision or relay reminder needs durable tracking, file it as its own work item and hold it through `bin/fm-captain-hold.sh hold`.
An escalated open-work receipt marked `standing: no` because no captain-held task was named has no proof it reached the captain: its unchanged row stays in the periodic waiting list as `escalated, no proof it reached the captain`, never as waiting on the captain; name the actual captain-held task with `--hold TASK_ID`.
Keep free-form task notes free of temporary paths, moving versions, ephemeral identifiers, and copied state that will rot; inspect the current note before replacing its considered body, archive the superseded body when recoverability matters rather than appending by default, preserve durable identifiers and completion artifact links, and route reusable knowledge through `AGENTS.md` section 6.
When the automatic transition gate applies, `bin/fm-spawn.sh` and `bin/fm-teardown.sh` own dispatch and completion transitions and refuse rather than report success without them (`docs/configuration.md` owns gate applicability and the manual-backend exception).
Work that lands under another task's pull request or a merge train still closes its item when the PR body's one `<!-- firstmate-backlog-closes:begin -->` ... `<!-- firstmate-backlog-closes:end -->` block (beginning on the body's first non-empty line, marker text nowhere else) names `Closes-backlog-item: <item-id>` or `Train-member: <pull request URL>`, and `bin/fm-pr-merge.sh` confirms and records the merge (`bin/fm-pr-closes-lib.sh` owns the syntax and `bin/fm-pr-close-items.sh` owns unclosed reasons).
Completing an item through `bin/fm-tasks-axi.sh`, teardown, or a captain-hold close also clears it from every other item's blocked-by list (`docs/configuration.md` owns the routes).
