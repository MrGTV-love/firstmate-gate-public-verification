# Agent lifecycle control plane

Firstmate talks to a running agent two ways, and they are not the same channel.

The **data plane** is [`bin/fm-send.sh`](../bin/fm-send.sh): conversational text for the agent to read.
For a `kind=secondmate` target it always prepends the from-firstmate routing marker, because a secondmate is itself a firstmate and its reply must come back through the status path rather than a chat nobody reads.

The [`fm-send.sh` header](../bin/fm-send.sh) owns typed-plane delivered-unconfirmed results, pending-reply retention, decision closure, and safe resend guidance; the [inbox ring owner](../bin/fm-task-inbox-lib.sh) owns pre-submit draft-risk deferral.
Do not retype or blindly resend after an unconfirmed submit.

The **control plane** is [`bin/fm-control.sh`](../bin/fm-control.sh): allowlisted lifecycle verbs addressed to an exact task id.

The split exists because the data plane's marking is exactly right for a message and exactly wrong for a lifecycle command.
A routing-marked `/quit` arrives as ordinary chat - `[fm-from-firstmate] /quit` - which the agent reasons about instead of executing.
The failure repeated across harnesses and homes, and the workaround (remember to use an unmarked send for agent-control commands, and improvise the right key or command per harness) lived only in agent prose, so it failed again every time a session did not happen to recall it.

## What the control plane owns

`bin/fm-control-lib.sh` is the single executable owner of three capability tables, which have no side effects, so they can be read as a contract:

- The **verb allowlist**: `interrupt`, `exit`, `stay`, `relaunch`, `authorize-continuation`, `reassociate`, `adopt`, `rerecord-slot`.
  There is no arbitrary-text and no generic raw-key entry point.
  A caller either names an allowlisted verb or is refused.
- **Per-harness mechanics**: the key that cancels a running turn, how many times it must be delivered, whether the composer needs clearing afterwards, the command that exits the agent, and which task kinds the adapter is verified to run.
  These were previously carried only in the [`harness-adapters`](../.agents/skills/harness-adapters/SKILL.md) skill's tool references, which now point here.
  `bin/fm-send.sh`'s `--key` path reads the composer-clear table from this owner too, rather than keeping a second copy of it.
- **Per-backend capability**: which named keys a runtime backend can deliver, and whether it has a recovery-grade agent-state classifier able to prove an agent stopped.

The [endpoint-absence proof](#reclaiming-a-task-whose-endpoint-is-gone) and its worktree-holder helper perform backend and process reads, and the relaunch-journal verdict (`fm_control_relaunch_journal_verdict`) reads one journal file; the capability tables remain pure, and sourcing the file performs no probes.

A recorded `harness=` is not always an exact adapter name: a task launched from a raw command records that command's basename instead.
`fm_control_harness_family` is the one place that prefix rule is stated, and an unrecognized value resolves to no adapter rather than being guessed into one.

## Verbs

| Verb | Effect | Postcondition |
| --- | --- | --- |
| `interrupt` | Deliver the harness's verified interrupt sequence while leaving the agent running. | Delivery succeeds while the endpoint still exists and the agent is still alive where the backend can classify that; cancellation is confirmed only from an adapter-owned acknowledgement and otherwise reports `cancel=unconfirmed`. |
| `exit` | Stop the agent, preserving the endpoint, the worktree, and every uncommitted change. | The backend's recovery-grade classifier reports the agent gone. Already-stopped is idempotent success. A `missing` endpoint goes through the shared [absence proof](#reclaiming-a-task-whose-endpoint-is-gone): proven gone reports `endpoint-gone`, a surviving idle pane reports `already-stopped`, and a surviving agent takes the ordinary interrupt-then-exit path. Unproven absence refuses. |
| `stay` | Close Claude's background-task exit picker for a live task and leave the agent running; see [Exit and the background-task picker](#exit-and-the-background-task-picker). | A readable viewport no longer shows the recognised picker and the endpoint still classifies the agent alive. Any other screen, harness, or stopped agent refuses with nothing sent. |
| `relaunch` | Replace the running agent with a new one in the same worktree by default (see the [missing-worktree exception](#relocating-a-task-whose-worktree-is-gone)) - and the same endpoint whenever that endpoint still exists - on the exact recorded adapter or an explicitly chosen harness, model, and effort. | The new agent is alive on the endpoint the task's record now names, and that record names the harness that is actually running. |
| `adopt` | Repair a live local Herdr omp task's session record without sending input or restarting anything. | The recorded pane, unique foreground PID, unique deepest workspace match, exclusive local pane claim, and unchanged generation are proved before publishing; see [Repairing a restored omp session record](#repairing-a-restored-omp-session-record). |
| `authorize-continuation` | Clear a ship or scout's recorded reconciliation-only restriction without launching or messaging a worker. | Only `recovery=reconcile-only` is removed atomically; unrelated metadata, holds, and dependencies are preserved. |
| `reassociate` | Re-point a ship or scout's record at the replacement copy its work moved to, without stopping, starting, or removing anything. With `--also <task>=<copy>` it re-points several records that share one pool slot root in the same call. | The record names the replacement copy and the copy it left as `prior_worktree=` (or `released_worktree=` for a pool slot it left); the old copy, the endpoint, and any pipeline run are untouched. Every record named in one call is re-pointed or none is. See [Reassociating a task with a replacement copy](#reassociating-a-task-with-a-replacement-copy). |
| `rerecord-slot` | Re-record a governed ship or scout's slot identity (`slot_base_sha=` and `slot_owned_path=`) from its own renewed durable slot record, without stopping, starting, or messaging anything; `--check` reports the verdict and writes nothing. | The record carries the renewed base and scope, the prior record is archived with an audit record, and the real adoption check admits the published record; any failure after publish restores the prior bytes. See [Re-recording a renewed slot identity](#re-recording-a-renewed-slot-identity). |

An exit that delivers lifecycle input but cannot prove the agent stopped fails with `exit=unconfirmed`, reports the observed agent state and any interrupt cancellation claim, and never claims that nothing changed.
Interrupt never rewrites busy state as proof of its own success.
Claude exposes no lifecycle acknowledgement for a manual interrupt, so delivery succeeds with `cancel=unconfirmed` and its adapter-owned busy state remains as observed.
Devin emits no lifecycle hook for cancellation either, so after an armed interrupt the control plane invalidates the interrupted turn's busy record to `unknown` with `cancel=unconfirmed`; that invalidation is a conservative loss of knowledge, never a fabricated idle.
Devin's double Escape also opens its `/revert` picker on an idle agent, where Enter reverts file changes, so its second press is sent only after the first renders a running turn's armed hint and never sooner than the adapter's press gap.
An interrupt whose first press shows no running turn stops there and reports `cancel=not-running`, leaving busy state untouched; a picker a mistimed press opened is closed with one Escape and reported as `revert-picker=dismissed`, and `exit` refuses to type into an open picker.
[`bin/fm-control-lib.sh`](../bin/fm-control-lib.sh) owns the arm signal, press gap, and picker signal.
muse's session log records `terminal=cancelled` for the interrupted run, so the control plane reports `cancel=confirmed` only after observing that exact acknowledgement.

Interrupt delivery does not guarantee an empty composer.
muse's verified adapter follows its interrupt key with Ctrl+U because leaving the cancelled prompt there would concatenate it with the next submitted line, including this plane's own exit command.
The clear is refused before anything is sent when the recorded backend cannot deliver it.
omp sends no clear key; queued follow-ups can return to its composer, with watcher-specific handling owned by [restored-wake recovery](watcher-continuity.md#omp-restored-wake-recovery).

`exit` reads the composer's state before typing the exit command and requires the exact `empty` verdict; a `pending` verdict refuses by naming the pending text, and any other verdict (`unknown`, `unknown-draft`, `pending-unproven`, or an unreadable read) refuses as not proven empty, matching the fail-safe contract every other consumer that can overwrite composer input follows.
The [shared composer classifier and its shape catalogue](../bin/fm-composer-lib.sh) own continuation containment, draft-risk verdicts, extraction, and known limits; lifecycle callers cannot treat a nested prompt or frame as independent empty proof.
The [inbox ring owner](../bin/fm-task-inbox-lib.sh) separately defines the advisory doorbell pre-check.
`exit` also refuses, naming the dialog as `blocked on a prompt`, when the screen shows a recognised dialog that a further Enter would answer, whether the dialog was open before the exit command was typed or the submitting Enter opened it.
A stopped agent whose pane still shows the dialog text is not refused.
[`fm_composer_blocking_dialog`](../bin/fm-composer-lib.sh) owns the recognised set, which today is only Claude's background-task exit picker; [its verification record](verification/runtime-backends.md#claude-background-task-exit-picker) lists the dialogs that are not covered.
The one answer `exit` gives a recognised dialog is the picker's, under the proof in the next section, and it never answers or dismisses a dialog it does not recognise, because any answer to one can write a permanent decline.

**Teardown and discard are not verbs and will not become verbs.**
`exit` stops an agent and preserves everything else.
Removing a worktree, closing an endpoint, or discarding work stays with [`bin/fm-teardown.sh`](../bin/fm-teardown.sh), whose header owns the landed-work test and the verified-bundle preservation record format, creation command and recovery command.
The header's attended recorded-bundle exception permits cleanup without asserting delivery; it never bypasses the other copy-removal proofs or Vernant's independent closeout verdict.

**`resume` is not a verb.**
It is not deterministic across the verified adapters: codex, grok, gemini, and devin resume only from a session id printed at exit, opencode continues the most recent session for the cwd, and claude, pi, pi-signed, omp, kimi, and agy have no verified general pane-resume contract.
`relaunch` uses the brief on disk - not a harness-private session - as the durable instruction when the backend can prove the old agent stopped and the composer is empty; Devin on Herdr and agy on tmux currently fail that composer check and refuse.
A relaunch does take one session reference when the endpoint's own runtime recorded it - see [the relaunch transaction](#transactional-relaunch) - but that is a relaunch input, not a caller-facing verb.

### Exit and the background-task picker

Claude opens a "Background work is running" picker when `/exit` meets a running background shell.
Its selected row is "Exit and stop tasks", and its footer reads "Enter to confirm · Esc to cancel".
A worker parked on it holds every later steering message behind it, so two supported answers exist.

- **A finished task is stopped.**
  `exit` chooses "Exit and stop tasks" only for a Claude ship or scout whose own state, read successfully through [`bin/fm-crew-state.sh`](../bin/fm-crew-state.sh), is a terminal `done`, and whose busy record read `idle` before anything was sent.
  An `unknown` busy record is never promoted to idle, so it refuses like a busy one.
  A task whose steering inbox still holds an unhandled record also refuses, because a parked picker blocks the doorbell and stopping the task would leave that steering unread; release it with `stay` first, let it read and acknowledge the steering, then `exit`.
  A `failed` task is not finished: it is usually steered and retried, so its picker is released with `stay`.
  The composer proof is this exit's own: the picker opened after the exit proved the composer `empty` and typed `/exit`, so `/exit` is the only input it holds.
  The endpoint is read again immediately before the confirming Enter and must still classify the agent `alive`, and on Herdr it must still pass the [live task-attribution guard](#live-herdr-task-attribution); an ambiguous, unreadable, or missing read refuses with the picker left as it was.
  The screen is read again immediately before the confirming Enter, and the postcondition is the ordinary agent-gone proof.
  A picker that was already open when `exit` began is first closed with the stay key and the composer is read again, so a draft the picker was hiding still refuses the exit and is preserved.
- **A live task is released with `stay`.**
  `fm-control <task> stay` sends one Escape, only while the recognised picker is the visible screen, and then requires a readable viewport that no longer shows it and an endpoint that still classifies the agent alive.
  Escape is the picker's own cancel key and is bound to the same handler as its Stay row, so the agent keeps running and its composer is usable again.
  A refused `exit` leaves the `state/<id>.control-exit` marker it wrote before typing `/exit`, so a person who answers the picker by hand still ends the session as deliberate.
  Closing the picker with `stay`, or with the stay key `exit` sends to a picker that was already open, cancels that exit, so the close removes the marker when it names the task's current busy generation and leaves a marker from any other generation alone.
  A cancelled exit therefore never suppresses the session-end auto-relaunch of an agent that keeps running.

Every other case keeps the refusal and names how to close the picker: a task whose state is not done, a state that cannot be read, a busy record that does not read idle (busy or unknown), unread steering in its inbox, a secondmate, any other harness, and `relaunch`'s own stop.
The state read happens only while the picker is showing, is bounded by `FM_CONTROL_CREW_STATE_WAIT`, and skips the forge read.
`stay` sends nothing on any screen that is not exactly the recognised picker, on any harness other than Claude, or to a stopped agent.
It never sends Ctrl+C or Ctrl+D, which the picker is configured to treat as an exit request.
For a remotely placed secondmate, the parent routes `stay` to the owning host's ordinary local control plane, which verifies those same postconditions there; no local endpoint is touched by the parent.
The [remote operation guide](remote-secondmates.md#release-a-background-task-exit-picker) describes the retained route and steering behavior.
The [verification record](verification/runtime-backends.md#claude-background-task-exit-picker) states what is measured and what is read from the vendor's source.

## Transactional relaunch

`relaunch` runs as a transaction with a journal at `state/<id>.control-relaunch`, the prior record preserved beside it, and a ship or scout's prior instructions preserved when a progress note is appended.

1. **Resolve the profile.**
   An explicit `--harness`, `--model`, or `--effort` wins.
   Otherwise a `kind=secondmate` task re-resolves its durable `config/secondmate-harness` pin, including that file's optional model and effort tokens, exactly as every other respawn does - so setting the pin and relaunching is the ordinary way to move a secondmate's runtime.
   A ship or scout keeps the harness already recorded for it, because that harness comes from firstmate's dispatch-profile judgment at intake and must not be silently re-read from configuration.
   A recorded raw-command basename that differs from its resolved adapter cannot reproduce the command actually running, so relaunch refuses before the checkpoint unless the caller passes an explicit `--harness` to choose the replacement runtime deliberately.
   A harness change resets model and effort unless they are named too, because a model chosen for one adapter does not transfer to another.
   `--claude-debug` is off by default, refused unless the resolved replacement harness is claude, and passed through to the launch; the [`bin/fm-spawn.sh`](../bin/fm-spawn.sh) header owns what it turns on, including the diagnostics file that names the signal of the next stop.
   A Claude or Pi replacement must also pass the home's [worker account pin](configuration.md#worker-account-pin-configclaude-account-configpi-account), so a pin that no longer resolves or is signed out refuses before the old agent stops.
   Claude replacements also honor the home's [Claude launcher](configuration.md#claude-launcher-configclaude-launcher) preflight.
   The resolved replacement is also subject to the home's [session launch policy](configuration.md#session-launch-policy-configsession-launch-policy) before checkpointing.
   Model resolution and selected-entry catalog preflight follow the [fleet model-index contract](configuration.md#fleet-model-index-configmodel-indexjson) before the old agent stops.
   A replacement model that a newer model of its own family and tier has passed is refused before the old agent stops, unless it is the model the task already records or `--captain-model-pin <model-id>` names it exactly; the pin is passed through to the launch, and [model freshness](configuration.md#model-freshness) owns the gate.
   Omp replacements must pass the [launch owner's billing-route admission](../bin/fm-spawn.sh) for explicit, recorded, indexed, and secondmate-pinned model selections before checkpointing or stopping the old agent.
   A dsh replacement must pass the executable probes and concrete DeepSeek model admission before the old agent stops, so a replacement with no DeepSeek model id refuses there rather than after the stop; [the dsh adapter reference](../.agents/skills/harness-adapters/references/harness/dsh.md) owns those checks without a version pin.
   A plain relaunch of a secondmate already running dsh never discards its conversation: when config/secondmate-harness names no model and no effort, or names the recorded ones (a role compares by the model it resolves to), the replacement keeps the recorded model and effort and resumes; when it names a different model or effort, the relaunch refuses before the old agent stops, naming both profiles, and an explicit `--model` or `--effort` that differs from the recorded profile starts a fresh conversation instead.
   Otherwise a configured dsh harness that names no model carries the calling DSH session's bound model, read through `bin/fm-dsh.py own-model` exactly as a spawn does, and refuses naming the missing model configuration when no live record supplies one.
   An explicit `--harness dsh` keeps the recorded model of a task already running dsh, and needs `--model` when it moves a task onto dsh; an explicit `--model` equal to the recorded one, or a role resolving to it, without `--effort` keeps the recorded effort, so the same conversation resumes.
   Ship and scout replacements also pass the [worker tool exclusion checks](configuration.md#worker-tool-exclusions-configcrew-exclude-tools) at this step.
2. **Check replacement admission, then checkpoint.**
   The control plane checks the launch owner's read-only backlog admission before appending a note or stopping the old agent, so a predictable held or dependency-blocked replacement refusal leaves that owner intact.
   [`bin/fm-backlog-transition-lib.sh`](../bin/fm-backlog-transition-lib.sh) owns the shared rule; both control and direct replacement launch recheck it.
   The recorded worktree must exist and be a worktree root; its head and dirty state are recorded.
   A ship whose recorded worktree is gone is the one exception, and only through [Relocating a task whose worktree is gone](#relocating-a-task-whose-worktree-is-gone).
   For a `kind=secondmate` task, the home's identity marker must match and its child records must be readable, so a relaunch can never strand child work behind an unreadable home.
   A secondmate's own crewmates run in their own endpoints and outlive its relaunch; the relaunched secondmate reconciles them from its home's durable records at startup.
3. **Record the note.**
   A ship or scout relaunch requires `--note`, because the replacement inherits the local copy but none of the conversation; the note is appended to the instructions it reads.
   A secondmate relaunch does not require one and never rewrites its standing charter.
4. **Stop the old agent** through the `exit` verb, with its postcondition.
   Before the stop, a Claude replacement must pass the [Claude API key guard](configuration.md#claude-api-key-guard), so a relaunch whose replacement an Anthropic credential would reach refuses while the old agent and its instructions are untouched.
   The exit verb writes `state/<id>.control-exit` bound to the busy generation before it types the exit command.
   A known non-delivery (`send-failed`) removes that marker before refusing; this includes the [Herdr pre-Enter proof refusals](herdr-backend.md#claude-composer-proof).
   A completed exit retires the busy record, so the session-end tick already skips it; the marker covers an exit whose command was delivered but whose agent did not stop within the exit wait, and `bin/fm-session-end-relaunch-lib.sh` owns how a later tick reads it.
5. **Launch the replacement** through its single owner, `bin/fm-spawn.sh --relaunch`, which uses the checkpointed worktree without allocating one, adopts the recorded endpoint when it still exists, clears the previous harness's per-task wiring, and arms a fresh busy generation.
   When the recorded endpoint is proven gone rather than merely idle or unreachable, the launch owner creates one fresh endpoint in that worktree and republishes the binding, subject to the backend policy in [Reclaiming a task whose endpoint is gone](#reclaiming-a-task-whose-endpoint-is-gone).
   A relaunch of a governed task is not a new scope declaration: when the record names its slot manifest, the relaunch adopts that recorded manifest and never runs the project's provisioner (`fm_slot_adopt_check` in `bin/fm-slot-provision-lib.sh` owns the decision).
   After the project renews the durable slot record (a forward merge plus a scope refresh), the task record still holds the old identity and adoption refuses `base_mismatch` or `scope_mismatch`; [Re-recording a renewed slot identity](#re-recording-a-renewed-slot-identity) is the supported step that renews it.
   The manifest must belong to this task's own copy, branch, base and scope, and the existing copy-custody owners must agree, or the relaunch refuses by name before the agent is stopped, with the manifest, record and copy unchanged.
   When the provisioner keeps both a durable and a legacy record for the copy, the recorded pointer must name the durable one and the two must agree on owner, branch, base and scope; a creation timestamp is not compared.
   The recorded pointer, when named like a provisioner record, must sit in one of the two record stores the relaunch computes from `CODEX_HOOK_STATE_DIR` and `WORKTREE_LIFECYCLE_STORE_DIR`; any other store refuses as `manifest_store_unknown`, so relaunch with the store configuration the task was provisioned with.
   `bin/fm-spawn.sh` checks the adoption again after the stop, the wiring rewrite and the record publish, just before it delivers the launch.
   If that second check refuses, the wiring and the task record were already written by the relaunch, and the recorded manifest and scope are still unchanged.
   On the adoption route, the task's own out-of-scope commits and uncommitted edits never block it, never change the recorded scope, and are printed as a labelled drift report by both `fm-control relaunch` and `fm-spawn --relaunch`.
   When `STATE` is a directory and the write succeeds, each run also writes the complete report to `state/<id>.drift-report.txt`; when more than a bounded sample of `uncertain,ignored` (git-ignored or generated) paths changed, the printed report then shows that sample, their count and the file's path, and every other path, each `proven` one included, is always printed.
   With no such directory, or when the write fails, the complete report is printed instead.
   Each later report whose write succeeds replaces that file.
   A report that could not be produced replaces it with its one-line reason, and a failed write leaves the earlier file in place.
   A session-end relaunch wake that quotes one report's count can therefore name a file whose list differs from that count.
   A path that reaches `HEAD` only through a merged side branch is labelled `uncertain`, never `proven`, and the launch artifacts Firstmate wrote (named by `state/<id>.wiring-sha`) and its `<artifact>.fm-kept.<time>.<n>` kept copies of them are not listed.
   A relaunch through `bin/fm-control.sh` that succeeds also removes that task's own `state/.session-end-refusal-<id>`, so a later death is a new cause; a hand-run `bin/fm-spawn.sh --relaunch` does not clear it, which is the documented manual-relaunch limit.
   A pool slot that another task claims refuses the relaunch by name (`custody_slot_claim`), unless that task's own record places its copy strictly inside the slot; a relaunch checks no other peer claims beyond that.
   The residual: Vernant's push-time `owned_paths` gate stays the control for what the task may push.
   An adopted relaunch keeps a launch artifact the worker edited since its last launch (its settings or plugin) byte for byte beside the fresh wiring instead of deleting it.
   Only the settings file is merged, so the edits of any other kept launch artifact (the OpenCode plugin) are kept aside and recoverable, not effective, and the relaunch prints one `WARNING` line naming the set-aside path.
   Of the kept settings, only the worker's hook entries (not this task's own Firstmate hooks) and its allow, deny and ask lists reach the active settings file; no other key does, and the kept copy stays byte for byte at its kept path.
   When the kept settings do not parse, a tracked file's staged version, else its committed version, is the base for that merge; an ignored file has no such version, so protections that exist only in its unparseable bytes are not effective.
   A relaunch with no recorded manifest, a relocation to a replacement copy, and the recovery of a first provisioning that was refused keep the provisioning route, where `fm_slot_foresee_refusals` names a foreseeable refusal before the stop.
   On the provisioning route, the task's own uncommitted edits, even inside the owned paths, refuse with `dirty_worktree` (commit them first), and its committed out-of-scope work refuses as `scope_mismatch`; both print the drift report.
   A non-relocating relaunch with no recorded manifest asks the same copy-custody owner before the stop, before the provisioner runs and before the launch is delivered, so a clean copy another task's record or claim holds is refused by name; the recovery of a refused first provisioning never takes the primary clone's provisioner for a copy that lacks the script.
   For a provisioner with neither a read-only manifest check nor a same-owner arm, `fm_slot_foresee_refusals` names an existing durable or legacy record at the provisioner's own record paths as `manifest_exists` before the stop.
   That early refusal recognizes a same-owner arm only by the text `_same_owner_outcome` in the script, a compatibility limit: a provisioner with the same logic under another name is refused early too, and its refusal text says so.
   A committed own out-of-scope change is refused as `scope_mismatch` naming every such path with the drift report, and a `manifest_exists` refusal names the collision file, so a cleared collision permits one new automatic attempt.
   `bin/fm-session-end-relaunch-lib.sh` owns why the automatic session-end relaunch does not retry a refusal whose cause is unchanged.
6. **Preserve runtime-bound status authority where supported.**
   The endpoint's runtime may bind pane status to one session identity; the launch owner preserves it only when that runtime records a reference the replacement adapter can consume, and otherwise launches the ordinary fresh session.
   This reference is a launch input, never authority to send, close, or act on the pane.
   [`docs/herdr-backend.md`](herdr-backend.md#agent-status-authority-and-relaunch) owns the mechanism and measured behavior.

Switching harness is therefore one ordinary relaunch rather than a separate mechanism.

### Inspecting a bare native restore

Herdr can resume a live omp harness after reboot without the Firstmate launch command.
That native restore is unmanaged: neither its resume path nor the original launch message proves which conversation the live process currently owns.
Only the explicit [omp session-record repair](#repairing-a-restored-omp-session-record) can later authorize lifecycle control for it.
`bin/fm-reboot-recover.sh` inspects only the current home's recorded Herdr ships, scouts, and local secondmates and reports unmanaged live launches without lifecycle input or task-record mutation.
The script's [header and help](../bin/fm-reboot-recover.sh) own invocation, bounded-scan scheduling, and its durable cursor.
Deferred startup inspection follows the existing bootstrap sweeps, which keep their recovery responsibilities.
The watcher repeats the bounded scan to catch panes restored only after a viewer attaches and emits each sweep's diagnostics as an independently keyed `check` wake.
A bounded scan reports a task's notice once per verdict and restored-agent identity (pane, PID, and start time), so an unchanged unmanaged agent wakes Firstmate once rather than on every scan; `state/<id>.reboot-notice` holds that last notice, and relaunch and teardown remove it.
The unbounded startup sweep always reports.
Remote secondmates, other backends, missing agents, and stopped agents retain their existing recovery owners.
Unreadable endpoint inspection is reported as a task-specific failure without lifecycle action, not silently treated as a missing or stopped agent.
The sweep never discovers other homes' panes or recursively enters a secondmate home.

The [control script's header and help](../bin/fm-control.sh) own its inspection-only relaunch option and argument exclusions.
Under the task's control lock it inspects the live launch and reports unmanaged proof without interrupting, exiting, checkpointing, noting, or replacing the agent.
It leaves managed and stopped agents untouched.
Unknown versioned proof refuses.
A legacy record (empty `launch_proof`) keeps exit and relaunch, so inspection reports an unpinned legacy omp as `legacy record; exit and relaunch are allowed` rather than unmanaged, and other legacy-unproven proof skips.
The bounded sweep reports that legacy notice once per restored-agent identity, like an unmanaged notice.
Drafts, busy state, task instructions, profile axes, charters, child records, and unlanded work remain unchanged.

### Repairing a restored omp session record

Run `FM_HOME=<home> bash bin/fm-control.sh <task-id> adopt` to repair a local Herdr omp session record after a restart.
Only the actual lock-owning main Firstmate may run it: a worker, the supervision branch in any posture, or a session that does not own the home's lock is refused without changing the record, under the same rule as `authorize-continuation` and `reassociate`.
The [control script header](../bin/fm-control.sh) owns the five required proofs, exact fields, locks, publication, and refusal contract; [the launch-proof library](../bin/fm-launch-proof-lib.sh) owns pane and foreground-process attribution.
The command writes only the session record, never unlocks a session, modifies a project, sends keys, or starts or stops an agent.
It preserves the recorded task session file and requires the pane's omp session-file reference to identify that same persisted file; a missing task session field can be initialized from that reference.
A stale registration alone grants no authority.
The resolved foreground process must also be omp by its readable process name or argv[0], so a registration that outlives its agent cannot make another program or another harness's agent in the worktree a lifecycle target.
Only a resolved foreground process with a positively readable environment without a usable launch pin is a repair candidate.
A matching or different usable pin, or an unreadable environment, refuses before staging the record, because a pinned process's extension may rewrite the record during repair and an unreadable environment cannot rule that out.
A record that already names the resolved foreground PID is refused unchanged, and the refusal says the record already names that PID, so a repeated `adopt` after a successful repair is reported as such.
That covers a record an earlier `adopt` wrote, a healthy activation for the resolved foreground PID, the extension's own empty unproven mark (written on shutdown, before a switch, or after a failed start), and an activation naming another file (a different conversation).
A record naming another live omp process is refused unchanged too, because that process's extension rewrites its record by rename and without the control locks.
Herdr still registering the original task file never overrides that evidence.
A recorded PID that is gone, or that a process other than omp has since reused (for example after a reboot), does not block repair, even when that process is another harness's agent.
Publication renames the new record into place only while the record still holds the bytes the proofs were gathered from; a changed record refuses.
Every refusal names the missing proof, and no refusal lowers the workspace or duplicate-pane requirements.

**This widens what authorizes lifecycle control: a re-stamped record can become managed without the original launch environment pin.**
Lifecycle readers recheck the adoption proofs and the same live PID and session file before using that alternative authorization, so a workspace claimed by another task, a duplicate pane claim, or a changed generation still refuses even after a successful repair.
After a permitted repair, a newly unreadable environment still reads `unknown` and authorizes nothing, while a different launch-generation pin refuses the alternative authorization at every recheck.
This is an explicit repair, not an automatic restart fix: the omp extension's launch-generation recovery and empty-session classification are unchanged.

**Residual risk:** nothing watches which conversation an adopted process runs.
The omp extension rewrites the record on every conversation switch only for a launch-pinned process, and an adopted process has no pin.
An adopted record therefore relies on Herdr's session registration until the extension records switches without a launch pin.
A switch to a personal conversation that Herdr has not yet registered is not seen, and the record can still read as managed.

### Live Herdr task attribution

`bin/fm-launch-proof-lib.sh` owns launch attribution, and runtime lifecycle paths to a live Herdr agent use one shared positive task-attribution guard before lifecycle input or a relaunch checkpoint, note, or record mutation.
A recorded endpoint or matching cwd alone never proves live task ownership; the explicit [omp repair route](#repairing-a-restored-omp-session-record) combines them with independent process, unique-claim, generation, and session-file proof.
The stopped-agent exception requires process-backed absence even when Herdr has not registered an agent; a live process still requires launch attribution, and unreadable process evidence refuses recovery.
Only managed launches authorize ordinary interrupt, exit, busy-exit, and relaunch of a record with `launch_proof`.
A record published before launch proofs existed (empty `launch_proof`) keeps the earlier rule: its live agent at the validated endpoint is attributed without a pin, and its relaunch publishes a proven launch.
New Herdr launches on every harness record `launch_proof=env-v1` and put the recorded `spawn_gen` into the agent's `FM_SPAWN_GEN` environment, **not** the persistent pane shell.
The staged launch runs in a subshell of the destination pane shell, preserving its raw-command syntax without leaking the incarnation into later bare resumes.
Every launch crosses an `env -i` boundary; without `config/launch-env-allowlist` a clean instance of the destination pane's own shell runs it, and an enabled allowlist still selects the POSIX-sh boundary.
`tests/fm-spawn-herdr-launch-shell.test.sh` exercises these shell and environment boundaries through staged launch delivery.
The unique ancestor-most non-shell process in the foreground group supplies the live PID; kernel ancestry excludes launcher shells and helper workers.
A process that Herdr lists but the later process table lacks has already exited and is dropped; a vanished agent, a broken chain, or two agents still read `unknown`.
On the ordinary launch-proof route, the kernel environment read from that PID must contain a nonempty `FM_SPAWN_GEN` exactly matching the recorded `spawn_gen`.
That matching live pin proves the launch incarnation, including interpreter-based harnesses and older records without a launch-proof field.
For omp, the existing worker extension, local-secondmate watcher, or explicit repair must also record the current session file and live PID for that task.
Argv and text embedded in other environment values never supply incarnation evidence.
Without the matching pin, an omp process is unmanaged, including Herdr-native `omp --resume`, unless its repaired session record passes the [full adoption proof](#repairing-a-restored-omp-session-record).
Resume arguments, native session-file headers, original launch briefs, task inbox paths, actual cwd, and current Herdr session registration never substitute for current-session proof on their own.
For a launch-pinned omp process, an in-process switch to a personal conversation is unmanaged even when the PID, argv, environment, and original task session file are unchanged.
An adopted process has no pin, so this switch protection does not cover it; see the [residual risk](#repairing-a-restored-omp-session-record).
Every other recorded harness remains unknown with missing or mismatched pins.
Unreadable environments, ambiguous foreground identity, and unsupported launch-proof versions also remain unknown.
Neither unmanaged nor unknown proof authorizes lifecycle action for a record with `launch_proof`.
Every Herdr replacement must have matching managed-launch proof, including current-session proof for omp, before transaction completion.
The normal failed-launch and published-record reconciliation rules below still apply.

The omp task record binds its initial session pathname once per launch generation and updates the active pathname and PID synchronously on session activation or switch, including before JSONL persistence under an existing canonical session directory; managed authority still requires persisted task and active files identifying the same file.
The shared attribution guard requires that active file to resolve to the recorded task file for the identified live PID and matching launch generation, proved by the live environment pin or by the guarded [adoption route](#repairing-a-restored-omp-session-record); missing, invalid, or personal-session proof refuses lifecycle action.
Session shutdown and pre-switch callbacks invalidate the active proof before replacement; returning to the recorded task session restores attribution, while workers without the extension remain unmanaged unless repaired by `adopt`.
Cancelled or rolled-back switches and branches restore the predecessor proof only after omp's session transition settles and only if no newer transition or shutdown intervened.
Every proof callback requires a unique registered top-level session sharing its context's session manager, and settled restoration rechecks that owner, so delegated or unregistered sessions cannot mutate the parent proof without relying on a context agent field.
The proof installer uses the live registry exposed by omp's extension API rather than importing an on-disk SDK package.
[`tests/fm-omp-harness-watch.test.sh`](../tests/fm-omp-harness-watch.test.sh) covers session transitions and child preservation with both minimum-runtime and newer context shapes; [`tests/fm-omp-task-session-live-e2e.test.sh`](../tests/fm-omp-task-session-live-e2e.test.sh) provides the installed-runtime refresh command without model calls.
This inspection does not change Herdr's session-wide auto-resume setting.
The [Herdr restart guide](herdr-backend.md#restart-and-liveness-behavior) owns that decision and its scope.

### Recovering an exited instruction owner

Restoring an exited owner to reconcile instructions is not permission to advance held or dependency-blocked work.
The [`bin/fm-control.sh`](../bin/fm-control.sh) header owns the reconciliation-only option and its admission limits; [`bin/fm-dod-lib.sh`](../bin/fm-dod-lib.sh) owns the replacement's current instruction contract, which supersedes historical execution instructions.
The task's recorded recovery scope survives ordinary and automatic replacement, including a session-end replacement after a genuine dependency completes.
The actual lock-owning main Firstmate must run `fm-control <task-id> authorize-continuation` after reconciling the real restrictions.
This metadata-only operation holds the lifecycle lock before the metadata lock, revalidates the local regular task record and recovery field, requires readable automatic-backlog ordinary admission, and refuses a pending authoritative close.
Missing, foreign, or dead session ownership, a worker, and the supervision branch in any posture cannot authorize clearance.
It does not start a worker or send conversational text.
After clearance, send a new continuation instruction with `fm-send` to a live owner, or use ordinary `fm-control <task-id> relaunch --note ...` for an exited owner.
When the task has open keyed decisions, that send states its choice, `--resolve-key <key>` or `--answers-none` (rule: the [`bin/fm-send.sh`](../bin/fm-send.sh) header, "Decision closure").
An `fm-send` message never clears recovery by its text.

### Reassociating a task with a replacement copy

A worker sometimes moves a task's work into a fresh local copy: it bundles the work, cuts a new copy with the right owned paths, carries the work over, and starts one fresh validation run there.
Until the record follows, `worktree=` still names the old copy, so `bin/fm-crew-state.sh`, the watcher's write probe, and every landing path read the old copy and its old run.
`relaunch` cannot fix that, because it deliberately reuses the recorded copy.

The actual lock-owning main Firstmate runs `fm-control <task-id> reassociate --worktree <replacement-copy> --note <why>`.
It updates metadata and preservation refs only: it never stops or starts an agent, closes an endpoint, aborts a run, or deletes, resets, or returns a copy.
It takes the task's lifecycle lock, then the shared Treehouse project lock, then the record lock, and revalidates the record under them.

It refuses without changing the record, instructions, or copies when:

- the caller is a worker, the supervision branch in any posture, or a session that does not own the home's lock;
- the task is a secondmate, a remotely placed task, or an Orca task, whose recorded `orca_worktree_id=` binds the copy Orca created;
- a recorded GitHub PR has no full recorded `pr_head=` and no readable forge head, either head is missing from Git or not an ancestor of the replacement's HEAD, or a successful forge response is malformed; other forge providers retain the recorded-PR refusal;
  The proof checks both the recorded head and the current forge head when reachable, regardless of whether the PR is open, closed, or merged, and retains the PR identity rather than treating closure as permission to lose its history;
- a pending backlog close or an unfinished relaunch transaction exists: a readable regular journal naming this task is closed when `phase=complete`, when `phase=failed:*` records `rollback=prior-record-kept`, `prior-record-kept-agent-dead`, or `instructions-restored`, or when `phase=failed:*` records `rollback=instructions-restored-agent-alive` or `instructions-restored-agent-state-<state>` with a suffix matching `[A-Za-z0-9._-]+` and the backend now proves the agent stopped or the endpoint missing;
  The rollback markers prove the prior task record was retained. The first three add no liveness check, so a live worker reassociates as it would with no journal. The last two left an agent observed alive or not proven stopped, so a live, ambiguous, unverified, or unreadable agent state refuses with the journal and records unchanged.
  Both `none-new-*` markers, missing or unrecognized rollback evidence, unreadable or symlinked journals, another task's journal, and every other unfinished phase still refuse;
- the task is a ship whose recorded copy no longer exists: reassociation re-points a live copy and is never a vanished-copy recovery, so the refusal names relocation through `relaunch --worktree`, which runs the lease proof in [Relocating a task whose worktree is gone](#relocating-a-task-whose-worktree-is-gone);
- the task has no regular `brief.md` to carry the note, the record already names the replacement copy, or the record carries more than one `kind=` line, more than one `branch=` line for a ship, or a `project=` that is not a directory;
- the replacement copy is not an isolated worktree root of the project's own repository, or is the project or primary checkout itself;
- a ship's replacement copy has a detached HEAD, or any brief `Ship branch:` line disagrees with the recorded branch, even when the replacement keeps that branch;
- either copy equals, contains, or is contained by another task record's `worktree=`, `home=`, or `prior_worktree=` in this home or any locally registered home, other than a record named with `--also` in the same call, which the joint route below checks instead; physical paths are compared, including aliases;
- either copy overlaps a managed pool worktree whose owner claim names another task or cannot be read;
- the existing current copy, a pool slot it leaves, or a prior copy inside such a slot is not a Git worktree root, has uncommitted or untracked-unignored changes (the refusal names them), cannot be inspected, or the current copy does not share the project's Git ref store; the dirty check is teardown's, from [`bin/fm-task-copy-lib.sh`](../bin/fm-task-copy-lib.sh)'s `fm_task_copy_preserve`, so only untracked `.claude/` contents, the exact `.fm-grok-turnend` and `.fm-kimi-turnend` files, and the paths of the task's own copies nested inside are exempt;
- any of those HEADs cannot be durably held in custody and verified in the project's shared Git ref store.

Two or more live ordinary records can name the same pool slot root while each task's real copy is nested in that root.
No order of single reassociations works for them: whichever record goes first, the other record's `worktree=` is the enclosing root and overlaps the first replacement copy, and the first record's new `prior_worktree=` then overlaps the second replacement copy.
Re-point them together with `fm-control <task> reassociate --worktree <copy> --also <other-task>=<other-copy> [--also ...] --note <why>`.
One call takes each named task's lifecycle lock, then the shared Treehouse project lock, then each record lock, and every named task must be a ship or scout of this home and of one project.
It proves every named record before it writes anything, with the checks listed above run for each task against that task's own copy, head, branch, recorded PR head, and instructions file.
Every refusal names the task it belongs to and the proof that is missing, and a refusal changes no record, no instructions file, no claim, and no copy.
The named tasks may overlap one another only through the root they leave: each task's current copy may be that root and each replacement copy may sit inside it, but replacement copies never overlap one another, and nothing else a named task records may overlap another named task's copies.
Every other record is checked as in a single reassociation, so a third live record on the root refuses, naming itself, until it is named with `--also` as well.
Each head is held in custody under that task's own id, and only after every named record's copies have been checked.
A named task whose replacement copy lies inside the root keeps its slot claim, and one whose replacement copy lies outside releases it, as in a single reassociation; a root left without a claim is claimed for the first named task whose replacement copy lies inside it.
The claims, the instructions files, and then the records are published together, and a failed write restores every record, instructions file, and claim already published, so no named task is left half moved; the custody refs stay.
A task whose replacement copy is nested in the root ends as an ordinary nested record that names the root as `prior_worktree=`, exactly as a single reassociation leaves it; a task that moved outside the root names it as `released_worktree=`.
Each nested record then names the root as preserved custody, but a record that has left the root for its own copy nested in it no longer owns the root, so ordinary `bin/fm-teardown.sh` of one of them takes the peer-slot route in the nested-copy rule below, which removes only that task's own proven copy.

When finished and parked ordinary tasks both record the same pool slot root, reassociation cannot go first: the other root record overlaps the replacement copy and may still claim the slot.
Before retiring a record that still holds the slot's Firstmate claim, or any record when the slot carries no claim, Treehouse's state must durably lease the slot under the existing [`fm_task_copy_pool_slot_held`](../bin/fm-task-copy-lib.sh) proof.
An absent claim counts as ownership for this protection, as it does for teardown's slot-owner check.
An unleased slot refuses with the command to lease that exact slot in place without changing its contents.
An unleased slot in a [superseded pool folder](configuration.md#superseded-pool-folders) with exactly one other root record does not refuse when the installed treehouse has `lease --path`: once every refusal check has passed, and before anything is removed, teardown leases it by its exact path for that record, so a close that refuses leaves no new lease.
A recovered-state lease has no supported non-forcing replacement on Treehouse 2.3.1-fm; retain the records and copies and report the slot, state file, lease holder, and installed version for operator recovery rather than returning the slot to change its lease.
When exactly one other root record names the slot, the command names it as the lease holder; when several do, it names none, lists every candidate with its last recorded status line, and the operator selects the live one.
This prevents another allocation from resetting the parked copies between cleanup and reassociation, while the remaining record still names only the root.
A finished root record whose slot claim already names another task, such as a slot an ordinary spawn handed on under a process-only lease, no longer owns the slot: it keeps teardown's existing reassigned-slot cleanup, retiring records-only with no lease proof, and leaves the claimant's record, claim, branches, and copy untouched.
Like a shared root record, a ship on that route must have its own recorded PR confirmed merged or its recorded branch proved landed; the claimant's copy, HEAD, and dirt are never judged, and an unproved ship refuses with its records in place.
Then run ordinary `bin/fm-teardown.sh <finished-task>` in that record's owning `FM_HOME` first.
The shared-root route reuses record-only retirement: it closes the finished task's endpoint and records, releases only that task's Firstmate claim beside the slot, and never returns the slot or touches its contents, nested copies, or branches.
Slot-wide run/process cleanup is skipped; when the retiring record names its own nested copy, only that copy's identity-proven parked pipeline run and its proved leftover processes are concluded (a launch agent rooted in it refuses instead) after the ordinary per-copy record clearance proves no other record names it, and that copy's ordinary non-forced safety check runs again before the claim or record is released; task-owned temporary resources retain their existing cleanup behavior.
It leaves Treehouse's durable lease intact and skips post-cleanup branch pruning.
A ship whose record names the shared root must have its own recorded PR confirmed merged or its recorded branch proved landed independently of that root's HEAD and dirt.
A scout still needs its regular nonempty report and the ordinary completed decision inventory; it needs no branch.
With three records sharing the slot, retire each finished root record this way, including a finished branch-less scout.
A finished record whose copy is nested in the slot also uses record-only retirement while another ordinary record still names the enclosing slot root; its nested copy is never returned or removed, and a ship's nested copy keeps the ordinary dirty and landed-work proof on that copy itself, so a merged PR does not waive later local commits or tracked edits.
Then reassociate the remaining task to its real nested or external copy with `bin/fm-control.sh <remaining-task> reassociate --worktree <copy> --note <why>`.
The existing component-aware exclusivity proof still requires finished nested scout records to retire first when they overlap the old root, even if their copy is disjoint from the replacement.
Do not retire an unfinished task to clear custody: it keeps its record and claim until its own delivery proof passes.
Before any forced Treehouse return of a Git directory, whether or not it is a pool slot, teardown also checks that directory's Git worktree registrations and refuses a nested copy that is not one of the retiring task's proven copies, naming each such copy, unless the foreign-copy proof below releases it or the held-copy rule below leaves it standing; `--force` does not waive that custody proof.
A child-worktree removal that hits this refusal stops there, with no `rm -rf` fallback, and a path that cannot be canonicalized is refused the same way.
The refusal prints the reassociate command with `FM_HOME=/path/to/owning-home`, because the owning task's record may live in a different home than the one running teardown.
A secondmate home that is a pool slot, and each descendant secondmate home, gets the same check before any endpoint, child, or record is touched.
When an active task record owns that copy's work, including the retiring task itself while its record still names the slot root, reassociate that task to the copy first.
When no active record owns it, such as a finished record's nested copy left after records-only retirement or a worker's own `.claude/worktrees/` copy (Vernant's `start_task_worktree.py` creates and locks one), a teardown of a ship or a scout that returns the pool slot releases it itself once it proves all of these, in [`bin/fm-teardown-nested-lib.sh`](../bin/fm-teardown-nested-lib.sh):
- No other active task record names the copy, even through a symlink alias.
- No process outside this teardown runs in the copy, and no live process outside this teardown is the launcher named in its lock. A process is this teardown's own when it, or an ancestor by parent chain, has a cwd exactly at the task's worktree, the slot, a nested copy of the task, or the task's scratch directory and passes the ownership proof the teardown header's Fix 2 owns; a cwd alone never makes a process, or its children, teardown's own. A launcher pid that started after the lock file was written is a recycled pid and owns nothing.
- Retire sends TERM, recording each signal like the others, to each launcher and each process in the copy that is this teardown's own, whatever its cwd, and waits briefly. One that is still alive keeps the copy, and the refusal names its pid. Retire sends no KILL. A process that is not this teardown's own is never signalled: it refuses the release, and the refusal names its pid.
- It is a clean worktree root, and each ignored file it holds is either regenerable machinery (the allow-list in `teardown_preservable_ignored`) or copied with its SHA-256 into the task's data directory at `data/<task-id>/nested-copy-preserved/` before removal.
  A foreign copy that holds any other ignored file is held instead (see Held copies) wherever the held-copy rule applies, and is preserved and released as just described wherever it does not.
- Its work passes the script header's landed-work test or attended recorded-bundle exception.

A copy locked by Vernant's creation lock is released and removed by Vernant's own driver, `scripts/git-stability/closeout_pr.py --cleanup-worktree <copy> --execute-cleanup`, run from the slot; an unlocked copy is removed with a plain non-forced `git worktree remove`.
A copy that passes neither the landed-work test nor the header's attended recorded-bundle exception stays, and teardown writes the reason.
The task's own nested copy that Vernant's creation lock holds takes the same driver route in place of a forced removal, once it also passes the record, process, launcher and ignored-file proofs above; an own copy that is not locked is removed as before.
Removal deletes the copy's checkout and the allow-listed ignored files in it (symlinks, virtual environments, `node_modules` and tool caches, `.DS_Store`, Firstmate's hook files, regenerable build caches such as `.next`, `*.tsbuildinfo`, `graphify-out`, `.import_linter_cache`, `.tac/tmp` and `.tac/uv-cache`, graft's generated `graft/` and `.ignore` at the copy root as `teardown_graft_generated` defines them, and anything ignored under its `.claude` and `.opencode` trees).
Every other ignored entry, including durable `.tac` state such as `.tac/loop-state`, is preserved as the proof above requires, just before the copy is removed.
Removal therefore loses no unique content, because it is preserved; no commit, because the work passes the landed-work test or the header's attended recorded-bundle exception; and no tracked change, because the clean proof refuses one.
The clean proof skips untracked files under `.claude` only; the ignored-file proof skips ignored files under `.claude` and `.opencode`; plain `git worktree remove` still refuses a copy that holds an untracked file.
On the pool-slot route the release runs before the final project-lock wait, so the driver never runs while the lock is held, except when teardown keeps project custody through the return.
A copy it cannot prove, an ignored entry it cannot copy and hash, a lock in any other format, a driver refusal, a half-removed copy, or a copy still registered afterwards refuses exactly as above unless the held-copy rule below applies, and `--force` waives none of it.
A nested copy that no teardown ever reaches, because its slot is never returned, falls to the [nested task copy sweep](configuration.md#nested-task-copy-sweep-configcopy-budget), and the header of [`bin/fm-copy-sweep.sh`](../bin/fm-copy-sweep.sh) owns which copies it removes and which it holds, including the locked copies it may release through Vernant's closeout driver once that copy's launcher is proved gone.
[Friction ledger](configuration.md#friction-ledger) owns the typed `REFUSED:` envelope a policy refusal of a copy prints, with its completing command or human-only question, and the plain `error:` a failure to read state prints instead.

**Held copies.**
A foreign copy that cannot be released does not stop the task that is closing from closing.
This holds when the task's own copy has passed the ordinary landed-work test, and every foreign copy that would stop the slot's return is clean, owned by no record, no process and no live launcher, and held back only by ignored files that exist nowhere else or by a HEAD that is not proved landed.
Teardown then closes the task: it moves the backlog item to Done with the merged evidence, removes the task's own record and runtime state, and removes only the task's own nested copies that the proof covers.
An own nested copy that holds another Git repository (a nested clone, a linked worktree of another project, or a bare repository other than one whose every file the copy's own repository tracks and holds unmodified, with no index flag such as assume-unchanged or skip-worktree hiding an edit, which is landed content) is not removed: the close refuses before it removes anything and names the repository, because no ref would keep that repository's commits.
It does not return the slot, and it does not touch the slot's claim or any foreign copy; it never deletes, moves, rewrites or changes the mode of anything inside one.
Before it removes anything, it reserves the slot under a durable lease in Treehouse state, exactly as an ordinary return does, because a slot taken with a plain `treehouse get` holds only a process lease that lapses when the worker exits and a later `treehouse get` could then reset it over the held copies.
A slot that is already durably leased is not changed.
When the slot cannot be proved durably leased, or the reservation fails, the whole close refuses before it removes anything, and the output says why.
A slot in a superseded pool folder is leased by its exact path with `treehouse lease --path`: Treehouse names a pool folder from the project's origin URL and root, so repointing origin or moving the root leaves earlier copies in the old folder, and `treehouse lease <name>` resolves a slot name in the current pool only, as [Superseded pool folders](configuration.md#superseded-pool-folders) describes.
That lease keeps Treehouse from handing out the slot even if the old folder becomes current again.
When the installed treehouse has no `lease --path` (it needs treehouse v3.1.7-fm or later), the close refuses before it removes anything, with one line naming that build, and the copies stay held.
A lease that an earlier teardown took by name on a same-named slot of the current pool, and only the current-pool slot bearing the recorded slot's name, is released after the reservation and the held-copy record checks, so a close those checks refuse releases no such lease; a rerun releases it, held close or ordinary close, including when its own slot is by then leased by path.
The output lists each foreign copy it left with its reason, says that the slot return is deferred, and says that the slot is reserved under a durable lease and stays claimed.
Nothing returns the slot automatically, and teardown removes no held copy: a held copy goes on the owner's word naming it.
The [nested task copy sweep](configuration.md#nested-task-copy-sweep-configcopy-budget), when its `--apply` job is armed, also removes an unlocked copy held for commits once its HEAD is landed, and may release a copy locked by Vernant's creation lock through Vernant's closeout driver, after preserving its unique ignored files, when that copy passes the proofs the header of [`bin/fm-copy-sweep.sh`](../bin/fm-copy-sweep.sh) owns; it never removes an unlocked copy held for unique ignored files, whether or not its HEAD is landed, so that goes only on the owner's word naming it.
For each held copy the output also prints the next step for that copy's owner, which depends on why the copy is held.
For a copy held for commits on no remote: list the commits only it holds with `git -C <copy> log --oneline HEAD --not --remotes`, land them, then remove the copy and return the slot with the commands the output prints.
For a copy held for unique ignored files: review them with `git -C <copy> status --ignored` and save the ones needed, with any commits only the copy holds, before the copy is removed in any way; the output names no removal command for it, because `git worktree remove` deletes ignored files without asking.
The output shows every copy path, slot path and reason with control characters replaced by `?`, and quotes each path in a printed command with `printf %q`; the record carries the same cleaned text.

**Record-less nested copies.**
A nested worktree whose task record is gone cannot be torn down by task id, because `bin/fm-teardown.sh <task-id>` refuses first with `task record is not a regular file`.
Remove it by path from the home that holds it: `FM_HOME=<home> bin/fm-teardown.sh --copy <absolute path> [--record-id <id>]`.
The header of [`bin/fm-teardown.sh`](../bin/fm-teardown.sh) ("By-path teardown") owns what the entry proves, what it refuses, its audit record and its rerun rules.
For a copy held only by a recorded bundle, record the bundle in `data/<record-id>/preservation-bundles.tsv` with the recipe in that header; a refusal prints the record id, and `--record-id` names another one, because one record serves one copy.
When no open captain-held row names the bundle and every recorded tip, the refusal prints the exact `bin/fm-captain-hold.sh hold` command that files the call; run it, then run the same teardown again.
A refusal leaves the copy as it was, and the entry never takes `--force`.

**Kept own copies.**
A task whose own nested copy Vernant's closeout driver keeps (exit 3, `cleanup_ignored_payload_archived_tree_retained`) closes instead of refusing on every retry.
Asking the driver again can only add archives: each `--execute-cleanup` call writes one more timestamped tar of the same ignored files under the slot's `.claude/bug-evidence/worktree-preservation/` and keeps the tree.
Teardown runs no destructive step on a kept copy: it removes, resets, checks out, signals and unlocks nothing in it.
It does four things only.
(a) It proves the copy landed and clean with the landed-work test (`teardown_landed`): every line of the full porcelain status counts, and a custody ref alone does not land it.
(b) It proves every unique ignored file saved: the driver's answer is one JSON document that refuses with that reason, names this copy as the tree it kept and no uncovered path of any kind, lists at least one non-empty unique path, and names, as its last preservation entry, a restore-verified archive of exactly that many paths at an absolute path outside the copy, a regular file whose SHA-256 is the one the driver recorded; every path the driver names is an object inside the copy, judged as the driver wrote it (not empty or absolute, no empty, `.` or `..` component, no symlink in a directory component, a final symlink that resolves to something inside the copy or to its root, a trailing slash only on a real directory); and the task's own preserve, written before the driver was asked, still agrees with the copy byte for byte, and then holds every ignored file of the copy's payload and every driver-named file as well, those it lacked being copied in first, never over a byte it holds.
(c) As soon as the driver keeps the copy, it writes one record, the nested-copy sweep's driver-retention receipt `data/copy-sweep/retained/<sha256 of the copy path>`: its first four lines keep the sweep's form (lock hash, copy, identity, one sentence saying why), and `key=value` lines add `task`, `slot`, `preserve` (the task's preserve directory), `reason`, `recorded-at`, `head`, `status-sha256`, `payload-sha256` (the state the driver answered for) and `answer-base64` (the driver's whole answer).
(d) It closes the task when (a) and (b) hold, and otherwise refuses with the named reason.
The preserve of an own copy that Vernant's creation lock holds is `data/<task>/nested-copy-preserved/<sha256 of the copy path>/`, written before the driver is asked on every route, kept or released.
Before the driver is asked it holds what preservation selects, copied as for any other copy; once the driver keeps the copy, every other ignored file of the payload fingerprint (all but the regenerable class, the `.claude` and `.opencode` trees whole, symlinks included) and every path the driver names are copied in too, never over a byte the preserve holds.
An existing preserve is never rebuilt, overwritten or removed: one that still agrees with the copy (it holds the selected files, and every file it already holds that the copy still has is byte for byte the copy's) is kept as it is, and otherwise the copy goes in the next free name, in the order `<sha256 of the copy path>/`, `<sha256 of the copy path>.<first 16 characters of the payload fingerprint>/`, then that name with `.2`, `.3` and so on, so each distinct selected state keeps one preserve directory; a preserve that disagrees with the copy is never adopted into, and the record's `preserve` line names the one that holds the copy.
A preserve holds the preserved files under `files/` and its own two files under `meta/` (`meta/copy-path` and `meta/SHA256SUMS`, which lists every preserved file by its path under `files/`), as the shared preserve writer lays it out, so a preserved file of any name never meets them; the preserve parent must pass the same safety check as for that writer (a real directory, outside what the teardown removes), and a new preserve is staged in the teardown's private run directory when that is on the preserve parent's filesystem (otherwise beside the preserve), so the rename into place stays on one filesystem.
Right before the driver is asked, the preserve must still hold the copy's bytes, so a file changed after it was preserved refuses with the driver not asked; after a release, the preserve must still hold the bytes the copy had when the driver was asked.
When the record cannot be written, the close refuses and a refusal record, `data/<task>/closeout-refused/<sha256 of the copy path>`, names the copy, its state and the cause (with the driver's answer when the driver had answered); every retry refuses before the driver while the record still cannot be written, and a run that writes the record, or releases the copy, deletes the refusal record.
A completed close marks the record `task-closed=<task>`, after the task record and the backlog item reach their final state; a later `bin/fm-teardown.sh` for the task prints that it is already closed, names that record and exits 0 before any copy is looked up, but only when the task record is positively gone (not unreadable or not a regular file), no pending backlog close is left for it, and a record carries that mark.
The task then closes as under the held-copy rule: the backlog item goes to Done, the task's record and runtime state go, the copy is left exactly as it was, and its slot stays under a durable lease and claim; a close that cannot prove that lease, or a kept copy in a slot another live task still works in, refuses instead.
At entry, the proof of an own locked copy asks the driver for a plan, as for any copy it releases. For an own locked copy only, an allowed plan whose disposition is `archive_then_retain_tree` is not a refusal: it means the driver will keep the tree, and the kept route above judges that copy after the execute; every other plan refusal (not allowed, a non-zero exit, no verdict) still refuses at entry, and a foreign copy or the nested-copy sweep still refuses on `archive_then_retain_tree`. A copy whose record still matches is judged from that record, and the driver is not asked for a plan either.
The driver is asked only when its answer can be recorded: a record that exists but cannot be read, a record folder that cannot be searched or written, a refusal-record folder that cannot be written, or a copy identity, lock or state that cannot be read refuses before the driver.
A copy that changed while the driver ran is not closed over.
A retry whose record still matches the copy (its path, identity, creation-lock bytes, HEAD, complete status and ignored-payload fingerprint) asks the driver nothing: it judges (a) and (b) again from the recorded answer, so a cause that has gone (a commit that landed since) lets the task close, and the retire step leaves that copy out of its swept roots, so no signal reaches it.
A first run reaps the swept roots as before, because the driver has not answered yet.
A record that no longer matches is ignored, never trusted, and the copy goes through the ordinary proofs and the driver again.
The nested-copy sweep reads the same receipt and neither preserves, executes nor removes the copy while it holds, by the rules in the header of [`bin/fm-copy-sweep.sh`](../bin/fm-copy-sweep.sh); a receipt that is not a regular readable file holds the copy too.
`--force` waives none of this, and the driver's other refusals (`cleanup_lease_conflict`, `cleanup_skipped_live_or_unknown`, `cleanup_policy_not_allowed`, another exit code, an answer that is not one JSON document) refuse exactly as before.
No command in this repository removes a creation-locked kept copy: plain `git worktree remove` refuses it, and the driver's `--execute-cleanup` keeps the tree and writes another archive, so do not run it for that copy.
Its release depends on Vernant's closeout driver, which lives outside this repository; the owner is the Vernant lane, through Main.
Until a person decides the removal, the copy, its slot, its lease and the receipt stay, and archives and saved driver output that earlier retries wrote are not touched.
Once every proof has passed and before it removes anything, teardown appends each such copy to `data/held-foreign-copies.log`, one line per copy with five tab-separated fields: the UTC time, the closing task id, the slot path, the copy path and the exact reason text.
A line already there for the same task, slot, copy and reason is not written again, and teardown never edits or clears the file.
A record that cannot be written refuses the close with nothing removed, so a close that happened never lacks its inventory; when it already cannot be written at entry and some held copy still lacks its line, the close refuses before the slot is reserved.
A refusal by a later step leaves the line, and the rerun adds nothing.
Once the task record and the task's own nested copies are gone, which no rerun can bring back, teardown prints the notices below, before the backlog close and the later steps, so a failure of the backlog close, of the fleet sync, or an idle-reaper timeout after that point still leaves them.
The notices are printed whichever completion line the close later prints, including the line of a `--legacy-record` close.
A foreign copy that lies inside one of the task's own nested copies is never held, because removing the own copy would take it along.
When such a copy cannot be released, or when one that can be released lies there beside a copy that would be held, the whole close refuses as it does without this rule.
A foreign copy that is also dirty, named by another record, running a process, or locked by anything other than a Vernant creation lock whose launcher is gone still refuses the whole close, and so does an own copy that is dirty or unlanded, or any other refusal of the ordinary close.
The refusal names that blocker, such as the owning record or the running process.
A copy whose landing could not be checked, as when fetching the default branch from origin fails, or whose ignored files could not be listed, is never held either: the close refuses, names what could not be read, and a rerun checks again.
A copy held for unique ignored files is held without a landing check, because its HEAD does not change why it stays.
`--force` never holds a foreign copy, and neither does retiring a secondmate home.
A foreign copy that the rule does not apply to for these reasons, or because its path holds a tab or a newline, and that holds unique ignored files, is not refused for them: the foreign-copy proof above copies them with their SHA-256 into the task's data directory and releases the copy once its work is landed.
To handle a refused copy by hand, inspect it with `git -C <copy> status --untracked-files=all` and `git -C <copy> log --oneline HEAD --not --remotes`, confirm nothing there is unlanded, then remove it with a plain `git -C <slot> worktree remove <copy>`, or for a Vernant-locked copy with the closeout command above, and rerun teardown.
The log test lists the commits of a squash-merged branch whose remote branch was deleted as unpushed, so judge those copies by their merged PR and the closeout driver's landing check, not by that list alone.
A plain `git worktree remove` refuses a locked copy, and neither `--force` nor unlocking by hand is the supported route.
A surviving recorded PR follows only under the head-containment proof above.
A durable lease added for this recovery stays on the slot after the remaining task moves to a copy outside it, so no record names the slot and teardown never returns it.
Release it by hand only after inspecting every copy left in the slot with `git -C <slot> status --untracked-files=all` and `git -C <project> worktree list --porcelain`, and only when no record names the slot or a copy inside it and nothing there is unlanded: `(cd <project> && treehouse return <slot-path> --if-lease-holder <remaining-task> </dev/null)`, where the holder is the one passed to `treehouse lease`.
The input redirection prevents the TTY prompt's default-yes answer from cleaning dirt; the noninteractive command refuses instead.
That return is not state-only: it terminates lingering processes in the slot and may clean and reset it, so carry over or land any remaining work first.
`--force` retains its existing collision refusals and is neither needed nor used for this route.
The script headers own the command syntax, and `tests/fm-control-reassociate.test.sh` exercises the complete sequence with unpushed commits, untracked files, and an external locked copy.

Before publishing the replacement, it holds the HEAD of the existing current copy, of each pool slot it leaves, and of each prior copy inside such a slot in the task's custody, `refs/fm/custody/<task>/<sha>` in the project's shared common Git directory ([`bin/fm-custody.sh`](../bin/fm-custody.sh); a custody ref already containing that HEAD is reused), and verifies each ref resolves to that exact commit. Every copy is checked before any custody ref is written. The first custody call against a repository, this one included, may run the one-time migration of the earlier `refs/fm/anchor` and `archive/<task>-*` refs into custody; it adds custody refs before it deletes any anchor. This preserves every ancestor, including all unlanded commits, even if an existing interactive Treehouse owner later detaches and resets the old slot on shell exit. Commit or carry over all uncommitted and untracked-unignored changes first; reassociation does not stash them or change the provider's release lifecycle. Ignored files are not protected by the custody ref.

Every reassociation holds the shared project lock through both copies' ownership scans and record publication, whether or not either copy is a pool slot.
Reassociation already holds the task's control lock, so it makes one nonwaiting attempt through [`bin/fm-project-lock-lib.sh`](../bin/fm-project-lock-lib.sh): a concurrent allocation, return, or reassociation, or any operation queued for the lock, makes it refuse rather than race the ownership proof, which runs only under the acquired lock.

For a proven rolled-back journal, after every read-only check and before holding or staging any reassociation write, it preserves an identical copy beside the journal at `state/<id>.control-relaunch.archived-<UTC-timestamp>.<counter>`.
Exclusive creation reserves the timestamp and numeric counter, advancing past existing entries without overwriting an earlier archive.
The active journal stays in place through staging and publication; after all records publish, it is renamed over that attempt's own archive before committing the reassociation.
If a later step fails, the original journal remains at its active path, or is restored from its retained archive if a joint call already moved it; a failed restoration reports that archive's recovery path.
Archives remain durable even after a failed attempt, and no journal is deleted.
A `phase=complete` journal remains untouched.

It then publishes, in order, so an earlier failure rolls back to the record that was there:

1. pool slot claims: a managed pool slot that overlaps the replacement copy is claimed for the task, keeping an existing claim's home, and one that overlaps only the copy it leaves has the task's claim released, so the pool may hand it out again;
2. the brief, with a ship's `Ship branch:` line moved to the replacement copy's branch and a `## Copy reassociation (<timestamp>)` block carrying the note, so a later relaunch agrees with the record and its worker knows where to work;
3. the record, with `worktree=` and a ship's `branch=` naming the replacement copy and one more `prior_worktree=` line naming the copy it left, or a `released_worktree=` line when that copy lies in a released pool slot (an earlier prior copy inside that slot moves to `released_worktree=` too). A scout's recorded copy that no longer exists but sat in Treehouse's `<pool>/<slot>/<repo>` layout beside its pool state file is recorded as `released_worktree=` as well, and the task's claim beside it is released, so the vanished path never blocks the task Treehouse later hands that slot to.

The brief and record are each read whole and staged with every write checked, so a read or write failure refuses before anything is published.
The brief is the durable reassociation narrative; no separate reassociation audit log is created.
If record publication fails and the original brief cannot be restored, its exact backup is retained at the path reported by the refusal for recovery.
Custody refs remain durable even if later publication fails; they are not rolled back, and only `bin/fm-custody.sh release` removes one.
Moving a task back to one of its prior copies removes that copy from `prior_worktree=`, so a mistaken reassociation is undone by reassociating again.
Own enclosing-to-nested and nested-to-enclosing moves are supported; the enclosing slot stays claimed by the task while it holds the task's current copy.
Teardown retires both shapes: see the nested-copy rule below.

After it, every reader of `worktree=` follows the replacement copy, so `fm-crew-state` reports that copy's real run.
A prior copy stays the task's preserved custody: its bytes are untouched, and [`bin/fm-task-copy-lib.sh`](../bin/fm-task-copy-lib.sh)'s record scan counts enclosing and nested custody as well as exact matches, so another task's cleanup cannot reach it, except for the peer-slot route in the nested-copy rule below.
A released pool slot is not custody: `released_worktree=` records only where the task was, and the slot's commits survive through the task's custody.
A reassociation leaves the endpoint's shell in the copy the task left, so a later `relaunch` that finds the shell in one of the task's `prior_worktree=` or `released_worktree=` copies sends it into the recorded copy before it launches; [`bin/fm-spawn.sh`](../bin/fm-spawn.sh)'s `spawn_path_is_prior_copy` owns that test, and a shell found anywhere else is treated as for any other relaunch.
Reassociation, the allocation gate below, and teardown use the same local-home traversal: the current home, the local root, and recursively registered local descendants. Remote entries are excluded; for reassociation and teardown an unsafe registry or unavailable registered local home refuses the scan. The one exception is teardown's custody scan while retiring a secondmate whose own registered home is already gone: that entry alone is skipped, since nothing there can be lost, and every other unavailable registered home still refuses. A validated owning ancestor's enclosing current home/worktree is not competing custody for a subordinate copy; its prior copies and Git common-directory storage remain protected.
[`bin/fm-teardown.sh`](../bin/fm-teardown.sh) checks worktrees, tasktmp and launch-namespace roots, secondmate homes, and recursive child cleanup against copy custody before process or endpoint cleanup, including forced cleanup.
Both containment directions count, across this record and all local homes: temporary cleanup roots cannot overlap any current, home, or prior copy, and copy/home removal cannot overlap preserved priors or records outside the admitted cleanup, except for the peer-slot route in the nested-copy rule below.
A destructive pool slot return is the one narrower case: against another ordinary task's current `worktree=` it refuses only on an exact path match, because the return resets that one slot, while `home=`, `prior_worktree=`, and a secondmate's `worktree=` keep the overlap rule.
The finished shared-root recovery route above returns nothing, so it does not require exclusive slot custody.
These checks also protect the shared Git common directory of preserved copies, including their objects and custody refs.
Forced child cleanup admits its locked ordinary current records, not preserved prior or reassociated non-pool copies.
For disjoint copies teardown still runs the landed-work test on the current copy, returns it only when it is a pool slot, and otherwise leaves it in place; recursive forced cleanup likewise leaves reassociated non-pool copies and their hooks untouched.
For a child secondmate, both its worktree root and home root use home admission: ordinary current copies of its locked descendants may be inside either root, while all preserved copies, their Git common directories, and records outside the locked cleanup set remain protected.
A reassigned child pool slot outside the retiring homes is left untouched while its stale child record is retired. This records-only exemption applies in both recursive preflight and cleanup; it does not exempt home or removal-root deletion from custody checks.
Recursive retirement validates each child against its owning home's registry and retires that registration under the owning registry lock after successful home removal, before checking later siblings. An unrelated unavailable registered home still refuses cleanup.
It never touches a prior copy outside the slot it returns and names each one it left, to be returned or removed only after its contents are confirmed landed or unwanted.

A task's own prior copies are not competing custody against the cleanup of its own current copy or slot, so a nested reassociation can be retired once the proof below passes.
The same rule retires a ship's current copy nested in a pool slot the task claims when the record has no `prior_worktree=` line; a scout keeps its own route.
[`bin/fm-teardown.sh`](../bin/fm-teardown.sh)'s `teardown_nested_slot` is the one owner of returning the enclosing slot once the task's own nested copy goes. It works in three phases, and a re-run derives its input from the record's `branch=` and `prior_worktree=`, or with no such line from the slot that encloses the recorded `worktree=` path, never from the nested copy still existing:

1. **Proof, with no side effects.** The nested copy passes the ordinary landed-work test. When an earlier teardown already removed it, that test runs on its `branch=` ref read from the project: local-main ancestry for a local-only ship, then a merged PR, then the merge-tree content check, then the script header's attended recorded-bundle exception, so neither the copy nor a recorded `pr=` URL is needed. When that branch ref is gone too, for example pruned after its PR merged, the forge's word on the recorded `pr=` settles it as for any missing worktree: a merged PR finishes with a plain re-run and is recorded as landed, while no recorded PR, or one the forge does not report merged, refuses. The slot and every own copy nested in it are clean worktree roots whose HEAD is landed by that same rule or held in the task's custody (`refs/fm/custody/<task>/`), and the slot's claim is this task's. When any recorded bundle (the task's own or a foreign copy's) admits the cleanup, every own copy it sweeps other than the returned slot, including one custody or landing already holds, must also pass the header's ignored-file rule: it refuses while it holds an ignored file outside `teardown_preservable_ignored`'s allow-list, also when the bundle admits the `branch=` ref of an already removed nested copy. Otherwise teardown stops before changing anything and names the copy and the reason.
2. **Retire, on every swept root.** Before any destructive step, teardown classifies every process at each root with the ownership proof and refuses before any process is signalled when one is unproven, and only then reaps the proved leaked processes on the current copy, the slot and each nested copy, each as its own root.
3. **Execute.** Teardown checks dirt and HEAD again with the project lock held, reusing only landing proofs tied to those same immutable commits; it refuses before removing anything if a new landing proof would be needed.
   Then it removes the nested copy (its branch stays), detaches the slot, returns it, drops the claim and removes the task record before releasing the project lock.
   A nested copy that Vernant's creation lock holds is released by the closeout driver under the release rule above, never by a forced removal; a driver refusal stops teardown with the copy, the slot claim, Treehouse's lease and the task record in place, and names its saved diagnostics under the teardown header's output-retention contract.
   If the return removes a stale `index.lock`, the slot is checked once more before the reset.

The teardown header owns the state-only slot reservation and lock boundaries; process cleanup, endpoint closure, backlog completion and clone synchronization are outside those ordinary pool critical sections.

`--force` skips the landed-work test on the current copy as always and does not waive the slot proof.
The same function covers the reverse shape, where the current copy is the pool slot and a prior copy is nested inside it: that copy is proved and removed before the ordinary return.
A refusal after the nested copy is gone leaves the record and the slot claim in place. A plain re-run, with no `--force` and no captain words, finds the slot through the task's own `prior_worktree=`, or with no such line through the recorded path's nearest existing ancestor, proves it again under the same rule, and returns it; a landed ship is recorded as landed, never as dropped.
The stale-lock proof covers the slot only: nested copies teardown already removed are not proved again.
If a later step fails after the slot was returned and its claim released, the re-run still judges the removed copy by its `branch=` ref, so the ship is again recorded as landed. The slot is no longer this task's, so it is neither returned a second time nor named in the prior-copy notice, and the completion line says the copy was already removed.
A nested current copy whose enclosing slot the task does not claim is left in place like a reassociated non-pool copy, unless the claim names a peer that works in the slot, which takes the peer-slot route below.

When other live ordinary records have each left the same slot root for their own copies nested in it and name the root as `prior_worktree=`, which is the shape a joint reassociation leaves, `teardown_nested_slot` takes the peer-slot route in place of returning the slot.
[`bin/fm-task-copy-lib.sh`](../bin/fm-task-copy-lib.sh)'s `fm_task_copy_prior_root_released` is the one owner of when such a record's prior custody no longer holds the root.
It requires that the retiring task itself names the root as `prior_worktree=`, and that the other record is a ship or scout of the same project, not an Orca task, whose current copy lies inside the root and apart from the retiring task's copy, while no other record still names the root or a directory enclosing it as `worktree=` or `home=`.
Any other overlap keeps the prior-custody refusal.
The route removes only the retiring task's own current copy, under the same proofs as above: the ordinary dirty and landed-work test, the process and launcher proofs, and for a copy that Vernant's creation lock holds the closeout driver run from the root.
It reserves, reaps, scans, detaches and returns nothing slot-wide, leaves Treehouse's lease and every other record and copy untouched, and passes the slot claim to the first remaining peer when it was this task's, so the last task out finds the slot its own.
A claim that already names a peer stays as it is.
The route works the same when a rerun finds the copy already removed, judged by its `branch=` ref as above.
A foreign copy in the root is neither judged nor touched by this route, and it is proved again when the last task out returns the root; a copy held back only by unlanded commits or only by unique ignored files then closes that last task under the held-copy rule above and the root stays.
A peer that has left the root between the proof and the removal refuses with the record in place, and a re-run takes the ordinary route.
`--force` skips only the landed-work test on the task's own copy, as always, and waives none of the other proofs.
`tests/fm-control-reassociate.test.sh` exercises the sequence from the joint reassociation through the last teardown.

Before a fresh spawn sends `treehouse get`, and before secondmate home seeding sends `treehouse get --lease`, each under the shared project lock used for allocation and return, [`bin/fm-task-copy-lib.sh`](../bin/fm-task-copy-lib.sh) checks whether a pool slot of the project strictly contains a task record's current copy (`worktree=`) in this home or any locally registered home.
`treehouse get` resets and hands out only a slot its pool state file records as not leased, so such a slot (the nested replacement-copy case) refuses the allocation unless Treehouse's state durably holds it.
A slot is held only when every state entry naming the same directory by device and inode identity is leased.
An unleased entry spelled with trailing slashes, `/.` components, or repeated slashes still makes the slot unsafe even beside a leased entry.
The same holds for an entry spelled that way that carries Treehouse's recovered-state holder on a slot that is not a local Firstmate home.
The raw path-suffix prefilter skips only entries with an ordinary lease, so it cannot hide a conflicting unleased, recovered-lease, or invalid-lease alias (a `leased` value that is neither JSON `true` nor `false`, which refuses the slot as unproved); skipping an ordinary leased alias can still leave the slot unproved and refuse allocation.
A lease carrying Treehouse's recovered-state holder counts only when the slot is itself a local Firstmate home.
Treehouse never frees a recovered lease by itself (`treehouse return --all` skips it); it stays until it is returned by name or acknowledged with `treehouse lease --recover`.
A live owner process, dirt, or an unmerged HEAD also makes a get skip a slot, but each can change before the get runs, so none of them counts; a slot with no state entry, an unreadable state file, or a host without `jq` to read it refuses as unproved.
The check refuses to prove any slot held when any entry path is relative or escaped by the TSV transport, including paths containing backslashes, tabs, carriage returns, or newlines.
It cannot safely exclude such an entry as unrelated without proving its directory identity, since even a different spelling can alias the requested slot.
The refusal names the offending entry and its path in TSV-escaped notation and asks the pool owner to remove or rename that entry so its recorded path is absolute and contains none of those characters.
This includes a legitimate directory containing a backslash: its state is not corrupt, but the pool remains unsupported while that entry exists, so merely reporting it or adding a lease cannot clear the refusal.
A nested copy inside a slot proved durably held, including another project's task copy under a leased secondmate home's `projects/` clone, does not stop an unrelated start.
For a singly recorded unleased slot with a unique state name, the refusal names `treehouse lease <name> --lease-holder <task>`, run from the project once `treehouse status` there lists that slot, to hold it in place without touching its contents; teardown's `treehouse return` releases that lease with the slot.
When an unleased entry's state name is duplicated or another entry names the same directory, the refusal instead requires `treehouse status` inspection and a repair report.
Treehouse leases only the first entry with the requested name, so a lease cannot reliably clear a duplicate-entry refusal in either entry order, and the refusal does not describe a partly leased slot as unleased.
No other refusal names a lease as its remedy.
A refusal for a recovered-state lease points to `treehouse status` instead, because `treehouse lease` refuses a slot that is already leased.
An unleased slot that `treehouse status` does not list, because the project's pool moved to a new folder, does not stop a start, because `treehouse get` allocates from the current pool only; this is judged again at each start, so a folder that becomes current again is protected again.
A missing-`jq` refusal says to install `jq` and retry, including when reached through secondmate home seeding.
A refusal for a slot with no state entry or an unreadable state file points to `treehouse status` for inspection.
This check scans every local home it can read: a registered local home or registry it cannot read is named in one warning line and skipped, so one broken home does not stop every allocation for a project.
A slot is recognized by the rule teardown uses: Treehouse's `<pool>/<slot>/<repo>` layout beside its pool state file, sharing the project's Git common directory.
A slot a task merely left holds no record's current copy, so it never blocks allocation.

After sending `treehouse get`, a fresh spawn polls the pane until two reads agree on an isolated worktree of the project.
The wait ends only after ten minutes without a changed pane path or changed output, or at the absolute thirty-minute extreme.
A live `treehouse get` does not expire at a short wall-clock window, but liveness alone does not reset the no-progress clock.
The same rule applies when the foreground cannot be read, as on zellij and cmux.
A waiting line every minute names the foreground evidence, elapsed time, idle time and last rejected path.
A refusal names the no-progress or absolute limit, the poll count, the last path seen, why it was rejected, and the spawning project.
Existing acquisition cleanup remains responsible for ending only the refused attempt and its process lease.
The [measurement record](verification/runtime-backends.md#treehouse-get-entry-wait) retains the earlier acquisition timings and their limitations; those timings did not justify the former short hard cutoff.
The shared project-lock wait follows observed holder progress rather than total hold age; [`bin/fm-project-lock-lib.sh`](../bin/fm-project-lock-lib.sh) owns its sampling and idle allowance.

Standalone PR registration locks its task-copy snapshot before retirement recovery, guard execution, or any forge request, and refuses publication if the recorded worktree or branch changed while the PR was being checked.

### Re-recording a renewed slot identity

A relaunch judges a governed task by the slot identity copied into its record at spawn (`slot_base_sha=` and the `slot_owned_path=` lines).
When the project renews the task's durable slot record after an authorized forward merge and scope refresh, nothing renews the task record, so every relaunch refuses `base_mismatch` or `scope_mismatch`.
`rerecord-slot` handles a renewed or grown scope of the same copy: it renews the record of the copy the task record already names, and it never writes `slot_manifest=`.
A task moved to a replacement copy at a different path is relocated with `reassociate` or `relaunch --worktree`, which is outside this verb (see the residuals below).
The actual lock-owning main Firstmate first runs `fm-control <task-id> rerecord-slot --check`, reviews what it prints, and then runs `fm-control <task-id> rerecord-slot --manifest-sha <sha256> --note <the ruling it carries out>`.
The verb rewrites only those slot lines, from the renewed record, and judges the renewed record by the same proofs whether or not the write is asked for.
It never writes the manifest, the copy, a ref, the brief, a pool claim, the endpoint, or the relaunch journal; it never fetches; and it never starts, stops, or sends input to an agent.
On Herdr, proving a `missing` endpoint absent can start the Herdr session server, as relaunch's own absence proof does; what a server start restores is not established, and `--check` runs that proof too.
The adoption decision itself is unchanged, and the next relaunch is the ordinary `relaunch --note`, whose adoption checks run as before.
The changed slot lines also change the session-end refusal fingerprint, which permits one new automatic attempt.

The guarantees, at Strict tier for a cooperative actor:

- the published identity names this task's own durable record for its recorded copy, branch, and owner (`owner_id` must equal the task id, which adoption does not compare);
- the published base is a forward move of the recorded base to `merge-base origin/<default> HEAD` in the copy;
- the published scope is the recorded scope plus the minimal cover of every path the branch changed since the manifest base, every changed path is covered, and an entry whose covered changes reached the branch only through a merged side branch is reported, never refused;
- the record, manifest, and copy `HEAD` are fingerprinted before the first proof and compared again at the rebind just before publish, the manifest and `HEAD` again after publish, the live manifest's owner is re-read, and the real adoption check must admit the published record;
- only the lock-owning main Firstmate writes, the write carries a note, and `--manifest-sha` must equal the sha256 of the manifest bytes now; the ruling the note names is recorded, not verified, and no separation of requester and approver is claimed.

The verb takes, in order, the task's control lock, its spawn lock (`state/.spawn-<id>.lock`, tried without waiting and held to exit), the shared Treehouse project lock (tried once), and the record lock; `--check` tries the spawn lock and releases it at once, then takes only the record lock.

| Step | Write run | `--check` |
| --- | --- | --- |
| 1. Actor | refuses `actor_not_main` (a worker or the supervision branch) or `session_lock_not_owned` | the same |
| 2. Locks | a live holder of the spawn lock refuses `launch_in_progress` | reported as `launch_proof=` |
| 3. Earlier interrupted runs | swept and resolved by the record's bytes (below) | reported as `pending_audit=` lines; any such line makes the verdict only `write_would=reconcile-pending:<audit records>` unless a launch owner holds the spawn lock, because the reconciliation's outcome decides what the later proofs judge; the run still prints `manifest_sha256=`, the command, the step 7 proof lines, and a `verdict_basis=pre-reconcile` line saying those proof lines and the base and scope lines describe the record before reconciliation, so `--check` runs again after a write reconciles |
| 4. Snapshot and fingerprints | taken | taken |
| 5. Content and location proofs | refuse by name | refuse by name |
| 6. No-op | `already recorded`, exit 0, nothing written | while no audit record is pending, `already recorded`, and `write_would=already recorded` unless a launch owner holds the spawn lock, because a write stops at the no-op before the later proofs; while an audit record is pending, neither `already recorded` nor `write_would=pass` is printed |
| 7. Journal, backlog close, then agent stopped | refuse by name | advisory `journal_proof=`, `backlog_close_proof=`, `stopped_proof=` and `write_would=` |
| 8. Note and manifest digest | refuse by name | not run; prints `manifest_sha256=` and the command to run |
| 9. Stage, verify, archive, rebind, publish, verify, commit | below | never |

Every refusal prints `error: slot rerecord refused: <reason>: <detail>` and changes no manifest, copy, or journal.
A refusal ends `; no record, manifest, copy or journal was changed` when the run's step 3 reconciliation acted on no audit record.
When that reconciliation acted on audit records, the refusal ends instead with `; before refusing, this run reconciled earlier interrupted runs:` and one entry per audit record, then `; no manifest, copy or journal was changed`.
Each entry reads `audit <file> <result> (<effect>)`.
For `rolled-back` after a restore, the effect is what the record's bytes hold when the entry is written: `the task record was restored to the prior record's bytes`, `the task record still holds the interrupted run's published record`, `the task record holds bytes that are neither the prior nor the staged record`, or `the task record could not be read`.
For `published-recovered` and `superseded-new`, the effect is `the audit was closed with the record left as published`.
For `abandoned`, `superseded-prior`, `superseded-other`, and a `rolled-back` audit whose record already held the prior bytes, the effect is `the audit was closed with the task record left unchanged`.
When the audit record could not be rewritten with its result, the entry reads `audit <file> could not be closed as <result> (<record effect>; the audit stays <result it still carries>)`, where the record effect is `the task record was restored to the prior record's bytes`, `the record was left as published`, or `the task record was left unchanged`.
A write run that stops on an error after step 3 and before its own publish ends its message by the same rule: `nothing was changed` (or `the record of task <id> is unchanged` after a failed publish) when the reconciliation acted on no audit record, and otherwise `before stopping, this run reconciled earlier interrupted runs:` with the same entries, then `; no manifest, copy or journal was changed`.
A write run that published its own staged record and then restored the prior record (`adopt_postcheck_failed`, a publish that reported failure after it landed, or an audit record that could not be closed as `published`) never says no record was changed; its message ends `this run published task <id>'s record and then restored the prior record from <archive>; the audit record <file> is <result>`, then `; before publishing, this run reconciled earlier interrupted runs:` with the step 3 entries when there are any, then `; no manifest, copy or journal was changed`.
When that restore itself fails, the rollback prints its own error and fails, and the run then prints `error: this run published task <id>'s record and` what the record's bytes hold at that moment: `the prior record could not be restored; it is archived at <archive>` while it still holds this run's published record; `then restored the prior record from <archive>, although the restore publish reported failure (<error>)` when the restore's rename landed but its publisher reported failure; while it holds other bytes, `the prior record could not be restored; the record now holds bytes that are neither the prior nor this run's published record; the prior record is archived at <archive>` when no restore publish ran, and, once one did, `the restore publish reported failure (<error>), so whether the prior record was restored is not known; the record now holds bytes that are neither ...` when it returned failure or `the restore publish returned success but the record did not read back as the prior record, so whether the prior record was restored is not known; ...` when it returned success; or `whether the prior record was restored is not known, because the task record could not be read; the prior record is archived at <archive>`; then `the audit record <file> is <result>` with the same step 3 entries and ending, and the EXIT trap adds nothing more.
The rollback's own error names the same state, and after its restore publish has run only the record's bytes decide it: the prior record prints `error: the restore publish of task <id>'s record reported failure (<error>) after its rename landed; the record holds the prior record, which is also archived at <archive>`; this run's published record prints `error: task <id>'s prior record could not be restored (<error>); it is archived at <archive>`; other bytes or an unreadable record print `error: the restore publish of task <id>'s record reported failure (<error>), so whether the prior record was restored is not known;` and then what the record reads as.
A restore publish that returned success but whose record then reads as this run's published record or as other bytes prints `error: the restore publish of task <id>'s record returned success but the record did not read back as the prior record (sha256 <P>)`, then that the prior record was not restored while the record holds this run's published record, or that whether it was restored is not known and that it holds bytes that are neither the prior nor the staged record otherwise; one whose record cannot be read back prints `error: the restore publish of task <id>'s record returned success but the record could not be read back, so whether the prior record was restored is not known`; a line names a publisher failure only when the publisher returned failure.
The run fails in every case.
A run interrupted by a signal after its own publish is rolled back by the EXIT trap, which prints the same restored or could-not-restore line.
A signal while a rename may still land (this run's publish, its audit commit, its restore, or a step 3 restore) keeps everything, so the trap restores nothing and prints `error: this run stopped while <publishing|committing|restoring> task <id>'s record, so that rename may still land; the record now holds <this run's published record, the earlier interrupted run's published record, the prior record, or bytes that are neither the prior nor the staged record>; the audit record <file> <audit state>` (or `the record could not be read` in place of `the record now holds ...` when no sha256 can be read from it), where the audit state is `is left <pending|rolling-back> for the next write run to reconcile` when its result is `pending` or `rolling-back`, `is <result>` for any other readable result, and `is unreadable` when its result field cannot be read (absent, present more than once, or the file unreadable), then the step 3 entries when there are any, then `no manifest, copy or journal was changed`.
A signal or unexpected error after this run's own publish that no message above reports prints the same line beginning `error: this run stopped after publishing task <id>'s record`.
A signal in the moment before a step 3 restore begins is rolled back by the trap, and that restored audit record joins the entries.
Any other exit that leaves through the EXIT trap after step 3 acted, such as a signal before this run's own publish or an unexpected error, prints `error: before stopping, this run reconciled earlier interrupted runs:` with the step 3 entries, then `; no manifest, copy or journal was changed`, unless the run's own message already named them.
A step 3 reconciliation that stops because a resumed restore of an earlier run failed prints that restore's error and then `error: before stopping, this run reconciled earlier interrupted runs:` with every audit record it closed and the one that restore was closing (`audit <file> reads <result> (this run stopped while closing it)`), then `; no manifest, copy or journal was changed`, and the EXIT trap adds nothing more.
Every one of these outcome lines is stored when the run reaches it and printed once by the EXIT trap, so a signal after a run stored its outcome prints that outcome once and nothing more.
A stored line carries a marker where the step 3 entries go, never a copy of them, and the trap fills it from the entries recorded when it prints, so an entry recorded after the outcome was stored is still named in it, once.
A signal right after a step 3 audit record's rename lands, before its entry is recorded, still names it: the trap reads its result back and adds the entry `audit <file> reads <result> (this run stopped while closing it)`.
A write run that exits 0 after its step 3 reconciliation acted on audit records adds one more line after `already recorded` or after its publish summary: `rerecord-slot <id>: before finding it already recorded, this run reconciled earlier interrupted runs:` (or `before publishing, this run reconciled earlier interrupted runs:`) with the same entries, then `; no manifest, copy or journal was changed`.
The content proofs read a private snapshot of the record and manifest bytes; the location proofs read live paths.

- **Shape:** `not_ship_or_scout` (not exactly one `kind=` line, or another kind); `not_recorded` (no slot manifest, base, or scope); `not_adoption_route` (`recovery=slot-provision-refused`); `local_only_source_unsupported` (a `slot_source_ref=` record).
- **Records:** `manifest_missing` (the pointer is not a regular file), and adoption's own `manifest_store_unknown`, `manifest_shadowed`, `manifest_records_disagree`, and `manifest_unreadable`.
- **Identity and copy:** `lifecycle_state_mismatch`, `worktree_path_mismatch`, `branch_mismatch`, `owner_mismatch`, `repository_mismatch`, `not_isolated`, `operation_in_progress` (the copy is not on its branch, or carries a merge, cherry-pick, revert, rebase, or sequencer marker; unlike adoption, no rebase allowance), and the copy-custody reasons by name.
- **Base:** `default_branch_unreadable`, `base_ref_mismatch` (the manifest must name `origin/<default>`), `base_invalid` (not a full commit id), `base_not_forward`, `base_not_on_default`, `base_not_in_head`, and `base_not_merge_base`.
  A project whose default branch resolves only locally has no `origin/<default>`, so it refuses `default_branch_unreadable` or `base_ref_mismatch`.
  The verb never fetches, so a stale local `origin/<default>` refuses `base_not_merge_base` until the primary clone is fetched.
- **Scope:** `scope_invalid`, `scope_not_canonical`, `scope_not_tracked`, `scope_uncovered_change` (naming every uncovered changed path), `scope_entry_not_own_work`, and `scope_release_strands_work`.
  Every renewed entry must already be in canonical form (`PurePosixPath(entry).as_posix()`, so no trailing slash); the provisioner accepts `lib/`, and this refusal is fixed by renewing with the canonical entry.
  A recorded entry is normalized to that form before every coverage test, so a recorded `src/` still covers `src/other.txt`.
- **Write preconditions:** `relaunch_unfinished`, `backlog_close_pending`, `agent_not_proven_stopped`, `launch_in_progress`, `note_required`, `manifest_sha_mismatch`, and `input_changed_during_rerecord`.
- **Transaction:** `adopt_precheck_failed`, `archive_unverified`, `adopt_postcheck_failed`, and `rerecord_audit_unreadable`.

The identity, base and scope verdicts pass only when the first line of their output is byte for byte `ok` and one newline, compared without reading it into a variable: an `ok` with no newline, one followed by a NUL, a tab or other text refuses under that step's reason (`manifest_unreadable`, `base_invalid` or `scope_invalid`) with `the verdict printed a malformed ok line`, and a verdict that exits non-zero refuses with `the verdict could not be computed`.

Each renewed entry is admitted by the first of these that holds: (a) it lies inside a recorded entry; (b) it is a path the branch changed; (c) it is the deepest directory tracked at the manifest base that holds a file the branch added.
The output and the audit record carry `added_scope=<entry> rule=b|c`, a `rule_c_entry=` line per directory lease with the added files it covers and the tracked files it newly leases (`tracked_newly_covered`, `untouched`), the uncommitted paths it newly covers, an `added_uncommitted_newly_covered=` total, a `released_scope=` line per recorded entry the renewal no longer covers, and `scope_split=`.
An added entry whose covered changes came only, or partly, through a merged side branch prints `side_branch_only=` or `side_branch_mixed=`; the labels follow the commit graph's first-parent line, so a fast-forwarded or cherry-picked peer branch is never labelled, and a path the drift report proves only through the reflog can be.
A release may not strand work: an uncommitted path (from `git status`, plus index-flagged tracked paths that differ) that a recorded entry covers and no renewed entry does refuses `scope_release_strands_work`.

The relaunch journal is read once through the shared classes of `fm_control_relaunch_journal_verdict`:

- `absent` and `complete` proceed;
- every `failed:*` class proceeds to the stopped proof, which judges it by sampling the endpoint the record names;
- an in-flight phase (any other phase, a missing one, or a bare `failed:`) and an unreadable, symlinked, or other-task journal refuse `relaunch_unfinished`.

| Rollback value | Record the task file holds | What the stopped proof samples |
| --- | --- | --- |
| `instructions-restored`, `instructions-restored-agent-alive`, `prior-record-kept-agent-dead`, `instructions-restored-agent-state-<s>` | the prior record | the old agent |
| `none-new-agent-confirmed`, `none-new-record-kept` | the record the launch owner published | the replacement |
| `prior-record-kept` | the prior record | the old agent, already stopped; a launch owner still running is caught by the spawn lock |

The verb never moves, edits, or archives the journal, and nothing restores `<journal>.meta-prior` into the task record.
An in-flight journal arises only when a relaunch dies without its trap or its failure-journal write fails; with a renewed manifest it has no supported exit yet, because closing it belongs to relaunch recovery, which this verb never touches; that follow-up is the fm-repair backlog item `fm-relaunch-inflight-journal-recovery`, which the refusal names.

The agent must be proven stopped: the backend reads `dead`, or `missing` with the absence proof reading `dead` or `gone`; zellij, Orca, and cmux always refuse.
The legitimate path for a live task is `exit`, then `rerecord-slot`, then `relaunch`.
The spawn-lock proof exists because the control lock does not exclude a launch owner: a TERM or HUP to `fm-control relaunch` writes a `failed:*` journal and releases the control lock while its `fm-spawn` child keeps running and holding the spawn lock.
A live holder refuses `launch_in_progress`, naming the holder of the task's spawn lock and its pid; the holder may also be a session cleanup or a remote secondmate spawn, which take the same lock.
The refusal ends when the holder exits, or when a holder that died without its trap is reclaimed by the next run; a holder that never exits, or a reused pid, belongs to the [`stuck-crewmate-recovery`](../.agents/skills/stuck-crewmate-recovery/SKILL.md) path.

The write is one transaction under `RERECORD_STAGE`, which the EXIT trap reads through `fm_slot_rerecord_trap_action`:

1. Stage the snapshot with its slot block replaced by the manifest's base and `owned_paths` verbatim, read it back, require every other line unchanged and adoption's own verdict to admit it (`adopt_precheck_failed`).
2. Archive the prior record as `data/<id>/slot-rerecord/prior-meta.<UTC>.<P12>.<n>` and verify it (`archive_unverified`), then write a `pending` audit record `<UTC>.<P12>.<n>.record` that appears only once complete; both names are reserved exclusively, the directory is 0700 and the files 0600, and the note is stored JSON-encoded on one line, so it cannot forge another line.
3. Rebind: the record, manifest, and `HEAD` fingerprints and `--manifest-sha` must still hold (`input_changed_during_rerecord`, `manifest_sha_mismatch`).
4. Publish through the task-record publisher; a rename that reports failure is judged by the record's bytes.
5. Verify the published record, the manifest, and `HEAD`, re-read the live manifest's owner (its whole verdict output must be byte for byte `ok` and one newline), and run the real adoption check; any failure refuses `adopt_postcheck_failed` and restores the prior bytes from the archive.
6. Commit the audit record as `published`; a commit rename that did not land rolls back.

The trap discards the staged record while it is unpublished, rolls back after publish, and changes nothing while the publish rename, the commit rename, or the restore's own rename may still be in flight; each of those windows is closed by the next write run.
Every write run first removes this task's leftover temporaries (`state/.<id>.meta.rerecord.*`, `.rerecord-restore.*`, `.rerecord-snap.*`), so a rename an earlier run left in flight can no longer land, and then resolves each `pending` or `rolling-back` audit record by the record's bytes: unchanged prior bytes close it `abandoned` or `rolled-back`; the staged bytes re-run the post-publish verification (`published-recovered`) or resume the rollback; a record another writer changed closes it `superseded-new`, `superseded-prior`, or `superseded-other` without touching the task record.
An audit record that cannot be read refuses `rerecord_audit_unreadable`; moving that private file aside closes the refusal.
On this host's bash 3.2.57 a TERM or HUP runs the EXIT trap at once even while a foreground child runs, and the `rerecord-slot` suites probe the bash they run under, through `tests/fm-control-rerecord-slot-helpers.sh`, before judging the in-flight windows.

Residuals:

- rerecord cannot tell whether the branch's changes were in the task's brief; the note's ruling carries that judgment and Vernant's push-time `owned_paths` gate stays the control on pushes;
- a brand-new nested file leases its whole deepest tracked directory, and the `rule_c_entry=` lines show that breadth before the write;
- an added file at the repository root, or an added file whose top-level directory is new, has no tracked proper ancestor, its own path is refused `scope_not_tracked` because every entry must be tracked at the manifest base, and `.` is refused `scope_invalid`, so renewal refuses `scope_uncovered_change`; the operator route is a hand edit, or landing the new path first so that it is tracked at the next base;
- `reassociate` re-points `worktree=` but leaves `slot_manifest=` naming the old copy's durable record, and this verb never writes it, so a later relaunch adoption refuses `worktree_path_mismatch` and `rerecord-slot` refuses `manifest_shadowed` or `worktree_path_mismatch`; a hand edit of the task record is the only route today. `relaunch --worktree` provisions a fresh slot record for the new copy and records its `slot_manifest=`, so it does not leave this residual. `rerecord-slot` renews only the record of the copy that the task record already names;
- a hand edit of the task record or the durable store bypasses every proof here;
- an already-equal record is a no-op that skips only the write preconditions and still runs the shape, record, identity, copy, base, scope and no-strand proofs against the synced record, so a hand-synced record is judged only by replaying `fm_slot_rerecord_verdict` read-only against the pre-sync record;
- that replay runs the write path's own content-proof sequence (identity, base, the default-branch tip, the own-line and uncommitted sets, and scope, with the same read-failure refusals) and omits only the write-only shape, record, copy and no-strand proofs, which `rerecord-slot --check` also runs;
- a SIGKILL, or a TERM or HUP while the publish rename is in flight, leaves a published record with a `pending` audit record until the next write run, and a relaunch in that window is judged by adoption alone;
- in the restore window the record already holds the staged identity, which passes adoption, so a relaunch that started after an interrupted run released its locks could in principle be overwritten by that run's late restore rename; the window is one rename wide against a relaunch that takes seconds;
- rerecord does not verify how the durable record was renewed.

### Reclaiming a task whose endpoint is gone

A terminal can disappear while its task's worktree, branch, commits, and uncommitted changes survive.
Reclaim supports Herdr's session-scoped absence proof and a tmux proof scoped to the recorded session and worktree.

Two endpoint verdicts can permit a relaunch, subject to the backend policy below:

- `dead` - the endpoint exists and confidently holds no agent. It is **adopted**, so the task keeps its exact recorded address.
- gone, **proven** - there is no endpoint and therefore no agent, and it cannot be adopted; when the backend policy below permits reclaim, the launch owner **creates one fresh Herdr endpoint in the recorded worktree** and the republished record rebinds the task to it.

That proof is its own step because an unreachable endpoint can still hold the live agent a rebind would duplicate.
Absence is proven and never inferred from a failed read; whether it is provable at all is a property of the backend:

- **Herdr can prove it.** The shared absence proof is the only recovery step that may ensure the recorded session, through the [safe server-start boundary](herdr-backend.md#named-server-and-session-routing); it then **re-reads the recorded pane**.
  Server startup is a mutation owned by recovery, not by the passive endpoint recheck or crew-state inspection.
  No workspace or tab is created by that server ensure.
  `dead` means the pane survived the restart and can be adopted; `alive` means an agent came back and refuses replacement; `missing` from an answering running server proves the pane itself did not survive.
  Passive classification reads a stopped session as `missing` only after proving that no server process or accepting socket remains, and never starts a server; that `missing` does not license re-creating the endpoint until the recheck reads the pane from a running server.
  `exit` and `relaunch` reach that proof only when the recorded endpoint reads `missing`, so they start a server only when the recorded session's server is proven absent.
  That server start is a real side effect: when the restarted pane holds no agent (`already-stopped`) or did not survive (`endpoint-gone`), `exit` leaves the restarted server running and idle.
- **tmux proves absence for the recorded endpoint only.**
  The record names a session and window but carries no socket identity, so the proof uses what the record does name: the exact recorded session on the server this process addresses, plus the recorded worktree.
  The addressed server must answer definitively, on two reads, that the whole server or the exact session is absent, or list the session without the recorded window.
  A window that answers on either read is never absent.
  Between the reads, one scan of the machine's process working directories must find no harness agent holding the recorded worktree or a directory under it, because a window on a socket this process does not address still leaves its agent running in that worktree.
  Logical and physical worktree roots are compared in `lsof`'s escaped NAME representation, including non-ASCII bytes and literal backslashes.
  The scan runs from `/`, so neither `lsof` nor its transient command-substitution shell becomes a worktree holder when recovery is invoked from the worktree or a descendant.
  Positively identified idle shells do not block the proof; an unattributed worktree holder does.
  Other tmux servers owned by the same uid, and their clients, say nothing about this endpoint and no longer block it; this proof never queries or lists them.
  Every harness counts as an agent here, including node-bundle harnesses such as Gemini, because each holder is classified from its name, its first argument and its full command line.
  A readable identity that cannot be attributed, including an ambiguous flattened script path, is not proof of a non-agent.
  An unreadable process table, a missing `lsof`, a scan that fails part way, a process record with no absolute working-directory path (including a CWD error returned as its NAME), a failed holder identity read, an empty or unattributed identity, or a tmux answer that is not definitive refuses.
  A renamed session or a window moved to another server still refuses while an agent holds the worktree.

Every transient or self-contradicting read stays `unreadable` or `ambiguous` and still refuses, so a momentary backend failure can never be mistaken for absence.

That proof has one owner for the whole control plane (`fm_control_endpoint_absence_verdict` in `bin/fm-control-lib.sh`), so `exit` and `relaunch` cannot reach two different answers about one endpoint.
`exit` reports what the proof established and nothing more - see its row in the verb table above.

What an endpoint-only reclaim is not (a simultaneous worktree change follows the separate [relocation contract](#relocating-a-task-whose-worktree-is-gone)):

- It is **not a teardown**. The worktree is reused exactly as the previous agent left it; nothing unlanded is ever discarded, and the ordinary `--note` requirement still applies.
- It does **not** change the task's identity.
  The task id, worktree, armed poll and registration, and status log are untouched; only the endpoint binding in the record moves.
  Its instructions are the one exception, and only in the way an ordinary relaunch already changes them: a ship or scout reclaim appends the required `--note` under a `## Progress note (<timestamp>)` heading in `data/<id>/brief.md`, so re-read that brief rather than assuming it is byte-identical - a reclaim that failed and was retried leaves one block per attempt.
  A secondmate's standing charter is never rewritten.
- It is **not** a peer seat's operation. `fm-control` resolves an exact task id against **this** home's `state/`, so only the home that owns the task can reclaim it.
- It does **not** cover a secondmate. A secondmate whose endpoint is gone already has one recovery path - `bin/fm-spawn.sh <id> --secondmate`, driven by the session-start sweep or the watcher's liveness tick - so control-plane reclaim refuses and names it rather than becoming a second path to the same outcome.

For a task already recorded on Herdr, the re-created tab is opened in the herdr session the record names, never in whichever session the recovering seat happens to sit in - relocating a task onto another herdr server would be an identity change published as a self-consistent but wrong record.
A seat that *claims* a herdr launcher pane belonging to a different session is refused rather than allowed to place the endpoint somewhere else, so reclaim such a task from a seat in the recorded session.
A seat with no herdr launcher pane at all - a plain ssh or cron shell, which is the ordinary way an operator reclaims - is not refused: placement falls back to the recorded session's labeled container, so the tab still lands in the session the record names.
The reclaim pins the recorded **session** but not the **workspace**: the container follows the reclaiming seat, so a reclaim run from a seat inside the recorded session places the new tab in *that seat's* workspace rather than the recorded `herdr_workspace_id`, even when the recorded workspace still exists and only the pane was destroyed.
The record is republished consistently and no work is lost, but the task's `herdr_workspace_id` moves with it.
The pane id necessarily changes (the pane did not survive), and the record follows it.
A Herdr reclaim deliberately uses the flat container shape rather than presentation projection: projection is a presentation-only layout that is never endpoint or ownership authority, and flat is already the documented fallback for every recovery it cannot bind exactly ([`docs/herdr-backend.md`](herdr-backend.md)).

A proven-gone tmux endpoint is replaced on Herdr **only when the task home's current configured spawn backend is `herdr` and passes spawn validation**.
Every other configured backend, including `tmux`, `zellij`, and `cmux`, retains the relaunch refusal: reclaim never recreates tmux endpoints and never migrates to another backend.
The Herdr replacement uses the home's current Herdr session resolution and the same flat placement path as an ordinary Herdr reclaim.
It never starts a tmux server, so reclaiming one rebooted task does not affect the absence proof for the home's remaining missing tmux tasks.
Herdr-to-Herdr reclaim continues to use its recorded session unchanged.

**Known limitation - a refusal before the record is republished leaves a stray husk pane** (follow-up bead `fm-herdr-rebind-leak-20260913`).
The rebind registers no abort cleanup, so a refusal in the window between the new tab being created and the record being republished leaves that pane behind while the record still names the old, gone one.
The stray pane holds a bare shell - the harness is not delivered until after publication - so the next reclaim cleans up after it: the re-created tab carries the same `fm-<id>` label, `tab create` finds it, classifies it a husk, and closes and replaces it.
That self-heals only when the retry resolves the *same* workspace, which the placement rule above does not guarantee.
The worktree and the task's records are unaffected either way.

### Relocating a task whose worktree is gone

A pool slot can vanish while its task's branch and every commit on it survive in the shared repository.
Plain `relaunch` refuses that task because it cannot checkpoint the missing recorded copy.
`fm-control <id> relaunch --worktree <path> --note ...` is the supported way out for a **ship**: it rebinds the task to a fresh copy of the same branch that the project's Treehouse lease allocated.
A scout has no branch to match and a secondmate's home is not a task copy, so both refuse.
`reassociate` is not a route here: it re-points only a ship whose recorded copy still exists, and refuses one whose copy is gone.
The lease is the only accepted source: a hand-made `git worktree add` copy, an Orca-allocated worktree, and a project with no Treehouse pool refuse by name, because none of them can prove which allocator produced the copy.
The `<pool>/<slot>/<repo>` layout is not that proof, since a hand-made copy can reproduce it; the copy must also have an entry, in any lease state, in its pool's Treehouse state file, which only Treehouse writes.

A ship of an Orca-backed project, or of a project with no Treehouse pool, has no in-place relocation, because no lease can prove its copy; continue its work on a new task from the surviving branch, and a detailed procedure for that is follow-up work.

[`bin/fm-control-worktree-lib.sh`](../bin/fm-control-worktree-lib.sh) owns the proof, and both `fm-control` and `fm-spawn --relaunch --worktree` run it, so the two cannot disagree.
The control-plane preflight checks all of the conditions below before stopping the agent or writing the relaunch journal or progress note.
The launch owner repeats the proof before publication; a later refusal can therefore occur after the control plane has journaled the attempt and stopped the old agent, following [Failure and rollback](#failure-and-rollback).

- **The recorded path is proven absent.**
  Absence is shown from a readable, searchable ancestor.
  `treehouse get` often enters the vanished copy's own path again, because it reuses a free slot; the recorded copy then exists, so `--worktree` refuses and names the route: run `git checkout --ignore-other-worktrees <branch>` in that slot, then run plain `fm-control <id> relaunch --note ...`.
  A path that exists, a dangling symlink, or an unreadable ancestry is "cannot say", never "gone".
  An unmounted volume looks like a deleted copy, so do not relocate while one is offline.
- **The fresh copy is an isolated worktree root of the same repository** as the recorded project, never the project's own checkout, with no uncommitted changes.
- **It is a Treehouse pool slot of the recorded project that its pool's state file records**; an entry in any lease state counts.
  Four causes refuse, and each refusal names its own remedy:
  a state file with no entry for the slot, or one that cannot be read, names the lease procedure in **Why the caller prepares the copy** below;
  a host without `jq` to read the state file says to install `jq` and retry;
  an entry with a TSV-escaped path, or one with a relative path, even another slot's entry, says that the pool's `treehouse-state.json` must be inspected, because that entry cannot be compared, and that a new lease slot does not clear the refusal.
- **It is checked out on the recorded branch**, which defaults to `fm/<id>` as in a fresh spawn.
- **Its HEAD contains every surviving recorded head:** the last head in git's reflog for the vanished copy, both applicable heads (`relocation_head` and `worktree_head`) in this task's prior control journal for that path, and the record's `pr_head`.
  Relocation refuses when none survives, when existing registration, reflog, or journal evidence cannot be read, or when history was rewritten between two recorded heads and the copy cannot contain both.
  A task with no PR and no prior control relaunch has only the reflog, so prepare the copy with `treehouse get` (no `-b`) from the recorded project and `git checkout --ignore-other-worktrees <branch>` in the slot it enters, and do not run `git worktree prune` first; only the pool slot the lease enters is an accepted destination.
  `treehouse get` can prune the vanished copy's registration itself when it builds a slot (Treehouse v3.1.4 does), and the reflog head goes with it.
  If the registration was already pruned, give a known commit of the branch as evidence, scoped by task:
  a task with no recorded `pr=` takes one line, `pr_head=<sha>`, in its task record (`state/<id>.meta`);
  a task with a recorded `pr=` takes the three lines `task=<id>`, `worktree=<vanished path>`, and `worktree_head=<sha>` in its control journal (`state/<id>.control-relaunch`), never a hand-written `pr_head=`, because `bin/fm-dod-lib.sh` and `bin/fm-review-diff.sh` read `pr_head` as the head the forge reported.
  The refusal names the remedy that fits the task.
  The journal names all checked sources as `relocation_head_source` and records the copy's proven HEAD as `relocation_head`.
  Recreating the copy with a reset (`checkout -B`) that drops any surviving recorded head is refused.
- **No other task of any local Firstmate home records it** (the root home and every registered local secondmate home, the same walk teardown uses); an unreadable home or registry refuses. Records are checked by path or alias in both `worktree` and `home`, and a Treehouse pool slot is not claimed by another task or by the same task id in another home.
  Every relocation repeats the ownership proof under the existing shared project lock and keeps that lock through atomic task-record publication. A free pool slot is claimed for this task under that lock, as a fresh spawn does; an unpublished abort removes only the claim that attempt newly acquired, before releasing the lock. Pre-existing claims and claims paired with a published replacement record remain intact.
- **It holds none of the harness files the launch overwrites or deletes** (the worktree-resident paths of `fm_control_harness_wiring_paths` in bin/fm-control-lib.sh).
  The control plane checks, and the launch owner checks again at the moment it would write.
  A file somebody else owns is therefore never touched, so there is no original to restore on an abort.

The journal keeps the current worktree checkpoint (`worktree_head`, `worktree_dirty`, and any child count) and `relocation_from`, `relocation_to`, `relocation_head`, and `relocation_head_source` through every rewrite, including failure phases.
Later ordinary relaunches checkpoint the current copy while preserving the prior relocation fields, and a repeated relocation is judged against both applicable head fields.
An existing unreadable journal refuses a control relaunch before it can overwrite recovery evidence.
The record's `worktree=` moves only at the launch owner's single atomic publication, alongside the ordinary relaunch profile updates (including an explicit harness switch).
A surviving endpoint is reused; a proven-gone endpoint follows the normal reclaim rules above.
The task id, status log, and armed poll are preserved.
The `--note` requirement still applies, and the progress note is appended to the existing brief.
Uncommitted changes in the vanished copy are not recoverable, and the progress note says so.

**Why the caller prepares the copy.**
The alternative is for `fm-spawn` to allocate a pool slot and check the branch out itself.
It cannot check the branch out while git still lists the vanished path as that branch's worktree, so it would have to prune that registration, which changes repository administration that every lane's worktrees share, or force the checkout on the caller's behalf.
It would also reuse the fresh-spawn acquisition path, a pane-driven `treehouse get` with a progress-based isolation poll (pane path or output) that has an absolute extreme, and abort cleanup that returns slots, and a pool that hands out another clone's slot refuses it after the fact.
The relocation proof reads the prepared copy and repository administration without allocating a slot, pruning registrations, or forcing a checkout; mutation remains with the existing relaunch transaction and launch owner.
The caller prepares the copy from the lease, never after `git worktree prune`: run `treehouse get` with no `-b` from the recorded project, then run `git checkout --ignore-other-worktrees <branch>` inside the slot it enters, and pass that slot.
`treehouse get -b <branch>` fails because the branch already exists, and a plain `git checkout <branch>` refuses while the vanished copy's registration still names the branch.
Do not prune that registration yourself, because its reflog may be the task's only recorded head.
`treehouse get` can prune it when it builds a slot, so it may already be gone after this step.
If `treehouse get` enters the vanished copy's own path, that path is the recorded copy again: check the branch out there and run plain `relaunch`, not `relaunch --worktree`.
If that registration is already gone and no other head survives, the refusal asks for a known commit as evidence: one `pr_head=<sha>` line in the task record for a task with no recorded `pr=`, or the three control journal lines `task=<id>`, `worktree=<vanished path>`, and `worktree_head=<sha>` for a task with one.
That evidence only gives the proof a head to check; the proof and the launch owner still make every change.
Rebinding the task by hand-editing its `worktree=` has none of those checks, no journal, and no lock against a concurrent launch.

### Failure and rollback

- A refusal **before** the agent is stopped leaves the durable record and the instructions byte-identical.
- A launch failure **after** the agent is stopped restores the prior durable record, keeps the progress note so a later recovery still has it, marks the journal `failed:launching`, and reports plainly that no agent is running and where the work is preserved.
- If the launch owner already published the new record but no running agent can be confirmed, the new record is kept: the task is recorded on the new harness with no agent confirmed, which is exactly what recovery reconciles.
  Rewriting it back to the old harness would be a second, worse inaccuracy.

## Fail-closed boundaries

The runtime lifecycle verbs have the boundaries below; metadata-only authorization follows [the instruction-owner recovery policy](#recovering-an-exited-instruction-owner) without requiring a runtime endpoint read.

- Targeting is exact.
  Only a bare task id with a `state/<id>.meta` record in this home is accepted, and that record must pass the shared endpoint-identity validation.
  A legacy `fm-<id>` window label, an explicit `session:window` endpoint, and a record whose `endpoint_task_id` names another task are all refused.
- A remotely placed secondmate is refused by name for `interrupt`, `exit`, and `relaunch`.
  Its agent runs on another host, so none of the postconditions this plane verifies could be read for it here; local endpoint validation would refuse the record regardless, because `window=remote:<id>` can never match a local backend's required shape.
  Drive that lifecycle on its own host and reconcile it through the secondmate recovery path.
  `stay` is the one verb the parent delegates: it runs `bin/fm-on.sh <id> fm-remote-secondmate-control.sh stay <id>`, so the owning host's ordinary control plane proves the picker, task attribution, and live agent beside the endpoint ([remote picker release](remote-secondmates.md#release-a-background-task-exit-picker)).
  For `relaunch`, drive the host through [`bin/fm-remote-secondmate-relaunch.sh`](../bin/fm-remote-secondmate-relaunch.sh), which runs `bin/fm-on.sh <id> fm-remote-secondmate-control.sh relaunch ...` and then republishes this home's route record from the identity the host confirmed; the host-local leg runs this same plane against a record that is ordinary and local there, so every checkpoint, journal, rollback, and postcondition below applies unchanged ([`docs/remote-secondmates.md`](remote-secondmates.md)); `interrupt` and `exit` have no such route.
- An unverified harness is refused rather than guessed at.
- An implicit relaunch from a prefixed raw-command basename is refused before the agent or durable state is touched because its original launch command cannot be reconstructed.
- An adapter that is not verified for this task's kind is refused **before** the running agent is stopped, not after.
  Muse is a crewmate and scout adapter only, so relaunching a secondmate onto it refuses while its agent is still up rather than leaving that secondmate with no agent when the launch owner refuses.
- A backend that cannot deliver the harness's interrupt key, or the composer clear that key needs, is refused rather than sent a different key.
  Orca's terminal API exposes only an interrupt and an Enter, so it can deliver neither Escape nor Ctrl+U.
- `exit` and `relaunch` require a backend with a recovery-grade agent-state classifier - tmux and herdr - because without one the "the agent stopped" postcondition cannot be proven.
  zellij, orca, and cmux are refused rather than reported as successful blind.
- An ambiguous or unreadable endpoint state refuses.
  Only a positively classified state acts.
- A live Herdr agent must pass the shared [live task-attribution guard](#live-herdr-task-attribution) before any lifecycle input or task checkpoint mutation.
- `exit`'s composer-empty check, above, is itself a fail-closed boundary that `relaunch` inherits by stopping the old agent through `exit`; `relaunch` inherits the picker refusal too and never answers it.
- `fm-spawn --relaunch` independently refuses unless the endpoint is positively agent-free - either a surviving `dead` endpoint or one proven gone by the shared absence proof - so a replacement can never join a live agent.
  An `alive`, `ambiguous`, or `unreadable` verdict refuses, as does any endpoint whose absence is unproven.
  For a ship or scout it also refuses, by name, a recorded worktree that is the home, the code root, or any repository's primary checkout (its git dir equals its git common dir, probed with inherited Git location variables cleared), so a worker only ever comes back in its own task worktree.
  This check lives only in the launch owner, so on the `relaunch` verb it fires after the old agent has stopped and the transaction ends as a failed launch.
  It also requires the shell to be in the selected worktree: every backend but Orca (which owns its own task worktree with no current-path probe) gets one explicit `cd` to that path, then a pre-launch path read that refuses before any harness starts unless it confirms the endpoint is sitting in that copy.

## Capability matrix

Backend capability comes from each adapter's real surface, not from a policy choice.

| Backend | Escape | Enter | Ctrl+C | Ctrl+U | Recovery-grade agent state |
| --- | --- | --- | --- | --- | --- |
| tmux | yes | yes | yes | yes | yes |
| herdr | yes | yes | yes | yes | yes |
| zellij | yes | yes | yes | yes | no |
| cmux | yes | yes | yes | yes | no |
| orca | no | yes | yes | no | no |

Per-harness interrupt keys, repeat counts, composer clears, exit commands, and supported task kinds live in `bin/fm-control-lib.sh` and are exercised for every verified harness by `tests/fm-control.test.sh`, with adapters outside its lane pinning their control mechanics in their own harness suites.
The empirical basis for each adapter's value is the `harness-adapters` skill's verification record for that adapter.

## Verification

- `tests/fm-control.test.sh` - the adapter contract for its verified-harness lane (adapters outside the lane pin their control mechanics in their own harness suites), the backend capability matrix, exact-id scoping, the closed verb list, the busy, idle, dead, and idempotent lifecycle cases, the exit-picker answers and `stay`, and marker non-regression, all against a stubbed session provider.
- `tests/fm-control-relaunch.test.sh` - the relaunch transaction, identity preservation, harness switching, progress notes, checkpoint refusals, and rollback.
- `tests/fm-control-relaunch-adopt.test.sh` - an adopted relaunch of a governed task with its own recorded manifest: the provisioner never runs, the recorded scope is unchanged, the task's own out-of-scope work is admitted and printed, and a foreign manifest or a copy another task records is refused by name.
- `tests/fm-control-relaunch-provision.test.sh` - a relaunch with no recorded manifest: the provisioning route, the foreseeable refusals named before the stop, and the `scope_mismatch` and `manifest_exists` refusals.
- `tests/fm-slot-adopt.test.sh` - unit cases for the adoption decision and its helpers in `bin/fm-slot-provision-lib.sh` and `bin/fm-task-copy-lib.sh`, and the read-only replay verdict `fm_slot_rerecord_verdict`, which runs the write path's own content-proof sequence and omits only its write-only proofs.
- `tests/fm-control-rerecord-slot.test.sh`, `tests/fm-control-rerecord-slot-controls.test.sh` and `tests/fm-control-rerecord-slot-hardening.test.sh` - `rerecord-slot` through the real entry point, split by size over the shared `tests/fm-control-rerecord-slot-helpers.sh`: every legitimate, harmful, named-refusal, crash, signal and recovery case and its sensitivity control, the journal classes, and the end-to-end relaunch before and after a re-record.
- `tests/fm-control-relaunch-recovery.test.sh` - Herdr reclaim, sequential tmux-to-Herdr reclaim, tmux absence scoped to the recorded endpoint despite unrelated servers, refusal of other configured backends, conservative process-read refusals, and refusals on a live window, a worktree-holding agent, or unreadable evidence; missing-worktree relocation cases cover recorded-head containment, foreign harness-file preservation, failure-journal recovery, concurrent destination ownership, and unpublished pool-claim cleanup.
- `tests/fm-control-relaunch-backends.test.sh` - positive live Herdr ownership and no-pin refusals across every lifecycle verb, and unmanaged native restore inspection and bounded copied-home diagnostics; omp session-record `adopt` cases cover each named proof refusal, the caller gates, refusal of a non-agent or other-harness foreground process under a lingering omp registration, refusal of a record that already names the live PID or names another live omp process, repair over a recorded PID reused by a process that is not an agent or by another harness's agent, and refusal of a pinned or unreadable-environment process before staging while the real extension activates a personal session.
- `tests/fm-launch-proof.test.sh` - versioned and legacy managed incarnation proof across supported harnesses, native restore and same-PID personal-session switches remaining unmanaged, and conservative foreground and process-environment refusals.
- `tests/fm-control-herdr-smoke.test.sh` - the second state-verified backend against the real herdr binary, on an isolated throwaway lab session.
