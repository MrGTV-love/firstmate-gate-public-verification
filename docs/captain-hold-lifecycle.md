# Captain-hold lifecycle mechanism

This document explains how a captain call is held, answered, reconciled, shown, and verified.
It is for maintainers changing `bin/fm-captain-hold.sh` or any surface that reads or closes a captain hold.

The normative policy is owned by `.agents/skills/captain-hold-lifecycle/SKILL.md` and is not restated here.
This document records the deterministic mechanism, structured surfaces, compatibility contract, and privacy-safe regression evidence.

## Find a topic

| Question | Section |
| --- | --- |
| What is a captain call, and which subcommand does what? | [Mechanism](#mechanism) |
| Why does cleanup of finished work leave a captain call open? | [Cleanup never closes a captain call](#cleanup-never-closes-a-captain-call) |
| How does a keyed answer from chat or a board reach the call? | [Answer-time resolution](#answer-time-resolution) |
| How is a call closed when it stopped being a question? | [Reconcile](#reconcile-re-check-reality-never-a-blind-close) |
| Who owns a call, and how is a call a captain ruling made moot released? | [Decision owner and honest release](#decision-owner-and-honest-release) |
| Why did a decision card disappear from the board? | [Card hygiene](#card-hygiene-a-landed-subject-is-not-a-live-call) |
| Where does a hold appear in snapshots and Bearings? | [Structured read surfaces](#structured-read-surfaces) |
| What does a `RECORD DIVERGENCE` section mean? | [Record divergence](#record-divergence) |
| How do rows from older installs still work? | [Compatibility with pre-collapse installs](#compatibility-with-pre-collapse-installs) |
| Which tests prove this, and how is the record refreshed? | [Verification record](#verification-record) |

## Mechanism

A decision is not a separate thing in this system.
It is an ordinary backlog task held for the captain, and the task id is the identity every surface and channel uses.
`bin/fm-captain-hold.sh` is the only lifecycle command layered on that primitive.
The command addresses the active home's configured data directory.
As a result, the existing backlog remains the only durable work database, and a secondmate-owned captain call stays in the secondmate home.
It never reads report bodies, review artifacts, terminal output, or chat.

### Subcommands at a glance

| Subcommand | What it does | Details |
| --- | --- | --- |
| `hold` | Creates or reuses a task and holds it for the captain. | [Creating a hold](#creating-a-hold-hold) |
| `answer` | Records the captain's exact words and resolves the call. | [Answering a call](#answering-a-call-answer) |
| `withdraw` | Releases a captain-kind hold that a recorded captain ruling made moot, without writing captain words. | [Decision owner and honest release](#decision-owner-and-honest-release) |
| `complete` | Records the reviewed captain-held task ids in the originating task's metadata. | [Recording a reviewed inventory](#recording-a-reviewed-inventory-complete) |
| `verify` | Read-only check that scout teardown runs before removing source state. | [Checking before scout teardown](#checking-before-scout-teardown-verify) |
| `open` | Read-only check of whether a row is still an open captain call. | [Cleanup never closes a captain call](#cleanup-never-closes-a-captain-call) |
| `freeze` | Declares the one project an open hold freezes. | [A hold can freeze a project](#a-hold-can-freeze-a-project) |
| `frozen` | Read-only check of whether an open hold in this home or a local home above it freezes a task's project. | [A hold can freeze a project](#a-hold-can-freeze-a-project) |
| `answers` | Channel-agnostic entry point for keyed answers. | [Answer-time resolution](#answer-time-resolution) |
| `bind`, `unbind`, `binding` | Record that a captured-answer source feeds the keyed-answer intake. | [Source bindings](#source-bindings) |
| `reconcile-requests` | Internal intake that records a reconcile request from a board selection. | [Reconcile](#reconcile-re-check-reality-never-a-blind-close) |
| `reconcile close`, `reconcile note`, `reconcile list` | Resolve verified calls, or retire/list pending board requests. | [Verifying and retiring a request](#verifying-and-retiring-a-request) |
| `reconcile close-key` | Record evidence and close a status-owned operational key without sending an answer. | [Operator-verified closure](#operator-verified-closure-without-a-board-request) |
| `diverged` | Read-only report of a call whose two records disagree. | [Record divergence](#record-divergence) |

### Creating a hold (`hold`)

The `hold` subcommand is the mandatory captain-hold creation path.
It works in this order:

1. It validates the new-hold boundary and if-no action before changing an existing task or creating one when nothing exists to hold; unresolved re-holds retain their recorded fields without requiring new ones.
2. It records the task's UTC hold-set timestamp as the leading line of the task body, with the supplied boundary and JSON-string-valued if-no action in the header.
3. When `--origin` is supplied, it records the origin on the task, replacing any previous association.
4. It invokes the underlying tasks-axi hold operation.
5. It verifies the hold and timestamp.

Publishing the stamp first ensures a snapshot cannot observe a newly captain-held task without the timestamp that defines its age.
The exact recommendation is a separate JSON-string-valued header field, not a guess from the four-part card's human-readable recommendation and reasons.
The tool accepts a hold without `--recommendation`, but every filer whose card carries a `Recommendation:` is expected to supply it.
Its value is the exact answer value that choosing the recommended option sends: the typed words for a typed answer, or for a keyed or Slack answer the option's answer value, never its number and never its display label.
On a Slack card the answer value is the text in parentheses after the label, so `1. Approve the charge (approve)` gives `approve`: a tap or a typed `1` is converted to `approve` before intake.
An answer equal to that value after trimming surrounding whitespace records the wait as one delay row.
The script's `--help` owns the filing fields and delay-log contract.

Repeat and edge cases:

- Retries of an active hold preserve its hold-set timestamp.
- Re-holding released work starts a new timestamped lifecycle.
- A closed task is refused rather than reopened.
- `--until` stores the captain's own deferral date through tasks-axi's date gate.
- Before the backend hold runs, `--origin` records the origin the call is held for on its own `Captain hold origin:` body line, which `complete` and `verify` check using backend identities rather than alias spellings.
  If that write fails, the backend hold is not attempted.
- The reason may contain parentheses, semicolons, quotes, and line breaks.
  [`bin/fm-hold-reason-lib.sh`](../bin/fm-hold-reason-lib.sh) owns the storage encoding and compatibility rules; [`bin/fm-tasks-axi.sh --help`](../bin/fm-tasks-axi.sh) owns the public read commands and output contract.

### Answering a call (`answer`)

The `answer` subcommand records the captain's exact words and resolves the call in the same act.

| Form | Effect |
| --- | --- |
| `answer` | Closes a question-shaped call. |
| `answer --release` | Frees a captain-gated work item to proceed without completing it. |

It requires a non-empty captain decision file of at most 8192 bytes.
A release is attended-only: while the away-posture record exists, `answer --release` and an automatic answer that would release a live work item are refused before anything is written, and the keyed-answer intake refuses a `release` line the same way, because only the captain in an attended session releases a captain hold.
A quiet record is a present captain and does not refuse, and a closing answer is not gated by posture.
[`tests/fm-captain-hold-release-attended.test.sh`](../tests/fm-captain-hold-release-attended.test.sh) pins the away and daemon-flag refusals, the recheck under the away-record lock, and the attended and quiet releases.
It then works in this order:

1. It durably writes a resolution block carrying the decision digest, a `Resolution mode:`, the UTC `Resolved at:` time, and, for a captain answer, an `Answered by:` value the script derives from the recorded source (`bin/fm-answered-by-lib.sh` owns the values, and [the fleet ledger](fleet-ledger.md) lists them).
2. It retains the leading hold-set stamp until the selected `tasks-axi done` or `tasks-axi unhold` transition succeeds.
3. It then restores the successful record's resolution-first body ordering.
   The previous body remains preserved below the block and archived through tasks-axi `--archive-body`.
4. It appends any delay record planned in that resolution header to the owning home's error log before publishing resolution; an exact answer replay can finish an interrupted append without creating a second record.

If the close is interrupted, the still-held task therefore keeps its original age basis.
A matching retry also completes any resolution-first normalization left unfinished after the close itself succeeded.

### Answer retries and tasks closed elsewhere

[`bin/fm-captain-hold.sh --help`](../bin/fm-captain-hold.sh) owns direct-answer retry compatibility; [answer-time resolution](#answer-time-resolution) explains automatic recovery.

On a task closed outside the script, `answer` records the missing block only when the captain-hold annotations tasks-axi preserves through a close prove the captain owned it.
It also verifies the task stays closed.

A hold whose `--until` date has passed keeps those annotations while tasks-axi reports it no longer held.
An expired deferral therefore remains answerable.

### Recording a reviewed inventory (`complete`)

While originating task metadata is live, the `complete` subcommand unions the reviewed captain-held task ids, called the reviewed inventory, into `decision_keys=` and records `decisions_reviewed=1` without disturbing an existing managed PR poll's identity footer.
A post-teardown visual review can complete against the surviving report and durable tasks without recreating volatile task metadata.

The authorized supervising firstmate owns this metadata attestation in the originating home's authoritative `FM_HOME`.
A confined scout or worker inventories its complete report and visual surface, records each genuine unresolved captain choice and its options (or explicitly none), and sends the report path and inventory through the existing status/inbox handoff.
For a scout report with no open choice or blocker keys, `done:` is report-ready for owner review, not task-completion certification.
A ship retains its selected delivery contract rather than adopting the scout's report-ready definition.
While any key remains open, a ship or scout sends its ready-work/report pointer and inventory through that keyed `needs-decision` or `blocked` status and stops without `done:` or `failed:`: the existing ship/scout terminal-status fold retires open keys, so a terminal notification would lose that handoff.
Only the actual owner resolution or verified durable hold/transfer permits the gated phase to proceed; the selected delivery and normal completion gates are unchanged.
The persistent secondmate channel is different: a later `done:` or `failed:` there may describe other work and never retires an escalation key, so the ship/scout rule against terminal status does not apply.
Only an exact-key `resolved` line or a verified captain-held transfer closes its escalation.
The worker does not run captain-hold mutation commands or obtain permission to write protected metadata.
The supervising firstmate reads the full surface, registers genuine calls through `hold`, reconciles operational keys through their existing owner, then runs the normal `complete <origin> <task-id>...` or `complete <origin> --none` command.
An executor/permission failure is not a captain choice: retain its evidence and resolve that operational key through the existing owner path before retrying the gate; never fabricate a captain answer or bypass the inventory check.
A secondmate acting as supervisor in its own authoritative home uses the same normal gate there.
No metadata permission, completion guard or native-helper admission changes for this handoff.

`complete` accepts `--none` as an explicit semantic inventory result.
`--none` is refused while the origin still has a lifecycle-open keyed status decision.
Before recording completion, `complete` verifies every listed task against tasks-axi.
On the markdown backend, a closed call that backlog retention moved to the done archive named by the home's `.tasks.toml` (beside the backlog when it names none) still resolves, but only when the newest resolution record in its archived body is the captain's recorded answer: the full record the answer path writes, with a non-empty `Captain decision:` text, which may follow blank lines.
A record written by the removed pre-collapse decision command counts too when it carries its full genuine shape: the decision digest, a non-empty `Routed identities:` line, an optional `Resolution mode:` of answered, repaired, routed, or declined (the oldest records have none), and a non-empty `Captain decision:` text.
A call closed only by `reconcile close` evidence, or a body that merely quotes the record markers, is refused, and the operator resolves that case by hand.
When the home's `.tasks.toml` names no archive but `~/.tasks-axi/config.toml` does, that path is not read and the gate refuses rather than falling back to the default archive file.
The archive setting is parsed by python3's `tomllib`, and the gate accepts only the plain `[markdown]` or `[ markdown ]` header with a plain quoted `archive` value.
A file that does not parse, a value that is not one non-empty string, an escape, a triple quote, an inline table, a quoted table name, or a dotted key (which tasks-axi does not read) is refused the same way.
A missing python3 or `tomllib` (3.11 or newer) is refused with its own reason.
`complete` prints `[answered and archived: <ids>]` for the keys that passed only through the archive.
[`bin/fm-captain-hold.sh --help`](../bin/fm-captain-hold.sh) owns the archive lookup and its limits.
The origin is never its own inventory entry, so a hold that failed cannot be vouched for by the origin row.
For a historical inventory that names its own origin, hold a separate captain task with `--origin`, replace only the invalid entry in the final `decision_keys=` line of the origin metadata with that task id while preserving all other entries, and re-run `complete`.
An entry whose recorded origin differs from the one being completed is refused.
An entry with no recorded origin, such as a hold made before origins were recorded or without `--origin`, is accepted on the durability check alone and named in the output.

With a non-empty inventory, `complete` appends a `captain-held [key=<key>]` transfer event for every still-open keyed status decision.
The event names the reviewed inventory.
`bin/fm-classify-lib.sh` recognizes it as closing the live status copy without claiming that the captain has answered it.

### Checking before scout teardown (`verify`)

Scout teardown calls the read-only `verify` subcommand after checking for the report and before removing any source state.
`verify` checks three things:

- The recorded attestation exists.
- Every recorded inventory entry still passes the [completion inventory checks](#recording-a-reviewed-inventory-complete).
- No keyed status decision opened after the last `complete`.

A keyed status decision opened after the last `complete` makes `verify` fail, and re-running `complete` is the repair.
The `--force` path remains the explicit captain-approved discard escape hatch.

## Cleanup never closes a captain call

The policy prefers holding the very work item a question gates.
So the backlog row a finished task's cleanup is about to close is routinely the captain's own call.

An ordinary `bin/fm-teardown.sh` invocation therefore asks the read-only `open` subcommand before its automatic backlog close:
The finished-session sweep's stricter admission is owned by [`bin/fm-idle-session-reap.sh`](../bin/fm-idle-session-reap.sh)'s header, not this retention path.

| `open` exit | Meaning | What ordinary teardown does |
| --- | --- | --- |
| 0 | The row is still an open captain call (not Done, `hold_kind: captain`). | Retains the row, as described below. |
| 1 | The row is not an open captain call. | Proceeds with its automatic close. |
| 2 | The answer could not be established. | Treats it as a refusal before any destructive step, never as permission to close. |

### Retaining the row on exit 0

On 0 only the close changes.
After cleanup, and still under the task's own lock, teardown does three things:

- It records one `Deliverable of the finished work: ...` line at the end of the task body.
  A later explicit reopen or new dispatch retires the line; [`configuration.md`](configuration.md#completion-and-discard) owns that rule.
- It copies a supported pull request or canonical `data/<id>/report.md` into the row's structured artifact fields.
  A Gerrit change URL is not a pull request tasks-axi accepts, so it appears only in the deliverable line.
- It runs `tasks-axi reopen`.

The row returns to Queued with its hold intact.
It remains on the appropriate Captain's Call or Charted Next decision surface instead of reading as work still under way.

### Interrupted cleanup

The interrupted close/retention marker's publication and replay safety gates are owned by [`bin/fm-backlog-transition-lib.sh`](../bin/fm-backlog-transition-lib.sh)'s CRASH RECOVERY header.

If a direct answer closes the row before replay, `answer` validates that record and copies any supported retained pull request or report into the row before closing it.
A retained Gerrit change URL is instead recorded as a `Gerrit change <url>` note on that close.
Replay then retires the record.

### Known retained-delivery gaps

Two retained-delivery gaps remain bounded by tasks-axi 0.2.6.
They are recorded for separate upstream work rather than representing defects introduced by this branch.

- A retained local-only delivery cannot reach the row.
  `--note` exists on `tasks-axi done` but not on `tasks-axi update`, while the durable pending-close record carrying that note is retired when retention completes.
- A relocated retained report cannot reach the row, because tasks-axi accepts only `data/<id>/report.md`.
  `done` reports `Task report link must be a data/<id>/report.md path`, and `update` reports `--report must be a data/<id>/report.md path`.

When an interrupted retention leaves such a relocated report in the validated pending-close record, `answer`, or cleanup replay converting retention to completion after a release, skips only that known-unsupported row artifact and closes normally.
The delivery then remains absent from Recently Landed instead of wedging the captain's answer.

A pending-close record that fails validation outright is a different case, and it still refuses the answer.
The refusal names the record and the validation reason, so the captain can repair it rather than facing a bare failure.

### What `--force` does not lift

`--force` does not lift the deferral, because it authorizes discarding unlanded work, never the captain's question.
Only `answer` with the captain's words or evidence-backed `reconcile close` resolves the call, by either closing the question or releasing the gated work.
`bin/fm-backlog-transition-lib.sh` owns the transition and its record, and `bin/fm-captain-hold.sh --help` owns the predicate's contract.

## A hold can freeze a project

A captain who stops a whole project, not one task, files one hold that declares the project, so no automatic cleanup touches that project's finished work until the captain answers.
The scope is declared, never inferred: it is a `Captain hold freezes project: <project>` line in the hold's header block, the lines under the hold-set stamp up to the first blank line.
The hold's repo and the task-name prefix are never read.

Declare it on a hold that is already open:

```bash
bin/fm-captain-hold.sh freeze <hold-task-id> --project <project>
```

A second `freeze` replaces the project.
Rewriting the hold's origin keeps the line.
An open hold is any captain-kind row that is not done, as `open` reads it.
A freeze therefore outlives the hold's `--until` revisit date: a revisit date is not a release, `freeze` accepts that still-open call, and re-holding it keeps the line.
The lapse of `--until` for ordinary holds is unchanged.
A resolution record (`answer`, `withdraw`, or `reconcile close`) moves the old header under it, so re-holding released work starts a new lifecycle with no freeze.

The read-only `frozen <task-id>` subcommand is the one owner of the question "is this task frozen by an open captain hold".
It compares the project named by the task's `project=` metadata with the declaration on every open captain hold in this home's own backlog and, in a local secondmate home, in the backlog of every local home above it.

| `frozen` exit | Meaning | What the idle reaper does |
| --- | --- | --- |
| 0 | An open captain hold declares the task's project; the hold's id is printed. | Parks the task with that reason and never offers it to teardown. |
| 1 | No open hold declares it, or the task records no project. | Applies its other gates unchanged. |
| 2 | The answer could not be established. | Parks the task, never reaps it. |

[`bin/fm-idle-reap-lib.sh`](../bin/fm-idle-reap-lib.sh) asks `frozen` as the last gate before a reap verdict, for a finished task and for a task whose interrupted teardown left a return-pending record, so a task that another gate already keeps from teardown pays no backlog read.
The scan, the locked teardown admission, and the merge-prune check share that classifier, so all three refuse a frozen task.
A parked row carries the reason in the scan output and in `state/idle-sessions.report`.
No refusal memo is written, because a memo would outlive the release; the first sweep after the answer finds the task eligible again.
Only the automatic paths honor a freeze; a teardown the captain or firstmate runs by hand is unchanged.

A local secondmate home also reads, read-only, the backlog of every local home above it.
It walks the `.fm-secondmate-parent` bindings its [parent channel](secondmate-parent-channel.md) uses, with the same walk, bound, and cycle check that `fm_firstmate_root_home` in [`bin/fm-secondmate-parent-lib.sh`](../bin/fm-secondmate-parent-lib.sh) uses.
So the captain's home declares a freeze once, for example on Main's `vernant-freeze-20261023`, and no mate or grandchild mate needs a mirror step.
A binding, a parent home, or a backlog that cannot be read, a home on the walk that carries the secondmate marker but no binding, a cycle, or a chain past the bound is exit 2, and the parked row names the link that failed.

Known limit, not covered: the walk stops at a remote binding, because a remote parent's records cannot be read from this host.
A remote mate, and every local home below it, sees only the freezes of the local homes it reached; a freeze filed above the remote binding does not stop its reaper.
That case is a follow-up.

## Answer-time resolution

"A keyed answer resolves its matching captain-held task" is one capability with one owner.
`answers` is its channel-agnostic entry point.
[`bin/fm-captain-hold.sh --help`](../bin/fm-captain-hold.sh) owns keyed input syntax, card-declared modes, replay compatibility, per-key output, and exit status.
Every guard therefore applies identically no matter which channel the answer arrived on.

Automatic resolution chooses whether to release or complete from fresh state under the task control lock shared with teardown.
A task whose worker still owns it, shown by an existing runtime record or an In flight backlog row, is released rather than completed.
If teardown finishes first and returns the held item to Queued without a runtime record, the answer closes it.
Completing live work would record a landing that has not happened, so cleanup remains responsible for completion; its [recovery owner](../bin/fm-backlog-transition-lib.sh) describes replay after a resolved hold.
A replay of that answer on an unheld, open item after the worker has ended stays a release.
Resolution records are never changed after they are written.
If a release was recorded but interrupted before lifting the hold, an automatic retry after teardown completes the finished held item without unholding it, leaving the record as `released`, only when its `Resolves hold set:` stamp identifies the currently open hold; the occurrence and parent decision key stay unchanged across retries.
A new hold receives its stamp under the task control lock and cannot reuse the newest resolution's associated stamp; a colliding `FM_CAPTAIN_HOLD_NOW` is refused.
A repeated answer on a re-held task is recorded as that hold's own answer, preserving prior resolution records.
An exact automatic answer replay after cleanup reaches Done preserves the recorded release and completed state while finishing parent publication and reconcile-request retirement.
An ambiguous legacy release without a hold association on finished, still-held work must be closed through reconciliation or a fresh direct answer rather than automatically completed.
Explicit direct-answer callers retain their strict mode checks.
Replay classification, parent publication, and reconcile-request retirement share the task control lock.
A released-row snapshot invalidated by a concurrent hold is skipped without resolving that hold or retiring its reconcile request.

`--source` is provenance text recorded in the durable decision, never a behavior switch, and the command carries no per-channel branch.
It only labels the record's `Answered by:` line, from two exact prefixes that `bin/fm-answered-by-lib.sh` owns; the label changes nothing else.

### Source bindings

`bind`, `unbind`, and `binding` record that a captured-answer source feeds this intake, as a private record under `state/decision-bindings/`.
An unbound source feeds nothing, so the path is opt-in per source.
`bind` deliberately does not require the source to exist yet.

### Channels that feed the intake

Three channels feed that one intake today, and all are ordinary callers rather than special cases.

`bin/fm-send.sh --resolve-key` is the chat channel:

- For a key the status log still owns, that script's header owns the status-log close.
- A key the status log no longer owns is resolved to a still-open captain-held task and fed as one keyed line.
  The script tries the key as a task id first, then the legacy derived identity.

`bin/fm-procevent.sh` is the captured-result channel:

- After capture, the runner passes a bound built-in source's result to `bin/fm-procevent-<adapter>.sh answers <result-file>`.
- The runner pipes whatever that prints into the intake.
- Any built-in adapter with an `answers` command therefore works.
- The runner names no adapter, parses no result, and carries no decision rule.

`bin/fm-procevent-lavish.sh answers` is one such built-in adapter command.
It reads only rows tagged `choice` and relays a card's declared close mode.
It can never let freeform captain prose forge a task id or a mode.

`bin/fm_slack_watch.py` is the Slack channel:

- It feeds the intake only while `slack-dm` is bound with `bin/fm-captain-hold.sh bind`.
- It passes one allowlisted owner reply or reaction from a mirrored DM thread as one keyed line and carries no decision rule.
- [`configuration.md`](configuration.md#slack-decision-plane-env) owns its configuration and mechanics.

Trusted external process-event adapters intentionally expose no answer operation and cannot feed this authority-bearing intake; [`extension-bindings.md`](extension-bindings.md#trust-boundary) owns that boundary.

## Decision owner and honest release

A secondmate home's parent channel carries two kinds of call, and a hold with a single owner could not tell them apart.
A mate that held a decision the main firstmate makes itself, such as an ask-user finding or a retry, filed it as a captain call.
The only closes were the captain's words, which the captain never gave, and an evidence-backed `reconcile close`, which refuses unfinished worker-owned work.
The merge gate then refused the task with no honest path forward.
That happened on 2026-10-10 twice and again on 2026-10-28 for a Mac mini mate's ship task.
On the retry the captain's words were that it should not have been a decision point and should have just been done.
So a call the main firstmate owns, such as an ask-user finding, a retry, or a hygiene call, is never held.
A decision Main owns goes to the parent as a keyed `needs-decision` status line, never as a captain hold; the home keeps working where it can, and Main's answer lets the work continue.
`hold` is for captain calls only.

### Owner recorded at filing

`hold` writes the owner on a `Decision owner:` line directly beneath the hold-set stamp, inside the hold's header block (the lines under the stamp, up to the first blank line), and every later header write keeps it there beside the origin and freeze lines.
The owner is a fact written at filing and is never inferred from the reason text.
A main home needs no `--owner`, because no parent exists and the owner is the captain.
A secondmate home must pass `--owner captain`, so a mate cannot file a call without saying it needs the captain's own words.
Any other owner is refused, in either home, with a message that names the routing to Main.
A hold filed before owners were recorded has no line.
It reads as the captain's in a main home and as `unrecorded` in a secondmate home.

### Withdrawing a call that a captain ruling made moot

`withdraw` is the honest release for a captain-kind hold on an open work item whose question a recorded captain ruling has already settled.
It never writes the captain's words and never completes unfinished work.
It lifts the hold so an unfinished ship or scout work item resumes queued and unheld.
Like `answer` without `--release`, it closes a row that no worker owns when the row is question-shaped (a `captain`-kind row) or is finished work that teardown retained with its deliverable, so neither a moot question nor finished work returns as dispatchable work.
It writes a `Resolution mode: withdrawn` record that names the ruling, the owner the hold was filed with, and the home role it ran from (derived, never typed).
It also records the evidence file and the line `Not a captain answer.`, and it publishes a `resolved` line saying the call was withdrawn.
The record carries a `Withdrawal evidence:` label instead of `Captain decision:`, so every reader that recognizes a captain answer skips it.
Bearings and the divergence guard read only open captain-kind holds, so a withdrawn call leaves both.

`withdraw` reads an open hold from its kind, never from tasks-axi's `held` bit, so a dated hold whose date has passed is still released by it.
The investigation completion gate (`complete` and `verify`) accepts a newest `withdrawn` record, live or archived, as a durable state, because it is attributed and marked `Not a captain answer.`.
`complete` lists an archived one under its own label, never as an answered call.
An archived withdrawal is never a ruling for `withdraw`.
A retried `withdraw` whose record is already written for the current hold finishes the release without writing a second record.
The retry keeps that record's evidence and ruling, even when it passes edited evidence or another ruling, and its `resolved` line closes the key the hold opened and names the recorded ruling.

The one eligibility fact is `--ruling <id>`, a closed captain call in this home, live or archived, whose newest record carries the captain's recorded words.
An evidence-only close, a release, and another withdrawal are not rulings.
The ruling must also name the withdrawn task id in its title, its hold reason (its question), or the text of its recorded captain answer.
Origin, owner, and other metadata lines in its body never count, so a call filed with `--origin <task>` does not name that task by its origin alone.
The answer text is the block under `Captain decision:` whose digest matches the record's own `Decision digest:`.
A ruling that never names the hold is refused, and the refusal says what was missing.
A name written only at withdraw time, such as in the evidence file, never counts, because it would let any closed ruling release any hold.
The ruling's answer must also be recorded after this hold's current `Captain hold set:` stamp.
That binds the ruling to one hold occurrence: a ruling made before the hold, including one an earlier withdrawal of the same task cited, is refused.
A hold with no stamp cannot show that any ruling postdates it, so it is refused too.
A legacy stamp that records only a date cannot order a ruling made the same day, so the ruling must be dated a later day.
The basis works on any captain hold, including one recorded as the captain's or filed before owners were recorded, because the captain has already ruled on it.

There is no weaker basis for `withdraw`.
A mate home reaches the captain only through its parent channel, so a call's delivery to that channel is also true of a genuine captain call and proves nothing about whose it is.
A captain-kind hold stays the captain's and is released only by his recorded words (`answer`) or by a recorded captain ruling (`withdraw --ruling`).
That includes a legacy hold filed before owners were recorded, which has no `Decision owner:` line and so cannot prove the decision was the parent's.
The legacy set is closed and cannot grow: a secondmate home refuses every new hold that names no owner, through `bin/fm-captain-hold.sh hold`.
The real hold behind PR 290 was filed before owners were recorded, so it stays the captain's.

## Reconcile: re-check reality, never a blind close

A captain call can stop being a question without the captain ever answering it.
That happens when the subject lands, the premise turns out to be false, or the choice becomes a matter of fact rather than the captain's to make.
`reconcile` is the standing third option for that case, and its whole point is that it is NOT an answer.
It means "go verify the latest state".
Once that verification has actually been done, it resolves in exactly one of two ways:

- Close the call with the evidence that made it moot.
- Leave it open with a note recording that it is genuinely still active.

### The keyed-answer intake refuses reconcile

The value remains reserved at the shared keyed-answer intake, which visibly refuses it from every channel and never passes it to `answer`.
A reconcile value delivered through chat or any ordinary keyed-answer caller therefore cannot complete a task, lift a hold, write a resolution record, or create a reconcile request.

### How a board selection creates a request

Board request creation uses a separate captured-source seam.
The board emits `fm-bearings-answer.v1` context with the slug-shaped selected option and the freeform note in separate fields.
Annotating Reconcile therefore cannot turn it into an ordinary answer value.

The Lavish adapter splits each capture between two commands:

| Command | What it emits |
| --- | --- |
| `bin/fm-procevent-lavish.sh answers` | A non-reconcile versioned selection (or a bare note when no option was selected), or an ordinary legacy answer, with its label and optional close mode. |
| `reconciles` | Only task ids whose structured selection is Reconcile, carrying their notes as request provenance. |

Versioned rows require the `fm-bearings-answer.v1` shape; both formats require the `choice` tag and a slug-shaped `question`.
Unversioned rows have neither `schema` nor `selection` and require a nonempty `answer`, or `choice` only when `answer` is absent.
Optional notes and bookkeeping fields are allowed.
A nonempty legacy note is appended to the label unless already present; it never supplies the answer.
The latest structurally valid choice per question replaces earlier choices before either output is selected, including across versioned and legacy rows.
Legacy bare and separator-annotated reconcile values suppress earlier choices but feed neither intake, because those rows do not separate the selected option from its note.
Every other structurally uncertain capture feeds neither intake, remains announced, and cannot forge a task id from freeform prose.

The adapter-agnostic runner pipes reconcile rows into `reconcile-requests` only for a bound source.
That intake verifies the named binding again before it creates anything.
Failures remain best-effort and never acknowledge or suppress the captured result.

### The reconcile request record

This captured-source intake records a durable reconcile request under `state/reconcile-requests/`.
There is one private record per task, carrying the requesting provenance and a UTC timestamp.
The record exists so the obligation to re-check cannot be lost between the wake that carried the answer and the turn that acts on it.
It is idempotent per task: repeating a reconcile keeps one request and its original timestamp.
The supported creator is the runner carrying the captain's board selection.
The binding-checked `reconcile-requests` command is that internal intake rather than an operator reconciliation outcome.

### Verifying and retiring a request

Verification retires a request through one of two outcomes.
By default, each outcome requires both the pending board-created request and the operator input that supports its claim; an explicitly verified close may instead use the [standalone path](#operator-verified-closure-without-a-board-request):

- `reconcile close <task-id> --evidence-file <path>` is the moot outcome.
  It writes a resolution record whose mode is `reconciled` and whose body is the supplied EVIDENCE under a `Reconciliation evidence:` label, then closes the task.
  The distinct mode and label are what keep the record honest: it says the call dissolved against verified evidence, and it never claims the captain answered.
- `reconcile note <task-id> --note-file <path>` is the still-active outcome.
  It appends one dated `Captain hold reconciled:` note to the task body, leaves the hold in place, and retires the request.
  The call stays the captain's, now carrying what the re-check found.
  A marker bound to the request timestamp, provenance, and note digest lets a matching retry finish retirement without appending again.
  A later request with the same finding still receives its own dated note.

`reconcile list` is the read-only enumeration of pending requests filed by board answers.
A successful normal answer also retires any pending request, because an answered call has no remaining re-check obligation.
`withdraw` retires it too, because it releases the captain-kind hold the request was filed against, and a stale request would otherwise let a later `reconcile close` pass for a new call on the same task.

Every retirement is checked.
If request removal fails after an answer, close, or note is already durable, the durable outcome stands, but the command fails and leaves the pending request visible for retry.
No path here closes a captain call without either the captain's words through `answer` or the evidence through `reconcile close`.

### Operator-verified closure without a board request

Already-recorded answers and moot operational questions need not originate in a board selection.
The standalone paths use the same owner, not a synthetic reconcile request or a new answer delivered to a worker.
[`bin/fm-captain-hold.sh --help`](../bin/fm-captain-hold.sh) owns their exact arguments, evidence limits, and refusal/retry contract; the lifecycle skill owns the verification policy.

For a captain-held task, the explicit verified outcome is incorporated into the evidence digest and written in the existing reconciled resolution block.
The close uses the same task control lock, body archival, retained-artifact handling, parent publication, and checked request retirement as board reconciliation.
Worker-owned unfinished work is not completed by this operator path.
Both standalone paths are decision answers under the [supervision role partition](pi-supervision-branch.md#consistency): main-owned while attended, refused for the supervision branch, and relocated to it only under the away-posture record.
The board-request `reconcile close`, `answer`, and `answers` are not part of that guard.
One exact-replay rule governs every retry of a task close, on the board-request path and the `--verified-outcome` path alike.
An interrupted close finishes only as an exact replay of the newest record for the current hold, and the retry publishes the parent resolution under the hold's original opening key.
A changed digest or outcome against the current hold's newest record is refused without stacking a record, and old evidence never closes a newer or reopened hold; the help text owns the full retry contract.
Only a `--verified-outcome` retry may finish without a pending board request; the default close and a still-active note need one in every state.

For an ordinary status-owned operational key, `reconcile close-key` addresses the active home's status stream, not a worker endpoint or another home's backlog.
It checks the key's owner before recording anything and leaves captain-held tasks and reserved library keys to their respective owners.
It also probes the migrated hold row a Beads migration recorded for the key, so a key backed by any open local captain-held task stays with that task.
The full evidence and verified outcome are saved together, bound to the status line that opened the call, before the normal status resolution event is appended through the self-announced writer.
The event carries the evidence digest rather than truncating the evidence into a status excerpt.
An interrupted append can retry against that saved evidence only while the call still has the opening the evidence was verified against; a successful exact retry appends nothing.
A changed evidence digest cannot rewrite a closed key, and neither an earlier matching close event nor staged evidence from an earlier opening can close a reopened key.

## Card hygiene: a landed subject is not a live call

`bin/fm-bearings-board.sh build` cross-checks every `decision` card before it publishes and drops stale subjects rather than trusting the composed inventory alone.

Three checks run, all on exact identity and none on prose:

- The card's key is the captain-held task id, so `bin/fm-captain-hold.sh open --distinguish-absent` is asked whether that task is still an open captain call.
  - Exit 1 means the task is present but closed, or no longer held for the captain, and drops the card.
  - Exit 2 means the answer could not be established, and keeps the card.
  - Exit 3 means the task is absent from the main backlog, which includes a home carrying no backlog file at all, and keeps the card.

  Exits 2 and 3 keep the card because a card wrongly shown is recoverable and a call wrongly hidden is not.
- The payload's own `landed` rows are the recently-landed artifacts.
  A decision card whose task id or `pr_url` appears among them has already shipped its subject, so it drops.
- A version decision can carry a structured `subject` with an artifact and numeric three-part version.
  A landed row carrying the same artifact at that version or a newer one supersedes the card without parsing prose.

### Dropped and kept cards

Dropped cards are named on stderr as `dropped-landed-card:` lines, so a rebuild states what it removed rather than quietly shrinking Captain's Call.
The landing procedure requires one immediate board rebuild to remove already-stale merged-PR and superseded-version cards without a committed migration or change-worktree state mutation.
A subject whose state cannot be established is kept, because a wrongly shown card is safer than a wrongly hidden call.
The validator's reservation scope must equal the adapter's reconcile-classification scope.
That scope is all card types, because the captured payload carries no card type.

### Remote-secondmate cards

Owner-aware routing for remote-secondmate decision cards is tracked separately.
That follow-up must query landedness and route reconciliation in the authoritative secondmate home while honoring the remote and local consistency principle.
Until then, an absent main-home task passes through this hygiene check unchanged.
Its Reconcile selection remains announced but cannot create a main-home request, because the main intake refuses an absent task.
For a main-home call, the reconcile option is the recovery path for whatever still slips through.

## Structured read surfaces

### Fleet snapshot buckets

`bin/fm-fleet-snapshot.sh` parses canonical tasks-axi `(hold: ...)`, `(hold-kind: ...)`, and `(hold-until: ...)` metadata alongside existing backlog fields.
It resolves every repeated `blocked-by:` edge against structured Done records and keeps missing blockers unresolved.
It then assigns every captain hold exactly one `hold_bucket`.
The bucket is decided only from structured fields: `hold_kind`, `state`, `hold_until`, `unresolved_blocker_ids`, and the machine-written hold-set timestamp.
Hold reason and body prose are never matched, so no wording can hide, reveal, or reclassify a decision.

The buckets are total and mutually exclusive.
The first matching row in this order decides the bucket:

| Order | `hold_bucket` | Condition |
| --- | --- | --- |
| 1 | `blocked` | Any blocker is unresolved. |
| 2 | `dated` | `hold_until` is in the future. |
| 3 | `aged` | An undated hold's hold-set timestamp is at least `FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS` old (default 14, floored elapsed days). |
| 4 | `live` | None of the above. |

No captain hold can fall through them and none can match two, which is what keeps a hold from vanishing from every view.
`captain_actionable` - waiting on the captain now - is exactly `hold_bucket == "live"`.

Existing undated holds without a hold-set stamp fall back to the task's `since` date.
That aging is a projection safety net only.
The durable deferral remains re-holding with `--until`.

The fleet snapshot's secondmate-home summary classifies an actionable captain hold as `captain_decision`.
It preserves every captain hold in the bounded queued inventory of the owning home.

### Bearings placement

`bin/fm-bearings-snapshot.sh` places each captain hold by its `hold_bucket` and inspects no prose of its own.

| `hold_bucket` | Where the hold appears |
| --- | --- |
| `live` | A default Captain's Call entry. |
| `blocked`, `dated`, or `aged` | Leaves the default Captain's Call, renders as a Charted Next gate stating why - the blocking work, the `until <date>`, or the floored age - and contributes to the concrete `omitted[]` disclosure. |

`--all-decisions` reveals every captain hold available within the remote-summary bound and drops its gate.
An available hold is therefore never in both Captain's Call and Charted Next.
An actively worked held task may also appear in Underway, which reports running work independently of those decision buckets.

### Accepted limits

Three accepted limits remain deliberate:

- A remote or secondmate hold retains the producer home's age and aging decision from the summary's capture time and threshold rather than being recomputed by the parent.
- A rare concurrent answer-close and re-hold race can leave the newly re-held task without its age basis.
- Cross-home summaries remain bounded by `FM_SNAPSHOT_SECONDMATE_DECISIONS` and `FM_SNAPSHOT_SECONDMATE_QUEUED`.
  A remote deferred hold beyond those bounds is not exported, so it can be neither gated nor revealed.

Re-holding through the wrapper with `--until` remains the durable fix rather than relying on the projection safety net.

### Recently Landed notes

[`bin/fm-landed-lib.sh`](../bin/fm-landed-lib.sh) owns Recently Landed's shared selection and artifact-display compatibility rules.
A local-only landing's note is written by `tasks-axi done --note` as the last of the row's indented body lines rather than into the row title.
The snapshot therefore reads that final line as the note as well as parsing the title, and the landing is published carrying its recorded note.
A body that carries a captain resolution record is the captain's own prose and is never mined for that note, so a decision worded `local main` does not become a delivery artifact.
The projection remains read-only and uses the canonical snapshot's structured fields, including the machine-written hold-set timestamp.

### Merge-to-cleanup window

The window between a merge landing and cleanup is an accepted structural residual rather than an oversight.
A re-hold inside that window makes ordinary teardown retain the row rather than publish it, so the delivery is omitted until the stale hold is cleared from that row.
The finished-session sweep instead follows its [automatic admission contract](../bin/fm-idle-session-reap.sh).
Queued forge merges cannot be covered locally.
The forge performs the merge asynchronously after the local command has returned, when no lock this code could hold would still be held.
The away-posture restriction on queued merges and its residual limits are owned by [architecture.md](architecture.md#delivery-modes-are-explicit-per-task).

## Record divergence

A captain call can have two records, and closing one does not close the other.
The status-log fold is the open-decision set `bin/fm-classify-lib.sh` reads from a task's status log, where a keyed `needs-decision` or `blocked` line opens a decision.
A `resolved [key=...]` line closes the status-log fold.
The structured captain-held task closes only through `answer`.

Until this guard existed, closing on the status side alone left no trace of the disagreement.
The fold went quiet, the durable record kept saying the captain owed an answer, and nothing warned.

### What the guard reports

`bin/fm-captain-hold.sh diverged` is the read-only report of that state.
`bin/fm-wake-drain.sh` prints it as a bounded `RECORD DIVERGENCE` section beside OPEN DECISIONS on every drain.

It flags exactly one condition, where all of these hold:

- The task is still open.
- The task still carries the captain-hold annotations.
- The task's key was closed on the status side by the resolve verb, resolved through the collapsed identity (the key is the task id) or the legacy derived one.

It closes nothing, ever.
A captain call closed wrongly leaves review entirely, so both reconciliation directions stay human-owned, and the printed hint names both.

### States that are not divergence

Three states are deliberately not divergence:

- A `captain-held [key=...]` close is the verified transfer `complete` writes, so the structured row staying open behind it is correct.
  `bin/fm-classify-lib.sh`'s `status_key_closing_verb` is what keeps the two closing verbs distinguishable.
- A still-open keyed status decision belongs to the OPEN DECISIONS fold.
- The absence of a routed work item is legitimate rather than incomplete.
  When the decision is the deliverable, there is nothing to route, so routed work is no part of the test.

### Cost and scope

Cost stays flat: one `tasks-axi list`, one key scan per status log, and the precise per-key fold only for a key that already names a still-open task.
The comparison is refused unless the status directory is the active home's own.
Because tasks-axi reads that home's backlog, a mismatch would report one home's logs against another's tasks.
If tasks-axi is unavailable or its listing cannot be parsed, the guard cannot read the structured record and prints nothing.

## Compatibility with pre-collapse installs

The collapse is the change that made a decision an ordinary captain-held task whose key is its task id.
Older installs created derived `<origin>-decision-<key>` identities through a pre-collapse decision command that has since been removed.
Those rows are already plain task ids, so they render, answer, verify, and close through the collapsed surfaces with no data migration.

Three legacy inputs are resolved in place:

- A `decision_keys=` metadata entry that names no task resolves through `<origin>-decision-<entry>`.
- A channel key that names no task resolves the same way when the source's binding carries a concrete legacy origin.
- Resolution records written by the old script are recognized wherever a record is read.

Listener retirement uses the shared resolver through the read-only `open-bound` predicate; the [captain-hold header and help](../bin/fm-captain-hold.sh) own its results and binding-read contract.

### Legacy ids on the Beads backend

On the Beads backend, an attested legacy markdown id that resolves to no task is accepted through the row the markdown-to-beads hold migration produced.
That row is found by the authoritative evidence first: a row whose notes carry the marker line `migrated from data/backlog.md id <legacy id>`, either alone or followed by ` on <date>` as fm-hold-migration wrote it on 2026-09-04.

Only when no row carries that marker line is the legacy id tried under the configured beads prefix.
That name-only guess is accepted solely for a single row still held for the captain.
Two such rows refuse rather than attest.
Because that acceptance rests on a name rather than on evidence, `complete` names the resolved row beside each prefix-attested legacy id in its completion line, so the guess is auditable after the fact.

A markdown home keeps its legacy rows verbatim, so its resolution is unchanged.

## Verification record

The focused end-to-end regression suites are the `tests/fm-captain-hold-*.test.sh` files, using only synthetic identities and decision text.
The [captain-hold groups](fm-test-portable-shards.md#captain-hold-groups) table names the file that owns each of the six original areas, and every case named below runs in exactly one of them.
`tests/fm-captain-hold-owner.test.sh` owns the decision-owner cases listed under "Decision owner coverage".
Together they prove the behaviors below.
The suites do not test the accepted merge-to-cleanup re-hold window or asynchronous queued-forge landing because those events occur after the locally serialized merge command has returned.

### Cleanup of a captain-held row

- Cleanup of a finished task whose own row is the captain call leaves that call open, queued, held, carrying its deliverable, and visible in Bearings' Captain's Call.
  That cleanup leaves no pending record behind.
  The call survives a `--force --drop-file <captain-words>` cleanup and closes only when `answer` records the captain's words.
  An ordinary finished task in the same home still closes with its report link.
- An interrupted cleanup leaves the row In flight and untouched with its pending record.
  When the row remains unanswered, the next session start retains it as queued and held with the deliverable recorded.
  `test_answer_before_cleanup_replay_preserves_the_retained_report` covers direct and keyed answers before [cleanup recovery](#interrupted-cleanup), including loss of runtime metadata, without losing the completed report from Recently Landed.
  The Gerrit answer-before-replay case uses ordinary cleanup of already-landed Git work, preserving the change URL rather than recording a forced ship discard as `dropped`.
- A pending-close record that cannot be validated refuses the answer while naming the record and the reason.
- A relocated data directory keeps the retention in its one configured backlog.

### Project freeze

- A hold that declares a project freezes only the tasks whose recorded project it names; a plain hold of the same repo, a same-prefix task of another project, a task with no recorded project, and a declaration quoted below the header block freeze nothing.
- Rewriting the origin keeps the declaration, a second `freeze` replaces it, and an answer ends it even when the same task is held again.
- A hold whose `--until` date has passed still freezes, accepts `freeze`, and keeps the declaration when it is held again.
- An unreadable backlog is exit 2, never exit 1.
- `tests/fm-idle-session-reap.test.sh` covers the reaper side: the scan and the sweep skip a frozen task, the teardown admission refuses it, an interrupted teardown of it is not retried, release restores eligibility, a secondmate home honors its parent's freeze and parks the task when the parent cannot be read, and a grandchild mate honors a freeze at the root, parks on an unreadable or missing middle link or a cycle, and is eligible again after the root releases it.

### Merges, releases, and unreadable holds

- Direct PR and local-only merge entrypoint calls refuse a still-held task before reaching the forge or moving local main.
- A released pull request passes the guarded PR entrypoint, cleanup records its artifact, and Recently Landed publishes it.
- An ordinary release still survives zero-retention cleanup and archives when configured.
- A ship row whose captain hold cannot be read refuses cleanup before any destructive step and surfaces the read failure.
- A released call whose decision text is `local main`, closed with no artifact, is not published as a local-only landing.

### Divergence coverage

- The reconstructed silent-divergence case is signalled.
  A status resolution over a still-open captain-held task reaches both `diverged` and the drain's `RECORD DIVERGENCE` section, under the collapsed and the legacy identity alike.
  The backlog task, its hold, and the status log all survive the report unchanged, and the printed hint names both reconciliation directions.
- The false-signal boundary holds.
  A captain call with no routed work item, a verified `captain-held` transfer, a still-open status decision, an already answered call, and an ordinary task whose keyed question was answered all stay silent.

### Completion and verification

- A report-only unresolved captain call refuses `--none` completion before teardown can erase the source.
- Non-forced scout teardown always requires the durable inventory verification.
- The recorded-answer guard holds: a bare `tasks-axi done` close fails `verify` until `answer` records the captain's word, and an ordinary finished task cannot be dressed up as an answered call.
- A call that backlog retention archived follows the same guard.
  `test_archived_answered_call_resolves_through_the_gate` and `test_scout_teardown_gate_follows_the_archived_answer` cover an answered archived call passing `verify`, `complete --none`, and non-forced scout teardown.
  `test_archive_is_read_from_the_configured_path` covers the `.tasks.toml` archive path.
  `test_archived_released_work_item_resolves_through_the_gate` covers a call answered through the release path.
  `test_archived_call_without_a_recorded_answer_refuses`, `test_archived_call_held_for_another_origin_refuses`, and `test_call_absent_from_backlog_and_archive_keeps_its_refusal` cover the unchanged refusals, and `test_live_rows_resolve_exactly_as_before_the_archive_lookup` covers live rows.
  `test_archived_evidence_only_close_refuses` and `test_archived_row_quoting_the_record_markers_refuses` cover the archive accepting only a recorded captain answer, never reconciliation evidence or quoted markers.
  `test_archived_retired_decision_hold_records_resolve` covers records of the removed decision command passing, including mode declined and the oldest records with no mode line.
  `test_archived_retired_decision_hold_records_that_are_not_answers_refuse` covers a retired record that is evidence-only, has an empty answer, lacks its `Routed identities:` line, or carries a mode it never wrote.
  `test_archived_answer_after_leading_blank_lines_resolves` covers a recorded answer whose text starts with blank lines.
  `test_archived_record_with_only_blank_lines_after_the_label_refuses` covers a record with no answer text before the end of the body or the next record.
  `test_user_level_only_archive_path_refuses` and `test_stale_default_archive_does_not_stand_in_for_the_user_level_archive` cover an archive path set only in `~/.tasks-axi/config.toml`.
  `test_archive_path_with_a_hash_is_read_whole`, `test_single_quoted_archive_path_with_a_hash_is_read_whole` and `test_trailing_comment_after_the_archive_path_still_works` cover a quoted archive path.
  `test_spaced_table_header_redirects_the_archive` covers a `[ markdown ]` header that redirects real retention, with a stale answer in the default archive.
  `test_inline_quoted_header_and_dotted_archive_settings_refuse` covers the settings tasks-axi does not read, at the gate.
  `test_archive_setting_reader_parses_every_toml_spelling` runs the reader on every plain spelling it reads and every setting it must refuse, including escapes, triple-quoted values, and multi-line values.
  `test_archive_setting_the_gate_cannot_read_exactly_refuses` covers duplicate tables and an unterminated, unquoted, empty, non-string, or non-table value at the gate.
  `test_missing_python3_or_tomllib_refuses_with_its_own_reason` covers a missing python3 or `tomllib`, run on the reader and at the gate, which names `tomllib` instead of blaming the file's syntax.

### Answers, stamps, and deferral

- [`tests/fm-captain-hold-keyed-answers.test.sh`](../tests/fm-captain-hold-keyed-answers.test.sh) covers bound-channel answer-time resolution and the intake's invalid-key and incompatible-replay refusals.
  Its `test_keyed_answer_releases_a_live_work_item` and `test_keyed_answer_waits_for_cleanup_before_selecting_its_mode` cover [automatic mode selection](#answer-time-resolution).
  `test_interrupted_keyed_release_closes_after_teardown` and `test_completed_keyed_release_replays_after_publication_failure` cover interrupted and completed release recovery.
  `test_stale_keyed_replay_preserves_a_concurrent_hold` covers replay invalidated by a concurrent hold.
  `test_repeated_keyed_answer_resolves_its_own_hold` and `test_legacy_keyed_release_requires_explicit_closure` cover hold association and the legacy refusal boundary.
- The chat channel reaches the same intake.
- Hold-set stamping precedes visible hold state, preserves an active lifecycle's timestamp, and resets after release.
- Interrupted answer closure retains the stamp until close and restores resolution-first ordering on retry.
- Deferral through `--until` leaves `captain_actionable` false until due.

### Legacy paths

- Composed `<origin>-decision-<key>` identities, valid pre-collapse `decision_keys=` inventories, old keyed-answer digest replay, and a concrete-origin binding remain supported.
  Historical self-inventories require the [documented repair](#recording-a-reviewed-inventory-complete).

### Task-body read-back cases

Two cases in `tests/fm-captain-hold-lifecycle.test.sh` pin how a task body is read back rather than any decision behavior, because both paths that read one are otherwise silent when they get it wrong.

The first case covers holding a task that carries a body, and cleanup's retention of a captain-held row.
Both work where the installed JSON::PP defaults `allow_nonref` off and therefore rejects the JSON-encoded bare string a shown scalar field arrives as.
The case forces that older default back off and probes that the simulation really does reject a bare scalar, so it cannot pass vacuously on a lenient library.
A fleet host does carry such a library, and both failures reproduce on it natively with no shim, so that behavior is observed and not only simulated.
The case still forces the older default rather than depending on the installed one, which is what makes it deterministic on any host.

The second case covers a retained body's non-ASCII characters, which survive cleanup's rewrite as their exact UTF-8 bytes.
The case asserts bytes rather than decoded strings.
A codepoint at or below U+00FF is the one a stream with no raw layer emits as a single latin-1 byte, and comparing decoded strings cannot see that.
It uses one row per character class, because any character above U+00FF makes the whole string print as UTF-8 and would mask the latin-1 case in a mixed body.
That latin-1 byte loss also reproduces natively on the fleet host carrying the older library, with no shim.

### Markdown-to-beads migration family

The markdown-to-beads migration family runs the beads fixture of `tests/fm-captain-hold-cleanup.test.sh` (bd-driven scratch graph, self-skipping on markdown-only tasks-axi installs).
It proves:

- `verify` and `complete` resolve an attested legacy id through a migrated row's marker note.
- They resolve it through the configured prefix when no row carries a note, naming the resolved row in the completion line.
- They resolve it through the marker note of a pre-collapse derived identity.
- A marker-noted row wins over an unrelated captain-held row occupying the bare prefix namesake.
- An unresolvable id is refused once naming the id (never an empty name).
- The attested id stays in `decision_keys=` for idempotent re-verification.

One case in that family needs no beads install and always runs.
It uses a stubbed tasks-axi that fails any markdown file override, and proves the captain-hold hold, answer, and close mutations reach a beads-configured home without one.

### Decision owner coverage

The owner and withdrawal paths are pinned in `tests/fm-captain-hold-owner.test.sh`, and the merge gate cases in `tests/fm-pr-merge-checks.test.sh`:

- A secondmate home refuses a hold with no owner, `--owner parent`, or an unknown owner, and a main home refuses `--owner parent`.
- An open captain call in a secondmate home is never re-filed as the parent's, and the merge gate refuses a captain-owned hold and names `answer` and `withdraw`.
- `withdraw` releases a call that is moot under a recorded captain ruling, leaves the work open, writes no captain words, and drops the call from Bearings.
  A withdrawn question-shaped row is closed and is absent from `tasks-axi ready`, while a withdrawn work item stays queued and unheld.
  After teardown retains a finished work item, `withdraw` closes it with its deliverable and `tasks-axi ready` does not list it, while unfinished work is only released.
  It refuses a missing basis, a missing ruling, a self ruling, an open task as ruling, an evidence-only close as ruling, a ruling that does not name the hold, a ruling that names the task only by its origin, a ruling reused after the task was re-held, a ruling recorded the same day as a date-only hold-set stamp, and a missing evidence file.
- `withdraw` releases a legacy secondmate hold moot under a recorded captain ruling, and refuses a captain call whose delivery to the parent channel is on record but that has no ruling, for a recorded and an ownerless hold alike.
- The divergence guard reports a legacy captain hold once and stops reporting it after the withdrawal.
- A legacy secondmate hold with no owner on record, including a genuine captain call the parent relayed, stays held for the captain: `withdraw` without a ruling refuses it and `open` still reads it as an open captain call.
- The completion gate accepts a withdrawal as durable, and a withdrawal retires the call's board reconcile request.
- A `withdraw` retried after an injected failed release finishes it without a second record or channel key.
  Retried with edited evidence, it resolves the key the hold opened; retried with another ruling, its `resolved` line and record both name the first ruling.
- Recording the owner keeps a freeze in force for `frozen` and the idle reaper, and keeps the owner beside the origin.
- The completion gate accepts a withdrawal whose row retention archived, and `complete` lists it apart from answered calls.
- `withdraw` releases a dated hold whose date has passed.

### Reconcile coverage

The reconcile path is pinned in `tests/fm-captain-hold-reconcile.test.sh`, apart from the one case below that names `tests/fm-captain-hold-keyed-answers.test.sh`:

- A reconcile answer arriving through the keyed-answer intake is refused, in the default automatic-resolution mode and in the `release` mode a captain-gated work card declares.
  It leaves both tasks held with no resolution record or request.
- Only the separately bound captured-source intake records one durable request per task, idempotently across a replay.

It also proves the two verification outcomes:

- An evidence-backed `reconciled` close records the evidence under its own label and never as the captain's words.
- A note leaves the call queued, held, and dated.

Around those outcomes, it proves:

- Default close and note refuse without a pending board request; a verified close needs the explicit attestation and evidence instead.
- `test_verified_close_without_board_request` covers recorded-answer and moot outcomes, durable evidence, exact replay, and parent-publication recovery with no request.
- `test_verified_close_retries_only_its_own_hold` covers an interrupted standalone close, original hold age, and refusal to reuse evidence across hold lifecycles.
- `test_verified_closes_refuse_unanswered_or_unsupported_calls` covers active/unanswered outcomes, absent, empty, or reserved evidence, and unfinished or non-held work.
- `test_operational_key_closes_with_durable_evidence_and_replay` covers full evidence retention, exact retry, changed evidence, reopened calls, and preservation of unrelated keys.
- `test_close_key_leaves_a_migrated_captain_hold_to_its_owner` covers a Beads-migrated captain hold keeping its key until the owner closes it.
- `test_operational_key_close_refusals_and_interrupted_append` covers captain-task and library ownership, required attestation, absent keys, retry after evidence publication but before status append, and refusal of that staged evidence once the key has reopened.
- `test_interrupted_close_retries_only_as_an_exact_replay` covers an interrupted close refusing changed evidence or a changed outcome without stacking a record, then finishing on the exact retry and resolving the original parent key.
- `test_standalone_closes_follow_the_supervision_role_partition` covers the attended branch refused on both standalone paths, the board-request close left unguarded, the away record relocating both, and main unaffected.
- `test_verified_close_retry_matrix` covers the exact-replay rule over open or closed task, same or changed evidence, same or changed outcome, request present or absent, stamped or legacy hold, and same or reopened opening, plus the board-path retry and a legacy hold with stacked records.
- Each durable mutation applies only once across close, probe, and request-retirement failures.
- A later distinct request with the same note still appends its own dated record.
- Every failed retirement is surfaced with its pending request retained.
- Incompatible resolution modes cannot replay as captain answers.
- Normal close, release, and replay paths retire pending requests.

The captured-source coverage proves:

- Lavish deduplicates each card before separating versioned structured selections from notes.
- Bare and annotated Reconcile choices never reach keyed answers.
- `test_unversioned_deck_shapes_with_extra_fields_still_route`, in `tests/fm-captain-hold-keyed-answers.test.sh`, covers legacy notes, bookkeeping fields, and the `choice` alias through the shared intake.
- `test_legacy_reconcile_replaces_previous_choices` covers both legacy answer field names and Reconcile spellings, mixed formats, and reversed row order.
- Mixed repeated selections preserve every other card's final value.
- The generic runner creates a request only through a verified bound source.
- Chat reconcile text creates none.
- The resulting board request authorizes evidence-backed closure.

### Board suite

The board's half is pinned in `tests/fm-bearings-board.test.sh`:

- Every published decision card carries exactly one reconcile option.
- Authored options reserve that value across every card type.
- Recommendations name authored options.
- A decision card whose structured subject appears in the payload's landed rows is dropped.
  A genuinely open one is kept even when an unrelated landed id contains its key after a newline.
- A build requires a fresh authoritative listed-open result before binding or arming.
- A reopen retires the pre-reopen source generation and waits for a fresh live listener.
- A rebuild of an already-armed board with no live listener starts one.

That suite drives its Lavish session through a protocol-shaped stub.
`tests/fm-bearings-board-lavish-live-e2e.test.sh` is the default-on capability guard for the installed provider, and [`verification/process-event-sources.md`](verification/process-event-sources.md) owns the version-scoped evidence.
[`verification/process-event-sources.md`](verification/process-event-sources.md) owns the process-event ownership and reclamation evidence exercised by `tests/fm-procevent.test.sh`.

### Classifier and projection suites

`tests/fm-classify-decision-key.test.sh` pins `status_key_closing_verb` itself.
It separates a resolution from the durable-transfer close and from a still-open key.
It reports the last real transition across re-openings and both key positions, and treats a prose mention as no transition.

Projection regressions live in two suites:

| Suite | What it covers |
| --- | --- |
| `tests/fm-fleet-snapshot-view.test.sh` | The total structured-only bucket classifier, hold-until parsing, kind-independent captain actionability, undated-hold aging, and title stripping. |
| `tests/fm-bearings-snapshot.test.sh` | Default and expanded decision-bucket membership, deferral explanations, blocker-overflow disclosure, working-hold dual surfaces, remote-summary schema invalidation, exact leading-kind inference, artifact-kind mismatch and answered-question exclusion, kind-bearing and kindless local-only landings publishing their recorded note, and scout-report precedence over competing pull-request links. |

### Refreshing this record

The exact commands and their summarized outputs are recorded in the shipping PR's evidence.
To refresh this record, run:

- The captain-hold suites above (`tests/fm-captain-hold-*.test.sh`), `tests/fm-classify-decision-key.test.sh`, `tests/fm-fleet-snapshot-view.test.sh`, and `tests/fm-bearings-snapshot.test.sh`.
- `tests/fm-send-resolve-key.test.sh`, `tests/fm-bearings-board.test.sh`, and `tests/fm-procevent.test.sh`.
- `bin/fm-lint.sh`.

After a lavish-axi upgrade, run `FM_BEARINGS_LAVISH_LIVE=1 tests/fm-bearings-board-lavish-live-e2e.test.sh`.
