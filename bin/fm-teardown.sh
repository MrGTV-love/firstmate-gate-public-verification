#!/usr/bin/env bash
# Tear down a finished task: return the treehouse worktree, release the Orca
# worktree, or retire a secondmate home; kill the recorded runtime endpoint,
# clear volatile state, and transition this home's backlog item for ship and
# scout tasks before reporting success (a secondmate teardown transitions none,
# since secondmates are not backlog items), then refresh/prune the project's
# clone for PR-based ship tasks.
# An endpoint whose close could not do its job REFUSES before any record naming
# it is removed: those records are the only thing that names what survived, so
# reporting such a close as a completed cleanup strands the endpoint instead of
# merely leaving it behind. endpoint_close_refusal below owns that refusal and
# the one site where --force overrides it, and bin/fm-backend.sh's
# fm_backend_kill owns what each backend can prove about its own close - an
# already-exited endpoint is not a failure and stays silent.
# bin/fm-backlog-transition-lib.sh owns the fused metadata/backlog transition,
# its exemptions, and the pending-close lifecycle in its CRASH RECOVERY header.
# Teardown reports manual follow-up for exempt homes; an automatic transition
# failure is fatal and loud rather than reporting cleanup success.
# The close - and only the close - is replaced by `tasks-axi reopen` with the
# deliverable recorded while the backlog item is still an open captain call
# (bin/fm-captain-hold.sh `open` owns that predicate), because the policy holds
# the very work item a question gates and cleanup must never retire the
# captain's own question.
# NOTE: this uses `open`'s silent default and depends only on its unchanged
# 0/1/2 exit-code contract. The optional `--identity` output that bin/fm-watch.sh
# asks for prints only on an exit 0 and changes nothing read here.
# The same pending-close record carries that intent as
# `mode=retain`, so an interrupted cleanup replays the retention rather than a
# close. "Cannot tell" refuses before any destructive step, --force does not
# lift the deferral (it authorizes discarding unlanded WORK, never the
# captain's question), and bin/fm-captain-hold.sh answer stays the only act
# that closes the call.
# Automatic sweep calls additionally require reap eligibility before cleanup;
# bin/fm-idle-session-reap.sh's header owns that admission contract.
# The captain-call retention path below applies to ordinary teardown admission.
# REFUSES if a ship's deliverable has not LANDED and its locally-only tips
# lack recorded bundle preservation below, because cleanup hard-resets/removes
# the worktree and kills its processes.
# A pushed branch is recoverable work, not a delivered result.
# A ship has landed only when its PR is merged and
# GitHub reports a PR head that contains the current local work, or its content is
# already present in the up-to-date default branch. This recognizes the common
# squash-merge-then-delete-branch flow, where the branch's own commits live nowhere
# on a remote yet the change is fully in main. A task whose meta records
# base_branch= (bin/fm-spawn.sh) runs that content check against origin's copy of
# its base branch instead of the default branch.
# Formal model-check pointer: .agents/skills/verify-vernant-dispatch/SKILL.md
# models forge-confirmed closure invariants (`CloseAfterMerge` and
# `NoPrematureClose`); run its check before changing teardown closure gating.
# Squash merges collapse the branch's commits, so per-commit patch ids against main
# no longer match, and a pipeline rebase can leave the local worktree diverged from
# the PR head. A diverged copy is not treated as landed: path-set coverage, git
# cherry, and merge-tree containment each fail to prove content landed without also
# accepting unlanded edits to the same paths. Teardown still accepts a merged PR
# whose head contains the current local work (ancestor or equivalent patch ids),
# or a clean content-in-default tree match. A copy left on pre-rebase commits
# (even ones pushed to another remote) is also accepted when every commit the PR
# head and the default branch lack has a patch id among the PR head's own commits
# and each merge commit is exactly what git produces from its parents; a refusal
# then names the commits that are not proven. The pipeline's own review and
# document steps rewrite and add commits, so a copy that was the pipeline's input
# is also accepted when the no-mistakes run record proves it: a run whose pr_url is
# the merged PR pushed exactly the merged PR head (last_pushed_sha), and the copy's
# HEAD is that run's input head (submitted_head_sha). A copy at any other commit,
# a run that pushed another head, or a missing record
# (state database, run row, pushed head, input head) refuses and names the record.
# Anything else refuses unless the recorded bundle alternative below holds.
# Recorded bundle preservation is an attended cleanup alternative, not proof of
# delivery. The idle reaper (FM_IDLE_REAP_ADMISSION=1), supervision branch
# (FM_SUPERVISION_ACTOR=branch), and away or quiet cleanup (a .afk or
# .afk-contract record in $STATE) cannot use it, even on an interrupted return.
# The independent bin/fm-copy-sweep.sh never uses this alternative either.
# A close note is bookkeeping only and grants no removal authority.
# Its record is $DATA/$ID/preservation-bundles.tsv (normally
# $FM_HOME/data/<task-id>/preservation-bundles.tsv): exactly ONE line of three
# TAB-separated fields: absolute bundle path, lowercase SHA-256 (64 hex), and
# space-separated full commit tips advertised by git bundle list-heads.
# Re-bundling replaces the line; a record of more than one line, or a blank or
# malformed one, refuses. The path cannot contain TAB, CR or newline.
# The record and source bundle must be regular nonsymlink files. Admission
# copies the proved bundle into $DATA/$ID/preserved-bundles/<sha256>.bundle and
# verifies the stored SHA-256 and git bundle verify once; later proofs reuse that
# fixed path while its SHA-256 matches the record. Only the stored copy's
# physical location is checked: it must be outside
# roots this cleanup removes (the copies, returned slot, tasktmp, launch-home
# scratch, and task state directories: .inbox, .git-hooks, .dsh and
# .nm-read-cache-<task-id>). Symlink aliases into those roots also refuse.
# Other registered worktrees and enclosing pool folders are not removal roots;
# a firstmate home can keep its data there. No source-location restriction is
# needed once the stored copy is proved. A missing source can use the already
# stored copy; an existing but changed source still refuses.
# The recorded bundle must pass git bundle verify in the copy, match its recorded
# SHA-256, advertise and record every maximal tip of git rev-list --children
# <ref> <removed-refs> --not --remotes, and restore on its own: fetching every
# recorded tip from it into a fresh empty repository must succeed and pass
# git fsck --strict. <ref> is the copy's HEAD (detached included) or a removed
# copy's branch tip, and must carry a locally-only commit of its own, so a
# pushed-but-undelivered ship still requires the existing delivery proof.
# <removed-refs> covers the task and returned slot HEADs in this ref store and
# task archive branches archive/<task>-(submitted|pipeline)-<8hex>, the only
# additional branch refs teardown can delete; the archive reaper still needs
# its independent merged-lineage proof. Unrelated unheld branches survive and
# need not be bundled. Each removed nested/foreign copy also gets its own proof.
# A thin bundle, truncated pack or missing tip refuses; ancestors need not be
# separate bundle heads.
# Every proof reads the record and the bundle's digest again and verifies coverage
# again; only a completed isolated restore is remembered in this process, by
# bundle digest, object format and recorded tips, so the final custody rechecks
# and the nested, prior and foreign copy proofs do not repeat it. No proof
# result is cached on disk.
# Success prints the bundle path, hash and preserved tips, and never waives dirt,
# ignored-file preservation, process, ownership or closeout-driver proofs.
# The returned slot keeps its ignored files. On the ordinary bundle route, every
# own copy cleanup sweeps (including anchored or landed prior copies) refuses
# while it holds an ignored file outside teardown_preservable_ignored's allow-list:
# land the task's commit to leave the bundle route, or move the file out.
# Landed-only cleanup and --force keep their existing rules.
# Those commits still go to the captain to land or drop, so the bundle route
# also requires the captain's call to be filed already: this task's backlog row
# must be held for the captain, and an open captain-held task in this home
# (this row, or a separate one when this row is held on another question) must
# have a hold reason that names the bundle path and every recorded tip in full.
# Teardown only reads held rows; it never creates or changes a hold. Without
# that call it refuses and prints the exact bin/fm-captain-hold.sh hold command
# (with --title and the ship's --repo when the task has no row, so it files a
# captain-kind row under that project), whose reason
# names the copy's unlanded tips apart from the bundle's recorded advertised
# tips, since an advertised tip may already be landed. A home whose backlog
# transition does not apply (Orca cleanup recovery or a manual backlog) has no
# row that can hold the call, and a closed row cannot be held, so the route
# refuses there with that predicate and no command. Work that the
# ordinary landing proof accepts never reaches this requirement. The held row
# then takes the captain-held retention described above, recording
# "Deliverable of the finished work: preserved in bundle <bundle path>, not
# landed", never a PR or "local main". A later proof that changes the close's
# links restages the pending close. The captain's answer closes the row with no
# note, and its captain hold kind keeps it out of Recently Landed; a replay
# that finds the hold already released closes it on the bundle note, which
# bin/fm-landed-lib.sh keeps out of Recently Landed without marking it a drop.
# A Vernant-locked copy still needs its driver's independent landing verdict.
# To create a self-contained bundle and its record (no creator is run by teardown),
# choose an absolute source bundle path (temporary locations are supported),
# set copy, task and FM_HOME explicitly, then run under bash:
#   bundle=/durable/preservation/task.bundle
#   mkdir -p "${bundle%/*}" "$FM_HOME/data/$task"
#   git -C "$copy" bundle create "$bundle" --all &&
#   git -C "$copy" bundle verify "$bundle" &&
#   digest=$(shasum -a 256 "$bundle" | awk '{print $1}') &&
#   tips=$(git bundle list-heads "$bundle" | awk '{print $1}' | LC_ALL=C sort -u | paste -sd ' ' -) &&
#   printf '%s\t%s\t%s\n' "$bundle" "$digest" "$tips" > "$FM_HOME/data/$task/preservation-bundles.tsv"
# then file the captain's call with the command a refusal prints, for example
#   bin/fm-captain-hold.sh hold "$task" --owner captain \
#     --boundary destructive --if-no 'Keep the copy and bundle; do not discard the commits' \
#     --reason "Land or drop the unlanded commits of $task: preserved in bundle $bundle, recorded tips $tips."
# The original record remains the held call's identity; its SHA-256 names the
# fixed stored path, which the close note also names. The original bundle may be
# deleted after admission. Keep data/<task> until the commits are no longer
# needed; ordinary task cleanup retains it. Retiring a firstmate home (a
# secondmate home, or a forced child home) refuses before any removal while any
# data/*/preserved-bundles/*.bundle remains in it, and lists each one: remove a
# stored bundle once its land-or-drop call is answered, or move it to a durable
# location outside that home and update its record. Restore from the stored path:
# git -C <restore-repo> fetch <stored-bundle-path> <tip-sha>:refs/heads/recovered.
# The PR itself is resolved from the task's recorded pr= when present, or - when
# no pr= was ever recorded (e.g. a yolo-authorized merge on a repo with no PR CI,
# where the usual "checks green" fm-pr-check.sh trigger never fires) - by looking
# up a merged PR whose head branch matches the worktree's branch, fetching its head
# via refs/pull/<n>/head when the branch itself was deleted. So a missing pr= never
# by itself causes a false refusal of landed work.
# A gh lookup error falls back to the content check; if that is also inconclusive,
# teardown refuses rather than risk discarding unlanded work.
# Uncommitted changes are never landed; dirty refusals distinguish untracked-only
# leftovers from tracked edits and list at most ten non-exempt untracked paths.
# local-only projects additionally accept a clean existing copy whose HEAD is
# contained in refs/heads/<default>, regardless of remote reachability.
# An absent recorded copy or one that is not a Git worktree completes only
# when its recorded GitHub PR is confirmed merged by the forge, or through
# captain-authorized forced discard below; otherwise the backlog stays open.
# The one exception is a task's own nested copy that an earlier teardown
# removed: teardown_nested_slot judges it first by its branch= ref.
# After landing and runtime cleanup pass, ship teardown also reaps only local
# archive/<task>-{submitted,pipeline}-<8 lowercase hex> branches whose exact head
# is an ancestor of the merged PR head, or whose non-merge commits all have
# equivalent patches in that head.
# The PR head must match its forge-reported merge commit on every changed path.
# Forced discard, unavailable proof, non-ancestor merge commits, checked-out
# archives, an archive that is a symbolic ref or a filesystem symlink, or a
# concurrently moved ref keep the archive and name it; another
# task's refs and records-only shared/reassigned slots remain untouched.
# Scout tasks (kind=scout in meta) carve out of that check: their worktree is
# declared scratch and the regular, nonsymlink, nonempty report at
# data/<task-id>/report.md is the work product. Non-forced teardown also requires
# the shared unresolved-decision completion gate to verify its captain-held inventory.
# A scratch copy (kind=scout) and a --force run discard untracked content.
# Treehouse's return resets with `git clean -fd`, which never deletes a nested
# git repository, so the pool slot stays dirty and later checkouts skip it.
# Before that return, teardown runs `git clean -ffdq` in the copy, and a forced
# secondmate teardown does the same in each child copy it returns.
# The second -f removes nested repositories, and -x stays off so ignored files remain.
# A ship teardown without --force does not run that clean: it refuses untracked
# entries, except those under the .claude/ allowance, so a nested repository
# there can still survive the return.
# After a return that succeeds, teardown reads `git status --porcelain --untracked-files=all`.
# Any remaining output, a status read that fails, or a copy that is missing or
# no longer a readable worktree is reported at once with the lost pool slot and
# what remains. Teardown then finishes every cleanup step, reports the lost slot
# instead of a clean return, and exits 4. Exit 4 means only "cleaned up, but a
# returned pool slot was lost"; refusals and errors exit 1, and an invalid
# request exits 2. A local retirement of a remote secondmate whose remote run
# exits 4 still completes locally, forwards only the remote lost-slot warning
# to stderr, and then exits 4.
# Before destructive cleanup, teardown validates task check artifacts as
# ordinary single-link files on the state device. It refuses and preserves
# task state when that proof fails; otherwise it removes the task's check,
# trust record, PR sidecar, and publication record with the rest of the
# volatile state.
# That volatile state includes the watcher's per-task .seen-* signature for
# the task's turn-ended file, minted by bin/fm-wake-lib.sh (the .seen-*
# signature for its status file and its .hb-surfaced- heartbeat marker are
# already retired by status_retire_presentation_task) - and, once the
# recorded pane is proven gone, an orphaned Herdr presentation journal: a
# binding of exactly that pane, or a version 1 attempt whose
# token-bearing projected workspace is itself confirmed gone, names nothing the
# session-start sweep could still close, while a journal bound to any other pane
# - or a version 1 attempt whose workspace is still present or unreadable - may
# name a live quarantined space and is retained for that sweep.
# data/<id>/ is deliberately left in place: a successor spawn reads brief.md
# from it.
# Worktree-slot ownership (teardown-slot-collision): a treehouse pool slot is
# reused across tasks, so a stale, duplicated, or drifted worktree= record can
# name a slot a DIFFERENT live task now holds. Cleanup reaps task-owned processes
# and hard-resets the path before returning it, so releasing a slot that is not
# genuinely this task's destroys another worker's live work. Before the first
# cleanup step, teardown verifies record exclusivity: no OTHER task record in
# this home or any locally registered Firstmate home may name the same live path
# in its worktree=, home=, or prior_worktree=. One live path with two task records
# is the reuse collision itself, whichever record is stale. A non-forcing
# cleanup of a finished ship or scout sharing a pool slot with another
# ordinary root record is records-only, even for a nested copy: it skips
# slot-wide cleanup, proves
# delivery from its recorded PR or own branch when its record names the shared
# root (a nested own copy keeps the ordinary dirty and landed-work proof and
# stays in place; a scout still needs its report and completion gate), and
# releases only its own Firstmate claim beside the slot. Before that, while this task still holds the slot's claim or the slot
# carries none, Treehouse's state must durably hold the slot under
# fm_task_copy_pool_slot_held's proof, protecting the interval before the
# remaining record moves; an unleased-slot refusal names the state-only lease
# remedy, while a recovered-state lease has none (docs/agent-control.md). A root
# record whose slot claim names another task is not on this route: the slot
# was reassigned, so it needs no lease proof and keeps the reassigned-slot
# cleanup below, which leaves that claim intact.
# Treehouse's lease and every copy, branch and file under the slot stay
# untouched; slot-wide run/process cleanup and post-cleanup branch pruning
# are skipped, but a retiring task's own nested copy gets the ordinary
# identity-proven run, private launch-agent and process cleanup, then its
# ordinary safety recheck before its claim or record goes. Retire other
# finished shared records the same way, then use
# fm-control reassociate for the remaining record's real copy;
# docs/agent-control.md owns that route.
# A slot whose owner claim (below) names another task likewise touches nothing
# under the slot. Its exclusive return scan, dirty/landed-copy admission and
# post-cleanup clone sync are skipped: that copy and its Git refs belong to the
# claimant, not the stale task whose endpoint and records are being retired.
# Like the shared root, it still proves delivery from its recorded PR or own
# branch, and refuses with its records in place otherwise.
# Forced cleanup keeps its existing overlap refusals; this records-only
# shared-root route never needs --force.
# Two or more live ordinary records can work in their own copies nested in one
# pool slot, each naming the slot as prior_worktree= (the shape
# bin/fm-control.sh reassociate --also leaves). A task's cleanup then removes
# only its own current copy, once the ordinary dirty and landed-work proof and
# the closeout-driver proofs below pass for that copy alone, and leaves the
# slot, Treehouse's lease, every other record and every copy in it untouched:
# it reserves, reaps, scans and returns nothing slot-wide, and passes the slot's
# claim to the first remaining peer when it was this task's. A peer's
# prior_worktree= custody is passed over only while
# bin/fm-task-copy-lib.sh's fm_task_copy_prior_root_released proves that peer
# works in its own copy inside the slot and no other record still names the slot
# or a directory enclosing it as worktree= or home=; any other overlap keeps its
# refusal. The last task out returns the slot by the ordinary route, with its
# foreign-copy proofs (docs/agent-control.md owns the rule).
# That scan alone cannot prove THIS record is the current owner, because the task
# that took the slot next may leave no record it can reach - its own worker may
# have exited and its record been cleaned up, or it may live in a home this
# machine does not register - which is how a released-then-reassigned slot was
# returned out from under a live worker (observed 2026-09-07). So teardown also
# reads the slot's own owner claim, written by bin/fm-spawn.sh at the moment the
# slot is taken and dropped here once it is genuinely returned; bin/fm-wake-lib.sh
# owns the claim, its location, and its states. A claim naming another task is
# proof of reassignment: the slot is no longer this task's, so teardown warns,
# names the claimant, and then finishes only this task's own endpoint and records.
# A claim that cannot be read proves nothing either way and refuses; inspect or
# repair the claim file at the printed path and re-run - never remove it, since
# an absent claim proceeds and would return a slot that may be another task's. An
# absent claim - a slot taken before claims existed, or already returned - keeps
# the record-scan protection, because refusing it would strand every task in
# flight across that change on no evidence at all. Independently, before any
# forced Treehouse return of a Git directory (pool slot or not), its Git
# worktree registrations must contain no nested
# copy outside this task's individually proven copies; otherwise teardown
# refuses, even with --force, and names each such copy, except that without
# --force a copy the held-copy rule below leaves standing does not refuse the
# close. If an active record
# owns that copy's work, reassociate that task to it first. A nested copy that
# no record of this task names is a foreign copy (Vernant's
# start_task_worktree.py creates and locks one at <slot>/.claude/worktrees/<name>),
# and teardown releases it only after it proves all of: no other active task
# record names it; no process outside this teardown runs in it and no live
# process outside this teardown is its lock launcher (a process is teardown's
# own when it, or an ancestor by parent chain, has a cwd exactly at a root retire
# sweeps and passes Fix 2's ownership proof, and a launcher pid that started after the lock file was written is a
# recycled pid and owns nothing); retire sends TERM to each such launcher and
# each such process running in the copy, waits a bounded time, and sends no KILL,
# and one still alive refuses the release, named by its pid, while a process
# that is not teardown's own is never signalled and refuses at once, named by its
# pid; it is a clean worktree root, and each ignored file it holds is either
# regenerable machinery or copied with its SHA-256 into the task's data
# directory before removal (a foreign copy that holds any other ignored file is
# held instead, below, wherever the held-copy rule applies); and its work passes
# the existing landed-work rule, which also accepts the recorded bundle
# alternative above. A copy whose work is neither proved landed nor held by a
# recorded bundle stays, with the reason written, and refuses the close unless
# the held-copy rule below applies.
# A copy locked by Vernant's creation lock (vernant-session-active
# owner=launcher:<pid> launcher=<pid>) is released and removed by Vernant's own
# driver, scripts/git-stability/closeout_pr.py --cleanup-worktree <copy>
# --execute-cleanup, run from the slot (FM_TEARDOWN_VERNANT_PYTHON names the
# interpreter); an unlocked copy is removed with a plain non-forced git worktree
# remove. Removal deletes the copy's checkout and the allow-listed ignored files
# in it (symlinks, virtual environments, node_modules and tool caches,
# .DS_Store, Firstmate's hook files, regenerable build caches, and anything
# ignored under its .claude and .opencode trees); any other ignored entry is
# preserved first in data/<task>/nested-copy-preserved with its SHA-256. It loses
# no commit, because the work is landed or held by a recorded bundle, and no
# tracked change, because the clean proof refuses one. The clean proof skips
# untracked files under .claude only; the ignored-file proof skips ignored files
# under .claude and .opencode; plain git worktree remove still refuses a copy
# that holds an untracked file. On the pool-slot route the release runs before
# the final project-lock wait, so the driver never runs while the lock is held,
# except when teardown keeps project custody through the return. A lock in any
# other format, a driver refusal, or a copy still registered afterwards refuses.
# A driver refusal saves its complete combined output unchanged in a private
# data/<task>/vernant-closeout.XXXXXX file, names that file (or the data/<task>
# directory it could not save into), and prints the last 20 lines with control
# characters sanitized. Successful closeouts print no driver output and create
# no durable output file.
# The task's own nested copy that Vernant's creation lock holds takes the same
# driver route instead of a forced removal, before the final project-lock wait
# like a foreign copy, after the clean and landed proof and the same ignored-file,
# record, process and launcher proofs; an own copy that is not locked is removed
# as before.
# Apart from the held-copy rule below and the kept-own-copy rule after it, every
# other case, including a half-removed copy, refuses as before; --force never
# waives these proofs. The by-hand route is in docs/agent-control.md.
# Held copies. A foreign copy that is clean, owned by no record, process or live
# launcher, and held back only by ignored files that exist nowhere else or by a
# HEAD that is not proved landed does not stop the close of a task whose own copy
# passed the landed-work proof (bin/fm-teardown-nested-lib.sh owns the rule).
# The task closes: its backlog item goes to Done, its record and runtime state go,
# and only its own nested copies the proof covers are removed; an own nested copy
# that holds another Git repository or linked worktree refuses instead, since no
# ref would keep that repository's commits. The pool slot is reserved under a
# durable lease exactly as an ordinary return reserves it, but it is not
# returned, and no foreign copy is touched; a slot that cannot be proved durably
# leased refuses the close before anything is removed. Each held copy is appended
# to data/held-foreign-copies.log, once, after every proof has passed and before
# anything is removed; a record that cannot be written refuses the close. The
# output names each held copy and the next step for its owner. --force never
# holds a copy, nor does retiring a secondmate home, a copy inside the task's own
# nested copy is never held, and a copy that is dirty, owned, or has a process in
# it (this teardown's own included) still refuses. A copy the hold does not apply
# to that holds unique ignored files has them preserved and is released like any
# other proved copy. docs/agent-control.md owns the rule.
# Kept own copies. When the driver keeps an own nested copy (exit 3 with
# cleanup_ignored_payload_archived_tree_retained: it writes one more archive and
# keeps the tree on every call), teardown runs no destructive step on that copy (no
# removal, reset, checkout, signal or lock release). It records the driver's answer
# in one record, the copy sweep's receipt data/copy-sweep/retained/<sha256 of the
# copy path>, and closes the task as a held copy does, the slot under a durable
# lease, only when the copy is landed and clean and its unique ignored files are in
# the driver's verified archive and in the task's preserve; otherwise it refuses
# with the named reason. A retry whose record still matches the copy asks the driver
# nothing and judges the recorded answer again; the retire step then leaves that copy
# out of its swept roots. A first run reaps as before, since the driver has not yet
# answered. An own locked copy's preserve is never rebuilt, overwritten or removed:
# a copy no preserve agrees with goes in the next free name beside it. A close that refuses
# because the copy's record cannot be written leaves a refusal record in
# data/<task>/closeout-refused/. A retry of a task that closed this way says it is
# already closed and names the record. --force waives none of it, and nothing here
# removes a kept copy: its release depends on Vernant's driver.
# bin/fm-teardown-nested-lib.sh ("Kept own copies") owns the mechanics and
# docs/agent-control.md the rule.
# Why Treehouse's own state cannot answer this for crewmate slots, and why the
# claim file sits on top of it, is owned by bin/fm-wake-lib.sh's slot-owner
# claim comment.
# The recorded endpoint's exact task identity and the record's spawn incarnation
# are validated separately
# before cleanup. Its current working directory is only incidental process
# state: the same worker remains the owner after changing directory, so cwd can
# never veto teardown of that exact recorded endpoint.
# The ownership scan and pool mutations hold a project-identity lock in the
# local root Firstmate home's state directory, as resolved by
# bin/fm-wake-lib.sh's fm_firstmate_root_home; a home seeded from another
# machine anchors its own lock. Fresh Treehouse spawns hold that same lock
# from allocation through metadata publication, closing the publication gap.
# Ordinary teardown takes it briefly to prove ownership, again after every
# non-destructive refusal check to recheck ownership and reserve its slot with
# Treehouse's state-only durable lease, and finally to recheck, return the slot
# and remove the record that names it. A refusal before that reservation
# leaves no new lease; a failed cleanup after it retains the lease.
# A recheck that finds the slot's claim now names another task reserves and
# returns nothing: the earlier landed-work proof may have read the claimant's
# copy, so teardown releases project custody and re-proves this record's own
# delivery as the reassigned-slot cleanup above does, before its next
# destructive step, refusing with its records in place when that proof fails.
# That holds when the record's copy is the slot itself. A current copy nested
# inside the slot, reassociated or, for a ship, not, stays this task's own
# whoever the claim names: only the slot steps are dropped, and the copy's
# runtime is retired and its landing proved exactly as for any reassociated copy.
# Pool-custody admission alone does not identify a slot to return: a nested
# copy with no derived return slot uses ordinary copy cleanup, even when an
# interrupted teardown left a pending-return record with an empty slot field.
# A slot whose state is neither held nor unleased (recovered, conflicting,
# unreadable, or needing jq), or an unleased slot whose installed treehouse is
# missing or has no lease command (probed once with treehouse lease --help),
# cannot be reserved; teardown logs that state and keeps project custody from
# the reservation point through the return with treehouse return --force, as
# before the narrowing.
# So does an unleased slot in a superseded pool folder: treehouse lease takes a
# slot NAME and resolves it in the project's current pool, and a pool folder
# follows the origin URL and the Treehouse root, so a copy left in an older
# folder after either moved shares its name with a different copy. Such a slot
# takes the ordinary route: the landed-work test runs unchanged first, and only
# then is the slot returned by path with the same treehouse return --force every
# ordinary teardown uses; no operator --force is involved. A held close or a
# shared-slot retire, which leaves copies in it, leases it by its exact path
# with treehouse lease --path, and refuses when the installed treehouse has no
# --path. After the reservation and the held-copy record checks, the lease an
# earlier teardown took by name is released with treehouse return <path>
# --if-lease-holder <this task>: only the current-pool slot that bears the
# recorded slot's name, only when this task holds it, no other task claims it,
# no process runs inside it, and no copy is registered or recorded inside it
# (docs/configuration.md "Superseded pool folders").
# Placing an unleased slot, or one held by this task's own lease, is fast where
# Treehouse has pool-dir; otherwise it costs one 11-23 s treehouse status listing
# per teardown under the project lock.
# Pipeline conclusion, process reaping, endpoint closure, status retirement,
# backlog completion and clone sync otherwise run outside project custody.
# Successful landing proofs bind to immutable commits; final dirty/HEAD checks
# reuse those proofs without doing forge or fetch work while the narrowed lock
# is held.
# Forced secondmate teardown proves every descendant under its project locks
# just before its first child is touched, durably reserves the owned slots and
# releases project custody before slow cleanup, or keeps every descendant lock
# through cleanup when a slot cannot be reserved. Each actual child return and
# matching record removal otherwise takes only that child's project lock and
# releases it immediately. A refused return of a child whose own slot is
# durably leased, whatever state its siblings' slots are in, keeps that slot,
# the child's record and the pending-return record for a retry; only a child
# whose slot was never leased, and so ran under whole-cleanup custody, falls
# back to the guarded raw removal of its copy.
# Project-lock contention uses bin/fm-project-lock-lib.sh's FIFO wait, which
# refuses only when the holder stalls past the measured allowance, with holder
# progress messages; callers no longer need retry loops for allocation/return
# contention. Before anything is closed, the idle reaper's teardown
# (FM_IDLE_REAP_ADMISSION=1) instead makes nonwaiting ownership and reservation
# attempts, so contention exits FM_PROJECT_LOCK_BUSY_EXIT with nothing closed
# and the next sweep retries. Once processes or endpoints may be gone, the
# reaper's return stage and every forced child return wait in that FIFO queue
# instead, each waited admission follows the progress-based idle allowance and
# 30-minute telemetry-uncertainty extreme owned by bin/fm-project-lock-lib.sh.
# Independently, the reaper and bin/fm-merge-prune.sh stop a teardown that has gone
# silent (no output and no process-tree CPU progress for their stall interval); it
# keeps its durable record and is retried by the next sweep without a refusal memo.
# While a read-only no-mistakes query waits, teardown prints a progress line every
# tenth of the repo-wide quiet interval, so that outer stop never mistakes a live
# wait for silence; the query's own stall interval (FM_TEARDOWN_NM_STALL_SECS) is
# the one judge of a silent daemon. A query that goes silent leaves the answer
# unknown, never "no run is parked", "still parked" or "not landed". A run-record
# read the landing proof needed prints "unknown: the no-mistakes run record did not
# answer; retry teardown", fires no unlanded-work guard event and exits
# FM_PROJECT_LOCK_BUSY_EXIT, except in the skipped-copy release pass
# (teardown_skipped_copies), which keeps that copy's lease and leaves the exit
# status alone. A silent parked-run lookup or abort confirmation
# prints an UNKNOWN line and exits FM_PROJECT_LOCK_BUSY_EXIT with nothing more closed,
# except under --force, where the captain's authorized discard goes on and prints
# and records (data/<id>/no-mistakes-unknown.log) that the run state is unknown;
# from then on every daemon read of that teardown and its children (FM_NM_READ_STALLED)
# is unknown at once instead of waiting out the stall again. A final-outcome
# delivery whose ship acceptance is unknown (`fm-inactive-reconcile.sh report`
# exits 75) also prints an UNKNOWN line, keeps every record and exits
# FM_PROJECT_LOCK_BUSY_EXIT; under --force that report instead delivers the line
# marked acceptance unknown (bin/fm-inactive-reconcile.sh's header owns it).
# The sweeps retry FM_PROJECT_LOCK_BUSY_EXIT and record no refusal for it.
# As soon as a slot is reserved, or this task's own claim
# beside a slot another task leases awaits release, and before any cleanup
# that can fail and before the pending backlog close is published, teardown
# records state/<id>.teardown-return-pending (bin/fm-wake-lib.sh's
# fm_teardown_return_pending owns the contract; a forced secondmate teardown
# records it for itself, naming the child; an accepted --legacy-record stamp
# rebinds it to the stamped generation, and a rolled-back stamp rebinds it
# back). Any later refusal keeps that
# durable record: the open-work ledger reports it, session-start backlog
# replay leaves the record for the retry, the idle reaper selects the task by
# that record unless its worker reads busy again, and every project
# admission of that retry, including ownership and reservation, waits in the
# FIFO queue. A waited admission that reaches the stall limit exits
# FM_PROJECT_LOCK_BUSY_EXIT, so the next sweep retries it rather than standing
# on a refusal memo; a lock error keeps exit 1 and is recorded as a refusal.
# Project holders never wait for task custody (fresh spawn refuses a held
# task-set lock), so these waits cannot deadlock with the descendant locks
# recursive cleanup holds.
# Recursive cleanup already holds every descendant home's lifecycle locks, so
# its admission makes one nonwaiting attempt per descendant project lock that
# never jumps a queued waiter; it collects and deduplicates those paths and
# tries them in global byte order before slot proofs, so opposite child
# enumeration orders cannot each hold the project the other needs.
# Project waits run after this task's lease-guard, control and metadata locks,
# so a steer or control action on this same task waits for teardown; no other
# task waits on those locks. Project custody never spans a wait for task custody,
# which would stall unrelated allocation behind that task's lifecycle action.
# Other lifecycle lock refusals are unchanged.
# These refusals are not relaxed by --force: --force authorizes discarding THIS
# task's unlanded work, never another task's live work. Nothing of this task's
# own is removed by a refusal; reconcile whichever record is wrong and re-run.
# Orca tasks use the same safety checks, then close the recorded terminal and
# remove the recorded worktree through `orca worktree rm`; teardown never guesses
# an Orca target from ambient CLI state.
# A Herdr presentation journal never authorizes cleanup. Teardown still closes
# only the exact task pane from ordinary endpoint metadata and never calls
# `workspace close`. It retires the non-authoritative journal only when a
# read-only token correlation agrees with that endpoint and pane closure is
# confirmed. Otherwise the journal stays quarantined for manual inspection.
# Projected closes share the presentation-order lock, refuse to close the
# captain's active tab, and restore the exact response-derived pre-close tab
# if Herdr's last-pane cleanup focuses an unrelated neighboring workspace.
# Secondmates (kind=secondmate in meta) are retired explicitly. Normal
# teardown refuses while their home has in-flight crewmate meta files; --force
# is the approved discard path that prevalidates child removal targets, locks each
# descendant home's task set before enumeration, and holds those locks through
# child cleanup. Contention refuses the complete forced teardown before child
# mutation. Local and remote retirement serialize their destructive phase with
# that mate's backlog-handoff lock under the registry lock. Pending handoff wake
# state is retired with the home, and local removal failure restores that state
# before preserving the route for retry. After a successful local or remote
# secondmate retirement, every parent pending-reply record for that id (resolved
# leftovers included) and its delivery confirmation is removed so retired mates
# cannot leave durable reply expectations behind. Non-forced retirement refuses
# while any of those records is still unresolved. Teardown then discards child
# work, kills child runtime endpoints, and removes the retired home. Removing a
# leased home releases its durable treehouse lease so the pool slot is freed,
# never left leased forever. If the treehouse return fails, teardown leaves the
# leased home and state in place instead of hiding a still-held lease.
# Usage: fm-teardown.sh <task-id> [--force [--drop-file <path>]] [--legacy-record]
#        fm-teardown.sh --copy <path> [--record-id <id>]   (by-path teardown, below)
# Shared slot-root recovery (from the lock-owning main session):
#   (cd /path/to/project && treehouse status)
#   If not already leased and the finished task holds the slot claim (or none
#   exists): (cd /path/to/project && treehouse lease <slot-name> \
#     --lease-holder <remaining-task>)
#   FM_HOME=/path/to/owning-home bin/fm-teardown.sh <finished-task>
#   Repeat for any other finished root record, including a completed scout.
#   FM_HOME=/path/to/owning-home bin/fm-control.sh <remaining-task> reassociate \
#     --worktree /path/to/remaining-copy --note 'Recover the actual task copy'
#   Only if that lease was added and the copy is outside the slot: inspect every
#   copy in the slot, then (cd /path/to/project && treehouse return \
#     /path/to/slot --if-lease-holder <remaining-task> </dev/null);
#   docs/agent-control.md.
#   --force skips ordinary-task dirty and landed-work checks, skips scout report
#   checks, and discards secondmate child work for kind=secondmate. Only use it
#   when the captain has explicitly said to discard the work. Ordinary work
#   additionally requires --drop-file satisfying the words-file contract in
#   bin/fm-tasks-axi.sh's header: the exact words are retained before discard.
#   A forced ship records the fixed note "dropped" without a landing probe.
#   A forced scout with a regular, nonsymlink, nonempty report keeps report
#   completion instead; either retains the captain's exact words.
#   --legacy-record accepts a task record that predates the spawn_gen field:
#   teardown then proceeds only when the recorded endpoint is confirmed dead or
#   agent-less (bin/fm-backend.sh's recovery-grade classifier), and without
#   --force the worktree still passes the ordinary landed-work checks. The
#   accepted legacy incarnation is stamped into the record before its close is
#   recorded and named in the teardown line; the flag never relaxes the
#   unlanded-work refusal, which requires authorized forced discard to bypass. A legacy- stamp
#   an abandoned attempt left behind never counts as a published incarnation:
#   the record still reads as a legacy record, so a recorded endpoint runs the
#   endpoint gate again and the retry still needs --legacy-record. The safe
#   windowless exception below retries its retained stamp without the flag.
#   A tmux record with no window names no live endpoint, so there is nothing
#   for that classifier to inspect and nothing to kill. Combined with a
#   missing spawn_gen, that leftover would otherwise deadlock: automatic
#   teardown refuses for want of spawn_gen, and --legacy-record then refuses
#   for want of a window. When backlog incarnation validation applies, such a
#   leftover (no window, no spawn_gen or only a retained legacy stamp, no
#   backend other than tmux, no Orca terminal= or other backend's <backend>_*
#   endpoint identity, and every other identity field passing the shared
#   endpoint validator as if it named the task's own window) is accepted as a
#   missing-endpoint legacy record with or without --legacy-record; the shared
#   endpoint validator is skipped so it cannot be read as the current window,
#   kill is skipped, and ship completion still faces the ordinary landed-work
#   or missing-copy admission above. Every other windowless record, including one with a
#   spawn_gen, a non-tmux backend, or an ambiguous field, still faces the
#   validator and refuses.
#
# By-path teardown: fm-teardown.sh --copy <path> [--record-id <id>]
#   The supported removal of ONE nested worktree that no task record names, such
#   as a copy whose record was lost. It reads no task record and takes no --force,
#   --drop-file or --legacy-record: each is refused by name with exit 2, and so is
#   a relative path, a symbolic link or an unknown flag. It reuses the ordinary
#   foreign-copy code (bin/fm-teardown-nested-lib.sh, "By-path teardown" owns the
#   mechanics): the same landed-work test, the same recorded-bundle route and the
#   same non-forced removal; the held-task exception and the ignored-file preserve
#   below are what differ. docs/agent-control.md owns the operator steps.
#   The target is a worktree registered strictly inside a project clone under this
#   home's projects/ or inside a Treehouse pool slot of one, and is removed with
#   non-forced `git -C <clone> worktree remove` (Vernant's closeout driver when it
#   carries Vernant's creation lock). A slot, a clone, an unregistered directory, a
#   path outside this home and any path that is not exactly a registered worktree
#   refuse. No treehouse call is made, no slot is returned and no branch is deleted.
#   The copy is removed only when every proof holds, each refusal names its reason,
#   leaves the copy untouched and exits 1:
#     - no live task record in this home or any local home names it as worktree=,
#       home= or prior_worktree=, and a Treehouse slot's owner claim does not name
#       a task whose record is live in any local home, a claim naming this run's own
#       record id included (a claim naming no live task is stale; one that cannot
#       be read refuses);
#     - no process has it as cwd or holds a file open in it, by a scan of every open
#       file that refuses when it cannot run, run first and again immediately before
#       the audit line and the removal; nothing is ever signalled;
#     - it is a clean worktree root and holds no ignored file that exists nowhere
#       else outside .claude and .opencode, which are preserved whole (the retained
#       mode of the ignored-file preserve) in data/<record-id>/nested-copy-preserved
#       before the removal; ignored files only: .claude or .opencode content that
#       git does not ignore is untracked and stops git's own non-forced removal;
#     - it holds no other registered worktree and no other Git repository, found
#       anywhere in it, .claude and .opencode included: a nested clone, another
#       project's worktree or a bare repository (HEAD, objects and refs together),
#       except a bare repository whose every file the copy's own repository tracks
#       and holds unmodified, with no index flag (assume-unchanged, skip-worktree)
#       hiding an edit, which is landed content (a fixture): an untracked, ignored,
#       modified, flagged or unreadable file in it, or a failed git read, counts;
#     - it carries no lock but Vernant's creation lock, whose launcher process must
#       be proved gone: a ps that was refused, failed or said anything but "no such
#       process" counts as possibly alive, and a process-table read made under the
#       restriction that refused ps proves nothing (rule=lock-launcher-owner);
#     - its HEAD passes teardown_landed with no branch and the plain no-mistakes
#       rule (reachable from origin's default branch, or its content already
#       there), or the recorded-bundle route above: a verified bundle recorded in
#       data/<record-id>/preservation-bundles.tsv, attended only, and the captain's
#       land-or-drop call, which for a copy with no task row is ANY open
#       captain-held row whose reason names the bundle path and every recorded tip.
#       That exception to the held-task rule is judged where it is granted
#       (teardown_by_path_exception_clear), by the owner of each proof, whatever ran
#       before it: a clean stable tree and no unique ignored file, no live record in
#       any local home, no process in the copy or holding a file in it, no creation
#       lock launcher that may be alive, no live task's slot claim (the run's own
#       record id included), no other registered worktree or Git repository, and
#       the recorded bundle verified again with every recorded tip named by the open
#       call; its refusal names that row. Locating the copy, the audit record, the
#       path lock and the lack of any --force are the route's mechanics, not the
#       widened harm. When no row names the bundle, the refusal prints the exact
#       bin/fm-captain-hold.sh hold command. Landed work needs no call.
#   The record id names data/<record-id>/ for the bundle record: --record-id <id>,
#   or by default `copy-` and the first 16 hex digits of the SHA-256 of the copy's
#   canonical path, which a refusal prints. An id that names a live task refuses.
#   After the proofs and before the removal it appends one line to
#   data/record-less-copy-removals.log: UTC time, record id, clone, copy, HEAD and
#   the proof (`landed` or `bundle <stored bundle>`), tab separated; a line for the
#   same id, copy and HEAD is not written twice, and the line is never a proof.
#   One run holds a lock on the path (state/.teardown-copy-<hash>.lock), so a second
#   run on it refuses. A rerun proves everything again. A copy already gone that
#   no clone still registers, every registration list read, exits 0 and names its
#   audit line, or refuses when no line names it; a gone copy a clone still
#   registers refuses and names `git worktree prune`, which this mode never runs,
#   and a registration list or projects folder that cannot be read refuses, for a
#   present copy too. A registration, or its gitdir, that is a link whose target
#   cannot be checked (dangling, or inside a folder nobody may search) cannot be
#   read either: git leaves it out and exits 0, so the refusal names it.
#
# Transient / stale worktree git lock recovery (teardown-lock-race): a crew process
# killed mid-git-operation can leave a .git/worktrees/<wt>/index.lock (or, for a
# non-linked worktree, .git/index.lock) that makes `treehouse return --force` fail
# with Unable to create '...index.lock': File exists. That lock is usually transient
# (the dying process finishes or exits within seconds) and must never be force-deleted
# while a live git process might still own it - the fix is patience, not rm.
#
# On that failure signature only, teardown_treehouse_return:
#   1. Retries up to FM_TREEHOUSE_RETURN_LOCK_RETRIES times (default 3), waiting
#      FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS (default 1s; falls back to the older
#      FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS name when the new one is unset) between
#      attempts. Retries key off the error text, not whether the lock file still
#      exists after the failed attempt - a lock that self-clears mid-check still
#      deserves a retry of the return. When the caller passes a post-lock
#      safety check, a retry waits on while the lock is still there and, once
#      it has cleared, runs that check first, as after step 3's cleanup: the
#      process that held the lock may have left work the forced return would
#      reset.
#   2. Other treehouse return failures still abort immediately and loudly (no retry).
#   3. If every retry still hits the lock signature and the lock remains, it is removed
#      and the return tried once more ONLY when the lock is provably stale per
#      bin/fm-lock-lib.sh's fm_lock_is_provably_stale, passing the worktree dir as the
#      companion directory and FM_STALE_WORKTREE_LOCK_AGE_SECS (default 30s) as the age
#      threshold. That shared proof owns the exact lsof-holder, mtime-age, and fail-safe
#      rules.
#   4. If retries exhaust and the lock is not provably stale, teardown fails as loudly
#      as a normal return failure and notes that the lock persisted across the retry
#      window. A missing `lsof`, or a lock that fails any stale check, is treated as
#      NOT provably stale (fail safe): the lock is left untouched.
# The same proof is used when non-force safety inspection cannot run because the lock
# is present; teardown clears only a provably stale lock, then re-runs the safety
# checks before any destructive return. Teardown output notes every wait, retry, and
# removal so the operator can see what happened.
#
# Pre-teardown cleanup sequence (runs once every landed/discard-work safety
# refusal above has already passed, and BEFORE any worktree return, branch
# delete, or backend kill below - a still-active run or a leaked process may
# own live work in that worktree):
#   Fix 1 - conclude the task's own no-mistakes run. A ship task's worktree can
#     be torn down while its no-mistakes pipeline run is still PARKED at a gate
#     (awaiting_approval/fix_review/any awaiting_agent field), with no worker
#     left to ever answer it - the run then sits there holding a fleet slot
#     indefinitely (observed 2026-08-03: runs parked 7h39m and parked at a
#     post-CI approval gate after the worker was already cleaned up). A run
#     with an autonomous step still under way (running/fixing/ci) is left
#     alone: no-mistakes drives those against its own gate-repo clone, not the
#     crew's worktree, so they are not orphaned by removing the worktree.
#     conclude_task_no_mistakes_run attributes the active-or-most-recent run to
#     THIS task only when its branch AND code identity (bin/fm-nm-run-lib.sh's
#     strict fm_nm_head_matches_worktree rule) both match this worktree, then
#     runs `no-mistakes axi abort --run <id>` for that verified run instance.
#     When the run head is absent from this copy's object store - the pipeline
#     committed its fix round in its own repo and the task copy never fetched
#     it - attribution falls to the same lib's shared
#     fm_nm_runs_status_for_worktree ledger rule, whose anchored continuation
#     recognition is the only remaining path, which refuses every row shape
#     it cannot prove, and which authorizes the abort only for an explicitly
#     active (`running`) proved continuation - a terminal newest word is
#     finished history, never an abort authorization (observed 2026-09-03: a
#     run parked at a post-CI gate after fix rounds advanced its head past
#     the submitted head stayed parked forever once the task was cleaned up).
#     A run already terminal
#     (an outcome is set) or not parked at a gate is left untouched. Idempotent:
#     an already-aborted run reads back terminal and is skipped on retry.
#   Fix 2 - reap leaked descendant processes. A backgrounded/disowned process
#     started under the worktree (or its per-task tasktmp) does not receive the
#     SIGHUP/SIGTERM that closing the backend pane sends to its own foreground
#     process group, so it survives reparented to init (observed 2026-08-03:
#     two `go test` binaries, deadlines blown past by ~100x, pinning CPU for
#     hours with no live task meta to attribute them to once teardown had
#     already removed it). reap_task_worktree_processes finds every process
#     whose CURRENT WORKING DIRECTORY is this task's own worktree or tasktmp
#     root via `lsof -a -d cwd` (cheap: bounded by process count, not by
#     walking the worktree's file tree) and sends TERM, then KILL after a short
#     grace period to any survivor whose process identity still matches.
#     Ownership: a cwd at a root is only where to look. A shared service can
#     start inside a copy and keep that cwd (observed 2026-11-26: the shared
#     no-mistakes daemon auto-started in a task's slot was killed by that
#     task's teardown, ending 12 pipeline runs in three homes). A process is
#     signalled only when task_pid_proved_own proves it the task's by parent
#     chain, a proof that cannot expire: it is the shell of the validated
#     endpoint's pane or descends from it in one process-table read, or
#     descends from a process already proved, which keeps its proof by its
#     recorded pid and birth identity after the reap ends the shell above it.
#     A shared process group proves nothing (its proved members can leave and
#     its id can be reused), nor can an inherited environment or session (a
#     daemon inherits its launcher's environment, and a harness tool shell can
#     be its own session leader).
#     The endpoint is classified once: Herdr's shell_pid for the recorded pane
#     id, and for tmux, which records no pane id, the panes of the exact
#     recorded session whose window name is exactly the recorded one (a window
#     selector is never used, because tmux answers an absent window from the
#     active one). One pane is proven, none is absent, several are ambiguous;
#     an ambiguous or unreadable endpoint refuses before any close, because
#     closing it could end processes nothing proves.
#     teardown_decide_before_any_close is the one decision before any endpoint
#     close, run abort or signal: the task's endpoint, then for a secondmate
#     every child endpoint and child copy (each proved against that child's own
#     pane) and the home it returns, and for any other task the roots its route
#     sweeps and their launch agents. A home's process-event runner counts only
#     when its claim's recorded birth identity matches the live process, the
#     check its sweep makes before its first signal; its group members do not.
#     So a home that teardown returns through Treehouse, and whose process-event
#     source has a process other than the runner itself in the home (a source
#     child that inherited a cwd there), refuses even with --force: run
#     `fm-procevent.sh retire <source-id>` for that home first, then rerun
#     teardown.
#     Any process the decision cannot prove refuses before anything is closed or
#     signalled, even with --force, naming its pid, birth identity and
#     executable (never its arguments), and the copy and task stay. The later
#     checks right before each signal and each forced return apply the same
#     rule, so they refuse a set the decision accepted only for a process that
#     arrived after it, or one whose proof has changed since: the nested retire
#     proves its queued processes again after the task's no-mistakes runs are
#     concluded, and refuses one that lost its proof, or whose support lost its
#     own other than by that retire's signal. Proceeding would not spare an unproven
#     holder: `treehouse return --force` ends every process with its cwd in
#     the copy, so teardown_return_holders_proven runs immediately before each
#     forced return (slot, child worktree and home alike). A holder arriving
#     between that scan and treehouse's own is a residual the installed
#     treehouse cannot close: its refusing return mode does no cleanup, so
#     forced cleanup cannot use it.
#     The tasktmp-only sweep (a task that no longer owns its copy) names an
#     unproven tasktmp holder and continues, since removing the directory does
#     not need it dead, only when the endpoint's pane shell was proved and the
#     refusal was an unproven holder; it signals nothing after such a refusal.
#     Nested-lane boundary: a matched cwd inside a linked git worktree that
#     sits beneath either root (registered by any repository, the project or
#     a sibling clone, and including lanes this task's own worker created) is
#     never signalled, because no record proves which task owns that lane.
#     A lane that is itself a scan root - the task's own copy nested in the
#     pool slot it returns - is scanned as its own root instead.
#     Teardown refuses instead, even with --force, naming the pid, its birth
#     identity, the matched path, and the lane. A lane is either a worktree
#     the project, a git-backed scan root, or an available local task project's
#     repository still registers there, even when its directory or .git is
#     missing or prunable, or a linked worktree git discovers from the cwd;
#     outer-worktree discovery never proves custody.
#     Only a cwd exactly equal to a live recorded scan root is
#     eligible for signalling. Every other descendant cwd, existing or deleted,
#     refuses with its pid, birth identity, matched path and scan root, because
#     a damaged sibling lane cannot be distinguished from an own-tree directory.
#     One exception: before this sweep, retire sends TERM to a creation-lock
#     launcher of a foreign nested copy and to a process running in that copy,
#     each only when the ancestry test proved it teardown's own (it is, or
#     descends by parent chain from, a process whose cwd is exactly a scan root
#     and that the ownership proof above shows is the task's), whatever its own
#     cwd. That proof is recorded by pid and birth identity, with the support it
#     rests on, when it is decided. Retire proves every queued process again from
#     one fresh scan before its first signal and refuses, signalling nothing, when
#     a live one lost its proof; right before each signal its support must still
#     be proved or be one retire itself signalled. A queued process that has
#     exited or whose pid was reused is skipped and never signalled. It waits a bounded time and
#     sends no KILL; one still alive refuses, named by its pid, and a process
#     that fails the test is never queued or signalled and refuses.
#     A missing lsof refuses too: without the scan no target can be audited, so
#     no unaudited process or process-group signal is ever sent.
#     Before each signal, state/<id>.teardown-processes records one tab-separated
#     row: epoch, signal, pid, birth identity, executable,
#     start time, cwd, matched open path (cwd descriptor), and
#     cmdline-sha256=<SHA-256 of the full command line ps prints> (never the
#     arguments themselves, which can carry credentials), all shell-escaped
#     with printf %q. For such a process both cwd columns name the cwd of the
#     process it was proved through, the process itself or the ancestor it
#     descends from, not necessarily its own. This audit survives task-record
#     retirement and records signal intent, not proof of delivery: an immediate
#     birth-identity recheck can still skip the signal. Failed command/start collection skips the target
#     only when a changed birth identity or kernel ESRCH proves it replaced or
#     vanished; a live matching target or uncertain result refuses, as do authorization
#     and write failures. Idempotent: nothing left to find is a silent no-op.
#   Fix 3 - refuse on in-copy no-mistakes launch agents (runs BEFORE Fix 2,
#     because Fix 2 can neither prove custody of nor durably stop what an agent
#     owns). A private no-mistakes home can install a KeepAlive
#     launchd agent, com.kunchenguid.no-mistakes.daemon.<hash>, that survives
#     reboots and relaunches its daemon after a kill; killing the process alone
#     cannot release the copy durably.
#     retire_task_private_nm_launch_agents reads every such plist in
#     $FM_LAUNCH_AGENTS_DIR (default ~/Library/LaunchAgents) and acts only on
#     one whose Label matches its file name and whose absolute `--root` is the
#     task copy or inside it after resolving symlinks and normalizing path
#     segments and separators; lookalike prefixes such as <copy>-x never match.
#     The Fix 2 nested-lane boundary also applies: a root belonging to a nested
#     lane is skipped, and unreadable registry or lane classification refuses.
#     Registries are checked even when the task copy is already gone, so
#     admitted missing-copy recovery still excludes registered nested lanes.
#     A root inside the copy is where the agent's daemon works, not proof that
#     the task created the agent, and no Firstmate record names the agents a
#     task created, so teardown never boots one out or archives its plist: an
#     in-copy agent, loaded or not, refuses even with --force, naming its label
#     and plist with the manual bootout for its owner, and the copy stays.
#     A symlinked plist is read through its target and judged the same way;
#     one whose target cannot be read or parsed refuses.
#     The shared daemon's agent (root ~/.no-mistakes), another task's agent, and
#     regular plists that cannot be parsed are left as found; teardown never
#     runs `no-mistakes daemon stop`, which targets the shared daemon.
#     tests/fm-teardown-cleanup.test.sh's in-copy, foreign, nested, and
#     absent-copy launch-agent cases exercise this boundary with a fake launchctl.
#   Fix 4 - remove the task's own Docker stacks. Docker resources survive process
#     exit, so after the process reap teardown calls bin/fm-task-docker-lib.sh,
#     whose header owns object attribution, removal, and retry metadata.
#     Apart from the daemon case below, any Docker listing, verification, or
#     removal failure stops teardown with task identity records and the worktree
#     kept, even under --force; rerun teardown after resolving the failure.
#     A missing Docker CLI is silent. A stopped or unreachable daemon stops
#     teardown only when the task record already retains docker_projects;
#     otherwise teardown warns and continues, on ship, scout, and
#     forced-descendant paths alike.
#     Standalone secondmate retirement skips its own Docker cleanup.
#     Forced cleanup closes each child's endpoint before its Docker snapshot.
#     Ordinary, Orca, and recursive descendants use their own metadata for Docker
#     cleanup. A nested secondmate's own Docker cleanup runs before its recursive
#     descendant retirement and home removal, which owns its process-event sweep.
#     A Docker refusal retains the child's retry records even though its endpoint
#     may have already stopped.
#     A reassigned slot is not used to attribute a Docker workdir; the library's
#     remaining non-path ownership rules still apply.
#     Docker path roots are owned worktrees only, never tasktmp; nested registered
#     Git lanes and linked worktrees are excluded, including through symlinks.
#     A lane scan that fails names its cause and stops teardown; it is skipped
#     when the task has no path root.
#     Only matching metadata basenames AND inodes identify the same task record;
#     differently named hardlinks remain sibling identities.
#     The shared-stack identity comes from the primary project's
#     supabase/config.toml project_id. Reading a present config requires python3's
#     standard-library tomllib parser; unreadable or invalid configuration refuses
#     cleanup before Docker removal.
#     tests/fm-teardown-cleanup.test.sh covers failure/retry and forced-descendant
#     cleanup.
#     Residual: teardown leaves autonomous pipelines live, and forced-descendant
#     cleanup does not reap a child's processes; a still-live producer can create
#     a stack after the final listing. Snapshot cleanup cannot stop a live producer.
# After Fix 1, Fix 3, and Fix 2, but before Fix 4, when config/pipeline-spend opts this home in, a ship
# task whose local copy this teardown owns has its no-mistakes pipeline spend
# recorded by bin/fm-pipeline-spend.sh, which owns the attribution and the
# ledger. It runs before the task branch it attributes runs by is deleted and
# before state/<id>.meta is removed, and is best effort: a failure warns and
# never blocks cleanup.
set -eu

# The directory this run started in. A home, state, data or config folder given relative to it is
# printed absolute in a completing command (teardown_refuse_copy), so the command works from any directory.
# The trailing "." keeps a final newline of the directory through the capture.
TEARDOWN_START_PWD=$(pwd -P 2>/dev/null && printf .) || TEARDOWN_START_PWD=
TEARDOWN_START_PWD=${TEARDOWN_START_PWD%.}
TEARDOWN_START_PWD=${TEARDOWN_START_PWD%$'\n'}
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
SECONDMATE_REG="$DATA/secondmates.md"
SUB_HOME_MARKER=".fm-secondmate-home"
SUB_HOME_PARENT_MARKER=".fm-secondmate-parent"
# A missing `.` target is not a teardown result. Stock Bash 3.2 can abort it
# into an EXIT trap whose status is 0, and a newer Bash can print the
# diagnostic and continue into cleanup. Refuse by name before sourcing.
teardown_require_source() {  # <path>
  if [ ! -f "$1" ] || [ ! -r "$1" ]; then
    echo "error: teardown refused: required source $(basename "$1") is missing or unreadable; nothing was changed" >&2
    exit 1
  fi
}

teardown_require_backend_prerequisites() {  # <backend> <task-id>
  local backend=$1 task_id=$2
  if ! fm_backend_source "$backend"; then
    echo "error: teardown refused: required $backend source is missing or unreadable for $task_id; nothing was changed" >&2
    return 1
  fi
}
for _teardown_source in \
  fm-tasks-axi-lib.sh \
  fm-backlog-transition-lib.sh \
  fm-timeout-lib.sh \
  fm-task-docker-lib.sh \
  fm-backend.sh \
  fm-control-lib.sh \
  fm-lock-lib.sh \
  fm-classify-lib.sh \
  fm-status-record-lib.sh \
  fm-status-decision-lib.sh \
  fm-status-event-lib.sh \
  fm-status-wake-lib.sh \
  fm-status-io-lib.sh \
  fm-file-identity-lib.sh \
  fm-status-cap-lib.sh \
  fm-utc-lib.sh \
  fm-pr-lib.sh \
  fm-public-followup-lib.sh \
  fm-x-lib.sh \
  fm-env-lib.sh \
  fm-secondmate-registry-lib.sh \
  fm-secondmate-parent-lib.sh \
  fm-pending-reply-lib.sh \
  fm-operational-input.sh \
  fm-marker-lib.sh \
  fm-tmux-lib.sh \
  fm-composer-lib.sh \
  fm-cursor-lib.sh \
  fm-wake-lib.sh \
  fm-project-lock-lib.sh \
  fm-path-lib.sh \
  fm-refuse-lib.sh \
  fm-teardown-nested-lib.sh \
  fm-hold-reason-lib.sh \
  fm-lease-lib.sh \
  fm-busy-lib.sh
do
  teardown_require_source "$SCRIPT_DIR/$_teardown_source"
done
unset _teardown_source
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-task-docker-lib.sh
. "$SCRIPT_DIR/fm-task-docker-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-lock-lib.sh
. "$SCRIPT_DIR/fm-lock-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-public-followup-lib.sh
. "$SCRIPT_DIR/fm-public-followup-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# --copy <path> [--record-id <id>] is the by-path mode in this script's header.
# It reads no task record: the request becomes an ordinary-looking one for a
# placeholder id, and teardown_by_path_prepare (bin/fm-teardown-nested-lib.sh)
# replaces that id before anything else uses it.
TEARDOWN_BY_PATH=
TEARDOWN_BY_PATH_COPY=
TEARDOWN_BY_PATH_RECORD_ID=
if [ "${1:-}" = --copy ]; then
  [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "error: --copy requires a path" >&2; exit 2; }
  TEARDOWN_BY_PATH=1
  TEARDOWN_BY_PATH_COPY=$2
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --record-id)
        if [ "$#" -lt 2 ] || ! fm_task_id_path_safe "$2"; then
          echo "error: --record-id requires a path-safe id" >&2
          exit 2
        fi
        TEARDOWN_BY_PATH_RECORD_ID=$2
        shift
        ;;
      --force|--drop-file|--legacy-record)
        echo "error: teardown --copy takes no $1: a record-less copy is removed only when every proof holds, and nothing here authorizes discarding work; nothing was changed" >&2
        exit 2
        ;;
      *)
        echo "error: invalid teardown request" >&2
        exit 2
        ;;
    esac
    shift
  done
  set -- "${TEARDOWN_BY_PATH_RECORD_ID:-by-path-pending}"
fi
if [ "$#" -lt 1 ] || ! fm_task_id_path_safe "$1"; then
  echo "error: invalid teardown request" >&2
  exit 2
fi
ID=$1
TEARDOWN_LOST_SLOT_EXIT=4
FORCE=
LEGACY_RECORD_GIVEN=0
DROP_FILE=
shift
while [ "$#" -gt 0 ]; do
  case "$1" in
    --force) FORCE=--force ;;
    --drop-file)
      shift
      DROP_FILE=${1:-}
      [ -n "$DROP_FILE" ] || { echo "error: --drop-file requires a path" >&2; exit 2; }
      ;;
    --legacy-record) LEGACY_RECORD_GIVEN=1 ;;
    *)
      echo "error: invalid teardown request" >&2
      exit 2
      ;;
  esac
  shift
done
fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: teardown refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
[ -z "$TEARDOWN_BY_PATH" ] || ID='by-path pending'
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-project-lock-lib.sh
. "$SCRIPT_DIR/fm-project-lock-lib.sh"
# shellcheck source=bin/fm-task-copy-lib.sh
. "$SCRIPT_DIR/fm-task-copy-lib.sh"
# shellcheck source=bin/fm-tools-lib.sh
. "$SCRIPT_DIR/fm-tools-lib.sh"
# The one index-flag check and the one pool-row validation shared with the spawn's proof (Main 1886 N1, N7).
# shellcheck source=bin/fm-slot-provision-lib.sh
. "$SCRIPT_DIR/fm-slot-provision-lib.sh"
# shellcheck source=bin/fm-refuse-lib.sh
. "$SCRIPT_DIR/fm-refuse-lib.sh"
# shellcheck source=bin/fm-teardown-nested-lib.sh
. "$SCRIPT_DIR/fm-teardown-nested-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-branch-ref-dirs-lib.sh
. "$SCRIPT_DIR/fm-branch-ref-dirs-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# Supervision lease guard: post-landing cleanup is overlap territory between
# the two Pi supervision actors; refuse while the OTHER actor holds this
# task's live lease (contract: bin/fm-lease-lib.sh; no-op in homes without
# leases).
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
# Role partition: forced teardown discards work, and the supervision branch
# never discards anything - only an ordinary landed-work teardown is branch
# territory (contract: bin/fm-lease-lib.sh).
if [ "$FORCE" = --force ] && [ "$(fm_lease_actor)" = branch ]; then
  echo "error: forced teardown refused - the supervision branch cannot discard work" >&2
  exit "$FM_LEASE_REFUSE_EXIT"
fi
fm_lease_guard "$ID" "teardown (fm-teardown)"
# By-path mode: ID is not a lease id until here, so the guard above returned at once;
# teardown_by_path_run takes it for the real id after the lock on the path, so a second
# run on the same copy refuses there instead of waiting on the lease.
[ -z "$TEARDOWN_BY_PATH" ] || teardown_by_path_prepare || exit $?
teardown_friction_outcome retried

# The physical path <path> names, resolved through every link, including one
# whose target is already gone (the link text still names it). The record's own
# worktree= is resolved once, at entry and before teardown can remove the copy,
# and that answer is reused, so a search that starts from the path after the
# copy is gone finds the same pool slot whether the record names the copy or an
# alias of it. Without python3 the path is used as it is.
TEARDOWN_RECORD_WT_RAW=
TEARDOWN_RECORD_WT_PHYSICAL=
teardown_physical_path() {  # <path>
  if [ -n "$TEARDOWN_RECORD_WT_PHYSICAL" ] && [ "$1" = "$TEARDOWN_RECORD_WT_RAW" ]; then
    printf '%s' "$TEARDOWN_RECORD_WT_PHYSICAL"
    return 0
  fi
  python3 -I -c 'import os, sys; sys.stdout.write(os.path.realpath(sys.argv[1]))' "$1" 2>/dev/null \
    || printf '%s' "$1"
}

# The pool slot of <project> that encloses a record's current copy without
# being it: the slot that strictly contains the copy or, once the copy is gone,
# the record's own prior_worktree= pool slot that encloses its recorded path,
# else, for a record that is not a scout, the pool slot that strictly contains
# that absolute path through its nearest existing ancestor - what a nested
# teardown leaves when it stops after removing that copy. That search starts
# from the path's physical form (teardown_physical_path), so a record whose
# worktree= is an alias of the copy finds the slot as the copy's own path would.
# No prior_worktree= line is needed to find it; who the slot claim names is
# teardown_nested_slot's question.
teardown_record_enclosing_slot() {  # <meta> <project> <worktree>
  local meta=$1 project=$2 worktree=$3 copy line prior prior_real tail=
  if copy=$(fm_task_copy_canonical_dir "$worktree"); then
    fm_task_copy_enclosing_pool_slot "$project" "$copy"
    return
  fi
  [ -n "$worktree" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in prior_worktree=?*) ;; *) continue ;; esac
    prior=${line#prior_worktree=}
    prior_real=$(fm_task_copy_canonical_dir "$prior") || continue
    case "$worktree" in "$prior"/*|"$prior_real"/*) ;; *) continue ;; esac
    fm_treehouse_pool_slot "$project" "$prior_real" || continue
    printf '%s\n' "$prior_real"
    return 0
  done < "$meta"
  case "$worktree" in /*) ;; *) return 1 ;; esac
  [ "$(fm_meta_get "$meta" kind)" != scout ] || return 1
  worktree=$(teardown_physical_path "$worktree")
  while [ -n "$worktree" ] && [ ! -d "$worktree" ]; do
    tail=/${worktree##*/}$tail
    worktree=${worktree%/*}
  done
  copy=$(fm_task_copy_canonical_dir "$worktree") || return 1
  fm_task_copy_enclosing_pool_slot "$project" "$copy$tail"
}

# True when a record's worktree is a pool slot of its project or a slot
# encloses it: the two shapes whose teardown returns a slot under the project
# lock.
teardown_record_in_pool_slot() {  # <meta> <project> <worktree>
  ! fm_treehouse_pool_slot "$2" "$3" || return 0
  teardown_record_enclosing_slot "$1" "$2" "$3" >/dev/null
}

META="$STATE/$ID.meta"
TREEHOUSE_PROJECT_LOCK=
TREEHOUSE_PROJECT_LOCK_HELD=0
TREEHOUSE_SLOT_LOCK_REQUIRED=0
TEARDOWN_DEFERRED_POOL_CLEANUP=
TEARDOWN_META_REMOVED=0
if [ -f "$META" ] && [ ! -L "$META" ]; then
  TEARDOWN_LOCK_KIND=$(fm_meta_get "$META" kind)
  [ -n "$TEARDOWN_LOCK_KIND" ] || TEARDOWN_LOCK_KIND=ship
  TEARDOWN_LOCK_BACKEND=$(fm_meta_get "$META" backend)
  [ -n "$TEARDOWN_LOCK_BACKEND" ] || TEARDOWN_LOCK_BACKEND=tmux
  TEARDOWN_LOCK_WT=$(fm_meta_get "$META" worktree)
  TEARDOWN_LOCK_PROJECT=$(fm_meta_get "$META" project)
  TEARDOWN_RECORD_WT_RAW=$TEARDOWN_LOCK_WT
  case "$TEARDOWN_LOCK_WT" in /*) TEARDOWN_RECORD_WT_PHYSICAL=$(teardown_physical_path "$TEARDOWN_LOCK_WT") ;; esac
  if [ "$TEARDOWN_LOCK_KIND" != secondmate ] \
     && [ "$TEARDOWN_LOCK_BACKEND" != orca ] \
     && teardown_record_in_pool_slot "$META" "$TEARDOWN_LOCK_PROJECT" "$TEARDOWN_LOCK_WT"; then
    TREEHOUSE_SLOT_LOCK_REQUIRED=1
    TREEHOUSE_PROJECT_LOCK=$(fm_treehouse_project_lock_path "$TEARDOWN_LOCK_PROJECT") || {
      echo "REFUSED: cannot resolve the shared Treehouse project lock for ${TEARDOWN_LOCK_PROJECT:-<missing>}; nothing was changed" >&2
      exit 1
    }

  fi
fi
# A waited admission that reaches the stall limit is contention, not an error:
# report it as FM_PROJECT_LOCK_BUSY_EXIT and keep 1 for real lock errors.
teardown_project_lock_wait() {  # <lock> <operation>
  fm_project_lock_acquire "$1" "$2" && return 0
  [ -z "$FM_PROJECT_LOCK_ERROR" ] || return 1
  return "$FM_PROJECT_LOCK_BUSY_EXIT"
}

teardown_acquire_project_lock() {  # [wait]
  local rc=0
  [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ] || return 0
  if [ "${FM_IDLE_REAP_ADMISSION:-0}" = 1 ] && [ "${1:-}" != wait ] \
     && ! fm_teardown_return_pending "$STATE" "$ID"; then
    fm_project_lock_try "$TREEHOUSE_PROJECT_LOCK" "teardown $ID" || rc=$?
  else
    teardown_project_lock_wait "$TREEHOUSE_PROJECT_LOCK" "teardown $ID" || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    echo "REFUSED: cannot acquire the shared Treehouse project lock for $TEARDOWN_LOCK_PROJECT; the task record and slot are retained" >&2
    return "$rc"
  fi
  TREEHOUSE_PROJECT_LOCK_HELD=1
}

teardown_release_project_lock() {
  [ "$TREEHOUSE_PROJECT_LOCK_HELD" = 1 ] || return 0
  fm_project_lock_release "$TREEHOUSE_PROJECT_LOCK" || return 1
  TREEHOUSE_PROJECT_LOCK_HELD=0
}

# Whether the installed treehouse has the state-only lease command, probed
# once: an older Treehouse reports an unknown command and a missing one
# reports nothing, and neither can reserve a slot. The same probe records
# whether that lease takes --path, which leases the worktree at an exact path in
# the pool that holds it.
TEARDOWN_TREEHOUSE_LEASE_SUPPORT=
TEARDOWN_TREEHOUSE_LEASE_PATH_SUPPORT=
teardown_treehouse_lease_floor_label() {
  local ver
  if ver=$(fm_tool_version treehouse-lease 2>/dev/null) && [ -n "$ver" ]; then
    printf 'treehouse v%s or later' "$ver"
  else
    printf 'a newer treehouse'
  fi
}

teardown_treehouse_supports_lease() {
  local help
  if [ -z "$TEARDOWN_TREEHOUSE_LEASE_SUPPORT" ]; then
    TEARDOWN_TREEHOUSE_LEASE_SUPPORT=0
    TEARDOWN_TREEHOUSE_LEASE_PATH_SUPPORT=0
    if fm_treehouse_available \
        && help=$("$(fm_treehouse_bin)" lease --help 2>&1) \
        && grep -Eq '(^|[^[:alnum:]_-])--lease-holder([^[:alnum:]_-]|$)' <<<"$help"; then
      TEARDOWN_TREEHOUSE_LEASE_SUPPORT=1
      ! grep -Eq '(^|[^[:alnum:]_-])--path([^[:alnum:]_-]|$)' <<<"$help" || TEARDOWN_TREEHOUSE_LEASE_PATH_SUPPORT=1
    fi
  fi
  [ "$TEARDOWN_TREEHOUSE_LEASE_SUPPORT" = 1 ]
}

# Leases pool slot <slot> for <holder> by its exact path, in the pool folder
# that holds it, and proves the durable lease in that folder's state. A slot in
# a superseded pool folder that keeps copies needs this: a lease by name would
# hold a same-named copy of the current pool. Without --path it prints one line
# naming the treehouse build that has it and changes nothing.
teardown_lease_path_supported() {  # <slot>
  teardown_treehouse_supports_lease && [ "$TEARDOWN_TREEHOUSE_LEASE_PATH_SUPPORT" = 1 ] && return 0
  echo "REFUSED: pool slot $1 is in a superseded Treehouse pool folder and keeps copies, so it must be leased by its exact path, which needs $(teardown_treehouse_lease_floor_label) (treehouse lease --path); the installed treehouse has no lease --path, so the copies stay held and nothing was changed." >&2
  return 1
}
teardown_lease_slot_by_path() {  # <slot> <project> <holder>
  local slot=$1 project=$2 holder=$3
  teardown_lease_path_supported "$slot" || return 1
  (cd "$project" && "$(fm_treehouse_bin)" lease --path "$slot" --lease-holder "$holder" </dev/null) >/dev/null || return 1
  FM_TASK_COPY_POOL_STATE_FILE=
  FM_TASK_COPY_POOL_STATE_ENTRIES=
  fm_task_copy_pool_slot_held "$slot"
}

# A reservation that an earlier teardown took by slot NAME while the project's
# pool had moved to a new folder leased a same-named copy of the current pool
# for this task. Release such a lease, and only it: it is the current-pool slot
# named <slot-name>, the name the recorded copy's slot has in its own superseded
# folder and so the name that earlier `treehouse lease <name>` resolved, its
# holder is this task, no other task claims the slot, no process is inside it,
# no copy is registered inside it, no local task record names a copy in it, and
# the return is the conditional one a holder match gates, never forced. Another current-pool
# slot this task holds under a different name is not that lease and is never
# touched. A lease that cannot be released or found is reported with its exact
# command and never blocks this teardown.
teardown_release_misdirected_leases() {  # <project> <task-id> <slot-name>
  local project=$1 task_id=$2 slot_name=${3:-} path procs state_dir meta copy record records_known=1 named scan_limit scan_end
  local -a record_copies=()
  if [ -z "$slot_name" ]; then
    echo "warning: the recorded copy's slot has no name in its pool folder's Treehouse state, so the lease an earlier teardown may have taken for $task_id by that name in the current pool cannot be singled out; inspect with (cd '$project' && treehouse status), and release that slot with: (cd '$project' && treehouse return '<slot path>' --if-lease-holder '$task_id' </dev/null)" >&2
    return 0
  fi
  if ! fm_task_copy_current_pool_listing "$project"; then
    echo "warning: treehouse status cannot be read from $project, so a lease an earlier teardown may have taken for $task_id by slot name in the current pool cannot be found; inspect with (cd '$project' && treehouse status), and release a slot leased to $task_id with: (cd '$project' && treehouse return '<slot path>' --if-lease-holder '$task_id' </dev/null)" >&2
    return 0
  fi
  if fm_local_firstmate_state_dirs "$STATE"; then
    teardown_scan_window_to scan_limit scan_end
    for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
      for meta in "$state_dir"/*.meta; do
        [ -f "$meta" ] && [ ! -L "$meta" ] || continue
        teardown_scan_deadline_check "$scan_end" "$scan_limit" "the misdirected-lease walk for task $task_id"
        copy=$(fm_task_copy_canonical_dir "$(fm_meta_get "$meta" worktree)") && record_copies+=("$copy")
      done
    done
  else
    records_known=0
  fi
  while IFS=$'\t' read -r path procs; do
    path=${path#P}
    [ -n "$path" ] || continue
    if ! teardown_slot_registered_copies "$path" || [ "${#TEARDOWN_SLOT_COPIES[@]}" -gt 0 ]; then
      echo "warning: leaving $path leased to $task_id: copies are registered inside it, or its copies cannot be listed; once inspection shows none holds work, release it with: (cd '$project' && treehouse return '$path' --if-lease-holder '$task_id' </dev/null)" >&2
      continue
    fi
    named=0
    for record in ${record_copies[@]+"${record_copies[@]}"}; do
      fm_task_copy_paths_overlap "$record" "$(fm_task_copy_canonical_dir "$path")" && named=1 && break
    done
    if [ "$records_known" = 0 ] || [ "$named" = 1 ]; then
      echo "warning: leaving $path leased to $task_id: a local task record names a copy in it, or the local task records cannot be read; once inspection shows none holds work, release it with: (cd '$project' && treehouse return '$path' --if-lease-holder '$task_id' </dev/null)" >&2
      continue
    fi
    fm_treehouse_slot_owner_state "$path" "$task_id"
    case "$FM_TREEHOUSE_SLOT_OWNER" in
      mine|absent) ;;
      *)
        echo "warning: leaving $path leased to $task_id: its slot claim is not this task's ($FM_TREEHOUSE_SLOT_OWNER); once that claim is gone and inspection shows none holds work, release it with: (cd '$project' && treehouse return '$path' --if-lease-holder '$task_id' </dev/null)" >&2
        continue
        ;;
    esac
    if [ "${procs#N}" != 0 ]; then
      echo "warning: leaving $path leased to $task_id: ${procs#N} process(es) are running inside it; once they have exited and inspection shows none holds work, release it with: (cd '$project' && treehouse return '$path' --if-lease-holder '$task_id' </dev/null)" >&2
      continue
    fi
    if (cd "$project" && "$(fm_treehouse_bin)" return "$path" --if-lease-holder "$task_id" </dev/null) >/dev/null; then
      echo "teardown: released the lease on $path that an earlier teardown took by slot name in the project's current pool" >&2
    else
      echo "warning: could not release the lease on $path that an earlier teardown took by slot name; release it with: (cd '$project' && treehouse return '$path' --if-lease-holder '$task_id' </dev/null)" >&2
    fi
  done < <(jq -r --arg id "$task_id" --arg name "$slot_name" '.[]
    | select(.lease_holder == $id and ((.name // "") | tostring) == $name)
    | ["P" + (.path // "" | tostring), "N" + ((.processes // []) | length | tostring)] | @tsv' \
    <<<"$FM_TASK_COPY_CURRENT_POOL_JSON" 2>/dev/null)
}

# A process lease lapses when the worker exits. Reserve only this slot before
# releasing project custody, so unrelated allocation can proceed during the
# slow process and status phases without ever resetting this copy.
# A failed cleanup deliberately retains this state-only lease for its retry.
# treehouse lease takes a slot name and resolves it in the project's current
# pool, so the slot is leased only when it is proved to be in that pool
# (fm_task_copy_slot_in_current_pool); a copy in a superseded pool folder or a
# slot whose pool cannot be placed is never leased by name.
# Sets TEARDOWN_SLOT_CUSTODY to lease when the slot is durably held, or to
# project when its state can be neither proved held nor leased: the caller
# then keeps project custody through the return, which names the slot by path.
# Sets TEARDOWN_SLOT_SUPERSEDED to 1 when the slot is in a superseded pool
# folder, unleased or held there by this task's own lease (an earlier held
# close's lease by path, whatever route this close takes); a held close leases
# an unleased one by path
# (teardown_lease_slot_by_path), and the caller releases this task's
# misdirected leases (teardown_release_misdirected_leases) after the
# reservation and the held-copy record checks. With it, it sets
# TEARDOWN_SLOT_SUPERSEDED_NAME to the slot's name in its own folder's state:
# the name an earlier reservation by name resolved in the current pool.
TEARDOWN_SLOT_CUSTODY=
TEARDOWN_SLOT_SUPERSEDED=
TEARDOWN_SLOT_SUPERSEDED_NAME=
teardown_reserve_pool_slot() {  # <slot> [project] [task-id]
  local slot project=${2:-$PROJ} task_id=${3:-$ID} name
  TEARDOWN_SLOT_CUSTODY=
  TEARDOWN_SLOT_SUPERSEDED=
  TEARDOWN_SLOT_SUPERSEDED_NAME=
  slot=$(cd "$1" && pwd -P) || return 1
  FM_TASK_COPY_POOL_STATE_FILE=
  FM_TASK_COPY_POOL_STATE_ENTRIES=
  if fm_task_copy_pool_slot_held "$slot"; then
    TEARDOWN_SLOT_CUSTODY=lease
    name=$FM_TASK_COPY_SLOT_NAME
    if [ "${FM_TASK_COPY_SLOT_HOLDER:-}" = "$task_id" ] \
        && ! fm_task_copy_slot_in_current_pool "$project" "$slot" "$name" \
        && [ "$FM_TASK_COPY_POOL_CURRENCY" = superseded ]; then
      TEARDOWN_SLOT_SUPERSEDED=1
      TEARDOWN_SLOT_SUPERSEDED_NAME=$name
    fi
    return 0
  fi
  if [ "$FM_TASK_COPY_SLOT_STATE" != unleased ]; then
    echo "warning: pool slot $slot is in Treehouse state '$FM_TASK_COPY_SLOT_STATE' and $FM_TASK_COPY_SLOT_REASON; keeping project custody through its return instead of reserving it" >&2
    TEARDOWN_SLOT_CUSTODY=project
    return 0
  fi
  if ! teardown_treehouse_supports_lease; then
    echo "warning: pool slot $slot is unleased and the installed treehouse is missing or has no lease command to reserve it; keeping project custody through its return instead" >&2
    TEARDOWN_SLOT_CUSTODY=project
    return 0
  fi
  if ! fm_task_copy_slot_in_current_pool "$project" "$slot" "$FM_TASK_COPY_SLOT_NAME"; then
    if [ "$FM_TASK_COPY_POOL_CURRENCY" = superseded ]; then
      echo "warning: pool slot $slot is not in the project's current Treehouse pool, so it is not leased by slot name, which would hold a different copy" >&2
      TEARDOWN_SLOT_SUPERSEDED=1
      TEARDOWN_SLOT_SUPERSEDED_NAME=$FM_TASK_COPY_SLOT_NAME
    else
      echo "warning: pool slot $slot cannot be placed in the project's current Treehouse pool because treehouse status cannot be read, so it is not leased by slot name" >&2
    fi
    TEARDOWN_SLOT_CUSTODY=project
    return 0
  fi
  name=$FM_TASK_COPY_CURRENT_SLOT_NAME
  (cd "$project" && "$(fm_treehouse_bin)" lease "$name" --lease-holder "$task_id") || return 1
  FM_TASK_COPY_POOL_STATE_FILE=
  FM_TASK_COPY_POOL_STATE_ENTRIES=
  fm_task_copy_pool_slot_held "$slot" || {
    echo "REFUSED: pool slot $slot was not proved durably leased after reservation; retaining its task record and contents" >&2
    return 1
  }
  TEARDOWN_SLOT_CUSTODY=lease
}

# Whether this task's return-pending record path can take a new record, which
# teardown_mark_return_pending writes by renaming over it: absent; a regular
# file; or a link that resolves to a regular file inside this home's state
# directory (the rename replaces the link, not its target). In each case the
# entry itself must be one this user can delete or replace. A dangling link, a
# link to anything else or to a place outside the state directory, and any other
# kind of entry are refused. Sets TEARDOWN_RETURN_PENDING_ERROR on a refusal.
TEARDOWN_RETURN_PENDING_ERROR=
teardown_return_pending_target_ok() {
  local marker="$STATE/$ID.teardown-return-pending" target state_real
  TEARDOWN_RETURN_PENDING_ERROR=
  { [ -e "$marker" ] || [ -L "$marker" ]; } || return 0
  if [ -L "$marker" ]; then
    if ! target=$(fm_backlog_canonical_existing "$marker") || [ ! -e "$target" ]; then
      TEARDOWN_RETURN_PENDING_ERROR="it is a link that resolves to nothing"
      return 1
    fi
    if [ ! -f "$target" ] || [ -L "$target" ]; then
      TEARDOWN_RETURN_PENDING_ERROR="it is a link to something that is not a regular file"
      return 1
    fi
    state_real=$(fm_backlog_canonical_existing "$STATE") || state_real=
    case "$target" in
      "${state_real:-/nonexistent}"/*) ;;
      *)
        TEARDOWN_RETURN_PENDING_ERROR="it is a link that resolves outside $STATE"
        return 1
        ;;
    esac
  elif [ ! -f "$marker" ]; then
    TEARDOWN_RETURN_PENDING_ERROR="it is not a regular file"
    return 1
  fi
  fm_backlog_path_deletable "$marker" && return 0
  TEARDOWN_RETURN_PENDING_ERROR="this user cannot replace it"
  return 1
}

# The private, per-run directory the entry preflight creates (teardown_run_dir_prepare)
# for every temporary file the protected mutations write before renaming it
# into place; empty until then, and removed by the EXIT trap.
TEARDOWN_RUN_DIR=
# The file the copy-clearance scan reads Git's answers from (see require_cleanup_copy_clearance); removed by the EXIT trap.
TEARDOWN_SCAN_TMP=

# Record, once this task's slot is reserved (or, for a slot shared with another
# task, once this task's claim beside it awaits release) and before any
# cleanup that can fail, that the slot is still held for it
# (bin/fm-wake-lib.sh's fm_teardown_return_pending owns the contract). A
# refusal from here on leaves the record for the retry.
teardown_mark_return_pending() {  # <slot> [child-id]
  local marker="$STATE/$ID.teardown-return-pending" tmp gen
  tmp="$STATE/.$ID.teardown-return-pending.${BASHPID:-$$}"
  [ -z "$TEARDOWN_RUN_DIR" ] || tmp="$TEARDOWN_RUN_DIR/teardown-return-pending"
  if teardown_return_pending_target_ok && gen=$(fm_teardown_return_pending_gen "$META") \
      && { printf 'spawn_gen=%s\n' "$gen" && printf 'slot=%s\n' "$1" \
           && { [ -z "${2:-}" ] || printf 'child=%s\n' "$2"; }; } > "$tmp" \
      && mv -f "$tmp" "$marker" && [ -f "$marker" ] && [ ! -L "$marker" ]; then
    return 0
  fi
  rm -f "$tmp"
  echo "warning: could not record that task $ID's pool slot $1 awaits its return at $marker" >&2
  return 1
}

teardown_refresh_return_pending() {
  local marker="$STATE/$ID.teardown-return-pending" tmp gen line
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 0
  tmp="$STATE/.$ID.teardown-return-pending.refresh.${BASHPID:-$$}"
  [ -z "$TEARDOWN_RUN_DIR" ] || tmp="$TEARDOWN_RUN_DIR/teardown-return-pending.refresh"
  if gen=$(fm_teardown_return_pending_gen "$META") \
      && { printf 'spawn_gen=%s\n' "$gen" \
           && while IFS= read -r line || [ -n "$line" ]; do
                case "$line" in spawn_gen=*) ;; *) printf '%s\n' "$line" ;; esac
              done < "$marker"
         } > "$tmp" && touch -r "$marker" "$tmp" && mv -f "$tmp" "$marker" \
      && [ -f "$marker" ] && [ ! -L "$marker" ]; then
    return 0
  fi
  rm -f "$tmp"
  echo "warning: could not rebind task $ID's pool-return record at $marker to its current record generation" >&2
  return 1
}

CONTROL_LOCK="$STATE/.control-$ID.lock"
CONTROL_LOCK_HELD=0
SM_LIVENESS_LOCK=
META_LOCK=
META_LOCK_HELD=0
BACKLOG_CLOSE_STAGE=
DESCENDANT_LOCK_PATHS=()
DESCENDANT_TASK_STATES=()
DESCENDANT_TASK_IDS=()
DESCENDANT_TASK_KINDS=()
DESCENDANT_TASK_HOMES=()
DESCENDANT_TREEHOUSE_LOCK_PATHS=()
DESCENDANT_LEGACY_CUSTODY=0
DESCENDANT_LEASED_SLOTS=()
teardown_descendant_slot_leased() {  # <slot>
  local slot s
  slot=$(cd "$1" 2>/dev/null && pwd -P) || return 1
  for s in ${DESCENDANT_LEASED_SLOTS[@]+"${DESCENDANT_LEASED_SLOTS[@]}"}; do
    [ "$s" != "$slot" ] || return 0
  done
  return 1
}
teardown_release_locks() {
  local status=$? i
  if [ -n "$BACKLOG_CLOSE_STAGE" ]; then
    fm_backlog_record_remove "$BACKLOG_CLOSE_STAGE" "pending-close staged record" "$STATE" || true
  fi
  [ -z "${TEARDOWN_RUN_DIR:-}" ] || rm -rf "${TEARDOWN_RUN_DIR:?}"
  [ -z "${TEARDOWN_SCAN_TMP:-}" ] || rm -f "$TEARDOWN_SCAN_TMP"
  if declare -F teardown_release_herdr_locks >/dev/null 2>&1; then
    teardown_release_herdr_locks || true
  fi
  for ((i=${#DESCENDANT_TREEHOUSE_LOCK_PATHS[@]} - 1; i >= 0; i--)); do
    fm_project_lock_release "${DESCENDANT_TREEHOUSE_LOCK_PATHS[$i]}" || true
  done
  DESCENDANT_TREEHOUSE_LOCK_PATHS=()
  for ((i=${#DESCENDANT_LOCK_PATHS[@]} - 1; i >= 0; i--)); do
    fm_lock_release "${DESCENDANT_LOCK_PATHS[$i]}" || true
  done
  DESCENDANT_LOCK_PATHS=()
  if [ -n "${HANDOFF_WAKE_RETIRE_LOCK:-}" ]; then
    fm_lock_release "$HANDOFF_WAKE_RETIRE_LOCK" || true
    HANDOFF_WAKE_RETIRE_LOCK=
  fi
  if [ -n "${LOCAL_HANDOFF_LOCK:-}" ]; then
    fm_lock_release "$LOCAL_HANDOFF_LOCK" || true
    LOCAL_HANDOFF_LOCK=
  fi
  if [ -n "${LOCAL_REGISTRY_LOCK:-}" ]; then
    fm_lock_release "$LOCAL_REGISTRY_LOCK" || true
    LOCAL_REGISTRY_LOCK=
  fi
  if [ "$META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$META_LOCK" || true
    META_LOCK_HELD=0
  fi
  if [ -n "${SM_LIVENESS_LOCK:-}" ]; then
    fm_lock_release "$SM_LIVENESS_LOCK" || true
    SM_LIVENESS_LOCK=
  fi
  if [ "$CONTROL_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CONTROL_LOCK" || true
    CONTROL_LOCK_HELD=0
  fi
  if [ "$TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
    fm_project_lock_release "$TREEHOUSE_PROJECT_LOCK" || true
    TREEHOUSE_PROJECT_LOCK_HELD=0
  fi
  fm_lease_guard_release || true
  [ -z "${TEARDOWN_SLOT_PROOF:-}" ] || rm -f "$TEARDOWN_SLOT_PROOF"
  return "$status"
}
# The record-driven teardown (everything down to the matching `fi` before
# pr_number_from_branch) is skipped by --copy, which never reads a task record;
# the by-path mode runs from the dispatch after task_process_identity_matches.
if [ -z "$TEARDOWN_BY_PATH" ]; then
trap teardown_release_locks EXIT
fm_lock_try_acquire "$CONTROL_LOCK" || {
  echo "error: another lifecycle action is already running for task $ID; nothing was changed" >&2
  exit 1
}
CONTROL_LOCK_HELD=1
FM_LOCK_LOG_PREFIX=teardown

fm_backlog_record_present "$META" "task record" "$STATE" || {
  # A task that closed around a kept own copy has no record any more, and the kept copy's
  # record carries the mark of that completed close, so a retry is told so, before any copy is
  # looked up (bin/fm-teardown-nested-lib.sh, teardown_retained_closed_note). A task record
  # that is damaged rather than gone, a pending backlog close, or a kept copy's record without
  # the mark is not a completed close and refuses as before.
  if fm_backlog_record_parent_authorized "$META" "task record" "$STATE" parent-only \
      && teardown_retained_closed_note "$META" "$STATE"; then
    exit 0
  fi
  echo "error: teardown refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
META_LOCK=$(fm_meta_lock_path "$META") || exit 1
fm_lock_acquire_wait "$META_LOCK"
META_LOCK_HELD=1
fm_backlog_record_present "$META" "task record" "$STATE" || {
  echo "error: teardown refused after locking: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
if [ "${FM_IDLE_REAP_ADMISSION:-0}" = 1 ]; then
  if [ -n "$FORCE" ] || ! (
    trap - EXIT
    teardown_require_source "$SCRIPT_DIR/fm-idle-reap-lib.sh"
    # shellcheck source=/dev/null # Analyzed separately as a canonical lint root; this re-source is subshell-only.
    . "$SCRIPT_DIR/fm-idle-reap-lib.sh"
    fm_idle_reap_classify "$FM_HOME" "$STATE" "$DATA" "$ID"
    if [ "$IDLE_REAP_CLASS" != reap ]; then
      printf 'REFUSED: automatic reap ineligible: %s: %s\n' "$IDLE_REAP_CLASS" "$IDLE_REAP_DETAIL" >&2
      exit 1
    fi
  ); then
    exit 1
  fi
fi
TEARDOWN_META_KIND=$(fm_meta_get "$META" kind)
[ -n "$TEARDOWN_META_KIND" ] || TEARDOWN_META_KIND=ship
if [ "$FORCE" = --force ] && { [ "$TEARDOWN_META_KIND" != secondmate ] || [ -n "$DROP_FILE" ]; }; then
  if ! fm_backlog_drop_words_file_valid "$DROP_FILE"; then
    echo "REFUSED: discarding assigned work requires --drop-file with the captain's own words (1..8192 bytes)." >&2
    exit 1
  fi
elif [ -n "$DROP_FILE" ]; then
  echo "error: --drop-file is only valid with --force" >&2
  exit 2
fi
# Retiring a persistent secondmate is main's alone in both postures; the kind
# is read under the metadata lock (role partition: bin/fm-lease-lib.sh).
[ "$TEARDOWN_META_KIND" != secondmate ] || fm_lease_forbid_branch "secondmate retirement (fm-teardown)"
# A secondmate's endpoint-liveness episodes (bin/fm-secondmate-liveness-lib.sh)
# serialize on this lock; retirement holds it to the end so no probe or relaunch
# can act on the route mid-teardown, and its relaunch ledger and park marker are
# removed with the route instead of surviving for a reused id.
if [ "$TEARDOWN_META_KIND" = secondmate ]; then
  fm_lock_try_acquire "$STATE/.secondmate-liveness-$ID.lock" || {
    echo "error: a secondmate liveness check is in progress for $ID; nothing was changed - retry teardown" >&2
    exit 1
  }
  SM_LIVENESS_LOCK="$STATE/.secondmate-liveness-$ID.lock"
fi
TEARDOWN_CLEANUP_RECOVERY=$(fm_meta_get "$META" cleanup_recovery)
TEARDOWN_META_SPAWN_GEN=
TEARDOWN_LEGACY_PENDING=0
TEARDOWN_LEGACY_ACCEPTED=0
TEARDOWN_LEGACY_ENDPOINT=
TEARDOWN_LEGACY_RETAINED_STAMP=
TEARDOWN_LEGACY_PRESTAMP_SIZE=0
TEARDOWN_BACKLOG_APPLIES=0
TEARDOWN_BACKLOG_SKIP_REASON=
TEARDOWN_WINDOWLESS=0
TEARDOWN_WINDOWLESS_SHAPE=0
TEARDOWN_WINDOW_COUNT=$(LC_ALL=C grep -c '^window=' "$META" 2>/dev/null || true)
TEARDOWN_BACKEND_COUNT=$(LC_ALL=C grep -c '^backend=' "$META" 2>/dev/null || true)
case "$TEARDOWN_WINDOW_COUNT:$(fm_meta_get "$META" window)" in
  0:|1:)
    case "$TEARDOWN_BACKEND_COUNT:$(fm_meta_get "$META" backend)" in
      0:|1:tmux)
        TEARDOWN_FOREIGN_ENDPOINT_KEYS='^terminal='
        for TEARDOWN_FOREIGN_BACKEND in $FM_BACKEND_KNOWN; do
          [ "$TEARDOWN_FOREIGN_BACKEND" = tmux ] \
            || TEARDOWN_FOREIGN_ENDPOINT_KEYS="$TEARDOWN_FOREIGN_ENDPOINT_KEYS|^${TEARDOWN_FOREIGN_BACKEND}_"
        done
        if ! LC_ALL=C grep -Eq "$TEARDOWN_FOREIGN_ENDPOINT_KEYS" "$META" 2>/dev/null; then
          TEARDOWN_SHAPE_META=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-teardown-shape.XXXXXX") || exit 1
          { LC_ALL=C grep -v '^window=' "$META" || true; printf 'window=leftover:fm-%s\n' "$ID"; } \
            > "$TEARDOWN_SHAPE_META"
          if fm_backend_validate_task_endpoint "$TEARDOWN_SHAPE_META" "$ID" 2>/dev/null; then
            TEARDOWN_WINDOWLESS_SHAPE=1
          fi
          rm -f "$TEARDOWN_SHAPE_META"
        fi
        ;;
    esac
    ;;
esac
if [ "$TEARDOWN_CLEANUP_RECOVERY" != orca ]; then
  if fm_backlog_transition_applies "$CONFIG" "$DATA" "$TEARDOWN_META_KIND"; then
    TEARDOWN_BACKLOG_APPLIES=1
  else
    TEARDOWN_BACKLOG_GATE_STATUS=$?
    if [ "$TEARDOWN_BACKLOG_GATE_STATUS" -eq 2 ]; then
      echo "error: task $ID cannot be torn down because its backlog data directory is inaccessible: $DATA ($FM_BACKLOG_TRANSITION_ERROR)" >&2
      exit 1
    fi
    TEARDOWN_BACKLOG_SKIP_REASON=$FM_BACKLOG_TRANSITION_SKIP
    fm_backlog_transition_skip_event "$ID"
  fi
fi
if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  if ! fm_backlog_meta_spawn_gen "$META" "$STATE"; then
    TEARDOWN_LEGACY_GEN_COUNT=$(LC_ALL=C awk -F= '$1 == "spawn_gen" { count++ } END { print count + 0 }' "$META" 2>/dev/null || printf '0\n')
    if [ "$TEARDOWN_LEGACY_GEN_COUNT" = 0 ] && [ "$TEARDOWN_WINDOWLESS_SHAPE" = 1 ]; then
      # A tmux record with no window names no live endpoint, so there is no
      # incarnation for spawn_gen to identify and nothing for --legacy-record
      # to classify. Accept it as a missing-endpoint leftover, with or without
      # the flag; a still-present worktree still faces the ordinary landed-work
      # checks below.
      TEARDOWN_WINDOWLESS=1
      TEARDOWN_LEGACY_PENDING=1
    elif [ "$TEARDOWN_LEGACY_GEN_COUNT" = 0 ] && [ "$LEGACY_RECORD_GIVEN" = 1 ]; then
      # A record that predates the incarnation field: acceptance is gated later,
      # once the recorded endpoint is known, so its state can be confirmed dead
      # or agent-less before any cleanup decision is made.
      TEARDOWN_LEGACY_PENDING=1
    elif [ "$TEARDOWN_LEGACY_GEN_COUNT" = 0 ]; then
      echo "error: task $ID's record has no spawn_gen that identifies one exact incarnation ($FM_BACKLOG_TRANSITION_ERROR); refusing automatic teardown - relaunch the task to publish an unambiguous incarnation, then retry teardown, or pass --legacy-record once its recorded endpoint is confirmed dead or agent-less" >&2
      exit 1
    else
      echo "error: task $ID's record has an unreadable spawn_gen that identifies one exact incarnation ($FM_BACKLOG_TRANSITION_ERROR); refusing automatic teardown - fix the record, then retry teardown" >&2
      exit 1
    fi
  else
    case "$FM_BACKLOG_META_SPAWN_GEN" in
      legacy-*)
        # Only this teardown path mints a legacy- token; a launch publishes
        # s<epoch>.<pid>.<random>. So one still on a retained record is the
        # stamp an abandoned --legacy-record attempt could not roll back, not
        # an incarnation any spawn ever published. The record is still the
        # legacy record it was, and is treated as one: the dead-or-agent-less
        # endpoint gate runs again on the retry instead of being skipped by
        # the abandoned attempt's own stamp.
        if [ "$TEARDOWN_WINDOWLESS_SHAPE" = 1 ]; then
          TEARDOWN_WINDOWLESS=1
        elif [ "$LEGACY_RECORD_GIVEN" != 1 ]; then
          echo "error: task $ID's record carries the legacy incarnation stamp $FM_BACKLOG_META_SPAWN_GEN left by an abandoned --legacy-record teardown, not an incarnation published by a spawn; refusing automatic teardown - relaunch the task to publish an unambiguous incarnation, then retry teardown, or pass --legacy-record once its recorded endpoint is confirmed dead or agent-less" >&2
          exit 1
        fi
        TEARDOWN_LEGACY_PENDING=1
        TEARDOWN_LEGACY_RETAINED_STAMP=$FM_BACKLOG_META_SPAWN_GEN
        ;;
    esac
  fi
  [ "$TEARDOWN_LEGACY_PENDING" = 1 ] || TEARDOWN_META_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN
fi
# Cleanup never closes a captain call (see the header). Asked here, before any
# destructive step, so "cannot tell" can refuse while everything is intact.
TEARDOWN_BACKLOG_TRANSITION=close
if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  TEARDOWN_CAPTAIN_OPEN_STATUS=0
  TEARDOWN_CAPTAIN_OPEN_OUT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" 2>&1) || TEARDOWN_CAPTAIN_OPEN_STATUS=$?
  case "$TEARDOWN_CAPTAIN_OPEN_STATUS" in
    0) TEARDOWN_BACKLOG_TRANSITION=retain ;;
    1) ;;
    *)
      echo "error: task $ID cannot be torn down because whether its backlog item is still held for the captain could not be read; fix that read and retry rather than risk closing a captain call with no recorded answer" >&2
      [ -z "$TEARDOWN_CAPTAIN_OPEN_OUT" ] || printf '%s\n' "$TEARDOWN_CAPTAIN_OPEN_OUT" >&2
      exit 1
      ;;
  esac
fi

REMOTE_HANDOFF_DIR_PRESENT=0
REMOTE_HANDOFF_DIR_REAL=
REMOTE_OUTBOX_PRESENT=0
PENDING_REPLIES_DIR_PRESENT=0
PENDING_REPLIES_DIR_REAL=
REMOTE_HANDOFF_LOCK=
REMOTE_REGISTRY_LOCK=
REMOTE_REPLY_LIFECYCLE_LOCK=
LOCAL_HANDOFF_LOCK=
LOCAL_REGISTRY_LOCK=
HANDOFF_WAKE_RETIRE_MARKER=
HANDOFF_WAKE_RETIRE_VALUE=
HANDOFF_WAKE_RETIRE_CORR=
HANDOFF_WAKE_RETIRE_LOCK=
HANDOFF_WAKE_RETIRE_STAGE=

handoff_wake_retire_validate() {
  local marker="$STATE/.backlog-handoff-$ID.wake-pending" value corr rec confirmation
  HANDOFF_WAKE_RETIRE_MARKER=
  HANDOFF_WAKE_RETIRE_VALUE=
  HANDOFF_WAKE_RETIRE_CORR=
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  [ -f "$marker" ] && [ ! -L "$marker" ] || {
    echo "REFUSED: receiver wake state for secondmate $ID is unsafe" >&2
    return 1
  }
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in
    pending|confirmed) ;;
    prepared:*)
      corr=${value#prepared:}
      corr=${corr%%:*}
      grep -Eq '^prepared:[a-f0-9]{16}:[a-f0-9]{16}$' <<<"$value" || {
        echo "REFUSED: receiver wake state for secondmate $ID is invalid" >&2
        return 1
      }
      ;;
    pending:*|confirmed:*)
      corr=${value#*:}
      grep -Eq '^[a-f0-9]{16}$' <<<"$corr" || {
        echo "REFUSED: receiver wake state for secondmate $ID is invalid" >&2
        return 1
      }
      ;;
    *)
      echo "REFUSED: receiver wake state for secondmate $ID is invalid" >&2
      return 1
      ;;
  esac
  if [ -n "$corr" ]; then
    rec=$(fm_pending_reply_path "$STATE" "$corr")
    if [ -e "$rec" ] || [ -L "$rec" ]; then
      [ -f "$rec" ] && [ ! -L "$rec" ] \
        && [ "$(fm_pending_reply_get "$rec" task_id)" = "$ID" ] || {
        echo "REFUSED: receiver wake correlation for secondmate $ID is unsafe or belongs to another task" >&2
        return 1
      }
    fi
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$corr")
    if [ -e "$confirmation" ] || [ -L "$confirmation" ]; then
      [ -f "$confirmation" ] && [ ! -L "$confirmation" ] || {
        echo "REFUSED: receiver wake delivery state for secondmate $ID is unsafe" >&2
        return 1
      }
    fi
    HANDOFF_WAKE_RETIRE_CORR=$corr
  fi
  HANDOFF_WAKE_RETIRE_MARKER=$marker
  HANDOFF_WAKE_RETIRE_VALUE=$value
}

handoff_wake_retire() {
  local marker=$HANDOFF_WAKE_RETIRE_MARKER corr=$HANDOFF_WAKE_RETIRE_CORR lock rec confirmation rc=0
  [ -n "$marker" ] || return 0
  [ -f "$marker" ] && [ ! -L "$marker" ] \
    && [ "$(cat "$marker" 2>/dev/null || true)" = "$HANDOFF_WAKE_RETIRE_VALUE" ] || return 1
  if [ -n "$corr" ]; then
    lock="$STATE/.pending-reply-$corr.lock"
    fm_lock_acquire_wait "$lock" || return 1
    rec=$(fm_pending_reply_path "$STATE" "$corr")
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$corr")
    if { [ ! -e "$rec" ] && [ ! -L "$rec" ]; } \
      || { [ -f "$rec" ] && [ ! -L "$rec" ] \
        && [ "$(fm_pending_reply_get "$rec" task_id)" = "$ID" ]; }; then
      rm -f -- "$confirmation" "$rec" "$marker" || rc=$?
    else
      rc=1
    fi
    fm_lock_release "$lock"
    return "$rc"
  fi
  rm -f -- "$marker"
}

handoff_wake_retire_stage_restore() {
  local stage=$HANDOFF_WAKE_RETIRE_STAGE marker rec confirmation name destination
  [ -n "$stage" ] || return 0
  marker="$STATE/.backlog-handoff-$ID.wake-pending"
  rec=
  confirmation=
  if [ -n "$HANDOFF_WAKE_RETIRE_CORR" ]; then
    rec=$(fm_pending_reply_path "$STATE" "$HANDOFF_WAKE_RETIRE_CORR")
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$HANDOFF_WAKE_RETIRE_CORR")
  fi
  for name in record confirmation marker; do
    [ -e "$stage/$name" ] || continue
    case "$name" in
      record) destination=$rec ;;
      confirmation) destination=$confirmation ;;
      marker) destination=$marker ;;
    esac
    [ -n "$destination" ] && [ ! -e "$destination" ] && [ ! -L "$destination" ] \
      && mv -- "$stage/$name" "$destination" || return 1
  done
  rm -f -- "$stage/corr" || return 1
  rmdir -- "$stage" || return 1
  if [ -n "$HANDOFF_WAKE_RETIRE_LOCK" ]; then
    fm_lock_release "$HANDOFF_WAKE_RETIRE_LOCK" || return 1
    HANDOFF_WAKE_RETIRE_LOCK=
  fi
  HANDOFF_WAKE_RETIRE_STAGE=
}

handoff_wake_retire_stage_commit() {
  local stage=$HANDOFF_WAKE_RETIRE_STAGE retired
  [ -n "$stage" ] || return 0
  retired="$stage.retired.$$"
  [ ! -e "$retired" ] && [ ! -L "$retired" ] || return 1
  mv -- "$stage" "$retired" || return 1
  HANDOFF_WAKE_RETIRE_STAGE=
  if [ -n "$HANDOFF_WAKE_RETIRE_LOCK" ]; then
    fm_lock_release "$HANDOFF_WAKE_RETIRE_LOCK" || return 1
    HANDOFF_WAKE_RETIRE_LOCK=
  fi
  rm -rf -- "$retired" || echo "warning: retired receiver wake state remains at $retired" >&2
}

handoff_wake_retire_stage_recover() {
  local home=$1 stage="$STATE/.backlog-handoff-$ID.wake-retiring" corr
  [ -e "$stage" ] || [ -L "$stage" ] || return 0
  [ -d "$stage" ] && [ ! -L "$stage" ] || {
    echo "REFUSED: receiver wake retirement state for secondmate $ID is unsafe" >&2
    return 1
  }
  if [ ! -e "$stage/corr" ] && [ ! -L "$stage/corr" ]; then
    rmdir -- "$stage" 2>/dev/null && return 0
    echo "REFUSED: receiver wake retirement state for secondmate $ID is incomplete" >&2
    return 1
  fi
  [ -f "$stage/corr" ] && [ ! -L "$stage/corr" ] || {
    echo "REFUSED: receiver wake retirement state for secondmate $ID is unsafe" >&2
    return 1
  }
  corr=$(cat "$stage/corr" 2>/dev/null || true)
  [ -z "$corr" ] || grep -Eq '^[a-f0-9]{16}$' <<<"$corr" || {
    echo "REFUSED: receiver wake retirement correlation for secondmate $ID is invalid" >&2
    return 1
  }
  local staged
  for staged in "$stage/marker" "$stage/record" "$stage/confirmation"; do
    [ ! -e "$staged" ] && [ ! -L "$staged" ] && continue
    [ -f "$staged" ] && [ ! -L "$staged" ] || {
      echo "REFUSED: receiver wake retirement state for secondmate $ID is unsafe" >&2
      return 1
    }
  done
  HANDOFF_WAKE_RETIRE_CORR=$corr
  HANDOFF_WAKE_RETIRE_STAGE=$stage
  if [ -n "$corr" ]; then
    HANDOFF_WAKE_RETIRE_LOCK="$STATE/.pending-reply-$corr.lock"
    fm_lock_acquire_wait "$HANDOFF_WAKE_RETIRE_LOCK" || return 1
  fi
  if [ -e "$home" ] || [ -L "$home" ]; then
    handoff_wake_retire_stage_restore
  else
    handoff_wake_retire_stage_commit
  fi
}

handoff_wake_retire_stage() {
  local stage="$STATE/.backlog-handoff-$ID.wake-retiring" marker=$HANDOFF_WAKE_RETIRE_MARKER
  local corr=$HANDOFF_WAKE_RETIRE_CORR rec confirmation
  [ -n "$marker" ] || return 0
  [ ! -e "$stage" ] && [ ! -L "$stage" ] || return 1
  (umask 077; mkdir -- "$stage") || return 1
  HANDOFF_WAKE_RETIRE_STAGE=$stage
  printf '%s\n' "$corr" > "$stage/corr" || { handoff_wake_retire_stage_restore || true; return 1; }
  if [ -n "$corr" ]; then
    HANDOFF_WAKE_RETIRE_LOCK="$STATE/.pending-reply-$corr.lock"
    fm_lock_acquire_wait "$HANDOFF_WAKE_RETIRE_LOCK" || {
      HANDOFF_WAKE_RETIRE_LOCK=
      handoff_wake_retire_stage_restore || true
      return 1
    }
    rec=$(fm_pending_reply_path "$STATE" "$corr")
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$corr")
    if [ -e "$rec" ] && ! mv -- "$rec" "$stage/record"; then
      handoff_wake_retire_stage_restore || true
      return 1
    fi
    if [ -e "$confirmation" ] && ! mv -- "$confirmation" "$stage/confirmation"; then
      handoff_wake_retire_stage_restore || true
      return 1
    fi
  fi
  if ! mv -- "$marker" "$stage/marker"; then
    handoff_wake_retire_stage_restore || true
    return 1
  fi
}

remote_teardown_locks_release() {
  if [ -n "$REMOTE_REPLY_LIFECYCLE_LOCK" ]; then
    fm_lock_release "$REMOTE_REPLY_LIFECYCLE_LOCK"
    REMOTE_REPLY_LIFECYCLE_LOCK=
  fi
  if [ -n "$REMOTE_HANDOFF_LOCK" ]; then
    fm_lock_release "$REMOTE_HANDOFF_LOCK"
    REMOTE_HANDOFF_LOCK=
  fi
  if [ -n "$REMOTE_REGISTRY_LOCK" ]; then
    fm_lock_release "$REMOTE_REGISTRY_LOCK"
    REMOTE_REGISTRY_LOCK=
  fi
}

# Validate $STATE/pending-replies for local and remote secondmate retirement:
# refuse a symlinked directory, any non-regular entry, and any entry whose
# basename is not a 16-hex correlation id or whose corr_id disagrees with that
# basename; pin the realpath so later cleanup cannot follow a swapped link
# target or a crafted confirmation path.
pending_replies_recovery_validate() {
  local mode=${1:-initial} pending_dir real rec base corr
  pending_dir="$STATE/pending-replies"
  if [ -e "$pending_dir" ] || [ -L "$pending_dir" ]; then
    [ -d "$pending_dir" ] && [ ! -L "$pending_dir" ] \
      || { echo "REFUSED: pending-replies recovery directory is unsafe" >&2; return 1; }
    real=$(CDPATH='' cd -- "$pending_dir" 2>/dev/null && pwd -P) || return 1
    if [ "$mode" = initial ]; then
      PENDING_REPLIES_DIR_PRESENT=1
      PENDING_REPLIES_DIR_REAL=$real
    elif [ "$PENDING_REPLIES_DIR_PRESENT" -ne 1 ] || [ "$PENDING_REPLIES_DIR_REAL" != "$real" ]; then
      echo "REFUSED: pending-replies recovery directory changed during retirement" >&2
      return 1
    fi
    for rec in "$pending_dir"/*; do
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      [ -f "$rec" ] && [ ! -L "$rec" ] \
        || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
      base=$(basename "$rec")
      grep -Eq '^[a-f0-9]{16}$' <<<"$base" \
        || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
      corr=$(fm_meta_get "$rec" corr_id)
      if [ -n "$corr" ]; then
        grep -Eq '^[a-f0-9]{16}$' <<<"$corr" \
          || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
        [ "$corr" = "$base" ] \
          || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
      fi
    done
  elif [ "$mode" != initial ] && [ "$PENDING_REPLIES_DIR_PRESENT" -ne 0 ]; then
    echo "REFUSED: pending-replies recovery directory changed during retirement" >&2
    return 1
  fi
}

remote_recovery_paths_validate() {
  local mode=${1:-initial} handoff_dir outbox real
  handoff_dir="$DATA/handoff"
  outbox="$handoff_dir/$ID.outbox.md"
  if [ -e "$handoff_dir" ] || [ -L "$handoff_dir" ]; then
    [ -d "$handoff_dir" ] && [ ! -L "$handoff_dir" ] \
      || { echo "REFUSED: remote handoff recovery directory is unsafe" >&2; return 1; }
    real=$(CDPATH='' cd -- "$handoff_dir" 2>/dev/null && pwd -P) || return 1
    if [ "$mode" = initial ]; then
      REMOTE_HANDOFF_DIR_PRESENT=1
      REMOTE_HANDOFF_DIR_REAL=$real
    elif [ "$REMOTE_HANDOFF_DIR_PRESENT" -ne 1 ] || [ "$REMOTE_HANDOFF_DIR_REAL" != "$real" ]; then
      echo "REFUSED: remote handoff recovery directory changed during retirement" >&2
      return 1
    fi
  elif [ "$mode" != initial ] && [ "$REMOTE_HANDOFF_DIR_PRESENT" -ne 0 ]; then
    echo "REFUSED: remote handoff recovery directory changed during retirement" >&2
    return 1
  fi
  if [ -e "$outbox" ] || [ -L "$outbox" ]; then
    [ -f "$outbox" ] && [ ! -L "$outbox" ] \
      || { echo "REFUSED: remote backlog outbox is unsafe" >&2; return 1; }
    if [ "$mode" = initial ]; then
      REMOTE_OUTBOX_PRESENT=1
    elif [ "$REMOTE_OUTBOX_PRESENT" -ne 1 ]; then
      echo "REFUSED: remote backlog outbox changed during retirement" >&2
      return 1
    fi
  elif [ "$mode" != initial ] && [ "$REMOTE_OUTBOX_PRESENT" -ne 0 ]; then
    echo "REFUSED: remote backlog outbox changed during retirement" >&2
    return 1
  fi
  pending_replies_recovery_validate "$mode" || return 1
}

# Remove every parent pending-reply record for $ID, plus its delivery
# confirmation when present. Shared by local and remote secondmate retirement
# after the home/route is safely gone.
pending_replies_cleanup_for_task() {
  local pending_dir=$1 expected_real=${2-} rec base corr task_id
  [ -d "$pending_dir" ] || return 0
  (
    CDPATH='' cd -- "$pending_dir" 2>/dev/null || exit 1
    if [ -n "$expected_real" ]; then
      [ "$(pwd -P)" = "$expected_real" ] || exit 1
    fi
    for rec in ./*; do
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      [ -f "$rec" ] && [ ! -L "$rec" ] || exit 1
      task_id=$(fm_meta_get "$rec" task_id)
      [ "$task_id" = "$ID" ] || continue
      base=${rec#./}
      grep -Eq '^[a-f0-9]{16}$' <<<"$base" || exit 1
      corr=$(fm_meta_get "$rec" corr_id)
      [ -z "$corr" ] || [ "$corr" = "$base" ] || exit 1
      rm -f -- "./.delivery-confirmed-$base" "$rec" || exit 1
    done
  )
}

remote_pending_replies_cleanup() {
  [ "$PENDING_REPLIES_DIR_PRESENT" -eq 1 ] || return 0
  pending_replies_cleanup_for_task "$STATE/pending-replies" "$PENDING_REPLIES_DIR_REAL"
}

# Refuse non-forced secondmate retirement while any parent pending-reply for
# this id is still unresolved (local and remote share the gate).
secondmate_unresolved_pending_replies_refuse() {
  local rec task_id phase
  [ -d "$STATE/pending-replies" ] || return 0
  for rec in "$STATE/pending-replies"/*; do
    [ -f "$rec" ] || continue
    task_id=$(fm_meta_get "$rec" task_id)
    [ "$task_id" = "$ID" ] || continue
    phase=$(fm_meta_get "$rec" phase)
    [ "$phase" = resolved ] || {
      echo "REFUSED: secondmate $ID still has an unresolved routed reply" >&2
      return 1
    }
  done
  return 0
}

remote_outbox_cleanup() {
  [ "$REMOTE_OUTBOX_PRESENT" -eq 1 ] || return 0
  (
    CDPATH='' cd -- "$DATA/handoff" 2>/dev/null || exit 1
    [ "$(pwd -P)" = "$REMOTE_HANDOFF_DIR_REAL" ] || exit 1
    [ -f "$ID.outbox.md" ] && [ ! -L "$ID.outbox.md" ] || exit 1
    rm -f -- "$ID.outbox.md"
  )
}

remote_secondmate_teardown() {
  local remote_host remote_root remote_home kind route_host route_root route_home out rc tmp
  remote_host=$(fm_meta_get "$META" remote_host)
  [ -n "$remote_host" ] || return 3
  kind=$(fm_meta_get "$META" kind)
  [ "$kind" = secondmate ] || { echo "REFUSED: remote placement metadata is valid only for a secondmate" >&2; return 1; }
  remote_root=$(fm_meta_get "$META" remote_root)
  remote_home=$(fm_meta_get "$META" home)
  [ -n "$remote_root" ] && [ -n "$remote_home" ] || { echo "REFUSED: remote secondmate metadata is incomplete" >&2; return 1; }
  secondmate_registry_line_for_id "$SECONDMATE_REG" "$ID" || { echo "REFUSED: remote secondmate route is missing or ambiguous" >&2; return 1; }
  [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ] || { echo "REFUSED: secondmate registry route is not remote" >&2; return 1; }
  route_host=$SECONDMATE_REGISTRY_HOST
  route_root=$SECONDMATE_REGISTRY_ROOT
  route_home=$SECONDMATE_REGISTRY_HOME
  [ "$route_host" = "$remote_host" ] && [ "$route_root" = "$remote_root" ] && [ "$route_home" = "$remote_home" ] \
    || { echo "REFUSED: remote secondmate metadata does not match its registry route" >&2; return 1; }
  handoff_wake_retire_validate || return 1
  remote_recovery_paths_validate initial || return 1
  if [ "$FORCE" != --force ] && [ "$REMOTE_OUTBOX_PRESENT" -eq 1 ]; then
    echo "REFUSED: remote secondmate $ID still has a pending backlog outbox; deliver it or explicitly discard with --force" >&2
    return 1
  fi
  if [ "$FORCE" != --force ]; then
    secondmate_unresolved_pending_replies_refuse || return 1
  fi
  "$SCRIPT_DIR/fm-procevent-remote-reply.sh" retire-quiesce-locked "$ID" "$FORCE" >/dev/null 2>&1 || {
    echo "REFUSED: remote secondmate $ID still has an unhandled captured reply" >&2
    return 1
  }
  "$FM_ROOT/bin/fm-guard.sh" || true
  if [ "$FORCE" = --force ]; then
    if out=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh retire "$ID" --force < /dev/null 2>&1); then rc=0; else rc=$?; fi
  else
    if out=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh retire "$ID" < /dev/null 2>&1); then rc=0; else rc=$?; fi
  fi
  if [ "$rc" -ne 0 ] && [ "$rc" -ne "$TEARDOWN_LOST_SLOT_EXIT" ]; then
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    if [ "$rc" -eq 255 ]; then
      echo "error: remote retirement completion is unknown; preserving the route and local records for same-host reconciliation" >&2
    elif ! "$SCRIPT_DIR/fm-procevent-remote-reply.sh" arm-locked "$ID" >/dev/null 2>&1; then
      echo "error: remote retirement failed and the reply source could not be re-armed" >&2
    fi
    return "$rc"
  fi
  if [ "$rc" -eq "$TEARDOWN_LOST_SLOT_EXIT" ]; then
    printf '%s\n' "$out" | grep -E '^(warning: treehouse return left pool slot |  )' >&2 || true
  fi
  remote_recovery_paths_validate recheck || {
    echo "error: remote home retired but local recovery paths changed; preserving the local route for retry" >&2
    return 1
  }
  "$SCRIPT_DIR/fm-procevent-remote-reply.sh" retire-finalize-locked "$ID" "$FORCE" >/dev/null 2>&1 || {
    echo "error: remote home retired but reply-source cleanup is incomplete; preserving the local route for retry" >&2
    return 1
  }
  if [ "$FORCE" = --force ]; then
    remote_outbox_cleanup || { echo "error: remote outbox cleanup failed; preserving the local route for retry" >&2; return 1; }
  fi
  remote_pending_replies_cleanup \
    || { echo "error: remote pending-reply cleanup failed; preserving the local route for retry" >&2; return 1; }
  handoff_wake_retire \
    || { echo "error: remote receiver wake cleanup failed; preserving the local route for retry" >&2; return 1; }
  tmp="$SECONDMATE_REG.tmp.$$"
  grep -vE "^- $ID( |$)" "$SECONDMATE_REG" > "$tmp" || true
  mv -f -- "$tmp" "$SECONDMATE_REG"
  [ ! -e "$CONFIG/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-fleet-ledger.sh" cleaned_up "$ID" || true
  status_retire_presentation_task "$STATE" "$ID" || return 1
  fm_backlog_atomic_transition remove "$STATE/$ID.meta" "task record" "$STATE" || return 1
  rm -f -- "$STATE/$ID.turn-ended" "$STATE/$ID.progress" \
    "$(fm_wake_signal_seen_path "$STATE" "$STATE/$ID.turn-ended")" \
    "$STATE/.secondmate-relaunch-$ID" "$STATE/.secondmate-relaunch-bound-$ID" \
    "$STATE/$ID.control-exit" "$STATE/$ID.janitor-exit" "$STATE/.session-end-relaunch-$ID" "$STATE/.session-end-handled-$ID" \
    "$STATE/.session-launch-refused-$ID" "$STATE/.$ID.wait-identity"
  printf 'teardown %s complete (remote %s:%s)\n' "$ID" "$remote_host" "$remote_home"
  return "$rc"
}

remote_secondmate_teardown_locked() {
  local rc
  [ -n "$(fm_meta_get "$META" remote_host)" ] || return 3
  REMOTE_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$REMOTE_REGISTRY_LOCK" || return 1
  REMOTE_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
  fm_lock_acquire_wait "$REMOTE_HANDOFF_LOCK" || {
    remote_teardown_locks_release
    return 1
  }
  REMOTE_REPLY_LIFECYCLE_LOCK=$(secondmate_reply_lifecycle_lock_path "$STATE" "$ID")
  fm_lock_acquire_wait "$REMOTE_REPLY_LIFECYCLE_LOCK" || {
    remote_teardown_locks_release
    return 1
  }
  if remote_secondmate_teardown; then rc=0; else rc=$?; fi
  remote_teardown_locks_release
  return "$rc"
}

if remote_secondmate_teardown_locked; then
  remote_teardown_rc=0
else
  remote_teardown_rc=$?
fi
if [ "$remote_teardown_rc" -eq 0 ] || [ "$remote_teardown_rc" -eq "$TEARDOWN_LOST_SLOT_EXIT" ]; then
  "$SCRIPT_DIR/fm-home-summary-refresh.sh" --detach || true
  exit "$remote_teardown_rc"
fi
[ "$remote_teardown_rc" -eq 3 ] || exit "$remote_teardown_rc"

# This is the first cleanup authorization check. It is metadata-only and must
# complete before fm-guard, a backend command, file removal, branch deletion,
# worktree return, registry change, or process termination can run.
# A windowless record names no endpoint: the shared validator would refuse it
# (and must keep refusing it for control/kill callers), so teardown skips the
# validator rather than probing or closing an ambient current window.
WT=$(fm_meta_get "$META" worktree)
PROJ=$(fm_meta_get "$META" project)
T_ORCA=
if [ "$TEARDOWN_WINDOWLESS" = 1 ]; then
  BACKEND=tmux
  T=
else
  fm_backend_validate_task_endpoint "$META" "$ID" || exit 1
  BACKEND=$FM_BACKEND_VALIDATED_BACKEND
  T=$FM_BACKEND_VALIDATED_TARGET
  [ "$BACKEND" != orca ] || T_ORCA=$T
fi
# The recorded backend, including every sibling its adapter sources, has to
# be readable before the first destructive step. --force does not override
# this. A forced descendant is proved in validate_firstmate_home_children_removal.
teardown_require_backend_prerequisites "$BACKEND" "$ID" || exit 1
if [ "${FM_TEARDOWN_GUARD_DONE:-0}" != 1 ]; then
  "$FM_ROOT/bin/fm-guard.sh" || true
fi
HOME_PATH=$(grep '^home=' "$META" | cut -d= -f2- || true)
PR_URL=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
# tasktmp is recorded by fm-spawn for tasks that set up a per-task temp root
# (/tmp/fm-<id>/); absent for tasks spawned before that change, so tolerate empty.
TASK_TMP=$(grep '^tasktmp=' "$META" | cut -d= -f2- || true)
BUSY_GEN=$(fm_meta_get "$META" busy_gen)
if [ -z "$BUSY_GEN" ]; then
  BUSY_GEN=$(cat "$STATE/$ID.busy-gen" 2>/dev/null || true)
fi
ORCA_WORKTREE_ID=$(fm_meta_get "$META" orca_worktree_id)
CLEANUP_RECOVERY=$TEARDOWN_CLEANUP_RECOVERY

KIND=$TEARDOWN_META_KIND
TEARDOWN_POOL_SLOT_LOST=0
EXPECTED_TREEHOUSE_PROJECT_LOCK=
if [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ] \
   && teardown_record_in_pool_slot "$META" "$PROJ" "$WT"; then
  EXPECTED_TREEHOUSE_PROJECT_LOCK=$(fm_treehouse_project_lock_path "$PROJ") || {
    echo "REFUSED: cannot resolve the shared Treehouse project lock for ${PROJ:-<missing>}; nothing was changed" >&2
    exit 1
  }
  if [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" != 1 ] \
     || [ "$TREEHOUSE_PROJECT_LOCK" != "$EXPECTED_TREEHOUSE_PROJECT_LOCK" ]; then
    echo "REFUSED: task $ID's Treehouse project identity changed while teardown acquired its locks; nothing was changed" >&2
    exit 1
  fi
elif [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ]; then
  echo "REFUSED: task $ID stopped naming a live Treehouse slot while teardown acquired its locks; nothing was changed" >&2
  exit 1
fi
MODE=$(grep '^mode=' "$META" | cut -d= -f2- || true)
[ -n "$MODE" ] || MODE=direct-PR
BASE_BRANCH=$(grep '^base_branch=' "$META" | cut -d= -f2- || true)

teardown_preserves_reassociated_copy() {
  local meta=$1 kind=$2 backend=$3 project=$4 worktree=$5 line
  [ "$kind" != secondmate ] && [ "$backend" != orca ] || return 1
  ! fm_treehouse_pool_slot "$project" "$worktree" || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in prior_worktree=?*|released_worktree=?*) return 0 ;; esac
  done < "$meta"
  return 1
}

# A ship's current copy that is not itself a pool slot but sits inside one,
# whatever the record's lines say; a scout, a secondmate or an Orca task keeps
# its own route.
# Its slot is the one owner above's answer.
teardown_current_copy_nested_in_slot() {  # <meta> <kind> <backend> <project> <worktree>
  [ "$2" != secondmate ] && [ "$2" != scout ] && [ "$3" != orca ] || return 1
  ! fm_treehouse_pool_slot "$4" "$5" || return 1
  teardown_record_enclosing_slot "$1" "$4" "$5" >/dev/null
}

# A record that bin/fm-control.sh reassociate re-pointed at a replacement copy
# names every copy the task worked in before in prior_worktree=, or in
# released_worktree= when the copy's pool slot was released. Teardown never
# touches a prior_worktree= copy: it is preserved custody that no landed-work
# test here has inspected. A released slot is already the pool's again, with its
# commits anchored, so it is history only. A current copy that is not a Treehouse pool slot was
# made by the task itself, not allocated by bin/fm-spawn.sh, so no pool return
# applies to it and its branch and hook files are not Firstmate's to remove:
# after the ordinary landed-work test it is left exactly as it is. A current
# copy that is a pool slot takes the ordinary return path below. So does a
# current copy nested inside a pool slot this task still claims, with or
# without a prior_worktree= line: it is removed and that slot is returned, since
# the slot would otherwise stay held by a task that no longer exists
# (teardown_nested_slot).
TEARDOWN_PRIOR_COPIES=()
while IFS= read -r teardown_prior_line || [ -n "$teardown_prior_line" ]; do
  case "$teardown_prior_line" in
    prior_worktree=?*) TEARDOWN_PRIOR_COPIES+=("${teardown_prior_line#prior_worktree=}") ;;
  esac
done < "$META"
TEARDOWN_KEEP_COPY=0
TEARDOWN_ENCLOSING_SLOT=
TEARDOWN_RECORD_SLOT=
if teardown_preserves_reassociated_copy "$META" "$KIND" "$BACKEND" "$PROJ" "$WT" \
   || teardown_current_copy_nested_in_slot "$META" "$KIND" "$BACKEND" "$PROJ" "$WT"; then
  TEARDOWN_KEEP_COPY=1
  TEARDOWN_RECORD_SLOT=$(teardown_record_enclosing_slot "$META" "$PROJ" "$WT") \
    || TEARDOWN_RECORD_SLOT=
  TEARDOWN_ENCLOSING_SLOT=$TEARDOWN_RECORD_SLOT
fi

# A record accepted as a legacy incarnation (no spawn_gen, and either
# --legacy-record given or the record is windowless) may be torn down only
# when its recorded endpoint is confidently gone or agent-less. Windowless
# leftovers name no endpoint and are treated as missing. For a recorded
# window, only the recovery-grade classifier's dead and missing license
# that, and every ambiguous, unreadable, or unverified endpoint state refuses
# while the record is still intact. Acceptance resolves the incarnation token
# here; the record itself is stamped only once every landed-work refusal has
# passed, immediately before the close marker binds to it, so any refusal
# leaves the record byte-identical.
if [ "$TEARDOWN_LEGACY_PENDING" = 1 ]; then
  if [ "$TEARDOWN_WINDOWLESS" = 1 ]; then
    TEARDOWN_LEGACY_ENDPOINT=missing
  else
    TEARDOWN_LEGACY_ENDPOINT=$(fm_backend_agent_state "$BACKEND" "$T")
    case "$TEARDOWN_LEGACY_ENDPOINT" in
      dead|missing) ;;
      *)
        echo "REFUSED: task $ID's record predates spawn_gen and its recorded endpoint reads '$TEARDOWN_LEGACY_ENDPOINT', not confidently dead or agent-less; --legacy-record teardown is refused while an agent may still be bound to it. Nothing was changed." >&2
        echo "Reconcile the endpoint first (bin/fm-crew-state.sh $ID), or relaunch the task to publish an unambiguous incarnation, then retry teardown." >&2
        exit 1
        ;;
    esac
  fi
  if [ -n "$TEARDOWN_LEGACY_RETAINED_STAMP" ]; then
    TEARDOWN_META_SPAWN_GEN=$TEARDOWN_LEGACY_RETAINED_STAMP
  else
    TEARDOWN_META_SPAWN_GEN="legacy-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  fi
  TEARDOWN_LEGACY_ACCEPTED=1
fi

PUBLIC_FOLLOWUP_HOME=$FM_HOME
PUBLIC_FOLLOWUP_STATE=$STATE
PUBLIC_FOLLOWUP_WORK_HOME=main
PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=0
PUBLIC_FOLLOWUP_RELAY_ACTIVE=0
public_followup_canonical_home() {
  local home=$1
  case "$home" in /*) ;; *) return 1 ;; esac
  CDPATH='' cd -- "$home" 2>/dev/null && pwd -P
}
public_followup_resolve_primary_home() {
  local parent=$1 child=$2 id=$3 parent_meta registry meta_home
  fm_pf_home_id_valid "secondmate:$id" || return 1
  parent=$(public_followup_canonical_home "$parent") || return 1
  child=$(public_followup_canonical_home "$child") || return 1
  [ "$parent" != "$child" ] || return 1
  parent_meta="$parent/state/$id.meta"
  [ -f "$parent_meta" ] && [ ! -L "$parent_meta" ] || return 1
  [ "$(fm_meta_get "$parent_meta" kind)" = secondmate ] || return 1
  meta_home=$(fm_meta_get "$parent_meta" home)
  meta_home=$(CDPATH='' cd -- "$meta_home" 2>/dev/null && pwd -P) || return 1
  [ "$meta_home" = "$child" ] || return 1
  registry="$parent/data/secondmates.md"
  secondmate_registry_validate_bindings "$registry" secondmate_registry_path_key "$id" "$child" || return 1
  printf '%s\n' "$parent"
}
if [ -f "$FM_HOME/$SUB_HOME_MARKER" ]; then
  SECOND_MATE_ID=$(sed -n '1p' "$FM_HOME/$SUB_HOME_MARKER")
  # The durable parent record (written once at seeding, next to the identity
  # marker) names this home's route to its parent: "local" when they share a
  # filesystem, "remote" when the parent lives on another machine. Absent for
  # a home seeded before this record existed, which preserves today's exact
  # env-var-only behavior for that legacy home rather than guessing its route.
  PARENT_ROUTE_FILE="$FM_HOME/$SUB_HOME_PARENT_MARKER"
  PARENT_ROUTE_RECORD=absent
  PARENT_ROUTE=
  PARENT_ROUTE_HOME=
  if [ -e "$PARENT_ROUTE_FILE" ] || [ -L "$PARENT_ROUTE_FILE" ]; then
    PARENT_ROUTE_RECORD=invalid
    if fm_secondmate_parent_record_parse "$PARENT_ROUTE_FILE"; then
      PARENT_ROUTE=$FM_SECONDMATE_PARENT_ROUTE
      PARENT_ROUTE_HOME=$FM_SECONDMATE_PARENT_HOME
      PARENT_ROUTE_RECORD=valid
    fi
  fi
  if [ "$PARENT_ROUTE_RECORD" = invalid ]; then
    PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
  elif [ "$PARENT_ROUTE" = remote ]; then
    # The entire promised-public-reply subsystem is same-filesystem by
    # construction (bin/fm-public-followup-emit.sh header): a parent recorded
    # on another machine can never hold a delegated promise for this child, so
    # the delegated-parent path is out of scope and never refuses cleanup on
    # its own. A token committed directly to THIS home's own .env is still a
    # real, same-filesystem signal, so it is still checked - but read only
    # from the file, never from the process environment, so an unrelated
    # export in the remote host's own login shell cannot trigger it the way
    # fm_pf_relay_active's environment-wins rule would.
    if [ -f "$FM_HOME/.env" ]; then
      HOME_ENV_TOKEN=$(fmx_env_get FMX_PAIRING_TOKEN "$FM_HOME/.env")
      [ -z "$HOME_ENV_TOKEN" ] || PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
    fi
    if [ "$PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE" = 1 ]; then
      PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
    else
      PUBLIC_FOLLOWUP_HOME=
      PUBLIC_FOLLOWUP_STATE=
    fi
  elif [ "$PARENT_ROUTE" = local ]; then
    PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
    PRIMARY_HOME_CANDIDATE=${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-$PARENT_ROUTE_HOME}
    PARENT_BINDINGS_MATCH=1
    if [ -n "${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}" ]; then
      LIVE_PARENT_HOME=$(public_followup_canonical_home \
        "$FM_PUBLIC_FOLLOWUP_PRIMARY_HOME") || PARENT_BINDINGS_MATCH=0
      DURABLE_PARENT_HOME=$(public_followup_canonical_home \
        "$PARENT_ROUTE_HOME") || PARENT_BINDINGS_MATCH=0
      if [ "$PARENT_BINDINGS_MATCH" = 1 ] \
        && [ "$LIVE_PARENT_HOME" != "$DURABLE_PARENT_HOME" ]; then
        PARENT_BINDINGS_MATCH=0
      fi
    fi
    if [ "$PARENT_BINDINGS_MATCH" = 1 ] \
      && fm_pf_home_id_valid "secondmate:$SECOND_MATE_ID"; then
      PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$SECOND_MATE_ID"
      if PUBLIC_FOLLOWUP_HOME=$(public_followup_resolve_primary_home \
          "$PRIMARY_HOME_CANDIDATE" "$FM_HOME" "$SECOND_MATE_ID"); then
        PUBLIC_FOLLOWUP_STATE="$PUBLIC_FOLLOWUP_HOME/state"
        PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
        if [ "$FORCE" != "--force" ] \
          && fm_pf_relay_active "$PUBLIC_FOLLOWUP_HOME"; then
          PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
        fi
      else
        PUBLIC_FOLLOWUP_HOME=
        PUBLIC_FOLLOWUP_STATE=
      fi
    fi
  else
    # A home seeded before the durable record existed retains the legacy
    # launch-time binding behavior unchanged.
    PRIMARY_HOME_CANDIDATE=${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}
    if [ -n "$PRIMARY_HOME_CANDIDATE" ]; then
      if fm_pf_relay_active "$PRIMARY_HOME_CANDIDATE"; then
        PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
      fi
    elif fm_pf_relay_active "$FM_HOME"; then
      PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
    fi
    if [ "$PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE" = 1 ]; then
      PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
      if fm_pf_home_id_valid "secondmate:$SECOND_MATE_ID"; then
        PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$SECOND_MATE_ID"
        if PUBLIC_FOLLOWUP_HOME=$(public_followup_resolve_primary_home \
            "$PRIMARY_HOME_CANDIDATE" "$FM_HOME" "$SECOND_MATE_ID"); then
          PUBLIC_FOLLOWUP_STATE="$PUBLIC_FOLLOWUP_HOME/state"
          PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
          if [ "$FORCE" != "--force" ] \
            && fm_pf_relay_active "$PUBLIC_FOLLOWUP_HOME"; then
            PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
          fi
        else
          PUBLIC_FOLLOWUP_HOME=
          PUBLIC_FOLLOWUP_STATE=
        fi
      fi
    else
      PUBLIC_FOLLOWUP_HOME=
      PUBLIC_FOLLOWUP_STATE=
    fi
  fi
elif [ "$KIND" = secondmate ]; then
  PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$ID"
  if [ "$FORCE" != "--force" ] && fm_pf_relay_active "$FM_HOME"; then
    PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
  fi
elif [ "$FORCE" != "--force" ] && fm_pf_relay_active "$FM_HOME"; then
  PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
fi

meta_value() {
  local meta=$1 key=$2
  fm_meta_get "$meta" "$key"
}

require_orca_worktree_id() {
  local meta=$1 id
  id=$(meta_value "$meta" orca_worktree_id)
  if [ -z "$id" ]; then
    echo "error: missing orca_worktree_id in $meta; cannot remove Orca worktree" >&2
    return 1
  fi
  printf '%s\n' "$id"
}

require_orca_terminal() {
  local meta=$1 terminal
  terminal=$(meta_value "$meta" terminal)
  if [ -z "$terminal" ]; then
    echo "error: missing terminal in $meta; cannot close Orca terminal" >&2
    return 1
  fi
  printf '%s\n' "$terminal"
}

if [ "$BACKEND" = orca ] && [ "$KIND" != secondmate ]; then
  ORCA_WORKTREE_ID=$(require_orca_worktree_id "$META") || exit 1
  T_ORCA=$(meta_value "$META" terminal)
  [ -z "$T_ORCA" ] || T=$T_ORCA
fi

# Where a harness's firstmate-owned global turn-end registry entry lives is
# owned by bin/fm-control-lib.sh, so teardown and the control plane's relaunch
# retire the same artifact rather than each carrying its own copy of the path.
remove_grok_turnend_auth() {
  local state_dir=$1 id=$2 token_path token='' path
  token_path=$(fm_control_harness_turnend_token_path grok "$state_dir" "$id") || return 1
  if [ -n "$token_path" ] && [ -f "$token_path" ]; then
    IFS= read -r token < "$token_path" || [ -n "$token" ] || return 1
  fi
  path=$(fm_control_harness_turnend_auth_path grok "$token") || return 1
  [ -n "$path" ] || return 0
  rm -f -- "$path"
}

remove_kimi_turnend_auth() {
  local state_dir=$1 id=$2 token_path token='' path
  token_path=$(fm_control_harness_turnend_token_path kimi "$state_dir" "$id") || return 1
  if [ -n "$token_path" ] && [ -f "$token_path" ]; then
    IFS= read -r token < "$token_path" || [ -n "$token" ] || return 1
  fi
  path=$(fm_control_harness_turnend_auth_path kimi "$token") || return 1
  [ -n "$path" ] || return 0
  rm -f -- "$path"
}

# Whether retire_busy_state will accept this task's busy generation, read at
# entry without the busy lock so its refusal comes before any endpoint close or
# removal. bin/fm-busy-event.sh retire owns the rule and still decides at
# retirement; a generation that changes during the run is refused there. Sets
# TEARDOWN_BUSY_ERROR on a refusal.
TEARDOWN_BUSY_ERROR=
teardown_busy_retire_ready() {  # <state-dir> <id> <gen>
  local gen_file="$1/$2.busy-gen" current
  if [ -n "$3" ]; then
    fm_busy_token_valid "$3" || { TEARDOWN_BUSY_ERROR="invalid busy-state gen for $2"; return 1; }
    if current=$(fm_busy_current_gen "$1" "$2"); then
      [ "$current" = "$3" ] || { TEARDOWN_BUSY_ERROR="stale busy-state gen for $2"; return 1; }
    elif [ -e "$gen_file" ] || [ -L "$gen_file" ]; then
      TEARDOWN_BUSY_ERROR="no armed busy-state gen for $2"
      return 1
    fi
  elif [ -f "$gen_file" ]; then
    fm_busy_current_gen "$1" "$2" >/dev/null || { TEARDOWN_BUSY_ERROR="no armed busy-state gen for $2"; return 1; }
  fi
  return 0
}

# The pool slot a return-pending record from an earlier run names when this task
# still claims it, printed; fails when there is no such record, it names no
# slot, or the slot's claim does not name this task. That slot still awaits its
# return, so the task record and the return-pending record are retired only
# after it is returned, or while this close holds it on purpose. A record that
# is a symbolic link, to any target, is not proof that the slot is settled:
# it is read through the link, and when no claimed slot can be read from it,
# an empty slot is printed and it still counts as owed. A scout keeps its own
# route, which returns only its copy and leaves the slot's claim, so a scout's
# record never owes a slot here.
teardown_return_pending_owed_slot() {
  local marker="$STATE/$ID.teardown-return-pending" slot=
  [ "$KIND" != scout ] || return 1
  if [ -L "$marker" ]; then
    [ ! -f "$marker" ] || slot=$(sed -n 's/^slot=//p' "$marker" 2>/dev/null | head -1)
    [ -n "$slot" ] && [ -d "$slot" ] || return 0
  else
    [ -f "$marker" ] || return 1
    slot=$(sed -n 's/^slot=//p' "$marker" 2>/dev/null | head -1)
    [ -n "$slot" ] && [ -d "$slot" ] || return 1
  fi
  fm_treehouse_slot_owner_state "$slot" "$ID"
  [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] || return 1
  fm_task_copy_canonical_dir "$slot"
}

# What an owed slot is, for a refusal: the slot, and whether the record that
# names it is a symbolic link.
teardown_owed_slot_text() {  # <owed-slot-or-empty>
  local marker="$STATE/$ID.teardown-return-pending" text
  if [ -n "$1" ]; then text="pool slot $1, which task $ID still claims"; else text="a pool slot that cannot be read from it"; fi
  [ ! -L "$marker" ] || text="$text (the return-pending record $marker is a symbolic link, which does not prove the slot settled)"
  printf '%s' "$text"
}

# The backstop, just before the task record is retired, for a slot this run
# meant to return but did not: while a return-pending record names a slot the
# task still claims, or is a link, and this close does not hold that slot on
# purpose (a held or peer close), it refuses so the task record and that record
# are kept.
teardown_owed_slot_settled() {
  local owed candidate
  [ "$KIND" != secondmate ] || return 0
  owed=$(teardown_return_pending_owed_slot) || return 0
  if [ -n "$owed" ]; then
    for candidate in "$TEARDOWN_HELD_SLOT" "$TEARDOWN_PEER_SLOT"; do
      [ -n "$candidate" ] || continue
      [ "$(fm_task_copy_canonical_dir "$candidate" 2>/dev/null)" != "$owed" ] || return 0
    done
  fi
  echo "REFUSED: task $ID's return-pending record names $(teardown_owed_slot_text "$owed"), and this run did not return it; the task record and the return-pending record are kept for a retry" >&2
  return 1
}

# Whether <slot> is one this teardown returns or holds: its enclosing, return,
# held, peer or shared slot, or its own copy when that copy is the pool slot.
# For a slot that cannot be read (empty), whether this teardown takes any slot
# route at all: its reservation then rewrites the record with the slot it holds.
teardown_route_covers_slot() {  # <canonical-slot-or-empty>
  local candidate real
  if [ -z "$1" ]; then
    for candidate in "$TEARDOWN_ENCLOSING_SLOT" "$TEARDOWN_RETURN_SLOT" "$TEARDOWN_HELD_SLOT" \
        "$TEARDOWN_PEER_SLOT" "$TEARDOWN_SHARED_SLOT"; do
      [ -z "$candidate" ] || return 0
    done
    fm_treehouse_pool_slot "$PROJ" "$WT"
    return
  fi
  for candidate in "$TEARDOWN_ENCLOSING_SLOT" "$TEARDOWN_RETURN_SLOT" "$TEARDOWN_HELD_SLOT" \
      "$TEARDOWN_PEER_SLOT" "$TEARDOWN_SHARED_SLOT" "$WT"; do
    [ -n "$candidate" ] || continue
    real=$(fm_task_copy_canonical_dir "$candidate") || continue
    [ "$real" != "$1" ] || return 0
  done
  return 1
}

# The task's runtime records teardown removes in one rm -f after its status is
# retired, in TEARDOWN_RUNTIME_PATHS; the entry preflight checks the same list.
TEARDOWN_RUNTIME_PATHS=()
teardown_task_runtime_paths() {
  TEARDOWN_RUNTIME_PATHS=("$STATE/$ID.turn-ended" "$STATE/$ID.progress"
    "$(fm_wake_signal_seen_path "$STATE" "$STATE/$ID.turn-ended")"
    "$STATE/$ID.pi-ext.ts" "$STATE/$ID.omp-ext.ts" "$STATE/$ID.omp-fallback.yml" "$STATE/$ID.live-model"
    "$STATE/$ID.grok-turnend-token"
    "$STATE/$ID.omp-session.json" "$STATE/$ID.reboot-notice" "$STATE/$ID.write-confinement.sb"
    "$STATE/$ID.kimi-turnend-token" "$STATE/$ID.muse-session"
    "$STATE/$ID.muse-session-current" "$STATE/$ID.cursor-session"
    "$STATE/$ID.control-relaunch" "$STATE/$ID.control-relaunch.meta-prior"
    "$STATE/$ID.control-relaunch.brief-prior" "$STATE/$ID.control-relaunch.note"
    "$STATE/$ID.reconcile-nudged" "$STATE/$ID.gemini-settings.json"
    "$STATE/$ID.claude-settings.json" "$STATE/$ID.devin-config.json" "$STATE/$ID.dsh-session"
    "$STATE/.$ID.branch-outcome-index"
    "$STATE/.secondmate-relaunch-$ID" "$STATE/.secondmate-relaunch-bound-$ID"
    "$STATE/$ID.control-exit" "$STATE/$ID.janitor-exit" "$STATE/.session-end-relaunch-$ID" "$STATE/.session-end-handled-$ID"
    "$STATE/.session-launch-refused-$ID" "$STATE/.$ID.wait-identity")
}

# One state record teardown removes later with rm -f, checked now: absent, or an
# entry that is not a directory and that fm_backlog_path_deletable says can be
# deleted. Sets TEARDOWN_PREFLIGHT_ERROR on a refusal.
teardown_preflight_removable() {  # <path> <label>
  { [ -e "$1" ] || [ -L "$1" ]; } || return 0
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    TEARDOWN_PREFLIGHT_ERROR="task $ID's $2 at $1 is a directory, which cleanup cannot remove"
    return 1
  fi
  fm_backlog_path_deletable "$1" && return 0
  TEARDOWN_PREFLIGHT_ERROR="task $ID's $2 at $1 cannot be removed by this user"
  return 1
}

# The entry preflight: every refusal that the state at entry already decides,
# made in one pass that leaves no persistent change (it creates and removes its
# private run directory), before the first protected mutation (the captain's
# drop record, the slot lease, the return-pending record, the endpoint close,
# and any copy, tasktmp, record or slot removal).
# It covers the records those later steps remove or replace (the previous
# pending-close record, the return-pending record, the task record, the busy,
# PR-poll, turn-end and status records), the busy generation, the held-copy
# record and the Docker cleanup's Supabase project_id. Each later step keeps its
# own check as the backstop for a change during the run. Sets
# TEARDOWN_PREFLIGHT_ERROR on a refusal it reports to the caller; a check that
# reports its own refusal leaves it empty.
TEARDOWN_PREFLIGHT_ERROR=
teardown_entry_preflight() {
  TEARDOWN_PREFLIGHT_ERROR=
  if ! teardown_preserve_plan; then
    TEARDOWN_PREFLIGHT_ERROR=$TEARDOWN_PRESERVE_WHY
    return 1
  fi
  teardown_run_dir_prepare || return 1
  teardown_entry_checks && return 0
  rm -rf "${TEARDOWN_RUN_DIR:?}"
  TEARDOWN_RUN_DIR=
  return 1
}

# Prints the device number of <path>, or of its nearest existing ancestor. Fails,
# printing nothing, when stat fails or prints anything but digits.
teardown_device_of() {  # <path>
  local path=$1 device
  while [ -n "$path" ] && [ ! -e "$path" ]; do path=${path%/*}; done
  [ -n "$path" ] || path=/
  case "$(uname -s)" in
    Darwin|*BSD) device=$(stat -f %d "$path" 2>/dev/null) || return 1 ;;
    *) device=$(stat -c %d "$path" 2>/dev/null) || return 1 ;;
  esac
  case "$device" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$device"
}

# Will this teardown store a recorded bundle in $DATA/$ID/preserved-bundles?
# Only when a preservation record exists and its bundle is not already stored
# there with the recorded digest; a record that cannot be read counts as yes.
teardown_bundle_store_pending() {
  local stored digest reason=${TEARDOWN_BUNDLE_REASON:-} rc=0
  [ -e "$DATA/$ID/preservation-bundles.tsv" ] || [ -L "$DATA/$ID/preservation-bundles.tsv" ] || return 1
  if teardown_bundle_record 2>/dev/null; then
    stored="$DATA/$ID/preserved-bundles/$TEARDOWN_BUNDLE_RECORD_HASH.bundle"
    [ -f "$stored" ] && [ ! -L "$stored" ] && digest=$(teardown_ignored_sha256 "$stored") \
      && [ "$digest" = "$TEARDOWN_BUNDLE_RECORD_HASH" ] && rc=1
  fi
  TEARDOWN_BUNDLE_REASON=$reason
  return "$rc"
}

# Creates the private per-run directory every protected mutation stages its
# temporary files in (mode 700, a unique name under the state directory), and
# proves it can be written and that each rename out of it stays on one
# filesystem. The rename targets are the parents each writer publishes into,
# taken only when that writer will run in this teardown: the state directory
# (the return-pending, pending-close and status records) always; the task's data
# directory for a captain's drop record (--force --drop-file); the preserve
# parent (teardown_preserve_parent) when a copy the release will preserve holds
# ignored files (TEARDOWN_PRESERVE_COPIES, from teardown_preserve_plan); the
# stored-bundle directory when a recorded bundle is still to be stored; and the
# peer slot's parent when this task's claim will be handed over. A device that
# cannot be read refuses. Refuses, writing nothing that stays, on doubt.
TEARDOWN_RUN_DEVICE=
TEARDOWN_PEER_PARENT_CHECKED=0
teardown_run_dir_prepare() {
  local dir device target target_device
  local -a targets=("$STATE")
  TEARDOWN_PEER_PARENT_CHECKED=0
  if ! dir=$(umask 077; mktemp -d "$STATE/.teardown-run.$ID.XXXXXX" 2>/dev/null) \
     || [ ! -d "$dir" ] || [ -L "$dir" ] || [ ! -w "$dir" ] || [ ! -x "$dir" ] \
     || ! : > "$dir/.write-check" 2>/dev/null || ! rm -f "$dir/.write-check"; then
    [ -z "${dir:-}" ] || rm -rf "${dir:?}"
    TEARDOWN_PREFLIGHT_ERROR="task $ID's private teardown directory could not be created and written under $STATE"
    return 1
  fi
  if ! device=$(teardown_device_of "$dir"); then
    rm -rf "${dir:?}"
    TEARDOWN_PREFLIGHT_ERROR="the filesystem of task $ID's private teardown directory under $STATE could not be read"
    return 1
  fi
  if [ "$FORCE" = --force ] && [ -n "$DROP_FILE" ] && [ "$KIND" != secondmate ]; then
    targets+=("$DATA/$ID")
  fi
  [ "${#TEARDOWN_PRESERVE_COPIES[@]}" -eq 0 ] || targets+=("$(teardown_preserve_parent)")
  ! teardown_bundle_store_pending || targets+=("$DATA/$ID/preserved-bundles")
  if [ -n "$TEARDOWN_PEER_SLOT" ] \
     && ( fm_treehouse_slot_owner_state "$TEARDOWN_PEER_SLOT" "$ID"; [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] ); then
    targets+=("$(teardown_peer_claim_parent)")
    TEARDOWN_PEER_PARENT_CHECKED=1
  fi
  for target in "${targets[@]}"; do
    if ! target_device=$(teardown_device_of "$target"); then
      rm -rf "${dir:?}"
      TEARDOWN_PREFLIGHT_ERROR="the filesystem of $target could not be read, so a rename from task $ID's private teardown directory into it cannot be proved atomic"
      return 1
    fi
    if [ "$target_device" != "$device" ]; then
      rm -rf "${dir:?}"
      TEARDOWN_PREFLIGHT_ERROR="task $ID's private teardown directory and $target are not on one filesystem, so a rename between them would not be atomic"
      return 1
    fi
  done
  TEARDOWN_RUN_DIR=$dir
  TEARDOWN_RUN_DEVICE=$device
}

# The directory the peer slot's claim file sits in, which the claim handoff
# renames into.
teardown_peer_claim_parent() {
  dirname "$(fm_task_copy_canonical_dir "$TEARDOWN_PEER_SLOT" 2>/dev/null || printf '%s' "$TEARDOWN_PEER_SLOT")"
}

# The checks of the entry preflight, run once the private directory exists.
teardown_entry_checks() {
  local path harness token_path token owed
  TEARDOWN_PREFLIGHT_ERROR=
  path=$(fm_backlog_close_marker_path "$STATE" "$ID") || return 1
  if ! fm_backlog_record_removable "$path" "pending-close record" "$STATE"; then
    TEARDOWN_PREFLIGHT_ERROR="the previous pending backlog $TEARDOWN_BACKLOG_TRANSITION for $ID could not be cleared ($FM_BACKLOG_TRANSITION_ERROR)"
    return 1
  fi
  if [ "$KIND" != secondmate ] && { [ -e "$META" ] || [ -L "$META" ]; } \
     && ! fm_backlog_record_removable "$META" "task record" "$STATE"; then
    TEARDOWN_PREFLIGHT_ERROR="task $ID's record could not be removed ($FM_BACKLOG_TRANSITION_ERROR)"
    return 1
  fi
  if [ "$KIND" != secondmate ] && { [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ] || [ "$TEARDOWN_SLOT_SHARED" = 1 ]; } \
     && ! teardown_return_pending_target_ok; then
    TEARDOWN_PREFLIGHT_ERROR="task $ID's return-pending record path $STATE/$ID.teardown-return-pending cannot take the pool slot's return record ($TEARDOWN_RETURN_PENDING_ERROR)"
    return 1
  fi
  if ! teardown_busy_retire_ready "$STATE" "$ID" "$BUSY_GEN"; then
    TEARDOWN_PREFLIGHT_ERROR="$TEARDOWN_BUSY_ERROR (event rejected)"
    return 1
  fi
  # retire_busy_state removes these only when a generation is recorded or armed.
  if [ -n "$BUSY_GEN" ] || [ -f "$STATE/$ID.busy-gen" ]; then
    for path in "$STATE/$ID.busy-gen" "$STATE/$ID.busy-state" "$STATE/$ID.progress"; do
      teardown_preflight_removable "$path" "busy-state record" || return 1
    done
  fi
  if ! validate_pr_poll_cleanup "$STATE" "$ID"; then
    TEARDOWN_PREFLIGHT_ERROR="task $ID's PR-poll records are not in a shape cleanup can retire"
    return 1
  fi
  path="$STATE/$ID.pr-poll-merge-notified"
  if { [ -e "$path" ] || [ -L "$path" ]; } && { [ ! -f "$path" ] || [ -L "$path" ]; }; then
    TEARDOWN_PREFLIGHT_ERROR="task $ID's PR merge-notified record at $path is not a regular file"
    return 1
  fi
  for path in "$path" "$STATE/$ID.check.sh" "$STATE/$ID.pr-poll" "$STATE/$ID.pr-poll-registration" \
      "$STATE/$ID.pr-poll-retirement" "$STATE/$ID.merge-authority" "$STATE/$ID.check-trust" \
      "$STATE/.pr-ready-reconcile/$ID.refused" "$STATE/$ID.check-stopped"; do
    teardown_preflight_removable "$path" "PR-poll record" || return 1
  done
  for harness in grok kimi; do
    token_path=$(fm_control_harness_turnend_token_path "$harness" "$STATE" "$ID") || token_path=
    token=
    if [ -n "$token_path" ] && [ -f "$token_path" ]; then
      if ! { IFS= read -r token < "$token_path" || [ -n "$token" ]; }; then
        TEARDOWN_PREFLIGHT_ERROR="task $ID's $harness turn-end token at $token_path cannot be read"
        return 1
      fi
    fi
    path=$(fm_control_harness_turnend_auth_path "$harness" "$token") || path=
    [ -z "$path" ] || teardown_preflight_removable "$path" "$harness turn-end authorization" || return 1
  done
  for path in "$STATE/$ID.status" "$STATE/.$ID.open-decisions-cursor" "$STATE/.$ID.home-appends" \
      "$(status_signal_seen_marker_path "$STATE" "$ID")" "$(status_heartbeat_seen_marker_path "$STATE" "$ID")" \
      "$(status_daemon_seen_marker_path "$STATE" "$ID")"; do
    teardown_preflight_removable "$path" "status record" || return 1
  done
  teardown_task_runtime_paths
  for path in "${TEARDOWN_RUNTIME_PATHS[@]}"; do
    teardown_preflight_removable "$path" "runtime record" || return 1
  done
  if ! status_retire_presentation_task_ready "$STATE" "$ID" "$TEARDOWN_RUN_DIR"; then
    TEARDOWN_PREFLIGHT_ERROR="the shared status manifest $STATE/.status-presentation-cursor cannot be retired for task $ID (not a readable regular file, a row that does not parse, or a state directory that cannot be written)"
    return 1
  fi
  if [ "$STATUS_RETIRE_REWRITES" = 1 ]; then
    teardown_preflight_removable "$STATE/.status-presentation-cursor" "status manifest" || return 1
  fi
  if [ "$KIND" != secondmate ] && owed=$(teardown_return_pending_owed_slot) \
     && ! teardown_route_covers_slot "$owed"; then
    TEARDOWN_PREFLIGHT_ERROR="task $ID's return-pending record names $(teardown_owed_slot_text "$owed"), but this teardown found no route that returns or holds that slot, so neither record may be retired"
    return 1
  fi
  if [ "$FORCE" = "--force" ] && [ -n "$DROP_FILE" ] && [ "$KIND" != secondmate ] \
     && ! fm_backlog_drop_record_writable "$DATA" "$ID" "$DROP_FILE"; then
    TEARDOWN_PREFLIGHT_ERROR="the captain's words for $ID cannot be retained at $DATA/$ID/captain-drop.md"
    return 1
  fi
  [ "$KIND" = secondmate ] || teardown_held_copies_record_or_refuse check || return 1
  [ "$KIND" = secondmate ] || teardown_docker_stacks_preflight "$ID" "$META" || return 1
}

retire_busy_state() {
  local state_dir=$1 id=$2 gen=${3:-}
  if [ -n "$gen" ]; then
    "$SCRIPT_DIR/fm-busy-event.sh" retire "$state_dir" "$id" --gen "$gen"
  elif [ -f "$state_dir/$id.busy-gen" ]; then
    "$SCRIPT_DIR/fm-busy-event.sh" retire "$state_dir" "$id" --current-gen
  fi
}

validate_pr_poll_cleanup() {
  local state_dir=$1 id=$2 state_device artifact has_artifact=0
  fm_task_id_path_safe "$id" || return 0
  for artifact in "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.pr-poll-degraded" "$state_dir/$id.pr-poll-train" \
    "$state_dir/$id.merge-authority" "$state_dir/$id.check-trust"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    has_artifact=1
  done
  [ "$has_artifact" -eq 1 ] || return 0
  [ -d "$state_dir" ] && [ ! -L "$state_dir" ] || return 1
  state_device=$(fm_pr_file_device "$state_dir") || return 1
  for artifact in "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.pr-poll-degraded" "$state_dir/$id.pr-poll-train" \
    "$state_dir/$id.merge-authority" "$state_dir/$id.check-trust"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    if [ ! -f "$artifact" ] || [ -L "$artifact" ] \
      || [ "$(fm_pr_file_device "$artifact")" != "$state_device" ] \
      || [ "$(fm_pr_file_link_count "$artifact")" != 1 ] \
      || { [ "$artifact" = "$state_dir/$id.merge-authority" ] \
        && [ "$(fm_pr_file_mode "$artifact")" != 600 ]; }; then
      echo "REFUSED: unsafe task PR-check artifact; preserving task state." >&2
      return 1
    fi
  done
  if [ -e "$state_dir/$id.pr-poll-retirement" ] \
    || [ -L "$state_dir/$id.pr-poll-retirement" ]; then
    fm_pr_poll_retirement_state_valid "$state_dir" "$id" || {
      echo "REFUSED: invalid PR-poll retirement receipt; preserving task state." >&2
      return 1
    }
  fi
}

remove_pr_poll_artifacts() {
  local state_dir=$1 id=$2
  validate_pr_poll_cleanup "$state_dir" "$id" || return 1
  fm_pr_poll_retirement_recover_one "$state_dir" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" || return 1
  fm_pr_poll_merge_notified_remove "$state_dir" "$id" || return 1
  fm_pr_poll_degraded_remove "$state_dir" "$id" || return 1
  rm -f "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.merge-authority" "$state_dir/$id.check-trust" \
    "$state_dir/.pr-ready-reconcile/$id.refused" || return 1
  fm_check_stop_episode_clear "$state_dir" "$id"
}
fi

# Resolve the PR number for a worktree branch via gh-axi. Echoes the number on a
# single match and returns 0; returns non-zero on no match or any lookup failure,
# so the caller treats it as "no PR found" (fail-safe).
pr_number_from_branch() {
  local branch=$1 out n
  [ -n "$branch" ] && [ "$branch" != HEAD ] || return 1
  out=$( cd "${TEARDOWN_LANDED_DIR:-$WT}" && gh-axi pr list --state all --head "$branch" --limit 1 2>/dev/null ) || return 1
  n=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*\([0-9][0-9]*\),.*/\1/p' | head -1)
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

pr_number_from_target() {
  local target=$1 n
  case "$target" in
    '' ) return 1 ;;
    *"/pull/"*)
      n=${target##*/pull/}
      n=${n%%[!0-9]*}
      ;;
    *"/pulls/"*)  # Forgejo addresses pulls as /pulls/<n> and serves refs/pull/<n>/head.
      n=${target##*/pulls/}
      n=${n%%[!0-9]*}
      ;;
    [0-9]*)
      n=${target%%[!0-9]*}
      ;;
    *) return 1 ;;
  esac
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

# The landed-work helpers below measure a ref in a directory: the task copy's
# HEAD by default, or, through teardown_landed, any other directory and ref.
ensure_commit_object() {
  local target=$1 commit=$2 n dir=${TEARDOWN_LANDED_DIR:-$WT}
  git -C "$dir" cat-file -e "$commit^{commit}" 2>/dev/null && return 0
  n=$(pr_number_from_target "$target") || return 1
  git -C "$dir" remote get-url origin >/dev/null 2>&1 || return 1
  git -C "$dir" fetch --quiet origin "refs/pull/$n/head" >/dev/null 2>&1 || return 1
  git -C "$dir" cat-file -e "$commit^{commit}" 2>/dev/null
}

# A git command that reads only stdin still resolves a working tree from the
# caller's CWD. A caller sitting in a task copy whose git directory this
# environment cannot resolve (for example a linked worktree mounted without the
# repository that owns it) then made patch-id fail, so every landed patch looked
# unproven and teardown falsely refused the copy. Anchor the whole pipeline at
# the directory the diff is read from, so the proof depends only on that copy.
patch_id_for_commit() {
  local commit=$1 dir=${TEARDOWN_LANDED_DIR:-$WT}
  git -C "$dir" show --pretty=medium --no-ext-diff "$commit" 2>/dev/null \
    | git -C "$dir" patch-id --stable 2>/dev/null \
    | awk 'NR == 1 { print $1 }'
}

unpushed_patches_are_in_pr_head() {
  local pr_head=$1 current base pr_patch_ids commit patch_id unpushed
  local dir=${TEARDOWN_LANDED_DIR:-$WT} ref=${TEARDOWN_LANDED_REF:-HEAD}
  current=$(git -C "$dir" rev-parse --verify "$ref" 2>/dev/null) || return 1
  base=$(git -C "$dir" merge-base "$current" "$pr_head" 2>/dev/null) || return 1
  pr_patch_ids=$(
    git -C "$dir" log --format=%H "$base..$pr_head" -- 2>/dev/null \
      | while IFS= read -r commit; do
          patch_id_for_commit "$commit"
        done \
      | sed '/^$/d' \
      | sort -u
  ) || return 1
  [ -n "$pr_patch_ids" ] || return 1
  unpushed=$(git -C "$dir" log --format=%H "$ref" --not --remotes -- 2>/dev/null) || return 1
  [ -n "$unpushed" ] || return 1
  while IFS= read -r commit; do
    [ -n "$commit" ] || continue
    patch_id=$(patch_id_for_commit "$commit") || return 1
    [ -n "$patch_id" ] || return 1
    grep -qxF "$patch_id" <<<"$pr_patch_ids" || return 1
  done <<EOF
$unpushed
EOF
}

# The default-branch ref that already-landed history is read from, resolved the
# way fm_task_copy_content_in_default resolves it but without fetching: origin's
# copy when the copy has an origin remote, else the local branch. A stale ref is
# still sound because every commit reachable from it is in the default branch.
landed_default_ref() {
  local name=${BASE_BRANCH:-} ref dir=${TEARDOWN_LANDED_DIR:-$WT}
  [ -n "$name" ] || name=$(fm_task_copy_default_branch "$PROJ") || return 1
  if git -C "$dir" remote get-url origin >/dev/null 2>&1; then
    ref="refs/remotes/origin/$name"
  else
    ref="refs/heads/$name"
  fi
  git -C "$dir" rev-parse --quiet --verify "$ref^{commit}" >/dev/null 2>&1 || return 1
  printf '%s\n' "$ref"
}

# One "<short sha> <subject>" line per commit whose change the merged PR head was
# not proven to carry. The refusal prints it so the next step names the work.
TEARDOWN_UNPROVEN_COMMITS=

# A pipeline rebase leaves the copy on pre-rebase commits that the PR head
# replays as new commits, and the copy's commits may sit on a remote the
# pipeline pushed to, so they are not unpushed. Every commit of the copy that
# neither the PR head nor the default branch contains must be proven present:
# a non-merge commit by a stable patch id found among the PR head's own commits,
# and a merge commit only when its tree is exactly what git produces by merging
# its two parents, because such a merge contributes nothing of its own. A commit
# with no proof, a merge with a hand-written change, a conflicted merge, or an
# octopus merge leaves the copy unproven. A copy whose commits were rewritten
# beyond their patch, as a conflict resolution during the rebase does, stays
# unproven on purpose: only the captain's own words discard it.
rebased_commits_are_in_pr_head() {
  local pr_head=$1 current default_ref base pr_commits pr_patch_ids candidates commit parents
  local patch_id tree merged proven unproven=
  local dir=${TEARDOWN_LANDED_DIR:-$WT} ref=${TEARDOWN_LANDED_REF:-HEAD}
  local -a fields
  TEARDOWN_UNPROVEN_COMMITS=
  current=$(git -C "$dir" rev-parse --verify "$ref" 2>/dev/null) || return 1
  default_ref=$(landed_default_ref) || default_ref=
  if [ -n "$default_ref" ]; then
    pr_commits=$(git -C "$dir" rev-list --no-merges "$pr_head" --not "$default_ref" -- 2>/dev/null) || return 1
  else
    base=$(git -C "$dir" merge-base "$current" "$pr_head" 2>/dev/null) || return 1
    pr_commits=$(git -C "$dir" rev-list --no-merges "$base..$pr_head" -- 2>/dev/null) || return 1
  fi
  pr_patch_ids=$(
    printf '%s\n' "$pr_commits" \
      | while IFS= read -r commit; do
          [ -n "$commit" ] || continue
          patch_id_for_commit "$commit"
        done \
      | sed '/^$/d' \
      | sort -u
  ) || return 1
  candidates=$(git -C "$dir" rev-list "$current" --not "$pr_head" ${default_ref:+"$default_ref"} -- 2>/dev/null) || return 1
  [ -n "$candidates" ] || return 1
  while IFS= read -r commit; do
    [ -n "$commit" ] || continue
    parents=$(git -C "$dir" rev-list --parents -n 1 "$commit" 2>/dev/null) || return 1
    read -r -a fields <<EOF
$parents
EOF
    proven=0
    case ${#fields[@]} in
      1|2)
        patch_id=$(patch_id_for_commit "$commit")
        if [ -n "$patch_id" ] && grep -qxF "$patch_id" <<<"$pr_patch_ids"; then
          proven=1
        fi
        ;;
      3)
        tree=$(git -C "$dir" rev-parse --verify "$commit^{tree}" 2>/dev/null) || tree=
        if merged=$(git -C "$dir" merge-tree --write-tree "${fields[1]}" "${fields[2]}" 2>/dev/null); then
          merged=$(printf '%s\n' "$merged" | head -1)
          if [ -n "$tree" ] && [ "$merged" = "$tree" ]; then
            proven=1
          fi
        fi
        ;;
    esac
    [ "$proven" = 1 ] || unproven="$unproven$(git -C "$dir" log -1 --format='%h %s' "$commit" 2>/dev/null)"$'\n'
  done <<EOF
$candidates
EOF
  TEARDOWN_UNPROVEN_COMMITS=${unproven%$'\n'}
  [ -z "$unproven" ]
}

# Why the pipeline-input proof below did not hold, one line per reason, so a
# refusal names the missing or mismatched record rather than guessing.
TEARDOWN_PIPELINE_INPUT_REASON=

# The pipeline's own review and document steps rewrite and add commits on the
# branch it pushes, so a copy that was the pipeline's INPUT is neither an
# ancestor of the merged PR head nor made of patches the PR head replays
# unchanged. Such a copy is proven landed from the no-mistakes run record, never
# from commit content: a recorded run for the merged PR pushed exactly the merged
# PR head, that run started from a recorded input head (submitted_head_sha), and
# this copy's HEAD is exactly that input head. The copy is then the input of the
# run whose pushed head merged. A copy at any other commit refuses, as does a run
# that pushed some other head; each missing record is named. Commit subjects and
# times never count.
pipeline_input_is_local_head() {  # <merged pr head> <merged pr url>
  TEARDOWN_PIPELINE_INPUT_REASON="no-mistakes pipeline mode is retired"
  return 1
}

# Is the worktree's PR merged for local work contained in that PR? Resolves the
# PR from the recorded pr= URL first, then from the branch name, and asks the
# forge for both the PR state and head: a recorded Forgejo URL is read through
# tea (fm_pr_forgejo_read_record), and everything else through GitHub. Returns
# non-zero when the PR is not merged, the current work is not contained in the
# PR head, no PR is found, or any forge read error occurs - the caller then
# falls back to the content check.
pr_is_merged() {
  local branch=$1 target view state remainder head resolved_url current landed=0
  local dir=${TEARDOWN_LANDED_DIR:-$WT} ref=${TEARDOWN_LANDED_REF:-HEAD}
  [ -d "$dir" ] || return 1
  if [ -n "$PR_URL" ]; then
    target=$PR_URL
  else
    target=$(pr_number_from_branch "$branch") || return 1
  fi
  [ -n "$target" ] || return 1
  if fm_pr_url_parse "$target" && [ "$FM_PR_PROVIDER" = forgejo ]; then
    fm_pr_forgejo_read_record "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" || {
      TEARDOWN_LANDED_UNASKED="the forge record of $target could not be read"
      return 1
    }
    [ "$FM_PR_RECORD_MERGED" = true ] || return 1
    head=$FM_PR_RECORD_HEAD
    fm_pr_head_valid "$head" || return 1
    resolved_url=$FM_PR_URL
  else
    view=$(cd "$dir" && gh pr view "$target" --json state,headRefOid,url -q '.state + "\t" + .headRefOid + "\t" + .url' 2>/dev/null) || {
      TEARDOWN_LANDED_UNASKED="gh pr view $target failed (exit $?)"
      return 1
    }
    state=${view%%$'\t'*}
    remainder=${view#*$'\t'}
    [ "$state" != "$view" ] || return 1
    head=${remainder%%$'\t'*}
    resolved_url=${remainder#*$'\t'}
    [ "$head" != "$remainder" ] || return 1
    case "$state" in
      MERGED|merged) ;;
      *) return 1 ;;
    esac
  fi
  [ -n "$head" ] || return 1
  ensure_commit_object "$target" "$head" || {
    TEARDOWN_LANDED_UNASKED="the merged head of $target could not be fetched"
    return 1
  }
  current=$(git -C "$dir" rev-parse --verify "$ref" 2>/dev/null) || return 1
  if git -C "$dir" merge-base --is-ancestor "$current" "$head" 2>/dev/null; then
    landed=1
  elif unpushed_patches_are_in_pr_head "$head"; then
    landed=1
  elif rebased_commits_are_in_pr_head "$head"; then
    landed=1
  elif pipeline_input_is_local_head "$head" "$resolved_url"; then
    landed=1
  fi
  [ "$landed" = 1 ] || return 1
  if [ -z "$PR_URL" ]; then
    [ -n "$resolved_url" ] || return 1
    PR_URL=$resolved_url
  fi
  return 0
}


# A successful landing proof binds to a directory and immutable commit, not
# to a branch name. Reuse it during the final return's dirty/HEAD recheck, so
# forge and fetch calls run outside project custody. A changed HEAD there
# refuses for a fresh proof on retry rather than doing network work under it.
TEARDOWN_LANDED_DIRS=()
TEARDOWN_LANDED_HEADS=()
# Why a failed proof could not ask the question (forge, fetch, HEAD or content
# comparison), empty when it answered "not landed". A reader that types
# refusals must not count an unasked proof as a policy refusal.
TEARDOWN_LANDED_UNASKED=
TEARDOWN_BUNDLE_PROOF=
# Any accepted bundle admits this cleanup, including foreign copies whose empty
# branch name must not change the task's own completion bookkeeping above.
TEARDOWN_BUNDLE_SWEEP_PROOF=
work_is_landed_bundle() {  # <branch> <dir> <head> [hint]
  teardown_bundle_preserved "$2" "$3" "${4:-}" || return 1
  TEARDOWN_BUNDLE_SWEEP_PROOF=$TEARDOWN_BUNDLE_ACCEPTED
  [ -z "$1" ] || TEARDOWN_BUNDLE_PROOF=$TEARDOWN_BUNDLE_ACCEPTED
}
# 1 when the run-record read the pipeline-input proof needed went silent. A copy
# no other proof could place is then neither landed nor unlanded but unknown, and
# work_is_landed exits for a retry instead of letting any caller refuse it.
TEARDOWN_NM_RECORD_SILENT=0
work_is_landed() {
  local branch=$1 dir=${TEARDOWN_LANDED_DIR:-$WT} ref=${TEARDOWN_LANDED_REF:-HEAD} head i
  TEARDOWN_LANDED_UNASKED=
  head=$(git -C "$dir" rev-parse --verify "$ref^{commit}" 2>/dev/null) || {
    TEARDOWN_LANDED_UNASKED="HEAD of $dir cannot be resolved"
    return 1
  }
  TEARDOWN_UNPROVEN_COMMITS=
  TEARDOWN_PIPELINE_INPUT_REASON=
  for i in "${!TEARDOWN_LANDED_DIRS[@]}"; do
    if [ "${TEARDOWN_LANDED_DIRS[$i]}" = "$dir" ] && [ "${TEARDOWN_LANDED_HEADS[$i]}" = "$head" ]; then
      return 0
    fi
  done
  if [ "$TREEHOUSE_PROJECT_LOCK_HELD" = 1 ] && [ "$TEARDOWN_SLOT_CUSTODY" != project ]; then
    # Bundle proofs are local, so re-read them even under final project custody.
    if work_is_landed_bundle "$branch" "$dir" "$head"; then
      teardown_restage_backlog_close
      return 0
    fi
    echo "REFUSED: $dir changed to HEAD $head after its landing proof; retain the lease and task record and retry for a fresh proof" >&2
    TEARDOWN_LANDED_UNASKED="HEAD changed to ${head:0:12} after its landing proof; retry for a fresh proof"
    return 1
  fi
  local TEARDOWN_LANDED_DIR=$dir TEARDOWN_LANDED_REF=$head
  TEARDOWN_NM_RECORD_SILENT=0
  if work_is_landed_proof "$branch"; then
    TEARDOWN_LANDED_DIRS+=("$dir")
    TEARDOWN_LANDED_HEADS+=("$head")
    return 0
  fi
  if [ "$TEARDOWN_NM_RECORD_SILENT" = 1 ]; then
    echo "unknown: the no-mistakes run record did not answer; retry teardown" >&2
    # The release pass for skipped copies must never end the teardown: it asks for a return, and reads
    # TEARDOWN_NM_RECORD_SILENT=1 afterwards to tell this unknown from a proof that came back unlanded.
    [ "${TEARDOWN_LANDED_RETURN_BUSY:-0}" != 1 ] || return 1
    exit "$FM_PROJECT_LOCK_BUSY_EXIT"
  fi
  work_is_landed_bundle "$branch" "$dir" "$head" hint
}

# A pushed branch proves recoverability, not delivery: require the landing
# proofs documented in this script's header even when every commit is pushed.
work_is_landed_proof() {
  local branch=$1
  local dir=${TEARDOWN_LANDED_DIR:-$WT} ref=${TEARDOWN_LANDED_REF:-HEAD}
  # Each call reports on its own directory and ref, never on an earlier call's.
  TEARDOWN_UNPROVEN_COMMITS=
  TEARDOWN_PIPELINE_INPUT_REASON=
  if [ "$MODE" = local-only ]; then
    local name
    name=$(fm_task_copy_default_branch "$PROJ") || name=
    if [ -n "$name" ] && git -C "$dir" merge-base --is-ancestor "$ref" "refs/heads/$name" 2>/dev/null; then
      return 0
    fi
  fi
  pr_is_merged "$branch" && return 0
  fm_task_copy_content_in_default "$dir" "$PROJ" "${BASE_BRANCH:-}" "$ref" && return 0
  [ -z "$FM_TASK_COPY_UNASKED" ] || TEARDOWN_LANDED_UNASKED=${TEARDOWN_LANDED_UNASKED:-$FM_TASK_COPY_UNASKED}
  return 1
}

# Vernant owns slot declarations and their removal. Only a ship's recorded
# MERGED PR and recorded branch retire the slot's record; every other task
# keeps it, as before. The forge proof is built before project custody, and
# both runtime routes retire with it before detaching/deleting the slot branch,
# after the route's own landed work proof and never on a discard proof.
# bin/fm-slot-manifest-retire.py's header owns report-only recovery of earlier
# stale declarations.
TEARDOWN_SLOT_PROOF=
teardown_slot_manifest_helper() {  # <slot> <phase arguments...>
  local slot=$1 branch keep=
  shift
  [ "$FORCE" != "--force" ] || return 0
  if [ ! -f "$PROJ/scripts/git-stability/provision_existing_slot.py" ] \
     && [ ! -f "$slot/scripts/git-stability/provision_existing_slot.py" ] \
     && [ ! -f "$PROJ/scripts/git-stability/retire_slot_manifest.py" ] \
     && [ ! -f "$slot/scripts/git-stability/retire_slot_manifest.py" ]; then
    return 0
  fi
  branch=$(fm_meta_get "$META" branch)
  if [ "$KIND" != ship ]; then
    keep="$KIND task records no merged PR"
  elif [ "$MODE" = local-only ]; then
    keep="local-only ship records no merged PR"
  elif [ -z "$branch" ]; then
    keep="task records no branch"
  fi
  python3 "$SCRIPT_DIR/fm-slot-manifest-retire.py" --project "$PROJ" \
    --firstmate-state "$STATE" --slot "$slot" --owner-id "$ID" \
    --owner-branch "$branch" --state-dir "${CODEX_HOOK_STATE_DIR:-/tmp/vernant-codex-hooks-$(id -u)}" \
    ${keep:+--keep "$keep"} "$@"
}
teardown_prove_slot_manifest() {  # <slot>
  [ "$TREEHOUSE_PROJECT_LOCK_HELD" != 1 ] || return 0
  TEARDOWN_SLOT_PROOF=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-slot-proof.XXXXXX") || {
    TEARDOWN_SLOT_PROOF=
    return 0
  }
  teardown_slot_manifest_helper "$1" --prove-to "$TEARDOWN_SLOT_PROOF" || true
}
teardown_retire_slot_manifest() {  # <slot>
  teardown_slot_manifest_helper "$1" --apply --proof-file "${TEARDOWN_SLOT_PROOF:-/dev/null}"
}

# Archive cleanup needs its own stricter proof, not the pipeline-input exception:
# the forge's merged PR head must match its merge commit on every path either
# side changed. Keep filenames NUL-delimited and literal, including deletions.
TEARDOWN_ARCHIVE_PR_HEAD=
task_archive_pr_matches_merge() {
  local target=$1 view state head merge parent base paths_file path
  local TEARDOWN_LANDED_DIR=$PROJ
  local -a paths=()
  TEARDOWN_ARCHIVE_PR_HEAD=
  view=$(cd "$PROJ" && gh pr view "$target" --json state,headRefOid,mergeCommit \
    -q '[.state, .headRefOid, (.mergeCommit.oid // "")] | join("\t")' 2>/dev/null) || return 1
  IFS=$'\t' read -r state head merge <<< "$view"
  [ "$state" = MERGED ] || return 1
  fm_pr_head_valid "$head" && fm_pr_head_valid "$merge" || return 1
  ensure_commit_object "$target" "$head" || return 1
  if ! git -C "$PROJ" cat-file -e "$merge^{commit}" 2>/dev/null; then
    git -C "$PROJ" fetch --quiet --no-tags origin "$merge" >/dev/null 2>&1 || return 1
    git -C "$PROJ" cat-file -e "$merge^{commit}" 2>/dev/null || return 1
  fi
  parent=$(git -C "$PROJ" rev-parse --verify "$merge^" 2>/dev/null) || return 1
  base=$(git -C "$PROJ" merge-base "$head" "$parent" 2>/dev/null) || return 1
  paths_file=$(mktemp "$STATE/.$ID.archive-paths.XXXXXX") || return 1
  if ! git -C "$PROJ" diff --no-ext-diff --no-renames --name-only -z "$base" "$head" -- > "$paths_file" \
     || ! git -C "$PROJ" diff --no-ext-diff --no-renames --name-only -z "$parent" "$merge" -- >> "$paths_file"; then
    rm -f -- "$paths_file"
    return 1
  fi
  while IFS= read -r -d '' path; do paths+=("$path"); done < "$paths_file"
  rm -f -- "$paths_file"
  # An empty path set compares the whole tree instead of proving nothing.
  git -C "$PROJ" --literal-pathspecs diff --no-ext-diff --no-textconv --quiet "$head" "$merge" -- \
    "${paths[@]+"${paths[@]}"}" || return 1
  TEARDOWN_ARCHIVE_PR_HEAD=$head
}

reap_task_archive_branches() {
  local refs ref sha symref branch target head cherry merges checked_out common reason
  local hex8='[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]'
  [ "$KIND" = ship ] && teardown_owns_worktree || return 0
  refs=$(git -C "$PROJ" for-each-ref --format='%(refname) %(objectname) %(symref)' \
    "refs/heads/archive/$ID-submitted-$hex8" "refs/heads/archive/$ID-pipeline-$hex8") || {
    echo "warning: could not enumerate task $ID's archive branches; keeping them" >&2
    return 0
  }
  [ -n "$refs" ] || return 0
  reason=
  head=
  if [ "$FORCE" = --force ]; then
    reason="forced discard is not landing proof"
  else
    target=$PR_URL
    [ -n "$target" ] || target=$(pr_number_from_branch "$(teardown_record_branch)") || target=
    if [ -n "$target" ] && task_archive_pr_matches_merge "$target"; then
      head=$TEARDOWN_ARCHIVE_PR_HEAD
    else
      reason="merged PR head and matching merge content could not be proven"
    fi
  fi
  checked_out=$(git -C "$PROJ" worktree list --porcelain 2>/dev/null) \
    || reason="checked-out branch inventory could not be read"
  common=$(git -C "$PROJ" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
    || reason="shared Git directory could not be located"
  while read -r ref sha symref; do
    [ -n "$ref" ] || continue
    branch=${ref#refs/heads/}
    if [ -n "$reason" ]; then
      echo "notice: keeping $branch ($reason)" >&2
      continue
    fi
    if [ -n "$symref" ] || [ -L "$common/$ref" ]; then
      echo "notice: keeping $branch (archive is a link to another ref)" >&2
      continue
    fi
    if grep -qxF "branch $ref" <<<"$checked_out"; then
      echo "notice: keeping $branch (checked out in a local copy)" >&2
      continue
    fi
    if ! git -C "$PROJ" merge-base --is-ancestor "$sha" "$head" 2>/dev/null; then
      # git cherry omits merge commits, so it alone cannot prove a merge's edits.
      # Non-ancestor merges stay archived rather than being silently discarded.
      if ! merges=$(git -C "$PROJ" rev-list --merges "$sha" --not "$head" -- 2>/dev/null) \
         || [ -n "$merges" ] \
         || ! cherry=$(git -C "$PROJ" cherry "$head" "$sha" 2>/dev/null); then
        echo "notice: keeping $branch (archive history is not proven carried by the merged PR head)" >&2
        continue
      fi
      case "$cherry" in
        +*|*$'\n+'*)
          echo "notice: keeping $branch (archive patches are not all carried by the merged PR head)" >&2
          continue ;;
      esac
    fi
    # The expected old value prevents a concurrently moved archive from being
    # deleted on proof about its previous head. Never detach another copy.
    if git -C "$PROJ" update-ref --no-deref -d "$ref" "$sha" 2>/dev/null; then
      echo "teardown: reaped $branch (carried by the merged PR lineage)" >&2
    else
      echo "notice: keeping $branch (archive deletion could not be completed at its proven head)" >&2
    fi
  done <<EOF
$refs
EOF
}

# The one cleanup commit rule (landing or recorded bundle), applied to <ref>
# in <dir>: the task copy's own HEAD,
# the enclosing slot's HEAD, or a removed copy's branch ref read from the
# project. <branch> names the PR lookup, as for work_is_landed.
teardown_landed() {  # <dir> <ref> <branch>
  local TEARDOWN_LANDED_DIR=$1 TEARDOWN_LANDED_REF=$2
  work_is_landed "$3"
}

# Copies this task's spawn skipped and left leased in place (bin/fm-spawn.sh spawn_skip_copy writes one
# $DATA/<id>/skipped-copies.tsv row per copy: path, reason, lease holder firstmate-skipped:<id>, epoch and, on rows written
# since it was added, the spawn's acquisition endpoint; a copy passed over because another holder's lease was already there
# has that holder instead and is never returned here). A copy kept because a process runs in it names that endpoint, which
# the spawn may have left open on it.
# This home owns each lease. It is released in one of three places, and never by --force: this teardown, the end of the
# spawn that made it, or bin/fm-release-skipped-copies.sh for what an earlier spawn left behind. The spawn end and
# bin/fm-release-skipped-copies.sh consider only copies skipped for this task's own target (not_fast_forward, head_not_target)
# and release a copy only when every proof of bin/fm-skipped-copy-lib.sh holds at that moment: a clean tree, no process
# running in the copy and no file open in it, the exact holder firstmate-skipped:<id>, a HEAD that is an ancestor of
# origin/<the branch a return resets it to>, and a guarded conditional return (docs/configuration.md "Pool copies a spawn
# skipped" states the rule).
# A copy still recorded here is released by this teardown only when it passes the same landed-work test as any other copy:
# a clean worktree root whose HEAD is landed (teardown_landed, with no recorded bundle accepting it; an anchor alone never
# releases), with no process running in it, no ignored file where the branch a return resets it to tracks a path
# (fm_slot_return_collisions, the proof's own comparison), and its lease still held by this task's skipped-copy holder.
# The return is the conditional one the holder gates, never forced.
# Any other outcome leaves the lease where it is and prints the exact command for a later release. A row
# whose copy is gone, or whose lease the pool now shows another holder has taken, is dropped; a row whose own holder
# column names another holder is kept untouched. This never changes the exit status.
# One skipped-copies.tsv row as read: four columns, or five when the row named the spawn's acquisition endpoint.
teardown_skipped_row() { # <copy> <reason> <holder> <epoch> <endpoint>
  if [ -n "$5" ]; then printf '%s\t%s\t%s\t%s\t%s\n' "$@"; else printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"; fi
}
# teardown_acquisition_pane_note <pane>: the one text a skipped-copy notice gives about the spawn's acquisition pane
# <pane>, the endpoint recorded in that row. Teardown does not check that window, so the note makes no claim about its
# state: the same words for every row, world and backend.
teardown_acquisition_pane_note() {  # <pane>
  printf 'acquisition pane %s of the spawn stood in it; teardown does not check that window, so it may still be live' "$1"
}

teardown_skipped_copies() {
  local record="$DATA/$ID/skipped-copies.tsv" copy reason holder when pane canonical row lease_holder procs dirt ignored_files hidden_work ok reset_branch
  local keep="$record.keep.${BASHPID:-$$}" changed=0
  [ -f "$record" ] && [ ! -L "$record" ] || return 0
  : > "$keep" || return 0
  if ! fm_task_copy_current_pool_listing "$PROJ"; then
    echo "warning: treehouse status cannot be read from $PROJ, so the copies this task's spawn skipped and left leased (listed in $record) stay leased; release one with: (cd '$PROJ' && treehouse return '<copy>' --if-lease-holder 'firstmate-skipped:$ID' </dev/null) once it is landed or unwanted" >&2
    rm -f "$keep"
    return 0
  fi
  # Unknown is never "none" (Main 1823 D-C). One row that cannot be read means the holder of any copy is unknown, so every
  # record stays; a row that does not say who holds the lease, or whose processes field is not a list, keeps its copy.
  if ! fm_slot_pool_rows_valid "$FM_TASK_COPY_CURRENT_POOL_JSON"; then
    echo "warning: the pool listing from $PROJ has a row that cannot be read, so every copy this task's spawn skipped (listed in $record) stays leased; release one with: (cd '$PROJ' && treehouse return '<copy>' --if-lease-holder 'firstmate-skipped:$ID' </dev/null) once it is landed or unwanted" >&2
    rm -f "$keep"
    return 0
  fi
  while IFS=$'\t' read -r copy reason holder when pane || [ -n "$copy" ]; do
    [ -n "$copy" ] || continue
    if [ "$holder" != "firstmate-skipped:$ID" ] && [ "$holder" != "$ID" ]; then
      # Only the exact holder this task's spawn leased under is this task's to return. A row naming anyone else (a copy the
      # spawn passed over because another holder's lease was already there) is never returned, whatever the pool says.
      echo "notice: the record row for $copy names holder '$holder', not this task's firstmate-skipped:$ID or $ID; that lease is not this task's, so nothing is returned and the row is left as it is${pane:+ ($(teardown_acquisition_pane_note "$pane"))}" >&2
      teardown_skipped_row "$copy" "$reason" "$holder" "$when" "$pane" >> "$keep"
      continue
    fi
    canonical=$(fm_task_copy_canonical_dir "$copy") || canonical=
    if [ -z "$canonical" ]; then
      # A path that cannot be resolved proves nothing about the lease. The copy stays leased and its record stays (rule Q).
      echo "warning: leaving $copy leased to $holder: its recorded path cannot be resolved, so nothing proves it is released (skipped for: $reason)" >&2
      teardown_skipped_row "$copy" "$reason" "$holder" "$when" "$pane" >> "$keep"
      continue
    fi
    row=$(jq -r --arg p "$canonical" '[.[] | select(.path == $p)] as $m
      | if ($m | length) == 0 then empty
        elif ($m | length) > 1 then ["", "?", "0"]
        else $m[0] | [(if (.lease_holder | type) == "string" then .lease_holder else "" end),
          (if (.processes | type) == "array" then (.processes | length | tostring) else "?" end),
          (if (.lease_holder | type) == "string" then "1" else "0" end)] end | @tsv' <<<"$FM_TASK_COPY_CURRENT_POOL_JSON" 2>/dev/null | sed -n 1p)
    if [ -z "$row" ]; then
      echo "notice: skipped copy $copy is no longer a leased slot of this pool; its record is dropped" >&2
      changed=1
      continue
    fi
    lease_holder=${row%%$'\t'*}
    procs=${row#*$'\t'}
    holder_known=${procs#*$'\t'}
    procs=${procs%%$'\t'*}
    if [ "$holder_known" != 1 ]; then
      echo "warning: leaving $copy leased to $holder: its pool row does not say who holds the lease, or the pool lists it more than once (skipped for: $reason)" >&2
      teardown_skipped_row "$copy" "$reason" "$holder" "$when" "$pane" >> "$keep"
      continue
    fi
    if [ "$lease_holder" != "$holder" ]; then
      echo "notice: skipped copy $copy is now leased to '${lease_holder:-nobody}', not $holder; it is not this task's to release, and its record is dropped" >&2
      changed=1
      continue
    fi
    ok=0
    if [ "$procs" = '?' ]; then
      echo "warning: leaving $copy leased to $holder: its pool row has no list of the processes running in it, so nobody is not proved (skipped for: $reason)" >&2
    elif [ "${procs:-1}" != 0 ]; then
      echo "warning: leaving $copy leased to $holder: ${procs:-some} process(es) are running inside it${pane:+ ($(teardown_acquisition_pane_note "$pane"))} (skipped for: $reason)" >&2
    elif ! dirt=$(git -C "$canonical" status --porcelain --untracked-files=all --ignore-submodules=none 2>/dev/null) || [ -n "$dirt" ]; then
      echo "warning: leaving $copy leased to $holder: it is not clean, or its status cannot be read (skipped for: $reason)" >&2
    elif ! hidden_work=$(fm_slot_hidden_work "$canonical") || [ -n "$hidden_work" ]; then
      echo "warning: leaving $copy leased to $holder: a tracked edit is hidden by an index flag, or the flags cannot be read (skipped for: $reason)" >&2
    elif ! reset_branch=$(fm_slot_return_base_branch "$canonical") || [ -z "$reset_branch" ]; then
      echo "warning: leaving $copy leased to $holder: the branch a return resets it to cannot be read, so its ignored files cannot be compared with it (skipped for: $reason)" >&2
    elif ! ignored_files=$(fm_slot_return_collisions "$canonical" "$reset_branch") || [ -n "$ignored_files" ]; then
      echo "warning: leaving $copy leased to $holder: ignored files sit where the branch a return resets it to tracks a path${ignored_files:+ ($ignored_files)}, or they cannot be compared with it (skipped for: $reason)" >&2
    else
      # Only the landed-work test releases a copy. An anchor makes a commit recoverable; it does not make it landed.
      # The proof runs in this shell, so its proof cache and its pending backlog restage are kept. work_is_landed returns
      # instead of ending the teardown when the no-mistakes run record does not answer (TEARDOWN_LANDED_RETURN_BUSY), so this
      # pass never changes the exit status; that unknown keeps the lease and is never read as landed.
      TEARDOWN_BUNDLE_ACCEPTED=
      TEARDOWN_NM_RECORD_SILENT=0
      TEARDOWN_LANDED_RETURN_BUSY=1
      if teardown_landed "$canonical" HEAD "" && [ -z "$TEARDOWN_BUNDLE_ACCEPTED" ]; then
        ok=1
      elif [ "$TEARDOWN_NM_RECORD_SILENT" = 1 ]; then
        echo "warning: leaving $copy leased to $holder: the no-mistakes run record did not answer, so its HEAD is not proved landed; retry teardown to release it (skipped for: $reason)" >&2
      else
        echo "warning: leaving $copy leased to $holder: its HEAD is not proved landed (skipped for: $reason)" >&2
      fi
      TEARDOWN_LANDED_RETURN_BUSY=0
    fi
    if [ "$ok" = 1 ] && (cd "$PROJ" && "$(fm_treehouse_bin)" return "$canonical" --if-lease-holder "$holder" </dev/null) >/dev/null 2>&1; then
      echo "teardown: released the lease on skipped copy $canonical (clean and landed)" >&2
      changed=1
      continue
    fi
    [ "$ok" = 0 ] || echo "warning: could not release the lease on skipped copy $canonical" >&2
    echo "  release it by hand once it is landed or unwanted: (cd '$PROJ' && treehouse return '$canonical' --if-lease-holder '$holder' </dev/null)" >&2
    teardown_skipped_row "$copy" "$reason" "$holder" "$when" "$pane" >> "$keep"
  done < "$record"
  if [ "$changed" = 1 ]; then
    if [ -s "$keep" ]; then mv -f "$keep" "$record" 2>/dev/null || rm -f "$keep"; else rm -f "$keep" "$record"; fi
  else
    rm -f "$keep"
  fi
  return 0
}

TEARDOWN_DROPPING=0
teardown_is_dropping() {
  local report="$DATA/$ID/report.md"
  [ -n "$DROP_FILE" ] && [ "$KIND" != secondmate ] || return 1
  if [ "$KIND" = scout ]; then
    [ -f "$report" ] && [ ! -L "$report" ] && [ -s "$report" ] && return 1
    return 0
  fi
  return 0
}

# The completion links this teardown already holds locally. A scout's
# deliverable is its report, a ship whose commits only a recorded bundle holds
# names that bundle and says it is not landed, a local-only ship lands on local
# main, and every other ship carries the PR recorded on its own record.
BACKLOG_DONE_ARGS=()
TEARDOWN_RECORDED_PR_ONLY=0

backlog_done_args() {
  local data_relative
  BACKLOG_DONE_ARGS=()
  if [ "$TEARDOWN_DROPPING" = 1 ]; then
    BACKLOG_DONE_ARGS=(--note dropped)
    return 0
  fi
  case "$KIND" in
    scout)
      data_relative=$(fm_backlog_data_relative "$DATA") || return 1
      BACKLOG_DONE_ARGS=(--report "$data_relative/$ID/report.md")
      ;;
    *)
      if [ -n "$TEARDOWN_BUNDLE_PROOF" ]; then
        BACKLOG_DONE_ARGS=(--note "preserved in bundle $TEARDOWN_BUNDLE_PROOF, not landed")
      elif [ "$MODE" = local-only ] && [ "$TEARDOWN_RECORDED_PR_ONLY" = 0 ]; then
        BACKLOG_DONE_ARGS=(--note "local main")
      elif [ -n "$PR_URL" ]; then
        BACKLOG_DONE_ARGS=(--pr "$PR_URL")
      fi
      ;;
  esac
}

# Closing the backlog item is this script's own last act on the record, not a
# printed instruction for a later turn (bin/fm-backlog-transition-lib.sh owns the
# invariant). This prints what already happened, so the follow-up wording stays
# only where a human still owes the edit.
backlog_refresh_reminder() {
  local backlog_display root backend=markdown
  [ "$KIND" = secondmate ] && return 0
  [ "$CLEANUP_RECOVERY" = orca ] && return 0
  if root=$(fm_backlog_root "$DATA"); then
    backend=$(fm_tasks_axi_backend "$root") || return 2
  fi
  if [ "$backend" != markdown ]; then
    backlog_display="this home's configured tasks-axi backend (data directory $DATA)"
  elif backlog_display=$(fm_backlog_file "$DATA"); then
    :
  else
    backlog_display="${DATA%/}/backlog.md"
  fi
  if [ "$BACKLOG_CLOSED" = 1 ] && [ "$BACKLOG_TRANSITION" = retain ]; then
    printf '%s\n' "Backlog: $ID stays open in $backlog_display, still held for the captain with its deliverable recorded. Relay the question and close it only with bin/fm-captain-hold.sh answer."
  elif [ "$BACKLOG_CLOSED" = 1 ]; then
    printf '%s\n' "Backlog: $ID is closed in $backlog_display. Run bin/fm-tasks-axi.sh ready for dependency-cleared candidates, check date gates, and dispatch only work whose blockers are gone and date is due."
  else
    printf '%s\n' "Backlog: $ID just finished ($BACKLOG_SKIP_REASON). Update $backlog_display - move $ID to Done, keep Done to the 10 most recent, then re-scan Queued and dispatch only work whose blockers are gone and date is due."
  fi
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
    "$ancestor"/*) return 0 ;;
  esac
  return 1
}

removal_target_abs_path() {
  local target=$1
  if [ -d "$target" ]; then
    cd "$target" && pwd -P
  else
    cd "$(dirname "$target")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$target")"
  fi
}

worktree_registered_for_project() {
  local project=$1 target=$2 abs_target listed line listed_abs
  [ -n "$project" ] || return 1
  [ -d "$project" ] || return 1
  git -C "$project" rev-parse --git-dir >/dev/null 2>&1 || return 1
  abs_target=$(removal_target_abs_path "$target")
  listed=$(git -C "$project" -c core.quotePath=false worktree list --porcelain 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in
      worktree\ *)
        listed_abs=$(removal_target_abs_path "${line#worktree }" 2>/dev/null || true)
        [ "$listed_abs" = "$abs_target" ] && return 0
        ;;
    esac
  done <<EOF
$listed
EOF
  return 1
}

retry_wait_secs_is_valid() {
  [[ "$1" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]]
}

STALE_WORKTREE_LOCK_AGE_SECS=${FM_STALE_WORKTREE_LOCK_AGE_SECS:-30}
# Bounded patience window for transient index.lock after killing a crew process.
# New knobs are preferred; FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS remains an alias
# for the per-attempt wait so existing tests and operators keep working.
TREEHOUSE_RETURN_LOCK_RETRIES=${FM_TREEHOUSE_RETURN_LOCK_RETRIES:-3}
TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=${FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS:-${FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS:-1}}
if ! retry_wait_secs_is_valid "$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS"; then
  echo "teardown: invalid treehouse return lock retry wait '$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS'; using 1s" >&2
  TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=1
fi
# Compatibility alias used by the safety-check wait path and older call sites.
STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS
TEARDOWN_TREEHOUSE_LOCK_REFUSED=2
TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED=3
TEARDOWN_PROCEVENT_RESTORE_FAILED=4
TEARDOWN_TREEHOUSE_CUSTODY_REFUSED=5

# True when treehouse/git stderr shows the transient index.lock "File exists" race.
# Other return failures must not enter the retry path.
treehouse_return_is_index_lock_error() {
  local text=$1
  grep -Eq "Unable to create ['\"].*index\\.lock['\"]: File exists" <<<"$text"
}

# Absolute path to the git index lock for a worktree/repo dir, or empty when it
# cannot be resolved (dir missing or not a git worktree at all).
worktree_git_lock_path() {
  local dir=$1 lock abs_dir
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  lock=$(git -C "$dir" rev-parse --git-path index.lock 2>/dev/null) || return 1
  [ -n "$lock" ] || return 1
  case "$lock" in
    /*) printf '%s\n' "$lock" ;;
    *)
      abs_dir=$(fm_task_copy_canonical_dir "$dir") || return 1
      printf '%s/%s\n' "$abs_dir" "$lock"
      ;;
  esac
}

# The lock-staleness proof (lsof holder check, mtime age, fail-safe defaults)
# is owned by bin/fm-lock-lib.sh's fm_lock_is_provably_stale, sourced above.
# Teardown passes the worktree dir as the companion directory and its own
# STALE_WORKTREE_LOCK_AGE_SECS threshold.

worktree_safety_blocked_by_lock() {
  local reason=$1 lock
  lock=$(worktree_git_lock_path "$WT") || lock=""
  [ -n "$lock" ] && [ -e "$lock" ] || return 1
  echo "teardown: cannot inspect worktree $WT for $reason while git lock $lock is present; checking whether the lock is stale" >&2
  return 0
}

cleanup_stale_lock_for_safety_check() {
  local dir=$1 lock
  lock=$(worktree_git_lock_path "$dir") || lock=""
  [ -n "$lock" ] && [ -e "$lock" ] || return 0

  echo "teardown: worktree safety check blocked by git lock $lock; waiting ${STALE_WORKTREE_LOCK_RETRY_WAIT_SECS}s and retrying (owning process may be exiting)" >&2
  sleep "$STALE_WORKTREE_LOCK_RETRY_WAIT_SECS"

  if [ ! -e "$lock" ]; then
    echo "teardown: worktree safety check lock cleared on its own; retrying safety checks" >&2
    return 0
  fi

  if fm_lock_is_provably_stale "$lock" "$STALE_WORKTREE_LOCK_AGE_SECS" "$dir"; then
    rm -f "$lock"
    echo "teardown: removed provably-stale git lock $lock (age >= ${STALE_WORKTREE_LOCK_AGE_SECS}s, no live holder) and retrying worktree safety checks" >&2
    return 0
  fi

  echo "teardown: worktree safety check blocked by git lock $lock that is not provably stale (may belong to a live process); leaving it in place" >&2
  return "$TEARDOWN_TREEHOUSE_LOCK_REFUSED"
}

# Record scans cannot see a parked copy whose record still names only the slot
# root. Registered nested copies must be this task's individually proven copies
# before cleanup, and must all be removed before any provider return, even on
# --force. Read the slot's own ref store, including paths containing newlines.
require_registered_slot_copies() {  # <task> <slot> [<proven-copy>...]
  local task=$1 slot=$2 canonical_slot inventory field copy known allowed refused=0
  shift 2
  if ! canonical_slot=$(fm_task_copy_canonical_dir "$slot"); then
    echo "REFUSED: cannot canonicalize pool slot $slot; retain its records and lease and inspect the slot path before retrying." >&2
    return 1
  fi
  slot=$canonical_slot
  inventory=$(mktemp "${TMPDIR:-/tmp}/fm-teardown-worktrees.XXXXXX") || return 1
  if ! git -C "$slot" worktree list --porcelain -z > "$inventory" 2>/dev/null; then
    rm -f "$inventory"
    echo "REFUSED: cannot inspect registered copies in pool slot $slot; retain its records and lease and report the Git inspection failure." >&2
    return 1
  fi
  while IFS= read -r -d '' field; do
    case "$field" in 'worktree '*) copy=${field#worktree } ;; *) continue ;; esac
    copy=$(fm_task_copy_canonical_dir "$copy") || copy=${field#worktree }
    case "$copy" in "$slot"/*) ;; *) continue ;; esac
    known=0
    for allowed in "$@"; do
      [ "$copy" != "$allowed" ] || known=1
    done
    [ "$known" = 0 ] || continue
    refused=1
    known=0
    for allowed in ${TEARDOWN_REFUSED_COPIES[@]+"${TEARDOWN_REFUSED_COPIES[@]}"}; do
      [ "$copy" != "$allowed" ] || known=1
    done
    if [ "$known" = 1 ]; then
      echo "REFUSED: pool slot $slot contains registered copy $(fm_refuse_text "$copy") that is not one of task $task's proven copies; its record and lease must stay in place, even with --force." >&2
    else
      FM_FRICTION_REVISION_FILE="$SCRIPT_DIR/fm-teardown.sh" \
        teardown_refuse_copy registered-copy-proven "pool slot $slot contains registered copy $copy that is not one of task $task's proven copies; its record and lease must stay in place, even with --force." "$copy"
    fi
  done < "$inventory"
  rm -f "$inventory"
  if [ "$refused" = 1 ]; then
    echo "Keep each listed copy and its records. For each one, run the completing-command or answer the human-only-exit question printed with its REFUSED line above, or, where an error: line was printed instead, fix what that line names and re-run; --force does not waive these proofs. Each listed copy may hold unlanded work. If an active task record owns a listed copy's work, reassociate that task to it first with FM_HOME=/path/to/owning-home bin/fm-control.sh <owning-task> reassociate --worktree <copy> --note <why>. If no active record owns a listed copy, inspect it by hand with git -C <copy> status --untracked-files=all and git -C <copy> log --oneline HEAD --not --remotes, confirm nothing there is unlanded, then remove it by hand with git -C $slot worktree remove <copy> (a copy locked by Vernant's creation lock is released by running scripts/git-stability/closeout_pr.py --cleanup-worktree <copy> --execute-cleanup from $slot, never by forcing the removal). Re-run this teardown afterwards." >&2
    return 1
  fi
}

# `treehouse return --force` itself TERMs and KILLs every process whose cwd is in
# the copy, except its caller and the caller's ancestors. Immediately before each
# forced return, every such process must therefore pass the Fix 2 ownership
# proof, or teardown refuses with nothing returned or signalled. The installed
# treehouse's refusing return mode (--if-lease-holder/--if-lease-id/--if-head/
# --if-reset-ref) cannot serve here: it also refuses untracked files and an
# unlanded HEAD and never cleans, which forced cleanup needs. A holder arriving
# between this scan and treehouse's own scan is a disclosed residual.
# Succeeds when <pid> is a process-event runner of <home>: its claim is owned by
# that home, its .runner file is exactly one line of digits naming the claim's
# pid, and fm_procevent_runner_leader_proved (the acceptance the home's sweep
# itself requires before its first group signal: the recorded birth identity
# matches and the runner leads its process group) holds. A reused pid, a
# non-leader, a .runner naming another pid, or any member of the runner's group
# proves nothing. Both the forced-cleanup preflight and the check right before
# the home's return use this rule.
teardown_home_runner_member() {  # <home> <pid>
  local live
  live=$(
    set +e
    # shellcheck source=bin/fm-procevent-lib.sh
    . "$SCRIPT_DIR/fm-procevent-lib.sh" >/dev/null 2>&1 || exit 1
    for runner_file in "$1/state/procevent"/*.runner; do
      [ -f "$runner_file" ] && [ ! -L "$runner_file" ] || continue
      source_id=${runner_file##*/}
      source_id=${source_id%.runner}
      fm_procevent_claim_load_locked "$source_id" 2>/dev/null || continue
      fm_procevent_claim_owned_by_state "$1/state" "$1" 2>/dev/null || continue
      case "$FM_PROCEVENT_CLAIM_PID" in (''|*[!0123456789]*) continue ;; esac
      # The runner writes its pid with printf '%s\n' "$$", so the file counts only
      # when its bytes are exactly the claim's pid and that newline. The file must
      # be a non-empty regular file, and its bytes are compared, never read into
      # the shell: the expected line is piped into cmp, and both statuses of that
      # pipeline are read before the verdict. Only a producer that succeeded and a
      # cmp that found the bytes equal (exit 0) prove the record; a failed
      # producer, a difference (cmp 1) or a compare error (cmp 2) do not.
      [ -f "$runner_file" ] && [ -s "$runner_file" ] || continue
      printf '%s\n' "$FM_PROCEVENT_CLAIM_PID" | cmp -s -- "$runner_file" - 2>/dev/null
      runner_cmp_status=("${PIPESTATUS[@]}")
      [ "${runner_cmp_status[0]}" = 0 ] && [ "${runner_cmp_status[1]}" = 0 ] || continue
      fm_procevent_runner_leader_proved "$FM_PROCEVENT_CLAIM_PID" "$FM_PROCEVENT_CLAIM_IDENTITY" 2>/dev/null || continue
      printf '%s\n' "$FM_PROCEVENT_CLAIM_PID"
    done
  ) || return 1
  grep -Fxq -- "$2" <<<"$live"
}

teardown_return_holders_proven() {  # <dir> <label>
  local dir=$1 label=$2 holders pid path identity command ancestors="" p n=0
  [ -d "$dir" ] || return 0
  if ! command -v lsof >/dev/null 2>&1; then
    echo "REFUSED: lsof is unavailable, so the processes the forced return of $label $dir would end cannot be proved $ID's; nothing was returned." >&2
    return 1
  fi
  if ! holders=$(pids_with_cwd_under "$dir"); then
    echo "REFUSED: the processes in $label $dir cannot be listed, so the forced return could end one that is not $ID's; nothing was returned." >&2
    return 1
  fi
  [ -n "$holders" ] || return 0
  p=$$
  while [ -n "$p" ] && [ "$p" -gt 1 ] && [ "$n" -lt 64 ]; do
    ancestors="$ancestors $p "
    p=$(LC_ALL=C ps -o ppid= -p "$p" 2>/dev/null | tr -d '[:space:]') || break
    n=$((n + 1))
  done
  while IFS=$'\t' read -r pid path; do
    [ -n "$pid" ] || continue
    case "$ancestors" in *" $pid "*) continue ;; esac
    if ! identity=$(task_process_identity "$pid"); then
      if perl -MErrno=ESRCH -e 'exit((kill(0, $ARGV[0]) == 0 && $! == ESRCH) ? 0 : 1)' -- "$pid"; then
        continue
      fi
      identity="identity unavailable"
    elif task_pid_proved_own "$pid" "$identity" && task_process_identity_matches "$pid" "$identity"; then
      continue
    elif [ -n "${TEARDOWN_HOLDERS_RUNNER_HOME:-}" ] && teardown_home_runner_member "$TEARDOWN_HOLDERS_RUNNER_HOME" "$pid"; then
      continue
    fi
    command=$(LC_ALL=C ps -p "$pid" -o comm= 2>/dev/null) || command=
    command=${command##*/}
    task_anchor_load
    echo "REFUSED: process $pid ($identity${command:+, $command}) has its cwd at $path in $label $dir, which the forced return would end, but nothing proves it belongs to $ID: $TASK_ANCHOR_NOTE. Teardown leaves it running and returns nothing; if it is this task's own leftover, stop it and rerun teardown, otherwise rerun once it has exited or moved." >&2
    return 1
  done <<HOLDERS
$holders
HOLDERS
}

# Runs <command...> with the ownership anchor taken from another task's
# endpoint (<backend> <target>), as forced secondmate cleanup does for each
# child, then restores this task's anchor. Processes proved meanwhile stay in
# TASK_OWNED: they are the retiring tree's own, and the later forced return of
# the same copy must still accept them by their retained pid and identity.
teardown_with_anchor() {  # <backend> <target> <command...>
  local saved_t=${T:-} saved_backend=${BACKEND:-} saved_read=$TASK_ANCHOR_READ saved_state=$TASK_ANCHOR_STATE
  local saved_pid=$TASK_ANCHOR_PID saved_identity=$TASK_ANCHOR_IDENTITY saved_note=$TASK_ANCHOR_NOTE rc=0
  BACKEND=$1 T=$2
  shift 2
  case "$BACKEND" in herdr|tmux) fm_backend_source "$BACKEND" >/dev/null 2>&1 || true ;; esac
  TASK_ANCHOR_READ=0 TASK_ANCHOR_STATE='' TASK_ANCHOR_PID='' TASK_ANCHOR_IDENTITY='' TASK_ANCHOR_NOTE=''
  "$@" || rc=$?
  T=$saved_t BACKEND=$saved_backend TASK_ANCHOR_READ=$saved_read TASK_ANCHOR_STATE=$saved_state
  TASK_ANCHOR_PID=$saved_pid TASK_ANCHOR_IDENTITY=$saved_identity TASK_ANCHOR_NOTE=$saved_note
  return "$rc"
}

# The one owner of the route forced secondmate cleanup takes with a child's
# copy, shared by teardown_forced_holders_preflight and
# cleanup_firstmate_home_children. TEARDOWN_CHILD_ROUTE is home (a secondmate
# child's home), orca, keep (a reassociated copy that stays), reassigned (a pool
# slot another task claimed, left untouched), pool (a pool slot the child still
# owns), return (a copy returned with treehouse return --force), remove (a copy
# removed without a return) or none (no copy). TEARDOWN_CHILD_OWNER_RC is the
# slot-owner verdict of a pool slot: 0 or TEARDOWN_SLOT_REASSIGNED_RC. Fails,
# naming the claim, when that claim cannot be read.
teardown_child_copy_route() {  # <meta> <id> <kind> <backend> <project> <worktree>
  TEARDOWN_CHILD_ROUTE=
  TEARDOWN_CHILD_OWNER_RC=0
  if [ "$3" != secondmate ] && fm_treehouse_pool_slot "$5" "$6"; then
    require_owned_worktree_slot_record "$2" "$6" 2>/dev/null || TEARDOWN_CHILD_OWNER_RC=$?
    case "$TEARDOWN_CHILD_OWNER_RC" in
      0|"$TEARDOWN_SLOT_REASSIGNED_RC") ;;
      *)
        TEARDOWN_CHILD_OWNER_RC=0
        require_owned_worktree_slot_record "$2" "$6" || return 1
        ;;
    esac
  fi
  if [ "$3" = secondmate ]; then
    TEARDOWN_CHILD_ROUTE=home
  elif [ "$4" = orca ]; then
    TEARDOWN_CHILD_ROUTE=orca
  elif teardown_preserves_reassociated_copy "$1" "$3" "$4" "$5" "$6"; then
    TEARDOWN_CHILD_ROUTE=keep
  elif [ "$TEARDOWN_CHILD_OWNER_RC" -eq "$TEARDOWN_SLOT_REASSIGNED_RC" ]; then
    TEARDOWN_CHILD_ROUTE=reassigned
  elif fm_treehouse_pool_slot "$5" "$6"; then
    TEARDOWN_CHILD_ROUTE=pool
  elif [ -z "$6" ] || [ ! -d "$6" ]; then
    TEARDOWN_CHILD_ROUTE=none
  elif [ -n "$5" ] && [ -d "$5" ] && fm_treehouse_available; then
    TEARDOWN_CHILD_ROUTE='return'
  else
    TEARDOWN_CHILD_ROUTE=remove
  fi
}

# Whether the route teardown_child_copy_route chose removes or forcibly returns
# the child's copy (return, pool, orca, or remove), so holders in that copy must
# be proved before any child endpoint closes. Only keep, reassigned, none, and
# home (which recurses separately) skip this check.
teardown_child_route_returns() {
  case "$TEARDOWN_CHILD_ROUTE" in
    return|pool|orca|remove) return 0 ;;
    *) return 1 ;;
  esac
}

# Forced secondmate cleanup closes each child endpoint and then returns or
# removes each child's copy, and finally the home, ending processes in them.
# Decide every one of those copies first: before any child endpoint is closed,
# every child endpoint must be closable, every process in each child copy that
# cleanup will return or remove (including Orca and direct removal) must be that
# child's own (its pane shell or a descendant) or this task's, and every process
# in a home that will be returned must be this task's, a child's, or the home's
# own proved process-event runner (never merely a group member). Any other
# holder refuses with no endpoint closed and nothing signalled. The check right
# before each return still runs.
teardown_forced_holders_preflight() {  # <home>
  local home=$1 sub_state child_meta child_id child_wt child_proj child_kind child_home child_backend child_t
  sub_state="$home/state"
  if [ -d "$sub_state" ]; then
    for child_meta in "$sub_state"/*.meta; do
      [ -e "$child_meta" ] || continue
      child_id=$(basename "$child_meta" .meta)
      child_wt=$(meta_value "$child_meta" worktree)
      child_proj=$(meta_value "$child_meta" project)
      child_kind=$(meta_value "$child_meta" kind)
      [ -n "$child_kind" ] || child_kind=ship
      child_backend=$(fm_backend_of_meta "$child_meta")
      if [ "$child_backend" = orca ]; then
        child_t=$(meta_value "$child_meta" terminal)
      else
        child_t=$(fm_backend_target_of_meta "$child_meta")
      fi
      teardown_with_anchor "$child_backend" "$child_t" teardown_endpoint_closable "child $child_id" || return 1
      teardown_child_copy_route "$child_meta" "$child_id" "$child_kind" "$child_backend" "$child_proj" "$child_wt" || return 1
      if [ "$TEARDOWN_CHILD_ROUTE" = home ]; then
        child_home=$(meta_value "$child_meta" home)
        [ -n "$child_home" ] || child_home=$child_wt
        [ -n "$child_home" ] && [ -d "$child_home" ] || continue
        teardown_with_anchor "$child_backend" "$child_t" teardown_forced_holders_preflight "$child_home" || return 1
        continue
      fi
      teardown_child_route_returns || continue
      teardown_with_anchor "$child_backend" "$child_t" \
        teardown_return_holders_proven "$child_wt" "child $child_id worktree" || return 1
    done
  fi
  firstmate_home_has_treehouse_slot "$home" || return 0
  TEARDOWN_HOLDERS_RUNNER_HOME=$home teardown_return_holders_proven "$home" "firstmate home"
}

# Refuses when the endpoint now in $T/$BACKEND cannot safely be closed: its
# recorded window holds several panes, or it cannot be read, so a close could
# end processes nothing proves. An absent endpoint has nothing to close.
teardown_endpoint_closable() {  # <label>
  task_anchor_load
  case "$TASK_ANCHOR_STATE" in
    proven|absent) return 0 ;;
  esac
  echo "REFUSED: the endpoint ${T:-<none>} of $1 cannot be closed safely: $TASK_ANCHOR_NOTE. Teardown closes and signals nothing; every durable task record is kept." >&2
  return 1
}

# The one decision before any endpoint close, backend close, run abort or
# signal of this teardown (Fix 2 header): the task's own endpoint, then for a
# forced secondmate every child endpoint, child copy and returned home, and for
# any other task the roots its route sweeps. It accepts only proofs that cannot
# expire, by the same rule the later checks use, so those later checks refuse a
# set it accepted only for a process that arrived or lost its proof since (Fix 2
# header). Runs once.
TEARDOWN_DECIDED=0
TEARDOWN_SWEPT=()
TEARDOWN_SWEPT_SET=0
teardown_decide_before_any_close() {
  [ "$TEARDOWN_DECIDED" = 0 ] || return 0
  teardown_endpoint_closable "task $ID" || return 1
  if [ "$KIND" = secondmate ]; then
    # A non-forced secondmate has no children left; its home is still decided.
    teardown_forced_holders_preflight "$HOME_PATH" || return 1
  elif teardown_owns_worktree; then
    teardown_nested_slot decide || return 1
  elif [ "$TEARDOWN_SLOT_SHARED" = 1 ] && [ -d "$WT" ] \
      && [ "$(fm_task_copy_canonical_dir "$WT")" != "$TEARDOWN_SHARED_SLOT" ]; then
    retire_task_private_nm_launch_agents "$WT" || return 1
    task_reap_preflight "$WT" "$TASK_TMP" || return 1
  else
    task_pids_under_roots "$TASK_TMP" || teardown_tasktmp_only_decision || return 1
  fi
  TEARDOWN_DECIDED=1
}

# The tasktmp-only route (the task no longer owns its copy), after its tasktmp
# scan or sweep refused: an unproven tasktmp holder is named and left running,
# since removing the directory does not need it dead, only when that refusal's
# own last scan found the unproven holder and the endpoint's pane shell was
# proved; any other refusal stops teardown.
teardown_tasktmp_only_decision() {
  task_anchor_load
  if [ "${TASK_PIDS_HOLDER_UNPROVEN:-0}" = 1 ] && [ "$TASK_ANCHOR_STATE" = proven ]; then
    return 0
  fi
  echo "REFUSED: the tasktmp sweep for $ID refused and $(if [ "$TASK_ANCHOR_STATE" != proven ]; then printf '%s' "$TASK_ANCHOR_NOTE"; else printf 'the refusal was not an unproven holder'; fi), so teardown stops before closing the endpoint; every durable task record is kept." >&2
  return 1
}

# Return a worktree/home via `treehouse return --force`, tolerating a transient or
# stale git index.lock left by a killed crew process. See the script header.
teardown_treehouse_return() {  # <dir> <cd-dir> <label> <owner-task> [<post-cleanup-check>]
  local dir=$1 cd_dir=$2 label=$3 owner=$4 post_cleanup_check=${5:-}
  local out lock attempt=0 max_retries lock_desc check_custody=0

  # A directory Git cannot open has no worktree registrations to prove; every
  # Git directory, pool slot or not, must pass the custody check before each
  # forced return. Decide once, so a target lost mid-retry is still refused.
  ! git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || check_custody=1
  # Capture stdout+stderr so non-lock failures stay visible and lock failures can
  # be matched by signature even when the lock file is already gone mid-check.
  [ "$check_custody" = 0 ] || require_registered_slot_copies "$owner" "$dir" \
    || return "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED"
  teardown_return_holders_proven "$dir" "$label" || return "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED"
  if out=$( ( cd "$cd_dir" && "$(fm_treehouse_bin)" return --force "$dir" ) 2>&1 ); then
    [ -n "$out" ] && printf '%s\n' "$out"
    return 0
  fi
  [ -n "$out" ] && printf '%s\n' "$out" >&2

  if ! treehouse_return_is_index_lock_error "$out"; then
    return 1
  fi

  lock=$(worktree_git_lock_path "$dir") || lock=""
  if [ -n "$lock" ]; then
    lock_desc=$lock
  else
    lock_desc="index.lock"
  fi

  max_retries=$TREEHOUSE_RETURN_LOCK_RETRIES
  case "$max_retries" in ''|*[!0-9]*) max_retries=3 ;; esac

  while [ "$attempt" -lt "$max_retries" ]; do
    attempt=$(( attempt + 1 ))
    echo "teardown: $label return failed with transient git lock ($lock_desc); waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s and retrying ($attempt/${max_retries})" >&2
    sleep "$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS"

    # While the lock is still there a return would fail on it again, so wait
    # on. Once it has cleared on its own, the process that held it may have
    # left work here, so that work is proved again before the forced return
    # can reset it, as after a stale-lock cleanup below.
    if [ -n "$post_cleanup_check" ]; then
      if [ -n "$lock" ] && { [ -e "$lock" ] || [ -L "$lock" ]; }; then
        continue
      fi
      if ! "$post_cleanup_check"; then
        echo "teardown: $label return aborted on its lock retry because safety checks failed" >&2
        return 1
      fi
    fi
    [ "$check_custody" = 0 ] || require_registered_slot_copies "$owner" "$dir" \
      || return "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED"
    teardown_return_holders_proven "$dir" "$label" || return "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED"
    if out=$( ( cd "$cd_dir" && "$(fm_treehouse_bin)" return --force "$dir" ) 2>&1 ); then
      [ -n "$out" ] && printf '%s\n' "$out"
      echo "teardown: $label return succeeded on retry; lock cleared on its own" >&2
      return 0
    fi
    [ -n "$out" ] && printf '%s\n' "$out" >&2

    if ! treehouse_return_is_index_lock_error "$out"; then
      echo "teardown: $label return failed with a non-lock error after retry; aborting" >&2
      return 1
    fi
  done

  # Refresh lock path after the patience window; it may have appeared, moved, or
  # cleared while we waited.
  lock=$(worktree_git_lock_path "$dir") || lock=""
  if [ -n "$lock" ] && [ -e "$lock" ]; then
    lock_desc=$lock
    if fm_lock_is_provably_stale "$lock" "$STALE_WORKTREE_LOCK_AGE_SECS" "$dir"; then
      rm -f "$lock"
      echo "teardown: removed provably-stale git lock $lock (age >= ${STALE_WORKTREE_LOCK_AGE_SECS}s, no live holder) and retrying $label return" >&2
      if [ -n "$post_cleanup_check" ]; then
        if ! "$post_cleanup_check"; then
          echo "teardown: $label return aborted after stale-lock cleanup because safety checks failed" >&2
          return 1
        fi
      fi
      [ "$check_custody" = 0 ] || require_registered_slot_copies "$owner" "$dir" \
        || return "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED"
      teardown_return_holders_proven "$dir" "$label" || return "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED"
      if out=$( ( cd "$cd_dir" && "$(fm_treehouse_bin)" return --force "$dir" ) 2>&1 ); then
        [ -n "$out" ] && printf '%s\n' "$out"
        echo "teardown: $label return succeeded after stale-lock cleanup" >&2
        return 0
      fi
      [ -n "$out" ] && printf '%s\n' "$out" >&2
      echo "teardown: $label return still failing after stale-lock cleanup" >&2
      return 1
    fi

    echo "teardown: $label return failed: git lock $lock_desc persisted across ${max_retries} retries (waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s each) and is not provably stale (may belong to a live process); leaving it in place" >&2
    return "$TEARDOWN_TREEHOUSE_LOCK_REFUSED"
  fi

  echo "teardown: $label return failed: git index.lock signature persisted across ${max_retries} retries (waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s each) even after the lock file disappeared" >&2
  return 1
}

report_worktree_dirt() {
  # Use the same porcelain snapshot and exemptions as the refusal predicate.
  printf '%s\n' "$1" | awk '
    /^\?\? / { if (++untracked <= 10) paths = paths "  " substr($0, 4) "\n"; next }
    NF { tracked = 1 }
    END {
      if (tracked) print "uncommitted changes present (includes tracked edits)"
      else print "uncommitted changes present (untracked-only leftovers)"
      if (untracked) {
        print "untracked paths (up to 10):"
        printf "%s", paths
        if (untracked > 10) print "  ... additional untracked paths omitted"
      }
    }
  ' >&2
}

teardown_record_branch() {
  local branch
  branch=$(fm_meta_get "$META" branch)
  [ -n "$branch" ] || branch=fm/$ID
  printf '%s\n' "$branch"
}

teardown_refuse_removed_nested_copy() {
  echo "REFUSED: task $ID's nested copy $WT is already removed and its branch is not landed; a pushed branch alone is not completion." >&2
  echo "Land its PR (or merge it to local main for a local-only ship), then re-run teardown, or get the captain's own words to drop it and pass --force --drop-file." >&2
  return 1
}

# Scratch and --force copies are scrubbed before Treehouse return. See the
# script header for why `git clean -fd` is not enough and why a dirty return
# is not reported as clean. The registered-copy custody proof runs before the
# clean, so a refused return never deletes a registered nested worktree
# (tests/fm-teardown-pool.test.sh test_non_pool_returns_recheck_registered_copies).
teardown_scrub_scratch_copy() {  # <wt> <owner-task>
  local wt=$1 owner=$2
  # A non-git path has no nested repository this clean can remove.
  git -C "$wt" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  require_registered_slot_copies "$owner" "$wt" || return "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED"
  git -C "$wt" clean -ffdq || {
    echo "error: could not clean scratch in worktree $wt before returning it; teardown aborted" >&2
    return 1
  }
}

# Callers run this only for a copy that was a Treehouse pool slot before the
# return; a return removes any other copy, and the pool cannot lose it.
teardown_note_dirty_return() {
  local wt=$1 residue_rc=0 residue slot_dir slot_label
  if git -C "$wt" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    residue=$(git -C "$wt" status --porcelain --untracked-files=all) || residue_rc=$?
    [ "$residue_rc" -ne 0 ] || [ -n "$residue" ] || return 0
  else
    residue_rc=1
  fi
  TEARDOWN_POOL_SLOT_LOST=1
  slot_dir=$(canonical_existing_dir "$wt") || slot_dir=$wt
  slot_label=$(basename "$(dirname "$slot_dir")")
  [ "$residue_rc" -eq 0 ] || residue="cannot verify: the copy is missing or not a readable git worktree after return"
  echo "warning: treehouse return left pool slot $slot_label ($wt) dirty or unverified; the pool lost this slot. Remaining paths:" >&2
  printf '%s\n' "$residue" | sed 's/^/  /' >&2
}

validate_worktree_teardown_safety() {
  local dirty_raw dirty unpushed_raw unpushed branch recorded_pr_state wt_real
  TEARDOWN_BUNDLE_PROOF=
  [ "$FORCE" != "--force" ] || return 0
  case "$KIND" in
    secondmate|scout) return 0 ;;
  esac
  wt_real=$(fm_task_copy_canonical_dir "$WT") || wt_real=$WT
  if [ "$TEARDOWN_SLOT_REASSIGNED" = 1 ] \
      && { [ "$TEARDOWN_SLOT_SHARED" != 1 ] || [ "$wt_real" = "$TEARDOWN_SHARED_SLOT" ]; }; then
    # A reassigned slot's or shared root's HEAD and dirt may belong to its
    # claimant or remaining task. Use the retiring record's own delivery
    # evidence, never that copy's contents.
    if [[ "$PR_URL" =~ ^https://github[.]com/([^/]+/[^/]+)/pull/([0-9]+)$ ]] \
        && recorded_pr_state=$(gh pr view "$PR_URL" --json state -q '.state' 2>/dev/null) \
        && [ "$recorded_pr_state" = MERGED ]; then
      TEARDOWN_RECORDED_PR_ONLY=1
      return 0
    fi
    branch=$(teardown_record_branch)
    if git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$branch^{commit}" >/dev/null \
        && teardown_landed "$PROJ" "refs/heads/$branch" "$branch"; then
      return 0
    fi
    if [ "$TEARDOWN_SLOT_SHARED" = 1 ]; then
      echo "REFUSED: task $ID shares pool slot $TEARDOWN_SHARED_SLOT, but its recorded PR is not confirmed merged and its own branch $branch is not proved landed; its record and slot claim stay in place." >&2
      echo "Land this task's deliverable before re-running bin/fm-teardown.sh $ID; the shared slot will not be returned." >&2
    else
      echo "REFUSED: task $ID's recorded copy $WT was reassigned to task $TEARDOWN_SLOT_REASSIGNED_TO, but its recorded PR is not confirmed merged and its own branch $branch is not proved landed; its records stay in place." >&2
      echo "Land this task's deliverable before re-running bin/fm-teardown.sh $ID; the reassigned slot stays with its claimant." >&2
    fi
    return 1
  fi
  if [ ! -d "$WT" ] || [ "$(git -C "$WT" rev-parse --is-inside-work-tree 2>/dev/null)" != true ]; then
    if teardown_nested_slot landed; then
      [ -z "$TEARDOWN_BUNDLE_PROOF" ] || teardown_bundle_swept_ignored_kept "$wt_real" || return 1
      return 0
    fi
    if [ -n "$TEARDOWN_RECORD_SLOT" ] && [ ! -d "$WT" ] \
       && git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$(teardown_record_branch)^{commit}" >/dev/null; then
      teardown_refuse_removed_nested_copy
      return 1
    fi
    if [[ "$PR_URL" =~ ^https://github[.]com/([^/]+/[^/]+)/pull/([0-9]+)$ ]] \
        && recorded_pr_state=$(gh pr view "$PR_URL" --json state -q '.state' 2>/dev/null) \
        && [ "$recorded_pr_state" = MERGED ]; then
      TEARDOWN_RECORDED_PR_ONLY=1
      return 0
    fi
    if [ -n "$TEARDOWN_RECORD_SLOT" ] && [ ! -d "$WT" ]; then
      teardown_refuse_removed_nested_copy
      return 1
    fi
    echo "REFUSED: task $ID has no recorded Git worktree; completion requires a recorded GitHub PR confirmed merged by the forge." >&2
    echo "Restore its copy, land its recorded PR, or get the captain's own words to drop it and pass --force --drop-file." >&2
    return 1
  fi

  if ! dirty_raw=$(git -C "$WT" status --porcelain --untracked-files=all 2>/dev/null); then
    if worktree_safety_blocked_by_lock "uncommitted changes"; then
      return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
    fi
    echo "REFUSED: cannot inspect worktree $WT for uncommitted changes." >&2
    "$SCRIPT_DIR/fm-guard-event.sh" teardown-unlanded deny --rule landed-work --task "$ID" --source-ok true 2>/dev/null || true
    echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi
  dirty=$(fm_task_copy_dirty_status "$dirty_raw" "$wt_real" \
    ${TEARDOWN_NESTED_COPIES[@]+"${TEARDOWN_NESTED_COPIES[@]}"})

  if ! unpushed_raw=$(git -C "$WT" log --oneline HEAD --not --remotes -- 2>/dev/null); then
    if worktree_safety_blocked_by_lock "commits not on a remote"; then
      return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
    fi
    echo "REFUSED: cannot inspect worktree $WT for commits not on a remote." >&2
    "$SCRIPT_DIR/fm-guard-event.sh" teardown-unlanded deny --rule landed-work --task "$ID" --source-ok true 2>/dev/null || true
    echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi
  unpushed=$(printf '%s\n' "$unpushed_raw" | head -5)

  if [ -n "$dirty" ]; then
    echo "REFUSED: worktree $WT has uncommitted changes." >&2
    "$SCRIPT_DIR/fm-guard-event.sh" teardown-unlanded deny --rule landed-work --task "$ID" --source-ok true 2>/dev/null || true
    report_worktree_dirt "$dirty"
    echo "Commit them (or get the captain's explicit OK to discard, then --force)." >&2
    return 1
  else
    branch=${TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY:-}
    if [ -z "$branch" ]; then
      branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
      TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY=$branch
    fi
    if ! work_is_landed "$branch"; then
      echo "REFUSED: the ship deliverable is not landed; a pushed branch alone is not completion." >&2
    "$SCRIPT_DIR/fm-guard-event.sh" teardown-unlanded deny --rule landed-work --task "$ID" --source-ok true 2>/dev/null || true
      [ -z "$unpushed" ] || printf 'unpushed commits:\n%s\n' "$unpushed" >&2
      [ -z "$TEARDOWN_UNPROVEN_COMMITS" ] || printf 'commits whose change is not proven present in the merged PR head:\n%s\n' "$TEARDOWN_UNPROVEN_COMMITS" >&2
      [ -z "$TEARDOWN_PIPELINE_INPUT_REASON" ] || printf 'this copy is not proven to be the input of the pipeline run that produced the merged PR head:\n%s\n' "$TEARDOWN_PIPELINE_INPUT_REASON" >&2
      if [ "$MODE" = local-only ]; then
        echo "Merge the branch into local $(fm_task_copy_default_branch "$PROJ" 2>/dev/null || echo main) first (bin/fm-merge-local.sh after the captain approves), land its PR, or get the captain's own words to drop it and pass --force --drop-file." >&2
      else
        echo "Land its PR, or get the captain's own words to drop it and pass --force --drop-file." >&2
      fi
      return 1
    fi
    if [ -n "$TEARDOWN_BUNDLE_PROOF" ]; then
      teardown_bundle_swept_ignored_kept "$wt_real" || return 1
    fi
  fi
}

# The landed-work test above, with its stale-lock retry, as a refusal: exits on
# failure. --force skips it.
require_worktree_teardown_safety() {
  local safety_rc=0
  [ "$FORCE" != "--force" ] || return 0
  validate_worktree_teardown_safety || safety_rc=$?
  [ "$safety_rc" -ne 0 ] || return 0
  if [ "$safety_rc" -eq "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED" ]; then
    cleanup_stale_lock_for_safety_check "$WT" || exit 1
    validate_worktree_teardown_safety || exit 1
    return 0
  fi
  exit 1
}

# A later proof can admit the removal by another route than the one the staged
# close records: a reassigned slot's proof, or a bundle recheck of a HEAD that
# moved after its landing proof. Restage the pending backlog close whenever its
# completion links change, so the row records the proof that admitted removal.
teardown_restage_backlog_close() {
  local stage staged
  [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ] || return 0
  [ -n "$BACKLOG_CLOSE_STAGE" ] || [ "${BACKLOG_CLOSED:-0}" = 1 ] || return 0
  # Both are set only after the entry preflight created the private directory.
  stage="${TEARDOWN_RUN_DIR:?}/backlog-close"
  staged=$(printf '%s\n' "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}")
  if ! backlog_done_args; then
    echo "error: the pending backlog $BACKLOG_TRANSITION for $ID is not replayable; retaining every durable task record" >&2
    exit 1
  fi
  [ "$(printf '%s\n' "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}")" != "$staged" ] || return 0
  if ! fm_backlog_record_remove "$stage" "pending-close staged record" "$STATE" \
     || ! fm_backlog_close_marker_stage "$stage" "$ID" "$DATA" "$TEARDOWN_META_SPAWN_GEN" "$STATE" 0 \
       "${BACKLOG_TRANSITION_FLAGS[@]+"${BACKLOG_TRANSITION_FLAGS[@]}"}" \
       "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}" \
     || { [ "$BACKLOG_CLOSED" = 1 ] \
          && ! fm_backlog_atomic_transition publish "$stage" "$BACKLOG_CLOSE_MARKER" "pending-close record" "$STATE"; }; then
    fm_backlog_record_remove "$stage" "pending-close staged record" "$STATE" || true
    echo "error: the pending backlog $BACKLOG_TRANSITION for $ID could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); retaining every durable task record" >&2
    exit 1
  fi
}

# A slot found reassigned only at a later recheck was admitted by an owned-mode
# proof. Repeat the proof in reassigned mode and restage the pending backlog
# close for it, so a local-only ship settled on its recorded PR does not keep
# its owned-mode local-main note.
teardown_reprove_reassigned_slot() {
  teardown_release_project_lock || exit 1
  require_worktree_teardown_safety
  teardown_restage_backlog_close
}

conclude_task_no_mistakes_run() {  # <worktree>
  return 0
}

# Fix 2 ownership anchor (see script header): classifies the task's validated
# endpoint ($T) and prints one line, "proven <pane shell pid>", "absent",
# "ambiguous", "unreadable" or "noreader".
# tmux records no pane id, and a window selector answers an absent window from
# the client's active window, so the pane is found by exact membership: the
# panes of the exact session whose window name is exactly the recorded one. One
# pane is proven; several are ambiguous, because closing that window would end
# panes nothing proves. Absence is decided only by fm_backend_tmux_window_inventory
# (the session or server is definitively absent, or the window is not listed);
# any other failed read is unreadable.
# Herdr names the recorded pane id, and its answer must name that pane; a pane
# Herdr confirms gone is absent. Any other failed read is unreadable. A record
# with no endpoint is absent. Any other backend has no pane-shell reader and is
# noreader, which closes like absent but names the backend in every refusal.
task_endpoint_shell_pid() {
  local out pid='' session window rows count inventory_rc
  [ -n "${T:-}" ] || { printf 'absent\n'; return 0; }
  case "${BACKEND:-}" in
    tmux)
      session=${T%%:*}
      window=${T#*:}
      [ -n "$session" ] && [ -n "$window" ] && [ "$window" != "$T" ] || { printf 'unreadable\n'; return 0; }
      # Presence is read through the tmux backend's own inventory, the one owner
      # of which tmux answers mean absent; any other failed read is unreadable.
      inventory_rc=0
      out=$(fm_backend_tmux_window_inventory "=$session") || inventory_rc=$?
      case "$inventory_rc" in
        0) ;;
        2) printf 'absent\n'; return 0 ;;
        *) printf 'unreadable\n'; return 0 ;;
      esac
      # Membership is a pure in-memory match of the recorded name, quoted so its
      # glob characters are literal, against a whole line of the inventory: no
      # step that could fail sits between the inventory read and the verdict.
      # Only a recorded name equal to no listed line is absent.
      case $'\n'"$out"$'\n' in
        *$'\n'"$window"$'\n'*) ;;
        *) printf 'absent\n'; return 0 ;;
      esac
      # A printable delimiter: tmux under LC_ALL=C rewrites a tab to '_'.
      out=$(tmux list-panes -s -t "=$session" -F '#{window_name}|#{pane_id}|#{pane_pid}' 2>/dev/null </dev/null) \
        || { printf 'unreadable\n'; return 0; }
      rows=$(printf '%s\n' "$out" | awk -F '|' -v w="$window" 'NF == 3 && $1 == w')
      count=0
      [ -z "$rows" ] || count=$(printf '%s\n' "$rows" | wc -l | tr -d ' ')
      case "$count" in
        0) printf 'unreadable\n'; return 0 ;;
        1) pid=${rows##*|} ;;
        *) printf 'ambiguous\n'; return 0 ;;
      esac
      ;;
    herdr)
      out=$(fm_backend_herdr_cli "${T%%:*}" pane process-info --pane "${T#*:}" 2>/dev/null </dev/null) || out=
      pid=$(printf '%s' "$out" | jq -r --arg pane "${T#*:}" \
        'select(.result.process_info.pane_id == $pane) | .result.process_info.shell_pid // empty' 2>/dev/null) || pid=
      if [ -z "$pid" ]; then
        if declare -F fm_backend_herdr_endpoint_confirmed_gone >/dev/null 2>&1 \
           && fm_backend_herdr_endpoint_confirmed_gone "$T" >/dev/null 2>&1; then
          printf 'absent\n'
        else
          printf 'unreadable\n'
        fi
        return 0
      fi
      ;;
    *) printf 'noreader\n'; return 0 ;;
  esac
  case "$pid" in ''|*[!0-9]*) printf 'unreadable\n'; return 0 ;; esac
  [ "$pid" -gt 1 ] || { printf 'unreadable\n'; return 0; }
  printf 'proven %s\n' "$pid"
}

# Fix 2 (see script header): pid and matched cwd path for every process whose
# CURRENT WORKING DIRECTORY is exactly $1 or under it, from a bounded system-wide
# `lsof -a -d cwd` scan (never the recursive +D file-tree walk). Never $$.
# Empty output when nothing matches; failure means no safe result was established.
pids_with_cwd_under() {  # <dir>
  local dir=$1 out pid path line
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  dir=$(cd "$dir" && pwd -P) || return 1
  out=$(lsof -a -d cwd -Fpn 2>/dev/null) || return 1
  [ -n "$out" ] || return 0
  pid=
  while IFS= read -r line; do
    case "$line" in
      p*)
        pid=${line#p}
        case "$pid" in ''|*[!0-9]*) return 1 ;; esac
        ;;
      fcwd) [ -n "$pid" ] || return 1 ;;
      n*)
        [ -n "$pid" ] || return 1
        fm_lsof_name_to path "${line#n}"
        case "$path" in
          "$dir"|"$dir"/*)
            [ -n "$pid" ] && [ "$pid" != "$$" ] && printf '%s\t%s\n' "$pid" "$path"
            ;;
        esac
        ;;
      '') ;;
      *) return 1 ;;
    esac
  done <<EOF
$out
EOF
}

task_process_identity() {  # <pid>
  local pid=$1 proc_root stat_line starttime value
  local -a stat_fields
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -r "$proc_root/$pid/stat" ]; then
    stat_line=$(cat "$proc_root/$pid/stat" 2>/dev/null) || return 1
    read -r -a stat_fields <<< "${stat_line##*)}"
    [ "${#stat_fields[@]}" -ge 20 ] || return 1
    starttime=${stat_fields[19]}
    case "$starttime" in ''|*[!0-9]*) return 1 ;; esac
    printf 'starttime=%s\n' "$starttime"
    return 0
  fi
  value=$(LC_ALL=C ps -p "$pid" -o lstart= 2>/dev/null) || return 1
  value=${value#"${value%%[![:space:]]*}"}
  value=${value%"${value##*[![:space:]]}"}
  [ -n "$value" ] || return 1
  case "$value" in *$'\n'*|*$'\r'*) return 1 ;; esac
  printf 'lstart=%s\n' "$value"
}

task_process_identity_matches() {  # <pid> <identity>
  local current
  current=$(task_process_identity "$1") || return 1
  [ "$current" = "$2" ]
}

task_pid_list_contains() {  # <pid-list> <pid>
  grep -Fxq "$2" <<<"$1"
}

# Fix 2 ownership proof (see script header). TASK_ANCHOR_STATE is the endpoint's
# classification (proven, absent, ambiguous or unreadable) and
# TASK_ANCHOR_PID/IDENTITY its pane shell, read once per teardown. TASK_OWNED
# holds every "pid<TAB>birth identity" proved by parent chain, and each queued
# nested-copy target proved through such a process. Only such a proof is
# accepted, because it cannot expire: a proved process keeps it by its recorded
# pid and birth identity after the reap ends the shell it descended from. A
# shared process group proves nothing (its proved members can leave and its id
# can be reused).
TASK_ANCHOR_READ=0
TASK_ANCHOR_STATE=
TASK_ANCHOR_PID=
TASK_ANCHOR_IDENTITY=
TASK_ANCHOR_NOTE=
TASK_OWNED=()

task_anchor_load() {
  local line noreader=0
  [ "$TASK_ANCHOR_READ" = 0 ] || return 0
  TASK_ANCHOR_READ=1
  TASK_ANCHOR_PID=
  TASK_ANCHOR_IDENTITY=
  line=$(task_endpoint_shell_pid) || line=unreadable
  case "$line" in
    proven\ *) TASK_ANCHOR_STATE=proven; TASK_ANCHOR_PID=${line#proven } ;;
    noreader) TASK_ANCHOR_STATE=absent; noreader=1 ;;
    *) TASK_ANCHOR_STATE=${line:-unreadable} ;;
  esac
  case "$TASK_ANCHOR_STATE" in proven|absent|ambiguous|unreadable) ;; *) TASK_ANCHOR_STATE=unreadable ;; esac
  if [ "$TASK_ANCHOR_STATE" = proven ] && ! TASK_ANCHOR_IDENTITY=$(task_process_identity "$TASK_ANCHOR_PID"); then
    TASK_ANCHOR_STATE=unreadable
    TASK_ANCHOR_PID=
  fi
  case "$TASK_ANCHOR_STATE" in
    proven) TASK_ANCHOR_NOTE="it does not descend from the task's pane shell $TASK_ANCHOR_PID ($TASK_ANCHOR_IDENTITY) or from a process proved the task's" ;;
    absent)
      if [ "$noreader" = 1 ]; then
        TASK_ANCHOR_NOTE="the ${BACKEND:-<none>} backend has no pane-shell reader, so no process can be proved to descend from the pane of the task's endpoint $T; stop that agent and rerun teardown"
      else
        TASK_ANCHOR_NOTE="no single live pane shell could be read from the task's endpoint ${T:-<none>} (it is absent)"
      fi
      ;;
    ambiguous) TASK_ANCHOR_NOTE="no single live pane shell could be read from the task's endpoint ${T:-<none>} (its window holds several panes)" ;;
    *) TASK_ANCHOR_NOTE="no single live pane shell could be read from the task's endpoint ${T:-<none>} (it cannot be read)" ;;
  esac
}

# Succeeds when <pid> with <identity> is already proved by parent chain. The
# record is the proof: its pid and birth identity were checked when it was made.
task_owned_contains() {  # <pid> <identity>
  local entry
  for entry in ${TASK_OWNED[@]+"${TASK_OWNED[@]}"}; do
    [ "$entry" != "$1"$'\t'"$2" ] || return 0
  done
  return 1
}

# Succeeds when the process <pid>, whose birth identity is <identity>, is the
# task's own, read from one process table: already proved, or the anchor itself
# or a descendant, by parent chain, of the anchor or of a proved process that
# still has its recorded birth identity. A proof is recorded by pid and birth
# identity.
task_pid_proved_own() {  # <pid> <identity>
  local pid=$1 identity=$2 table member entry
  task_owned_contains "$pid" "$identity" && return 0
  task_anchor_load
  table=$(ps -axo pid=,ppid= 2>/dev/null) || return 1
  [ -n "$table" ] || return 1
  while IFS= read -r member; do
    [ -n "$member" ] || continue
    if [ -n "$TASK_ANCHOR_PID" ] && [ "$member" = "$TASK_ANCHOR_PID" ] \
       && task_process_identity_matches "$member" "$TASK_ANCHOR_IDENTITY"; then
      TASK_OWNED+=("$pid"$'\t'"$identity")
      return 0
    fi
    for entry in ${TASK_OWNED[@]+"${TASK_OWNED[@]}"}; do
      [ "${entry%%$'\t'*}" = "$member" ] || continue
      task_process_identity_matches "$member" "${entry#*$'\t'}" || continue
      TASK_OWNED+=("$pid"$'\t'"$identity")
      return 0
    done
  done < <(printf '%s\n' "$table" | awk -v p="$pid" '
    { parent[$1] = $2 }
    END { for (n = 0; p > 1 && n < 64 && (p in parent); n++) { print p; p = parent[p] } }')
  return 1
}

# Canonical form of <path> even when its tail no longer exists: the nearest
# existing ancestor is resolved and the missing components are kept verbatim.
task_canonical_path() {  # <path>
  local dir=$1 rest=""
  while [ ! -d "$dir" ]; do
    case "$dir" in /?*) ;; *) return 1 ;; esac
    rest=/${dir##*/}$rest
    dir=${dir%/*}
    [ -n "$dir" ] || dir=/
  done
  dir=$(CDPATH='' cd -- "$dir" && pwd -P) || return 1
  printf '%s%s\n' "${dir%/}" "$rest"
}

# Prints a discovered nested worktree lane beneath <root> that holds <path>.
# A lane in TASK_REGISTERED_LANES wins even when its directory or .git is gone;
# otherwise git classifies the nearest existing directory within <root>.
# A missing root returns empty after the registry check, supporting absent-copy
# recovery. Empty output is not proof of process custody.
# Fails when git cannot classify <path> under a git <root>.
task_nested_lane_for_path() {  # <root> <path>
  local root=$1 path=$2 dir lane top git_dir common_dir
  [ -e "$path" ] || path=${path% (deleted)}
  for lane in ${TASK_REGISTERED_LANES[@]+"${TASK_REGISTERED_LANES[@]}"}; do
    case "$path" in "$lane"|"$lane"/*) printf '%s\n' "$lane"; return 0 ;; esac
  done
  dir=$path
  while [ ! -d "$dir" ]; do
    case "$dir" in "$root"/*) dir=${dir%/*} ;; "$root") return 0 ;; *) return 1 ;; esac
  done
  while :; do
    if ! top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null); then
      git -C "$root" rev-parse --show-toplevel >/dev/null 2>&1 && return 1
      return 0
    fi
    top=$(CDPATH='' cd -- "$top" && pwd -P) || return 1
    case "$top" in "$root"/*) ;; *) return 0 ;; esac
    git_dir=$(git -C "$top" rev-parse --absolute-git-dir 2>/dev/null) || return 1
    common_dir=$(git -C "$top" rev-parse --git-common-dir 2>/dev/null) || return 1
    case "$common_dir" in /*) ;; *) common_dir=$top/$common_dir ;; esac
    git_dir=$(CDPATH='' cd -- "$git_dir" && pwd -P) || return 1
    common_dir=$(CDPATH='' cd -- "$common_dir" && pwd -P) || return 1
    if [ "$git_dir" != "$common_dir" ]; then
      printf '%s\n' "$top"
      return 0
    fi
    dir=${top%/*}
  done
}

# Adds one candidate registry source to TASK_LANE_SOURCES (read and written by
# task_registered_lanes_under_roots, which resets it) when it is a git work tree.
# Each distinct path is judged and read once: a fleet's task records name the
# same few project clones hundreds of times, and each repeat cost two git
# processes here and one more full registry read below, which made a single
# scan run for over a minute under a loaded fleet.
task_lane_source_add() {  # <path>
  case "$TASK_LANE_SOURCES_SEEN" in *$'\n'"$1"$'\n'*) return 0 ;; esac
  TASK_LANE_SOURCES_SEEN="$TASK_LANE_SOURCES_SEEN$1"$'\n'
  git -C "$1" rev-parse --show-toplevel >/dev/null 2>&1 || return 0
  TASK_LANE_SOURCES+=("$1")
}

# Refresh TASK_REGISTERED_LANES: every worktree, including missing or prunable
# entries, registered strictly beneath a scan root by the git-backed recorded
# project, scan roots, or available task projects in reachable local Firstmate
# states. Project registries remain sources when the scan root is missing; a
# recorded project that is gone or not a git repository has no registry to read.
# Every distinct source registry is read once per call.
task_registered_lanes_under_roots() {  # <canonical-root>...
  local root src registry line lane state_dir meta project scan_limit scan_end
  TASK_REGISTERED_LANES=()
  TASK_LANE_SOURCES=()
  TASK_LANE_SOURCES_SEEN=$'\n'
  for root in "$@"; do
    task_lane_source_add "$root"
  done
  [ -z "$PROJ" ] || task_lane_source_add "$PROJ"
  fm_local_firstmate_state_dirs "$STATE" || {
    echo "REFUSED: $FM_LOCAL_FIRSTMATE_ERROR; nothing was changed" >&2
    return 1
  }
  teardown_scan_window_to scan_limit scan_end
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for meta in "$state_dir"/*.meta; do
      [ -f "$meta" ] && [ ! -L "$meta" ] || continue
      teardown_scan_deadline_check "$scan_end" "$scan_limit" "the registered-lane walk for task ${ID:-?}"
      project=$(fm_meta_get "$meta" project)
      [ -n "$project" ] || continue
      task_lane_source_add "$project"
    done
  done
  for src in ${TASK_LANE_SOURCES[@]+"${TASK_LANE_SOURCES[@]}"}; do
    if ! registry=$(git -C "$src" worktree list --porcelain 2>/dev/null); then
      TASK_PIDS_FAILED_DIR=$src
      TASK_PIDS_ERROR="worktree registration could not be read"
      return 1
    fi
    while IFS= read -r line; do
      case "$line" in worktree\ *) ;; *) continue ;; esac
      if ! lane=$(task_canonical_path "${line#worktree }"); then
        TASK_PIDS_FAILED_DIR=${line#worktree }
        TASK_PIDS_ERROR="registered worktree path could not be resolved"
        return 1
      fi
      for root in "$@"; do
        case "$lane" in "$root"/*) TASK_REGISTERED_LANES+=("$lane") ;; esac
      done
    done <<EOF
$registry
EOF
  done
}

task_pids_under_roots() {  # <dir>...
  TASK_PIDS=
  TASK_PIDS_FAILED_DIR=
  TASK_PIDS_ERROR="lsof failed"
  TASK_PIDS_HOLDER_UNPROVEN=0
  TASK_PID_CWDS=()
  TASK_SCAN_PIDS=()
  local dir dir_matches pid path lane identity command root pids=""
  local -a scan_roots
  scan_roots=()
  for dir in "$@"; do
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    if ! path=$(CDPATH='' cd -- "$dir" && pwd -P); then
      TASK_PIDS_FAILED_DIR=$dir
      TASK_PIDS_ERROR="scan root could not be resolved"
      return 1
    fi
    scan_roots+=("$path")
  done
  [ "${#scan_roots[@]}" -gt 0 ] || return 0
  if ! command -v lsof >/dev/null 2>&1; then
    TASK_PIDS_FAILED_DIR=${scan_roots[0]}
    TASK_PIDS_ERROR="lsof is unavailable, so no signal target can be audited"
    return 1
  fi
  task_registered_lanes_under_roots "${scan_roots[@]}" || return 1
  for dir in "${scan_roots[@]}"; do
    if ! dir_matches=$(pids_with_cwd_under "$dir"); then
      TASK_PIDS_FAILED_DIR=$dir
      return 1
    fi
    while IFS=$'\t' read -r pid path; do
      [ -n "$pid" ] || continue
      if ! lane=$(task_nested_lane_for_path "$dir" "$path"); then
        TASK_PIDS_FAILED_DIR=$path
        TASK_PIDS_ERROR="git could not classify the worktree holding process $pid's cwd"
        return 1
      fi
      [ "$lane" != "$dir" ] || lane=
      for root in "${scan_roots[@]}"; do
        [ -z "$lane" ] || [ "$lane" != "$root" ] || continue 2
      done
      # During the preflight, a process the nested-copy proof already queued for
      # teardown_foreign_procs_retire is that step's to signal; the sweep after
      # it still refuses one that survives.
      if [ "${TASK_PREFLIGHT_QUEUED_OK:-0}" = 1 ] && [ "$path" != "$dir" ] \
         && task_foreign_queue_contains "$pid"; then
        continue
      fi
      if [ -n "$lane" ]; then
        identity=$(task_process_identity "$pid") || identity="identity unavailable"
        echo "REFUSED: process $pid ($identity) matched path $path inside registered nested worktree lane $lane, whose ownership by $ID is not proven; preserving it and task $ID without signalling." >&2
        TASK_PIDS_FAILED_DIR=$lane
        TASK_PIDS_ERROR="registered nested worktree lane holds process $pid"
        TASK_PIDS_HOLDER_UNPROVEN=1
        return 1
      fi
      if [ "$path" != "$dir" ]; then
        identity=$(task_process_identity "$pid") || identity="identity unavailable"
        echo "REFUSED: process $pid ($identity) matched path $path beneath scan root $dir, whose ownership by $ID is not proven; preserving it and task $ID without signalling." >&2
        TASK_PIDS_FAILED_DIR=$path
        TASK_PIDS_ERROR="descendant cwd holds process $pid without proven task custody"
        TASK_PIDS_HOLDER_UNPROVEN=1
        return 1
      fi
      # A cwd at the root is where to look, never proof of ownership.
      if ! identity=$(task_process_identity "$pid"); then
        # A process that has exited (kernel ESRCH) needs no proof.
        if perl -MErrno=ESRCH -e 'exit((kill(0, $ARGV[0]) == 0 && $! == ESRCH) ? 0 : 1)' -- "$pid"; then
          continue
        fi
        echo "REFUSED: process $pid has its cwd at $dir but no readable birth identity, so its ownership by $ID cannot be proven; preserving it and task $ID without signalling." >&2
        TASK_PIDS_FAILED_DIR=$dir
        TASK_PIDS_ERROR="process $pid at the root has no readable birth identity"
        TASK_PIDS_HOLDER_UNPROVEN=1
        return 1
      fi
      if ! task_pid_proved_own "$pid" "$identity" \
         || ! task_process_identity_matches "$pid" "$identity"; then
        task_anchor_load
        # The executable name only: arguments can carry credentials.
        command=$(LC_ALL=C ps -p "$pid" -o comm= 2>/dev/null) || command=
        command=${command##*/}
        echo "REFUSED: process $pid ($identity${command:+, $command}) has its cwd at $dir, but nothing proves it belongs to $ID: $TASK_ANCHOR_NOTE. It may be a shared service (a daemon that started in this copy), so teardown leaves it running and keeps the copy; if it is this task's own leftover, stop it and rerun teardown, otherwise rerun once it has exited or moved." >&2
        TASK_PIDS_FAILED_DIR=$dir
        TASK_PIDS_ERROR="process $pid at the root is not proven to belong to $ID"
        TASK_PIDS_HOLDER_UNPROVEN=1
        return 1
      fi
      # Under leased-copy spawns, a Herdr pane's own shell sits directly in the
      # worktree rather than above a treehouse get subshell. Signalling that
      # pane shell here would kill the pane before Herdr's focus-preserving
      # close and presentation-journal retirement run; skip only the proven
      # pane shell itself so its children are still reaped and Herdr closes it.
      if [ "${BACKEND:-}" = herdr ] \
         && [ "${TASK_ANCHOR_STATE:-}" = proven ] \
         && [ "$pid" = "${TASK_ANCHOR_PID:-}" ] \
         && [ "$identity" = "${TASK_ANCHOR_IDENTITY:-}" ]; then
        continue
      fi
      TASK_SCAN_PIDS+=("$pid")
      TASK_PID_CWDS+=("$path")
      pids="$pids
$pid"
    done <<EOF
$dir_matches
EOF
  done
  TASK_PIDS=$(printf '%s\n' "$pids" | grep -E '^[0-9]+$' | sort -un || true)
}

task_record_process_signal() {  # <pid> <birth-identity> <signal>
  local pid=$1 identity=$2 signal=$3 command start cwd="" i record epoch current exe digest
  record="$STATE/$ID.teardown-processes"
  for i in "${!TASK_SCAN_PIDS[@]}"; do
    [ "${TASK_SCAN_PIDS[$i]}" != "$pid" ] || { cwd=${TASK_PID_CWDS[$i]}; break; }
  done
  [ -n "$cwd" ] || return 1
  if ! command=$(LC_ALL=C ps -ww -p "$pid" -o command= 2>/dev/null) \
     || ! start=$(LC_ALL=C ps -p "$pid" -o lstart= 2>/dev/null) \
     || [ -z "$command" ] || [ -z "$start" ]; then
    if current=$(task_process_identity "$pid") && [ "$current" != "$identity" ]; then
      return 2
    fi
    if perl -MErrno=ESRCH -e 'exit((kill(0, $ARGV[0]) == 0 && $! == ESRCH) ? 0 : 1)' -- "$pid"; then
      return 2
    fi
    return 1
  fi
  # Arguments can carry credentials, so the audit keeps the executable in its
  # own field and a SHA-256 of the full command line `ps -ww -o command=`
  # prints (executable and arguments together), never the arguments.
  exe=$(LC_ALL=C ps -p "$pid" -o comm= 2>/dev/null) || exe=
  exe=${exe##*/}
  [ -n "$exe" ] || exe=${command%% *}
  exe=${exe##*/}
  digest=$(perl -MDigest::SHA=sha256_hex -e 'print sha256_hex($ARGV[0])' -- "$command") || return 1
  epoch=$(date +%s) || return 1
  fm_backlog_record_parent_authorized "$record" "teardown process audit" "$STATE" || return 1
  if [ -e "$record" ] || [ -L "$record" ]; then
    [ -f "$record" ] && [ ! -L "$record" ] || return 1
  fi
  (umask 077; printf '%q\t%q\t%q\t%q\t%q\t%q\t%q\t%q\t%q\n' \
    "$epoch" "$signal" "$pid" "$identity" "$exe" \
    "$start" "$cwd" "$cwd" "cmdline-sha256=$digest" >> "$record") || return 1
}

# Fix 2's preflight: classify every holder of <dir>... with the full proof and
# refuse before anything is signalled, so a route that signals other processes
# first (teardown_foreign_procs_retire) never signals while an unproven holder
# would make the later reap refuse.
task_foreign_queue_contains() {  # <pid>
  local record qpid identity
  for record in ${TEARDOWN_FOREIGN_PROCS[@]+"${TEARDOWN_FOREIGN_PROCS[@]}"}; do
    IFS=$'\t' read -r qpid identity _ <<< "$record"
    [ "$qpid" = "$1" ] || continue
    task_process_identity_matches "$qpid" "$identity" && return 0
  done
  return 1
}

task_reap_preflight() {  # <dir>...
  local rc=0
  TASK_PREFLIGHT_QUEUED_OK=1
  task_pids_under_roots "$@" || rc=$?
  TASK_PREFLIGHT_QUEUED_OK=0
  if [ "$rc" -ne 0 ]; then
    echo "REFUSED: cannot prove every process under ${TASK_PIDS_FAILED_DIR:-<missing>} belongs to $ID ($TASK_PIDS_ERROR); nothing was signalled and the worktree/tasktmp is preserved." >&2
    return 1
  fi
}

# Fix 2 in the script header owns exact-root custody and pre-signal auditing.
reap_task_worktree_processes() {  # <label> <dir>...
  local label=$1 pids pid identity current_pids i pass=1 max_passes=3
  local -a tracked_pids tracked_identities remaining_pids remaining_identities
  shift
  while [ "$pass" -le "$max_passes" ]; do
    if ! task_pids_under_roots "$@"; then
      echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($TASK_PIDS_ERROR); preserving the worktree/tasktmp for manual inspection or retry." >&2
      return 1
    fi
    pids=$TASK_PIDS
    [ -n "$pids" ] || return 0
    tracked_pids=()
    tracked_identities=()
    while IFS= read -r pid; do
      [ -n "$pid" ] || continue
      if ! identity=$(task_process_identity "$pid"); then
        if ! task_pids_under_roots "$@"; then
          echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($TASK_PIDS_ERROR); preserving the worktree/tasktmp for manual inspection or retry." >&2
          return 1
        fi
        if task_pid_list_contains "$TASK_PIDS" "$pid"; then
          echo "REFUSED: cannot verify leaked process $pid identity for $ID; preserving the worktree/tasktmp for manual inspection or retry." >&2
          return 1
        fi
        continue
      fi
      # Only the exact process the scan proved is ever tracked for a signal.
      if ! task_owned_contains "$pid" "$identity"; then
        echo "REFUSED: leaked process $pid changed identity between its ownership proof and its signal for $ID; preserving the worktree/tasktmp for manual inspection or retry." >&2
        return 1
      fi
      tracked_pids+=("$pid")
      tracked_identities+=("$identity")
    done <<EOF
$pids
EOF
    if [ "${#tracked_pids[@]}" -eq 0 ]; then
      pass=$((pass + 1))
      continue
    fi
    if ! task_pids_under_roots "$@"; then
      echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($TASK_PIDS_ERROR); preserving the worktree/tasktmp for manual inspection or retry." >&2
      return 1
    fi
    current_pids=$TASK_PIDS
    echo "teardown: reaping leaked $label process(es) for $ID: $(printf '%s' "$pids" | tr '\n' ' ')" >&2
    for i in "${!tracked_pids[@]}"; do
      pid=${tracked_pids[$i]}
      identity=${tracked_identities[$i]}
      if task_pid_list_contains "$current_pids" "$pid" \
         && task_process_identity_matches "$pid" "$identity"; then
        if task_record_process_signal "$pid" "$identity" TERM; then
          :
        else
          [ "$?" -ne 2 ] || continue
          echo "REFUSED: cannot durably record leaked process $pid identity for $ID; preserving the worktree/tasktmp without signalling it." >&2
          return 1
        fi
        task_process_identity_matches "$pid" "$identity" || continue
        # The ownership proof is checked last, right before the signal: only a
        # recorded parent-chain proof of this pid and birth identity counts.
        if ! task_owned_contains "$pid" "$identity"; then
          echo "REFUSED: leaked process $pid has no recorded parent-chain proof that it belongs to $ID before its signal; preserving the worktree/tasktmp without signalling it." >&2
          return 1
        fi
        kill -TERM "$pid" 2>/dev/null || true
      fi
    done
    sleep 1
    if ! task_pids_under_roots "$@"; then
      echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($TASK_PIDS_ERROR); preserving the worktree/tasktmp for manual inspection or retry." >&2
      return 1
    fi
    current_pids=$TASK_PIDS
    remaining_pids=()
    remaining_identities=()
    for i in "${!tracked_pids[@]}"; do
      pid=${tracked_pids[$i]}
      identity=${tracked_identities[$i]}
      if task_pid_list_contains "$current_pids" "$pid" \
         && task_process_identity_matches "$pid" "$identity"; then
        remaining_pids+=("$pid")
        remaining_identities+=("$identity")
      fi
    done
    if [ "${#remaining_pids[@]}" -gt 0 ]; then
      echo "teardown: force-killing leaked $label process(es) for $ID: ${remaining_pids[*]}" >&2
      if ! task_pids_under_roots "$@"; then
        echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($TASK_PIDS_ERROR); preserving the worktree/tasktmp for manual inspection or retry." >&2
        return 1
      fi
      current_pids=$TASK_PIDS
      for i in "${!remaining_pids[@]}"; do
        pid=${remaining_pids[$i]}
        identity=${remaining_identities[$i]}
        if task_pid_list_contains "$current_pids" "$pid" \
           && task_process_identity_matches "$pid" "$identity"; then
          if task_record_process_signal "$pid" "$identity" KILL; then
            :
          else
            [ "$?" -ne 2 ] || continue
            echo "REFUSED: cannot durably record leaked process $pid identity for $ID; preserving the worktree/tasktmp without force-killing it." >&2
            return 1
          fi
          task_process_identity_matches "$pid" "$identity" || continue
          # The ownership proof is checked last, right before the signal: only a
          # recorded parent-chain proof of this pid and birth identity counts.
          if ! task_owned_contains "$pid" "$identity"; then
            echo "REFUSED: leaked process $pid has no recorded parent-chain proof that it belongs to $ID before its signal; preserving the worktree/tasktmp without force-killing it." >&2
            return 1
          fi
          kill -KILL "$pid" 2>/dev/null || true
        fi
      done
    fi
    pass=$((pass + 1))
  done
  if ! task_pids_under_roots "$@"; then
    echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($TASK_PIDS_ERROR); preserving the worktree/tasktmp for manual inspection or retry." >&2
    return 1
  fi
  [ -z "$TASK_PIDS" ] && return 0
  echo "REFUSED: leaked $label processes for $ID remain after $max_passes reap attempts; preserving the worktree/tasktmp for manual inspection or retry." >&2
  return 1
}

# --copy dispatch: every landed-work and process helper the by-path mode reuses
# is defined above, and the record-driven teardown was skipped at its guard.
if [ -n "$TEARDOWN_BY_PATH" ]; then
  teardown_by_path_main
  exit $?
fi

# A Docker compose working directory inside a nested lane (a linked worktree
# under the task's root) belongs to that lane's task, not to this one. A path
# that cannot be classified is left alone.
fm_task_docker_path_excluded() {  # <root> <path>
  local lane
  [ "$1" != "$2" ] || return 1
  lane=$(task_nested_lane_for_path "$1" "$2") || return 0
  [ -n "$lane" ]
}

# The shared Supabase stack's project_id from <project>/supabase/config.toml,
# printed, or nothing when the project has no such file; refuses, naming
# <task-id>, when the file is there but its project_id cannot be read.
teardown_supabase_project_id() {  # <task-id> <project>
  [ -n "$2" ] && { [ -e "$2/supabase/config.toml" ] || [ -L "$2/supabase/config.toml" ]; } || return 0
  python3 - "$2/supabase/config.toml" <<'PY' || {
import sys
import tomllib
with open(sys.argv[1], "rb") as config:
    project = tomllib.load(config).get("project_id")
if not isinstance(project, str) or not project or any(c.isspace() for c in project):
    raise SystemExit("invalid Supabase project_id")
print(project)
PY
    echo "error: cannot identify the shared Supabase stack for $1; retaining task records" >&2
    return 1
  }
}

# The refusals of teardown_docker_stacks below that the state at entry already
# decides, checked read-only before the first lease, marker or endpoint close:
# the project's Supabase config, and the list of local Firstmate homes whose
# task records the cleanup must read. Docker cleanup itself still runs, and
# still refuses, in its place.
teardown_docker_stacks_preflight() {  # <task-id> <meta>
  command -v docker >/dev/null 2>&1 || return 0
  if ! fm_local_firstmate_state_dirs "$STATE"; then
    TEARDOWN_PREFLIGHT_ERROR=$FM_LOCAL_FIRSTMATE_ERROR
    return 1
  fi
  teardown_supabase_project_id "$1" "$(meta_value "$2" project)" >/dev/null
}

# Gathers what bin/fm-task-docker-lib.sh needs from this home and every local
# home - the other live task ids (a longer one claims its own prefixed names,
# the same id elsewhere makes the id ambiguous) and the task's path roots - then
# lets it remove the stacks this task owns.
teardown_docker_stacks() {
  local ID=$1 META=$2 STATE=$3 reassigned=$4 PROJ WT
  local state_dir other other_id siblings="" ambiguous=0 canon protected="" scan_limit scan_end
  local -a roots
  roots=()
  command -v docker >/dev/null 2>&1 || return 0
  WT=$(meta_value "$META" worktree)
  PROJ=$(meta_value "$META" project)
  fm_local_firstmate_state_dirs "$STATE" || {
    echo "REFUSED: $FM_LOCAL_FIRSTMATE_ERROR; nothing was changed" >&2
    return 1
  }
  teardown_scan_window_to scan_limit scan_end
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for other in "$state_dir"/*.meta; do
      [ -f "$other" ] || continue
      teardown_scan_deadline_check "$scan_end" "$scan_limit" "the docker-stack walk for task $ID"
      [ "${other##*/}" = "${META##*/}" ] && [ "$other" -ef "$META" ] && continue
      other_id=$(basename "$other" .meta)
      [ "$other_id" != "$ID" ] || ambiguous=1
      siblings="$siblings $other_id"
    done
  done
  if [ "$(meta_value "$META" kind)" != secondmate ] && [ "$reassigned" != 1 ] && [ -n "$WT" ]; then
    if canon=$(task_canonical_path "$WT" 2>/dev/null); then
      roots+=("$canon")
    fi
  fi
  if [ "${#roots[@]}" -gt 0 ]; then
    TASK_PIDS_FAILED_DIR=
    TASK_PIDS_ERROR=
    if ! task_registered_lanes_under_roots "${roots[@]}"; then
      echo "error: cannot establish nested worktree lanes for $ID${TASK_PIDS_ERROR:+ ($TASK_PIDS_ERROR: $TASK_PIDS_FAILED_DIR)}; retaining task records" >&2
      return 1
    fi
  fi
  protected=$(teardown_supabase_project_id "$ID" "$PROJ") || return 1
  fm_task_docker_cleanup "$ID" "$siblings" "$ambiguous" "$protected" "$META" ${roots[@]+"${roots[@]}"}
}


# Fix 3 (see script header): "label<TAB>root" for a no-mistakes daemon launch
# agent plist, from its Label and the `--root` of its `daemon run` arguments.
# Fails for anything that is not that exact, parsable shape.
nm_launch_agent_fields() {  # <plist>
  perl -e '
    local $/;
    my $x = <STDIN>;
    my ($label) = $x =~ m{<key>Label</key>\s*<string>([^<]*)</string>} or exit 1;
    $x =~ m{<key>ProgramArguments</key>\s*<array>(.*?)</array>}s or exit 1;
    my @a = $1 =~ m{<string>([^<]*)</string>}g;
    my $root;
    for my $i (0 .. $#a - 3) {
      next unless $a[$i] eq "daemon" && $a[$i + 1] eq "run" && $a[$i + 2] eq "--root";
      $root = $a[$i + 3];
      last;
    }
    defined $root && length $root or exit 1;
    my %e = (amp => "&", lt => "<", gt => ">", quot => "\"", apos => "\x27");
    for ($label, $root) { s/&(amp|lt|gt|quot|apos);/$e{$1}/g }
    exit 1 if $label =~ /[^A-Za-z0-9._-]/ || $root =~ /[\t\n\r]/;
    print "$label\t$root\n";
  ' < "$1"
}

# Fix 3: apply the script header's private-agent ownership and retirement
# contract before process reaping.
retire_task_private_nm_launch_agents() {  # <worktree>
  local wt=$1 dir plist label root canon_wt canon_root fields uid lane
  dir=${FM_LAUNCH_AGENTS_DIR:-${HOME:-}/Library/LaunchAgents}
  [ -d "$dir" ] || return 0
  canon_wt=$(task_canonical_path "$wt") || return 0
  if ! task_registered_lanes_under_roots "$canon_wt"; then
    echo "REFUSED: cannot establish nested worktree ownership under $canon_wt; preserving the launch agents and task $ID." >&2
    return 1
  fi
  uid=$(id -u)
  for plist in "$dir"/com.kunchenguid.no-mistakes.daemon.*.plist; do
    [ -f "$plist" ] || [ -L "$plist" ] || continue
    # A symlinked plist is read through its target: launchd loads it, so an
    # agent it names is judged like any other, and one whose target cannot be
    # read or parsed cannot be shown to point outside the copy, so it refuses.
    if ! fields=$(nm_launch_agent_fields "$plist"); then
      if [ -L "$plist" ]; then
        echo "REFUSED: no-mistakes launch agent plist $plist is a symbolic link to $(readlink "$plist" 2>/dev/null || printf '<unreadable>') whose target cannot be read or parsed, so whether its agent is rooted in $ID's copy cannot be decided; teardown neither unloads nor archives it and keeps the copy. Repair or remove the link $plist, then rerun teardown." >&2
        return 1
      fi
      echo "teardown: leaving unreadable no-mistakes launch agent $plist as found; its root cannot be proven to be $ID's" >&2
      continue
    fi
    label=${fields%%$'\t'*}
    root=${fields#*$'\t'}
    # A symlinked plist is judged by its target's content alone: a Label that
    # differs from the link's name never skips it.
    [ -L "$plist" ] || [ "$plist" = "$dir/$label.plist" ] || continue
    case "$root" in /*) ;; *) continue ;; esac
    canon_root=$(perl -MCwd=abs_path -e '
      my $path = "/";
      for my $part (split m{/+}, $ARGV[0]) {
        next if $part eq "" || $part eq ".";
        if ($part eq "..") {
          $path =~ s{/[^/]+$}{};
          $path = "/" if $path eq "";
          next;
        }
        my $next = ($path eq "/" ? "" : $path) . "/$part";
        if (-d $next) {
          $path = abs_path($next);
          defined $path or exit 1;
        } else {
          exit 1 if -e $next || -l $next;
          $path = $next;
        }
      }
      print "$path\n";
    ' "$root") || continue
    case "$canon_root" in "$canon_wt"|"$canon_wt"/*) ;; *) continue ;; esac
    if ! lane=$(task_nested_lane_for_path "$canon_wt" "$canon_root"); then
      echo "REFUSED: cannot classify the worktree holding no-mistakes launch agent $label's root $canon_root; preserving the launch agent and task $ID." >&2
      return 1
    fi
    [ -z "$lane" ] || continue
    # A root inside the copy says where the agent's daemon works, not who
    # created it, and no Firstmate record names the agents a task created, so
    # its bootout is never this teardown's to take: an independently managed
    # service could have that root. Nothing is unloaded or moved.
    echo "REFUSED: no-mistakes launch agent $label ($plist) has its daemon root $root inside $ID's copy, but no record of $ID proves the task created it, so teardown neither unloads nor archives it and keeps the copy. If it is this task's private agent, stop it yourself (launchctl bootout gui/$uid/$label, then move $plist aside) and rerun teardown; if it is another owner's service, leave it and move its root out of the copy first." >&2
    return 1
  done
}


# The task's own live slot, canonicalized, or empty when this record has no slot
# to release (a secondmate home, a record with no worktree=, or a path that is
# already gone). Every slot-ownership check below is scoped to that value, so a
# record with nothing live to return skips them rather than refusing.
teardown_live_slot_path() {
  [ "$KIND" != secondmate ] || return 1
  fm_treehouse_pool_slot "$PROJ" "$WT" || return 1
  fm_task_copy_canonical_dir "$WT"
}


require_exclusive_worktree_slot_record() {
  local record_meta=$1 record_id=$2 record_state=$3 worktree=$4 slot
  slot=$(fm_task_copy_canonical_dir "$worktree") || return 0
  # A reassigned slot is untouched: refusing its scan would strand the stale
  # record and block the claimant's own teardown.
  fm_treehouse_slot_owner_state "$slot" "$record_id"
  [ "$FM_TREEHOUSE_SLOT_OWNER" != other ] || return 0
  require_cleanup_copy_clearance "$record_meta" "$record_id" "$record_state" "$slot" 1 slot
}

require_exclusive_task_worktree_slot() {
  local slot
  slot=$(teardown_live_slot_path) || return 0
  require_exclusive_worktree_slot_record "$META" "$ID" "$STATE" "$slot"
}

# The refusal of a copy-clearance scan that ran past its deadline: one text for the scan's per-record
# check and for its inner pass. The caller returns 1 right after it.
teardown_clearance_deadline_refuse() {  # <task-id> <limit>
  echo "REFUSED: the copy-clearance scan for task $1 ran past its ${2}s scan deadline (FM_TEARDOWN_SCAN_DEADLINE_SECS) while holding the project lock, so it released the lock without changing anything; retry the teardown" >&2
}

require_cleanup_copy_clearance() {
  local record_meta=$1 record_id=$2 record_state=$3 target=$4 allow_current=${5:-0} target_kind=${6:-}
  local canonical state_dir other_meta line field copy copy_real copy_common retiring i owner_home keep_current overlaps own skipped
  local -a rec_lines=()
  local rec_kind wt_real
  local scan_limit=600 scan_end=0 released
  fm_task_copy_canonical_dir_to canonical "$target" || return 0
  # A scan that holds a project lock is bounded, whichever lock it is (this teardown's own, or a
  # child lock of a forced secondmate teardown; teardown_project_lock_held): it reads every task
  # record of every local home, and a spawn or another teardown waits on that lock for as long as
  # it runs. Past the deadline, checked before each record (a pure-bash scan cannot be interrupted),
  # it refuses. The scan only reads, and it sits where its other refusals do, so a refusal here
  # leaves exactly what they leave: nothing was changed by the scan, the EXIT trap releases the
  # lock, and a retry is safe. No process is signalled. The value is read once per scan.
  teardown_scan_window_to scan_limit scan_end
  # A retiring secondmate's own registered home that is already gone holds
  # nothing to lose, so it alone is not a reason to refuse; every other home
  # the walk cannot prove still refuses.
  fm_local_firstmate_state_dirs "$record_state" tolerant
  for skipped in ${FM_LOCAL_FIRSTMATE_SKIPPED[@]+"${FM_LOCAL_FIRSTMATE_SKIPPED[@]}"}; do
    if [ "$KIND" = secondmate ] && [ -n "${HOME_PATH:-$WT}" ] && [ ! -e "${HOME_PATH:-$WT}" ] \
       && [ ! -L "${HOME_PATH:-$WT}" ] \
       && [ "$skipped" = "registered local Firstmate home is unavailable: ${HOME_PATH:-$WT}" ]; then
      continue
    fi
    echo "REFUSED: $skipped; nothing was changed" >&2
    return 1
  done
  for state_dir in "${DESCENDANT_TASK_STATES[@]+"${DESCENDANT_TASK_STATES[@]}"}"; do
    FM_LOCAL_FIRSTMATE_STATES+=("$state_dir")
  done
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for other_meta in "$state_dir"/*.meta; do
      [ -f "$other_meta" ] && [ ! -L "$other_meta" ] || continue
      if [ "$scan_end" -gt 0 ] && [ "$SECONDS" -ge "$scan_end" ]; then
        teardown_clearance_deadline_refuse "$record_id" "$scan_limit"
        return 1
      fi
      retiring=0
      own=0
      if [ "${other_meta##*/}" = "${record_meta##*/}" ] && [ "$other_meta" -ef "$record_meta" ]; then
        own=1
      fi
      if [ "$allow_current" != 0 ]; then
        if [ "$own" = 1 ]; then
          retiring=1
        elif [ "$KIND" = secondmate ]; then
          if [ "${other_meta##*/}" = "${META##*/}" ] && [ "$other_meta" -ef "$META" ]; then
            retiring=1
          fi
          for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
            if [ "${other_meta##*/}" = "${DESCENDANT_TASK_IDS[$i]}.meta" ] \
               && [ "$other_meta" -ef "${DESCENDANT_TASK_STATES[$i]}/${DESCENDANT_TASK_IDS[$i]}.meta" ]; then
              if [ "$allow_current" = home ]; then
                retiring=1
              elif fm_meta_get_to rec_kind "$other_meta" kind; [ "$rec_kind" = secondmate ]; then
                fm_meta_get_to owner_home "$other_meta" home
                [ -n "$owner_home" ] || fm_meta_get_to owner_home "$other_meta" worktree
                case "$record_state" in "$owner_home"/state|"$owner_home"/*/state) retiring=1 ;; esac
              fi
            fi
          done
        fi
      fi
      keep_current=0
      if [ "$retiring" = 1 ] && [ "$allow_current" = home ] \
         && teardown_preserves_reassociated_copy "$other_meta" \
           "$(fm_meta_get "$other_meta" kind)" "$(fm_backend_of_meta "$other_meta")" \
           "$(fm_meta_get "$other_meta" project)" "$(fm_meta_get "$other_meta" worktree)"; then
        keep_current=1
      fi
      # The record's paths are read by pure bash into an array (bin/fm-task-copy-lib.sh):
      # a process substitution per record kept one pipe fd open per record until this
      # function returned, and Bash 3.2 faulted in its next fork once a pipe reached fd 256.
      fm_task_copy_record_paths_to "$other_meta"
      rec_lines=(${FM_TASK_COPY_RECORD_PATHS[@]+"${FM_TASK_COPY_RECORD_PATHS[@]}"})
      for line in ${rec_lines[@]+"${rec_lines[@]}"}; do
        field=${line%% *}
        if [ "$retiring" = 1 ] && [ "$field" != prior_worktree ]; then
          [ "$keep_current" = 1 ] || continue
        fi
        # The task's own prior copies never refuse its own slot cleanup here:
        # teardown_nested_slot proves each one a return would
        # sweep away, and a cleanup that returns nothing touches none of them.
        if [ "$own" = 1 ] && [ "$field" = prior_worktree ] \
           && [ "$target_kind" = slot ] && [ "$record_meta" = "$META" ]; then
          continue
        fi
        copy=${line#* }
        fm_task_copy_canonical_dir_to copy_real "$copy" || continue
        # Returning a pool slot (target_kind=slot) refuses another ordinary
        # task's current worktree= only on an exact path match, as origin/main
        # does: the return resets that one slot and never removes a copy that
        # merely sits inside it. Every other cleanup target is removed
        # outright; home=, prior_worktree= and a secondmate's worktree= (its
        # home) name custody no teardown may sweep away, so they keep the
        # component-aware overlap.
        overlaps=0
        fm_meta_get_to rec_kind "$other_meta" kind
        if [ "$target_kind" = slot ] && [ "$field" = worktree ] && [ "$retiring" = 0 ] \
           && [ "$rec_kind" != secondmate ] && [ "$own" = 0 ]; then
          [ "$canonical" != "$copy_real" ] || overlaps=1
        elif fm_task_copy_paths_overlap "$canonical" "$copy_real"; then
          overlaps=1
        fi
        # A record reassociated off this slot root into its own copy nested in
        # it no longer owns the root, so naming it as prior_worktree= does not
        # keep this task from removing its own copy (the proof is
        # fm_task_copy_prior_root_released's).
        if [ "$overlaps" = 1 ] && [ "$field" = prior_worktree ] && [ "$own" = 0 ] \
           && [ "$KIND" != secondmate ] && [ "$record_meta" = "$META" ] \
           && fm_task_copy_canonical_dir_to wt_real "$WT" 2>/dev/null && [ "$canonical" = "$wt_real" ]; then
          # The inner pass reads every record again, so it ends where this scan must end (status 3).
          released=0
          FM_TASK_COPY_SCAN_END=$scan_end
          fm_task_copy_prior_root_released "$other_meta" "$copy_real" "$canonical" "$record_meta" \
            "${FM_LOCAL_FIRSTMATE_STATES[@]}" || released=$?
          FM_TASK_COPY_SCAN_END=0
          case "$released" in
            0) overlaps=0 ;;
            3)
              teardown_clearance_deadline_refuse "$record_id" "$scan_limit"
              return 1
              ;;
          esac
        fi
        if [ "$overlaps" = 1 ] \
           && ! fm_task_copy_ancestor_current "$other_meta" "$record_state" "$field" "$copy_real" "$canonical"; then
          echo "REFUSED: task $record_id's cleanup target $canonical is also task $(basename "$other_meta" .meta)'s recorded $field ($copy_real); preserved $field custody overlaps it, so nothing was changed - not even with --force." >&2
          return 1
        fi
        # Git's answer goes through a file, not a command substitution: Bash 3.2 does not act on SIGTERM
        # while it reads a command substitution's pipe, so a git that ignored SIGTERM would hold this
        # teardown, and the project lock it holds here, past the signal. A foreground command is waited
        # for with the signal handled, so the EXIT trap runs at once.
        if [ -z "$TEARDOWN_SCAN_TMP" ] && ! TEARDOWN_SCAN_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-teardown-scan.XXXXXX"); then
          TEARDOWN_SCAN_TMP=
          echo "REFUSED: task $record_id's copy-clearance scan could not create its scratch file under ${TMPDIR:-/tmp}, so no other holder of $canonical is proved absent; nothing was changed; fix the directory (or TMPDIR) and retry the teardown" >&2
          return 1
        fi
        copy_common=
        git -C "$copy_real" rev-parse --path-format=absolute --git-common-dir > "$TEARDOWN_SCAN_TMP" 2>/dev/null \
          && IFS= read -r copy_common < "$TEARDOWN_SCAN_TMP" || copy_common=
        if [ -z "$copy_common" ] || ! fm_task_copy_canonical_dir_to copy_common "$copy_common"; then
          continue
        fi
        fm_task_copy_paths_overlap "$canonical" "$copy_common" || continue
        echo "REFUSED: task $record_id's cleanup target $canonical overlaps Git common-dir storage $copy_common for task $(basename "$other_meta" .meta)'s recorded $field ($copy_real); preserved $field custody overlaps it, so nothing was changed - not even with --force." >&2
        return 1
      done
    done
  done
  return 0
}

# Positive slot ownership, read from the claim the task that took the slot wrote
# into the slot itself (bin/fm-wake-lib.sh owns the claim and its states).
#
# For a slot this task still claims, or one with no claim, the record scan above
# proves that no OTHER task record names it. It cannot prove that THIS record is
# not the stale one, because the task that took the slot next may leave no record
# this scan can reach: its own worker may have exited and its record been cleaned
# up, or it may belong to a home this machine does not register. The claim closes that gap from the other side - it names the
# task that actually took the slot, and it is written under the same project lock
# that allocates it - so a claim naming another task is proof the slot was
# reassigned after this record was written.
#
# A claim naming another task does not refuse: it means the slot is no longer
# this task's, so the record's own cleanup proceeds and every slot step is
# skipped (see the script header for why refusing would strand the record and
# why skipping discards nothing). Returns TEARDOWN_SLOT_REASSIGNED_RC for that
# state so each caller gates its slot steps on one determination; the claimant
# stays in FM_TREEHOUSE_SLOT_OWNER_ID and FM_TREEHOUSE_SLOT_OWNER_HOME.
#
# An absent claim proceeds as the slot's owner: a slot taken before claims
# existed, or already returned to the pool, carries none, and refusing those
# would strand every task in flight across the change for no evidence at all.
# Those keep exactly the record-scan protection they had before.
TEARDOWN_SLOT_REASSIGNED_RC=3
require_owned_worktree_slot_record() {  # <task-id> <worktree>
  local record_id=$1 worktree=$2 marker
  fm_treehouse_slot_owner_state "$worktree" "$record_id"
  case "$FM_TREEHOUSE_SLOT_OWNER" in
    mine|absent) return 0 ;;
    other)
      echo "warning: task $record_id's recorded worktree $worktree was reassigned to task $FM_TREEHOUSE_SLOT_OWNER_ID${FM_TREEHOUSE_SLOT_OWNER_HOME:+ (home $FM_TREEHOUSE_SLOT_OWNER_HOME)}, which claimed that pool slot after this record was written; that slot is no longer $record_id's, so its processes, copy, and claim are left untouched and only $record_id's own cleanup runs." >&2
      return "$TEARDOWN_SLOT_REASSIGNED_RC"
      ;;
  esac
  marker=$(fm_treehouse_slot_owner_marker "$worktree" 2>/dev/null) || marker="beside $worktree"
  echo "REFUSED: task $record_id's recorded worktree $worktree carries a slot-owner claim that cannot be read, so the slot cannot be proved to still be this task's; nothing was changed - not even with --force." >&2
  echo "Inspect or repair the claim file at $marker (task= and home= lines), then re-run teardown." >&2
  return 1
}

TEARDOWN_SLOT_REASSIGNED=0
TEARDOWN_SLOT_REASSIGNED_TO=
TEARDOWN_SLOT_REASSIGNED_HOME=

# The slot claim answers two questions that must stay separate. This one is
# whether this teardown may still administer the pool slot enclosing a nested
# current copy: when it may not, nothing in that slot is reserved, returned or
# released, and the early proof's derivations are redone from the record as if
# the claim had never named this task. Whether the copy at WT and its runtime
# are this task's own is the other, teardown_owns_worktree.
teardown_release_enclosing_slot() {
  local line
  TEARDOWN_RESERVED_SLOT=
  TEARDOWN_ENCLOSING_SLOT=$TEARDOWN_RECORD_SLOT
  TEARDOWN_RETURN_SLOT=
  TEARDOWN_NESTED_COPIES=()
  TEARDOWN_PROOF_COPIES=()
  TEARDOWN_PRIOR_COPIES=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      prior_worktree=?*) TEARDOWN_PRIOR_COPIES+=("${line#prior_worktree=}") ;;
    esac
  done < "$META"
  teardown_nested_slot prove
}

require_owned_task_worktree_slot() {
  local slot=${1:-} rc=0
  if [ -z "$slot" ]; then
    slot=$(teardown_live_slot_path) || return 0
  fi
  require_owned_worktree_slot_record "$ID" "$slot" || rc=$?
  case "$rc" in
    0) return 0 ;;
    "$TEARDOWN_SLOT_REASSIGNED_RC")
      if teardown_live_slot_path >/dev/null; then
        TEARDOWN_SLOT_REASSIGNED=1
        TEARDOWN_SLOT_REASSIGNED_TO=$FM_TREEHOUSE_SLOT_OWNER_ID
        TEARDOWN_SLOT_REASSIGNED_HOME=$FM_TREEHOUSE_SLOT_OWNER_HOME
        TEARDOWN_RESERVED_SLOT=
      else
        teardown_release_enclosing_slot || return 1
      fi
      return 0
      ;;
  esac
  return 1
}

# A non-forcing cleanup sharing a slot with another ordinary root record
# retires only this record, using the reassigned-slot path. This record may
# name the root or a nested copy. Nothing under the slot is inspected for
# disposal or touched; completion is proved independently below. A root record
# whose claim already names another task keeps require_owned_task_worktree_slot's
# determination and never enters this route.
TEARDOWN_SLOT_SHARED=0
TEARDOWN_SHARED_SLOT=
TEARDOWN_SHARED_LEASE_HOLDER=
require_shared_task_worktree_slot() {
  local slot state_dir other_meta copy kind marker holder i last scan_limit scan_end
  local -a sharers=() sharer_metas=()
  [ "$FORCE" != --force ] || return 0
  teardown_owns_worktree || return 0
  slot=$(teardown_live_slot_path) || {
    [ "$KIND" != secondmate ] || return 0
    copy=$(fm_task_copy_canonical_dir "$WT") || return 0
    slot=$(fm_task_copy_enclosing_pool_slot "$PROJ" "$copy") || return 0
  }
  fm_local_firstmate_state_dirs "$STATE" || {
    echo "REFUSED: $FM_LOCAL_FIRSTMATE_ERROR; nothing was changed" >&2
    return 1
  }
  teardown_scan_window_to scan_limit scan_end
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for other_meta in "$state_dir"/*.meta; do
      [ -f "$other_meta" ] && [ ! -L "$other_meta" ] || continue
      teardown_scan_deadline_check "$scan_end" "$scan_limit" "the shared-slot walk for task $ID"
      [ "${other_meta##*/}" = "${META##*/}" ] && [ "$other_meta" -ef "$META" ] && continue
      kind=$(fm_meta_get "$other_meta" kind)
      case "$kind" in ''|ship|scout) ;; *) continue ;; esac
      copy=$(fm_task_copy_canonical_dir "$(fm_meta_get "$other_meta" worktree)") || continue
      [ "$copy" = "$slot" ] || continue
      sharers+=("$(basename "$other_meta" .meta)")
      sharer_metas+=("$other_meta")
    done
  done
  [ "${#sharers[@]}" -gt 0 ] || return 0
  fm_treehouse_slot_owner_state "$slot" "$ID"
  case "$FM_TREEHOUSE_SLOT_OWNER" in
    mine|absent)
      # Until reassociation, root-only records do not trigger the allocation
      # guard for nested current copies. Keep Treehouse itself from handing
      # out this slot throughout that interval, not just during our lock.
      # A slot in a superseded pool folder with one remaining record is leased
      # by its exact path for that record, as its lease remedy would hold it,
      # after every refusal check (TEARDOWN_SHARED_LEASE_HOLDER).
      if ! fm_task_copy_pool_slot_held "$slot" \
          && { [ "$FM_TASK_COPY_SLOT_STATE" != unleased ] \
            || fm_task_copy_slot_in_current_pool "$PROJ" "$slot" "$FM_TASK_COPY_SLOT_NAME" \
            || [ "$FM_TASK_COPY_POOL_CURRENCY" != superseded ] || [ "${#sharers[@]}" -ne 1 ] \
            || ! teardown_lease_path_supported "$slot"; }; then
        holder='<remaining-task>'
        [ "${#sharers[@]}" -ne 1 ] || holder="'${sharers[0]}'"
        echo "REFUSED: shared pool slot $slot $FM_TASK_COPY_SLOT_REASON; prove a durable lease before retiring its claimant's record, so another allocation cannot reset the remaining copies before reassociation. Nothing was changed." >&2
        case "$FM_TASK_COPY_SLOT_STATE" in
          unleased)
            if [ "$FM_TASK_COPY_POOL_CURRENCY" = current ]; then
              echo "Hold it in place without touching its contents: (cd '$PROJ' && treehouse lease '$FM_TASK_COPY_CURRENT_SLOT_NAME' --lease-holder $holder)" >&2
            elif [ "$FM_TASK_COPY_POOL_CURRENCY" = superseded ]; then
              echo "Hold it in place by its exact path without touching its contents ($(teardown_treehouse_lease_floor_label)): (cd '$PROJ' && treehouse lease --path '$slot' --lease-holder $holder)" >&2
            else
              echo "Hold it in place without touching its contents, once treehouse status run from '$PROJ' lists $slot (a lease takes a slot name and resolves it in the current pool only): (cd '$PROJ' && treehouse lease '$FM_TASK_COPY_SLOT_NAME' --lease-holder $holder)" >&2
            fi
            ;;
          recovered)
            echo "The installed Treehouse has no supported non-forcing route to replace this recovered-state lease: treehouse lease refuses an already-leased slot. Do not return it to change the lease while copies remain." >&2
            echo "Inspect with (cd '$PROJ' && treehouse status); report the slot $slot, state file $FM_TASK_COPY_POOL_STATE_FILE, recovered lease holder, and treehouse --version to firstmate for operator recovery. Keep all task records and copies in place." >&2
            ;;
          *)
            echo "Inspect its lease with: (cd '$PROJ' && treehouse status); report why its durable lease cannot be proved before attempting recovery." >&2
            ;;
        esac
        if [ "${#sharers[@]}" -ne 1 ]; then
          echo "Several other root records name this slot; select the live one whose work stays in it as <remaining-task>. Each candidate's last recorded status:" >&2
          for ((i=0; i < ${#sharers[@]}; i++)); do
            last=
            [ ! -f "${sharer_metas[$i]%.meta}.status" ] || last=$(tail -c 65536 "${sharer_metas[$i]%.meta}.status" 2>/dev/null | head -c 65536 | tail -1)
            echo "  ${sharers[$i]}: ${last:-(no status recorded)}" >&2
          done
        fi
        return 1
      fi
      [ "$FM_TASK_COPY_SLOT_STATE" != unleased ] || TEARDOWN_SHARED_LEASE_HOLDER=${sharers[0]}
      TEARDOWN_SLOT_REASSIGNED_TO=${sharers[*]}
      TEARDOWN_SLOT_REASSIGNED_HOME=
      ;;
    other)
      TEARDOWN_SLOT_REASSIGNED_TO=$FM_TREEHOUSE_SLOT_OWNER_ID
      TEARDOWN_SLOT_REASSIGNED_HOME=$FM_TREEHOUSE_SLOT_OWNER_HOME
      ;;
    *)
      marker=$(fm_treehouse_slot_owner_marker "$slot" 2>/dev/null) || marker="beside $slot"
      echo "REFUSED: shared pool slot $slot carries an unreadable owner claim at $marker; nothing was changed." >&2
      return 1
      ;;
  esac
  TEARDOWN_SHARED_SLOT=$slot
  TEARDOWN_SLOT_SHARED=1
  TEARDOWN_SLOT_REASSIGNED=1
  echo "notice: task $ID shares recorded pool slot $slot with task $TEARDOWN_SLOT_REASSIGNED_TO; only the finished task's endpoint and records will retire, and every copy in the slot will stay untouched." >&2
  return 0
}

# Whether the copy at WT, and the runtime inside it, are this task's own. A
# slot claim decides it only when WT is that pool slot itself, or when another
# record shares the slot; a worktree nested in a slot another task claims stays
# this task's own and loses only its slot steps (teardown_release_enclosing_slot).
teardown_owns_worktree() {
  [ "$TEARDOWN_SLOT_REASSIGNED" != 1 ]
}

# A pool return resets the whole slot, so it sweeps away every copy of this
# task that lies inside the slot. Two shapes put one there: a current copy
# nested inside the slot the task still claims (the slot is then its prior copy,
# or a ship's record names no prior copy at all), and a prior copy nested inside
# the slot that is its current copy. Neither refuses outright, because the record
# could then never be retired. Instead each own copy the return would sweep,
# other than the current copy the ordinary landed-work test covers, must be a
# clean worktree root whose HEAD is landed or held in this task's custody
# (refs/fm/custody/<task>/<sha>, bin/fm-custody.sh, held by bin/fm-control.sh reassociate).
# --force does not waive that proof: no captain words cover a prior copy.
#
# teardown_nested_slot is the one owner of that lifecycle, so a re-run after any
# refusal derives its input from the record's branch= and the slot
# teardown_record_enclosing_slot finds from it, never from the nested copy still
# existing:
#   prove    Phase A, no side effects. The slot and every own copy nested in it
#            are clean and landed or anchored, and the claim is this task's.
#   landed   Phase A for a nested copy an earlier teardown already removed: its
#            branch ref, read from the project, passes teardown_landed.
#   retire   Phase B. Conclude parked runs, retire launch agents and reap
#            processes on every root the return sweeps: the current copy, the
#            slot and each nested copy.
#   reprove  The proof again, for a call site that cannot refuse by itself.
#   return   Phase C. Prove again before anything is removed, then remove the
#            nested copies, detach the slot, return it and drop the claim. An
#            ordinary teardown has no nested copy, so only the return remains.
# Sets TEARDOWN_RETURN_SLOT to the slot this teardown returns, TEARDOWN_NESTED_COPIES
# to the proven copies inside it that are removed first, and TEARDOWN_PROOF_COPIES
# to every copy the proof covers. A nested current copy whose enclosing slot this
# task does not claim keeps the ordinary reassociated treatment: nothing of it
# is touched.
TEARDOWN_RETURN_SLOT=
TEARDOWN_NESTED_COPIES=()
TEARDOWN_PROOF_COPIES=()
TEARDOWN_PROOF_OUTCOME="nothing was changed - not even with --force"

# Peer slots. bin/fm-control.sh reassociate can leave two or more live records
# working in their own copies nested in one pool slot, each naming the slot as
# prior_worktree=. Returning that slot would sweep the other records' copies, so
# this teardown removes only its own proven copy: TEARDOWN_PEER_SLOT names the
# slot it leaves and TEARDOWN_RETURN_SLOT stays empty, so nothing slot-wide is
# reaped, reserved, scanned or returned. The slot claim passes to the first
# peer when this task held it, so the last task out finds it its own and returns
# the slot by the ordinary route. Detection reuses the shared proof that those
# records have left the root (fm_task_copy_prior_root_released).
TEARDOWN_PEER_SLOT=
TEARDOWN_PEER_IDS=()
TEARDOWN_PEER_HOMES=()

# Held slots. A task whose own copy passed the landed-work proof closes even when
# foreign copies in its slot hold commits that exist nowhere else or ignored
# files that exist nowhere else
# (bin/fm-teardown-nested-lib.sh owns which copies are held). The slot is
# reserved under a durable lease exactly as an ordinary return reserves it, but
# never returned; its claim and every foreign copy stay exactly as they were, and
# only the task's own nested copies the proof covers go. A held close that cannot
# prove that durable lease refuses before it removes anything; a slot in a
# superseded pool folder is leased by its exact path. teardown_nested_slot
# sets TEARDOWN_HELD_SLOT to that slot while all of this holds and recomputes it
# at each reprove.
TEARDOWN_HELD_SLOT=
# Reproves the slot and refuses when the route it was on changed meanwhile: a
# held close never turns into a slot return, and an ordinary one never into a
# held close, between the proof and the removal.
teardown_reprove_same_route() {
  local was=$TEARDOWN_HELD_SLOT
  teardown_nested_slot reprove || return 1
  if [ -n "$was" ] && [ -z "$TEARDOWN_HELD_SLOT" ]; then
    echo "REFUSED: the foreign copies held in pool slot $was changed since they were proved, so the held close no longer applies. $TEARDOWN_PROOF_OUTCOME." >&2
    return 1
  fi
  if [ -z "$was" ] && [ -n "$TEARDOWN_HELD_SLOT" ]; then
    echo "REFUSED: a foreign copy in pool slot $TEARDOWN_HELD_SLOT changed since the slot was proved, so the slot is not returned. $TEARDOWN_PROOF_OUTCOME." >&2
    return 1
  fi
}

# Names the held foreign copies, once the task record and the task's own nested
# copies are gone, which no rerun can bring back, and before the backlog close
# and the later steps that can still fail. Whatever completion line is printed
# later, these lines were already printed. The held-copy record was written
# before anything was removed (teardown_held_copies_record_or_refuse).
teardown_held_copies_report() {
  local i entry copy copy_q record="$DATA/held-foreign-copies.log" slot=$TEARDOWN_HELD_SLOT slot_q proj_q holder_q return_cmd sweep=
  FM_TASK_COPY_POOL_STATE_FILE=
  FM_TASK_COPY_POOL_STATE_ENTRIES=
  fm_task_copy_pool_slot_held "$slot" >/dev/null 2>&1 || true
  slot_q=$(printf '%q' "$slot")
  proj_q=$(printf '%q' "$PROJ")
  if [ -n "${FM_TASK_COPY_SLOT_HOLDER:-}" ]; then
    holder_q=$(printf '%q' "$FM_TASK_COPY_SLOT_HOLDER")
  else
    holder_q="'<the lease holder that treehouse status shows for the slot>'"
  fi
  return_cmd="(cd $proj_q && treehouse return $slot_q --if-lease-holder $holder_q </dev/null)"
  if [ "${#TEARDOWN_RETAINED[@]}" -gt 0 ]; then
    for copy in "${TEARDOWN_RETAINED[@]}"; do
      echo "notice: own nested copy $(fm_refuse_text "$copy") was kept by Vernant's closeout driver and stays untouched in pool slot $(fm_refuse_text "$slot") under a durable lease; its unique ignored files are in the driver's verified archive and in the preserve $(fm_refuse_text "$(teardown_retained_fields "$(teardown_retained_receipt "$DATA" "$copy")" preserve 2>/dev/null)"), and it is recorded in $(fm_refuse_text "$(teardown_retained_receipt "$DATA" "$copy")")."
    done
    echo "notice: no command removes a creation-locked retained copy today: its release depends on Vernant's closeout driver (owner: the Vernant lane, through Main), and the driver's --execute-cleanup only writes another archive and keeps the tree, so do not run it for this copy; nothing returns the slot automatically."
    [ "${#TEARDOWN_FOREIGN_HELD[@]}" -gt 0 ] || return 0
  fi
  echo "notice: the slot return is deferred: the foreign copies listed below hold work that exists nowhere else, and teardown never deletes, moves or rewrites a foreign copy."
  for i in "${!TEARDOWN_FOREIGN_HELD[@]}"; do
    entry=${TEARDOWN_FOREIGN_HELD[$i]}
    copy=${entry%%$'\t'*}
    copy_q=$(printf '%q' "$copy")
    [ "${TEARDOWN_FOREIGN_HELD_KIND[$i]}" != commits ] || sweep="; the nested task copy sweep, when it is armed, also removes an unlocked copy held for commits once its HEAD is landed, and may release a copy locked by Vernant's creation lock only through Vernant's closeout driver, only when its launcher is gone and every proof passes, including its content proved in the default branch; it never removes an unlocked copy held for unique ignored files"
    echo "notice: held foreign copy $(fm_refuse_text "$copy") stays in pool slot $(fm_refuse_text "$slot"): $(fm_refuse_text "${entry#*$'\t'}")."
    if [ "${TEARDOWN_FOREIGN_HELD_KIND[$i]}" = ignored ]; then
      echo "notice: next step for the owner of $(fm_refuse_text "$copy"): review its ignored files with git -C $copy_q status --ignored and save the ones you need, with any commits only it holds (git -C $copy_q log --oneline HEAD --not --remotes), before the copy is removed in any way, and when no copy is left in the slot return it with $return_cmd."
    else
      echo "notice: next step for the owner of $(fm_refuse_text "$copy"): list the commits only it holds with git -C $copy_q log --oneline HEAD --not --remotes, land them, remove the copy with git -C $slot_q worktree remove $copy_q (a copy locked by Vernant's creation lock goes through scripts/git-stability/closeout_pr.py --cleanup-worktree $copy_q --execute-cleanup, run from the slot), and when no copy is left in the slot return it with $return_cmd."
    fi
  done
  echo "notice: pool slot $slot is reserved under a durable lease and stays claimed, and nothing returns it automatically; a held copy is removed only on the owner's word naming it$sweep."
  echo "notice: each held copy is also listed in $record."
}

# Succeeds when no held-copy record write is needed that could not be made: every
# held copy already has its identical line in the record (the write skips it, so
# a retry needs no append and a read-only record does not stop it), or the record
# resolves to a writable regular file (the shape test the write uses, so a symlink
# to one passes and a directory or dangling symlink does not), or it does not
# exist yet and the nearest existing directory above it is writable. It writes nothing.
teardown_held_copies_record_writable() {
  local record="$DATA/held-foreign-copies.log" dir=$DATA entry missing=0
  [ "${#TEARDOWN_FOREIGN_HELD[@]}" -gt 0 ] || return 0
  for entry in "${TEARDOWN_FOREIGN_HELD[@]}"; do
    teardown_held_copy_recorded "$(fm_refuse_text "$TEARDOWN_HELD_SLOT")" \
      "$(fm_refuse_text "${entry%%$'\t'*}")" "$(fm_refuse_text "${entry#*$'\t'}")" || missing=1
  done
  [ "$missing" = 1 ] || return 0
  teardown_held_copies_record_shape_ok "$record" || return 1
  if [ -e "$record" ] || [ -L "$record" ]; then
    [ -w "$record" ]
    return
  fi
  while [ ! -e "$dir" ] && [ ! -L "$dir" ] && [ "$dir" != / ] && [ -n "$dir" ]; do
    dir=$(dirname "$dir")
  done
  [ -d "$dir" ] && [ -w "$dir" ]
}

# Writes the held-copy record before anything is removed, and refuses the close
# when it cannot, so a close that happened never lacks its inventory. A line
# already there for the same copy is not repeated. With check, it only proves
# the record can be written, before the slot is reserved, and writes nothing.
teardown_held_copies_record_or_refuse() {  # [check]
  [ -n "$TEARDOWN_HELD_SLOT" ] || return 0
  teardown_owns_worktree || return 0
  if [ "${1:-}" = check ]; then
    teardown_held_copies_record_writable && return 0
  else
    teardown_held_copies_record && return 0
  fi
  echo "REFUSED: the held-copy record $DATA/held-foreign-copies.log could not be written, and a held close never closes without its inventory of the foreign copies it leaves; nothing was removed." >&2
  return 1
}
teardown_slot_peers_detect() {  # <slot>
  local slot=$1 target state_dir other_meta line names_slot scan_limit scan_end released
  TEARDOWN_PEER_IDS=()
  TEARDOWN_PEER_HOMES=()
  target=$(fm_task_copy_canonical_dir "$WT" 2>/dev/null) || {
    # A copy an earlier teardown already removed: judge its place by its parent.
    target=$(fm_task_copy_canonical_dir "$(dirname "$WT")" 2>/dev/null) || return 0
    target=$target/$(basename "$WT")
  }
  fm_local_firstmate_state_dirs "$STATE" || return 0
  teardown_scan_window_to scan_limit scan_end
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for other_meta in "$state_dir"/*.meta; do
      [ -f "$other_meta" ] && [ ! -L "$other_meta" ] || continue
      teardown_scan_deadline_check "$scan_end" "$scan_limit" "the peer walk for task $ID"
      [ "${other_meta##*/}" = "${META##*/}" ] && [ "$other_meta" -ef "$META" ] && continue
      names_slot=0
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in prior_worktree=?*) ;; *) continue ;; esac
        [ "$(fm_task_copy_canonical_dir "${line#prior_worktree=}" 2>/dev/null)" != "$slot" ] || names_slot=1
      done < "$other_meta"
      [ "$names_slot" = 1 ] || continue
      released=0
      FM_TASK_COPY_SCAN_END=$scan_end
      fm_task_copy_prior_root_released "$other_meta" "$slot" "$target" "$META" "${FM_LOCAL_FIRSTMATE_STATES[@]}" || released=$?
      FM_TASK_COPY_SCAN_END=0
      [ "$released" != 3 ] || teardown_scan_deadline_refuse "$scan_limit" "the peer walk for task $ID"
      [ "$released" = 0 ] || continue
      TEARDOWN_PEER_IDS+=("$(basename "$other_meta" .meta)")
      TEARDOWN_PEER_HOMES+=("${state_dir%/*}")
    done
  done
}

# Whether <task-id> is one of the peers teardown_slot_peers_detect found.
teardown_slot_peer_named() {  # <task-id>
  local peer
  for peer in ${TEARDOWN_PEER_IDS[@]+"${TEARDOWN_PEER_IDS[@]}"}; do
    [ "$peer" != "$1" ] || return 0
  done
  return 1
}

# This task held the slot's claim and leaves a peer in the slot: hand the claim
# to the first peer, as reassociation claims a root for the first task whose
# copy is nested in it, so the peer's own teardown finds the slot its own. A
# claim already naming a peer, or none, stays as it is.
teardown_peer_claim_handoff() {
  local parent device
  fm_treehouse_slot_owner_state "$TEARDOWN_PEER_SLOT" "$ID"
  [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] || return 0
  # The entry preflight checked the claim's directory only when the claim was
  # this task's then; a claim that became this task's since is checked now.
  if [ "$TEARDOWN_PEER_PARENT_CHECKED" != 1 ]; then
    parent=$(teardown_peer_claim_parent)
    if ! device=$(teardown_device_of "$parent") || [ "$device" != "$TEARDOWN_RUN_DEVICE" ]; then
      echo "error: could not pass pool slot $TEARDOWN_PEER_SLOT's claim to task ${TEARDOWN_PEER_IDS[0]}: $parent is not provably on the filesystem of task $ID's private teardown directory; retaining task $ID's record for a retry" >&2
      exit 1
    fi
  fi
  fm_treehouse_slot_owner_claim "$TEARDOWN_PEER_SLOT" "${TEARDOWN_PEER_IDS[0]}" "${TEARDOWN_PEER_HOMES[0]}" "$TEARDOWN_RUN_DIR" || {
    echo "error: could not pass pool slot $TEARDOWN_PEER_SLOT's claim to task ${TEARDOWN_PEER_IDS[0]}; retaining task $ID's record for a retry" >&2
    exit 1
  }
}

# Removes this task's proven own nested copies that Vernant's creation lock does
# not hold (those the closeout driver already removed are skipped).
teardown_remove_own_nested_copies() {  # <slot-label>
  local copy known root
  for copy in ${TEARDOWN_NESTED_COPIES[@]+"${TEARDOWN_NESTED_COPIES[@]}"}; do
    known=0
    for root in ${TEARDOWN_OWN_RELEASED[@]+"${TEARDOWN_OWN_RELEASED[@]}"}; do
      [ "$root" != "$copy" ] || known=1
    done
    # A copy the closeout driver kept is never removed: the task closes around it.
    ! teardown_copy_retained "$copy" || known=1
    [ "$known" = 0 ] || continue
    git -C "$PROJ" worktree remove --force "$copy" >/dev/null 2>&1 || {
      echo "error: could not remove $ID's nested copy $copy $1; teardown aborted" >&2
      exit 1
    }
  done
}
# A recorded bundle holds only commits: every own copy its cleanup removes
# still needs an ignored-file proof, even when an anchor or landing holds HEAD.
# The returned slot keeps its ignored files, so it needs no such proof.
teardown_bundle_ignored_kept() {  # <copy> <refusal-subject> [proof-outcome]
  local unique bundle=${TEARDOWN_BUNDLE_SWEEP_PROOF:-$TEARDOWN_BUNDLE_ACCEPTED} lock_rc=0
  # A copy Vernant's creation lock holds is released or kept only through
  # teardown_own_copy_dispose, which preserves its ignored files before the driver
  # is asked and, when the driver keeps the copy, checks that preserve against the
  # copy; the bundle's ignored-file refusal is for a copy that would be removed
  # with them unpreserved.
  teardown_copy_lock_file "$1" || lock_rc=$?
  [ "$lock_rc" != 0 ] || return 0
  if unique=$(teardown_preservable_ignored "$1"); then
    [ -n "$unique" ] || return 0
    echo "REFUSED: $2 $1, during cleanup admitted by recorded bundle $bundle, but it holds ignored files no hash record preserves: $(printf '%s' "$unique" | paste -sd ' ' -)${3:+; $3}." >&2
  else
    echo "REFUSED: $2 $1, during cleanup admitted by recorded bundle $bundle, but its ignored files cannot be listed${3:+; $3}." >&2
  fi
  echo "Land that commit, or move those ignored files out of the copy, then re-run teardown." >&2
  return 1
}
teardown_bundle_swept_ignored_kept() {  # <admitted-copy> [proof-outcome]
  local copy
  if [ "$1" != "$TEARDOWN_RETURN_SLOT" ] && [ -d "$1" ]; then
    teardown_bundle_ignored_kept "$1" 'bundle-admitted teardown would remove copy' "${2:-}" || return 1
  fi
  # Preserve the existing force path, including its admitted-copy proof above.
  [ "$FORCE" != "--force" ] || return 0
  for copy in ${TEARDOWN_NESTED_COPIES[@]+"${TEARDOWN_NESTED_COPIES[@]}"}; do
    [ "$copy" != "$1" ] && [ "$copy" != "$TEARDOWN_RETURN_SLOT" ] && [ -d "$copy" ] || continue
    teardown_bundle_ignored_kept "$copy" 'bundle-admitted teardown would remove copy' "${2:-}" || return 1
  done
}
teardown_own_copy_disposable() {  # <canonical-copy>
  local copy=$1 what="recorded prior_worktree" rc=0
  [ "$copy" != "$TEARDOWN_ENCLOSING_SLOT" ] || what="claimed pool slot"
  fm_task_copy_preserve "$PROJ" "$ID" "$copy" 0 \
    ${TEARDOWN_NESTED_COPIES[@]+"${TEARDOWN_NESTED_COPIES[@]}"} || rc=$?
  case "$rc" in
    0) return 0 ;;
    2)
      TEARDOWN_BUNDLE_ACCEPTED=
      if teardown_landed "$copy" HEAD ""; then
        [ -n "$TEARDOWN_BUNDLE_ACCEPTED" ] || return 0
        teardown_bundle_swept_ignored_kept "$copy" "$TEARDOWN_PROOF_OUTCOME"
        return
      fi
      echo "REFUSED: returning pool slot $TEARDOWN_RETURN_SLOT would sweep away task $ID's $what $copy, whose HEAD $FM_TASK_COPY_HEAD is neither landed nor held in custody under refs/fm/custody/$ID/; $TEARDOWN_PROOF_OUTCOME." >&2
      echo "Land that commit, or move the task back to that copy and reassociate again so it is held, then re-run teardown." >&2
      return 1
      ;;
  esac
  echo "REFUSED: returning pool slot $TEARDOWN_RETURN_SLOT would sweep away task $ID's $what $copy, which $FM_TASK_COPY_REASON; $TEARDOWN_PROOF_OUTCOME." >&2
  if [ -n "$FM_TASK_COPY_DIRTY" ]; then
    report_worktree_dirt "$FM_TASK_COPY_DIRTY"
    echo "Commit and land them, or carry them over, then re-run teardown; it proves the copy again." >&2
  fi
  return 1
}

# The stale-lock return's post-cleanup check: one word, because
# teardown_treehouse_return runs it with no arguments. The nested copy is
# already removed by then.
teardown_nested_slot_reprove_after_lock() {
  TEARDOWN_PROOF_OUTCOME="the slot was not returned, but earlier cleanup steps already ran, including removing its nested and foreign copies; --force does not waive this proof"
  teardown_reprove_same_route
}

teardown_nested_slot() {  # prove | landed | decide | retire | reprove | return
  local phase=$1 current prior prior_real copy known root branch teardown_slot post_lock_check hook
  local -a kept=() proofs=() swept=() still=()
  case "$phase" in
    prove)
      [ "$KIND" != secondmate ] || return 0
      TEARDOWN_PEER_SLOT=
      TEARDOWN_PEER_IDS=()
      TEARDOWN_PEER_HOMES=()
      TEARDOWN_HELD_SLOT=
      if [ "$TEARDOWN_SLOT_SHARED" = 1 ]; then
        TEARDOWN_ENCLOSING_SLOT=
        return 0
      fi
      if [ -n "$TEARDOWN_ENCLOSING_SLOT" ]; then
        teardown_slot_peers_detect "$TEARDOWN_ENCLOSING_SLOT"
        fm_treehouse_slot_owner_state "$TEARDOWN_ENCLOSING_SLOT" "$ID"
        # A claim naming a peer that is working in the slot is not a
        # reassignment: the slot is shared, not taken from this task.
        if [ "$FM_TREEHOUSE_SLOT_OWNER" = other ] && teardown_slot_peer_named "$FM_TREEHOUSE_SLOT_OWNER_ID"; then
          :
        elif [ "$FM_TREEHOUSE_SLOT_OWNER" != mine ]; then
          TEARDOWN_PEER_IDS=()
          TEARDOWN_PEER_HOMES=()
          TEARDOWN_ENCLOSING_SLOT=
          case "$FM_TREEHOUSE_SLOT_OWNER" in
            absent|other)
              if [ ! -d "$WT" ]; then
                for prior in ${TEARDOWN_PRIOR_COPIES[@]+"${TEARDOWN_PRIOR_COPIES[@]}"}; do
                  prior_real=$(fm_task_copy_canonical_dir "$prior") || prior_real=$prior
                  case "$prior_real" in
                    "$TEARDOWN_RECORD_SLOT"|"$TEARDOWN_RECORD_SLOT"/*) ;;
                    *) still+=("$prior") ;;
                  esac
                done
                TEARDOWN_PRIOR_COPIES=(${still[@]+"${still[@]}"})
              fi
              ;;
          esac
        fi
      fi
      current=$(fm_task_copy_canonical_dir "$WT") || current=
      if [ -n "$TEARDOWN_ENCLOSING_SLOT" ] && [ "${#TEARDOWN_PEER_IDS[@]}" -gt 0 ]; then
        # Other live records work in this slot: remove only this task's own
        # copy, which the ordinary landed-work test covers, and return nothing.
        TEARDOWN_PEER_SLOT=$TEARDOWN_ENCLOSING_SLOT
        TEARDOWN_RETURN_SLOT=
        TEARDOWN_NESTED_COPIES=(${current:+"$current"})
        TEARDOWN_PROOF_COPIES=()
        teardown_nested_slot reprove || return 1
        return 0
      fi
      if [ -n "$TEARDOWN_ENCLOSING_SLOT" ]; then
        TEARDOWN_RETURN_SLOT=$TEARDOWN_ENCLOSING_SLOT
        require_exclusive_worktree_slot_record "$META" "$ID" "$STATE" "$TEARDOWN_RETURN_SLOT" || return 1
        TEARDOWN_NESTED_COPIES=(${current:+"$current"})
        proofs=("$TEARDOWN_RETURN_SLOT")
      elif ! teardown_owns_worktree || ! TEARDOWN_RETURN_SLOT=$(teardown_live_slot_path); then
        TEARDOWN_RETURN_SLOT=
        return 0
      fi
      for prior in ${TEARDOWN_PRIOR_COPIES[@]+"${TEARDOWN_PRIOR_COPIES[@]}"}; do
        prior_real=$(fm_task_copy_canonical_dir "$prior") || prior_real=$prior
        case "$prior_real" in
          "$TEARDOWN_RETURN_SLOT"|"$TEARDOWN_RETURN_SLOT"/*) ;;
          *) kept+=("$prior") ;;
        esac
      done
      while IFS= read -r prior_real; do
        known=0
        [ "$prior_real" != "$current" ] || known=1
        for copy in ${proofs[@]+"${proofs[@]}"}; do
          [ "$copy" != "$prior_real" ] || known=1
        done
        [ "$known" = 0 ] || continue
        proofs+=("$prior_real")
        TEARDOWN_NESTED_COPIES+=("$prior_real")
      done < <(fm_task_copy_priors_inside "$META" "$TEARDOWN_RETURN_SLOT")
      TEARDOWN_PROOF_COPIES=(${proofs[@]+"${proofs[@]}"})
      teardown_nested_slot reprove || return 1
      TEARDOWN_PRIOR_COPIES=(${kept[@]+"${kept[@]}"})
      ;;
    landed)
      [ -n "$TEARDOWN_RECORD_SLOT" ] && [ ! -d "$WT" ] || return 1
      branch=$(teardown_record_branch)
      git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$branch^{commit}" >/dev/null || return 1
      teardown_landed "$PROJ" "refs/heads/$branch" "$branch"
      ;;
    reprove)
      # A peer that left the slot, or one that arrived, since the proof changes
      # what this teardown may remove, so the proof is taken again.
      if [ -n "$TEARDOWN_PEER_SLOT" ]; then
        teardown_slot_peers_detect "$TEARDOWN_PEER_SLOT"
        if [ "${#TEARDOWN_PEER_IDS[@]}" -eq 0 ]; then
          echo "REFUSED: no other live task works in pool slot $TEARDOWN_PEER_SLOT any more, so task $ID's cleanup is no longer the peer route; re-run bin/fm-teardown.sh $ID. $TEARDOWN_PROOF_OUTCOME." >&2
          return 1
        fi
      fi
      # Foreign copies the library proves are allowed here; an unprovable one is
      # named by the library and refused by the custody check below. When every
      # refused one is a held copy, the slot is not returned, no foreign copy is
      # released, and the custody check is not asked to approve a return.
      TEARDOWN_HELD_SLOT=
      [ -z "$TEARDOWN_RETURN_SLOT" ] || teardown_foreign_copies_prove "$TEARDOWN_RETURN_SLOT"
      if [ -n "$TEARDOWN_RETURN_SLOT" ] && [ "${#TEARDOWN_FOREIGN_HELD[@]}" -gt 0 ] \
          && [ "$TEARDOWN_FOREIGN_REFUSED" = 0 ]; then
        TEARDOWN_HELD_SLOT=$TEARDOWN_RETURN_SLOT
        TEARDOWN_FOREIGN_COPIES=()
        # The held close removes the own nested copies with whatever they hold,
        # and the registered-copy check that would see a separate repository there
        # is not asked, so it is asked here.
        teardown_own_nested_other_repos || return 1
      elif [ -n "$TEARDOWN_RETURN_SLOT" ] && [ "$TEARDOWN_FOREIGN_REFUSED" = 0 ] && teardown_retained_own_present; then
        # An own nested copy the closeout driver kept, unchanged since its record
        # was written, closes the task as a held copy does: the slot stays under
        # its lease, no copy is touched, and the driver is not asked again.
        TEARDOWN_HELD_SLOT=$TEARDOWN_RETURN_SLOT
        TEARDOWN_FOREIGN_COPIES=()
        teardown_own_nested_other_repos || return 1
      elif [ -n "$TEARDOWN_RETURN_SLOT" ]; then
        require_registered_slot_copies "$ID" "$TEARDOWN_RETURN_SLOT" \
          ${TEARDOWN_NESTED_COPIES[@]+"${TEARDOWN_NESTED_COPIES[@]}"} \
          ${TEARDOWN_FOREIGN_COPIES[@]+"${TEARDOWN_FOREIGN_COPIES[@]}"} || return 1
        # This route releases the proved foreign copies, so each one's release
        # must be able to start (a held close releases none).
        teardown_foreign_copies_release_ready || return 1
      fi
      for copy in ${TEARDOWN_PROOF_COPIES[@]+"${TEARDOWN_PROOF_COPIES[@]}"}; do
        [ -d "$copy" ] || [ "$copy" = "$TEARDOWN_RETURN_SLOT" ] || continue
        teardown_own_copy_disposable "$copy" || return 1
      done
      # An own copy Vernant's creation lock holds is released by its driver, so it
      # also needs the release proofs a foreign copy gets.
      [ -z "${TEARDOWN_RETURN_SLOT:-$TEARDOWN_PEER_SLOT}" ] || teardown_own_locked_copies_prove || return 1
      # A foreign bundle can admit cleanup even when every own HEAD is already
      # anchored or landed. Its admission still cannot waive own ignored bytes.
      if [ "$FORCE" != "--force" ] && [ -n "$TEARDOWN_BUNDLE_SWEEP_PROOF" ]; then
        teardown_bundle_swept_ignored_kept "$WT" "$TEARDOWN_PROOF_OUTCOME" || return 1
      fi
      ;;
    decide)
      # The owned-copy part of teardown_decide_before_any_close: the swept roots,
      # their launch agents and every root's holders, decided before any run
      # is aborted, endpoint closed or process signalled.
      swept=("$WT")
      for root in ${TEARDOWN_RETURN_SLOT:+"$TEARDOWN_RETURN_SLOT"} \
          ${TEARDOWN_NESTED_COPIES[@]+"${TEARDOWN_NESTED_COPIES[@]}"}; do
        [ "$root" -ef "$WT" ] || swept+=("$root")
      done
      # An own nested copy whose record says the closeout driver kept it, unchanged since,
      # is not a swept root: nothing here ends a run, retires an agent or signals a process
      # in it. A process found in it through the slot's scan refuses by name instead.
      still=()
      for root in "${swept[@]}"; do
        for copy in ${TEARDOWN_NESTED_COPIES[@]+"${TEARDOWN_NESTED_COPIES[@]}"}; do
          if [ "$root" -ef "$copy" ] && teardown_retained_copy_held "$copy"; then
            echo "teardown: own nested copy $(fm_refuse_text "$copy") was kept by Vernant's closeout driver and is unchanged since; nothing in it is ended or signalled" >&2
            continue 2
          fi
        done
        still+=("$root")
      done
      TEARDOWN_SWEPT=(${still[@]+"${still[@]}"})
      TEARDOWN_SWEPT_SET=1
      still=()
      for root in ${TEARDOWN_SWEPT[@]+"${TEARDOWN_SWEPT[@]}"}; do
        retire_task_private_nm_launch_agents "$root" || return 1
      done
      task_reap_preflight ${TEARDOWN_SWEPT[@]+"${TEARDOWN_SWEPT[@]}"} "$TASK_TMP" || return 1
      ;;
    retire)
      # Fix 1, Fix 3 and Fix 2 of the script header, on every swept root the
      # decision just before this fixed (teardown_decide_before_any_close runs
      # it, and nothing runs between). The reaper's own scans apply the same
      # holder rule again before its signals; the nested copies' queued
      # processes are proved again before theirs.
      [ "${TEARDOWN_SWEPT_SET:-0}" = 1 ] || teardown_nested_slot decide || exit 1
      swept=(${TEARDOWN_SWEPT[@]+"${TEARDOWN_SWEPT[@]}"})
      for root in ${swept[@]+"${swept[@]}"}; do
        conclude_task_no_mistakes_run "$root" || exit 1
      done
      teardown_foreign_procs_retire || exit 1
      reap_task_worktree_processes worktree ${swept[@]+"${swept[@]}"} "$TASK_TMP" || exit 1
      ;;
    return)
      if [ -n "$TEARDOWN_PEER_SLOT" ] || [ -n "$TEARDOWN_HELD_SLOT" ]; then
        # Only this task's own copy goes; the slot and every peer's or held
        # foreign copy stay, and the claim moves to a peer when it was this
        # task's. A held slot keeps its claim as it stands.
        TEARDOWN_PROOF_OUTCOME="earlier cleanup steps already ran, but nothing was removed and the slot keeps its contents; --force does not waive this proof"
        teardown_reprove_same_route || exit 1
        [ ! -d "$WT" ] || require_worktree_teardown_safety
        # The claim moves before any copy goes, so a handoff that refuses
        # leaves every copy in place; a rerun after a later refusal still sees
        # the peer it was handed to as working in the slot.
        [ -z "$TEARDOWN_PEER_SLOT" ] || teardown_peer_claim_handoff
        teardown_own_locked_copies_release || exit 1
        teardown_remove_own_nested_copies "from pool slot ${TEARDOWN_PEER_SLOT:-$TEARDOWN_HELD_SLOT}, which keeps copies that are not this task's"
        return 0
      fi
      if [ -n "$TEARDOWN_ENCLOSING_SLOT" ] || [ "${#TEARDOWN_NESTED_COPIES[@]}" -gt 0 ]; then
        TEARDOWN_PROOF_OUTCOME="earlier cleanup steps already ran, but nothing was removed and the slot keeps its contents; --force does not waive this proof"
        teardown_reprove_same_route || exit 1
      fi
      # Foreign copies are released before anything else is removed, each proved
      # again first; a refusal leaves the slot as it is.
      if [ "${#TEARDOWN_FOREIGN_COPIES[@]}" -gt 0 ]; then
        teardown_foreign_copies_release || exit 1
      fi
      if [ -n "$TEARDOWN_ENCLOSING_SLOT" ] || [ "${#TEARDOWN_NESTED_COPIES[@]}" -gt 0 ]; then
        [ ! -d "$WT" ] || require_worktree_teardown_safety
        teardown_own_locked_copies_release || exit 1
        teardown_remove_own_nested_copies "before returning pool slot $TEARDOWN_RETURN_SLOT"
        # The driver kept an own copy: the slot is held under its lease, not returned.
        [ -z "$TEARDOWN_HELD_SLOT" ] || return 0
      fi
      teardown_slot=${TEARDOWN_ENCLOSING_SLOT:-$WT}
      branch=$(git -C "$teardown_slot" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
      teardown_retire_slot_manifest "$teardown_slot" || {
        "$SCRIPT_DIR/fm-guard-event.sh" teardown-unlanded deny --rule landed-work --task "$ID" --source-ok true 2>/dev/null || true
        exit 1
      }
      if [ "$branch" != "HEAD" ]; then
        if git -C "$teardown_slot" checkout --detach -q 2>/dev/null; then
          git -C "$teardown_slot" branch -D "$branch" >/dev/null 2>&1 || true
          # Deleting the last loose ref under the ship-branch prefix makes git remove
          # the empty folder a confined worker's next commit cannot create.
          fm_restore_branch_ref_dirs "$teardown_slot" "$(basename "$PROJ")" "$branch"
        fi
      fi
      # Remove our hook files so a reused pool worktree cannot fire signals for
      # a dead task. A hook file the slot's HEAD tracks is left: the forced
      # return resets it to HEAD anyway, and deleting it would show as slot work
      # to the post-lock reproof of a lock retry.
      for hook in .claude/settings.local.json .opencode/plugins/fm-turn-end.js .fm-grok-turnend .fm-kimi-turnend; do
        git -C "$teardown_slot" ls-files --error-unmatch -- "$hook" >/dev/null 2>&1 || rm -f "$teardown_slot/$hook"
      done
      # Kills remaining processes in the worktree (including the agent), resets, returns
      # to pool. treehouse resolves the pool from the working directory, so run it from
      # the project. teardown_treehouse_return tolerates transient and stale git locks
      # left by a killed crew process; see the script header for retry and stale-lock proof.
      post_lock_check=
      if [ -n "$TEARDOWN_ENCLOSING_SLOT" ]; then
        post_lock_check=teardown_nested_slot_reprove_after_lock
      elif [ "$FORCE" != "--force" ] && [ "$KIND" != scout ] && [ "$KIND" != secondmate ]; then
        post_lock_check=validate_worktree_teardown_safety
      fi
      if [ "$KIND" = scout ] || [ "$FORCE" = "--force" ]; then
        teardown_scrub_scratch_copy "$teardown_slot" "$ID" || exit 1
      fi
      local returned_pool_slot=0
      fm_treehouse_pool_slot "$PROJ" "$teardown_slot" && returned_pool_slot=1
      teardown_treehouse_return "$teardown_slot" "$PROJ" "worktree" "$ID" "$post_lock_check" || {
        echo "error: treehouse return failed for worktree $teardown_slot; teardown aborted" >&2
        exit 1
      }
      [ "$returned_pool_slot" = 0 ] || teardown_note_dirty_return "$teardown_slot"
      # The slot is back in the pool, so this task's claim on it is spent. Dropping
      # it here - and only after a return that succeeded - keeps a returned slot
      # unclaimed until its next holder claims it, and leaves the claim in place
      # whenever the return did not actually happen.
      fm_treehouse_slot_owner_release "$teardown_slot" "$ID"
      ;;
  esac
}

firstmate_home_has_treehouse_slot() {
  local home=$1
  worktree_registered_for_project "$FM_ROOT" "$home"
}

validate_removal_target() {
  local target=$1 label=$2 abs_target abs_home abs_root
  [ -n "$target" ] || return 0
  [ -e "$target" ] || return 0
  abs_target=$(removal_target_abs_path "$target")
  if abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
    :
  else
    abs_home=
  fi
  abs_root=$(cd "$FM_ROOT" && pwd -P)
  case "$abs_target" in
    ''|/) echo "REFUSED: unsafe $label removal target $target" >&2; return 1 ;;
  esac
  if [ -n "$abs_home" ] && [ "$abs_target" = "$abs_home" ]; then
    echo "REFUSED: unsafe $label removal target $target is the active firstmate home" >&2
    return 1
  fi
  if [ "$abs_target" = "$abs_root" ]; then
    echo "REFUSED: unsafe $label removal target $target is the firstmate repo" >&2
    return 1
  fi
  if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_target" "$abs_home"; then
    echo "REFUSED: unsafe $label removal target $target is an ancestor of the active firstmate home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_target" "$abs_root"; then
    echo "REFUSED: unsafe $label removal target $target is an ancestor of the firstmate repo" >&2
    return 1
  fi
  if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_home" "$abs_target"; then
    echo "REFUSED: unsafe $label removal target $target is inside the active firstmate home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_target"; then
    echo "REFUSED: unsafe $label removal target $target is inside the firstmate repo" >&2
    return 1
  fi
  printf '%s\n' "$abs_target"
}

registered_descendant_home_for_removal() {
  local reg=$1 target=$2 line id registered_home registered_abs
  [ -f "$reg" ] || return 1
  if ! secondmate_registry_validate_bindings "$reg" secondmate_registry_path_key; then
    echo "REFUSED: $SECONDMATE_REGISTRY_ERROR" >&2
    return 2
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "- "*)
        secondmate_registry_parse_line "$line" || {
          echo "REFUSED: malformed secondmate registry entry: $line" >&2
          return 2
        }
        id=$SECONDMATE_REGISTRY_ID
        registered_home=$SECONDMATE_REGISTRY_HOME
        registered_abs=$(removal_target_abs_path "$registered_home" 2>/dev/null || true)
        [ -n "$registered_abs" ] || continue
        [ "$registered_abs" = "$target" ] && continue
        if path_is_ancestor_of "$target" "$registered_abs"; then
          printf '%s\t%s\n' "$id" "$registered_abs"
          return 0
        fi
        ;;
    esac
  done < "$reg"
  return 1
}

validate_firstmate_operational_dirs_for_removal() {
  local home=$1 label=$2 name dir abs_home abs_dir
  abs_home=$(removal_target_abs_path "$home")
  for name in data state config projects; do
    dir="$home/$name"
    [ -e "$dir" ] || [ -L "$dir" ] || continue
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "REFUSED: unsafe $label $name path $dir is not a directory" >&2
      return 1
    else
      abs_dir=
    fi
    if [ -z "$abs_dir" ] || ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
      return 1
    fi
  done
}

validate_child_worktree_for_removal() {
  local target=$1 project=$2 abs_target abs_home abs_root
  [ -n "$target" ] || return 0
  [ -e "$target" ] || return 0
  abs_target=$(validate_removal_target "$target" "child worktree") || return 1
  if abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
    if path_is_ancestor_of "$abs_home" "$abs_target"; then
      echo "REFUSED: unsafe child worktree removal target $target is inside the active firstmate home" >&2
      return 1
    fi
  fi
  abs_root=$(cd "$FM_ROOT" && pwd -P)
  if path_is_ancestor_of "$abs_root" "$abs_target"; then
    echo "REFUSED: unsafe child worktree removal target $target is inside the firstmate repo" >&2
    return 1
  fi
  if ! worktree_registered_for_project "$project" "$target"; then
    echo "REFUSED: unsafe child worktree removal target $target is not a git worktree for ${project:-the recorded project}" >&2
    return 1
  fi
  printf '%s\n' "$abs_target"
}

safe_rm_rf() {
  local target=$1 label=$2
  validate_removal_target "$target" "$label" >/dev/null || return 1
  rm -rf -- "$target"
}

safe_rm_rf_child_worktree() {  # <target> <project> <owner-task>
  local target=$1 project=$2 owner=$3
  validate_child_worktree_for_removal "$target" "$project" >/dev/null || return 1
  if fm_treehouse_pool_slot "$project" "$target"; then
    require_registered_slot_copies "$owner" "$target" || return 1
  fi
  rm -rf -- "$target"
}

validate_firstmate_home_for_removal() {
  local home=$1 label=$2 expected_id=$3 registry=$4 abs_home_path marker_id conflict child_id child_home
  local bundle
  local -a stored=()
  [ -n "$home" ] || return 0
  [ -e "$home" ] || return 0
  abs_home_path=$(validate_removal_target "$home" "$label") || return 1
  if [ ! -f "$abs_home_path/$SUB_HOME_MARKER" ]; then
    echo "REFUSED: unsafe $label removal target $home is not a seeded secondmate home" >&2
    return 1
  fi
  if [ -n "$expected_id" ]; then
    marker_id=$(cat "$abs_home_path/$SUB_HOME_MARKER" 2>/dev/null || true)
    if [ "$marker_id" != "$expected_id" ]; then
      echo "REFUSED: unsafe $label removal target $home is marked for secondmate ${marker_id:-unknown}, expected $expected_id" >&2
      return 1
    fi
    if [ -e "$registry" ] || [ -L "$registry" ]; then
      if ! secondmate_registry_validate_bindings "$registry" secondmate_registry_path_key "$expected_id" "$abs_home_path"; then
        case "$SECONDMATE_REGISTRY_ERROR" in
          overlapping\ secondmate\ home\ assignment:*)
            echo "REFUSED: unsafe $label removal target $home contains registered secondmate home; $SECONDMATE_REGISTRY_ERROR" >&2
            ;;
          *) echo "REFUSED: $SECONDMATE_REGISTRY_ERROR" >&2 ;;
        esac
        return 1
      fi
    fi
  fi
  validate_firstmate_operational_dirs_for_removal "$abs_home_path" "$label" || return 1
  conflict=
  if conflict=$(registered_descendant_home_for_removal "$SECONDMATE_REG" "$abs_home_path"); then
    :
  else
    conflict_rc=$?
    [ "$conflict_rc" -eq 1 ] || return 1
  fi
  if [ -z "$conflict" ]; then
    if conflict=$(registered_descendant_home_for_removal "$abs_home_path/data/secondmates.md" "$abs_home_path"); then
      :
    else
      conflict_rc=$?
      [ "$conflict_rc" -eq 1 ] || return 1
    fi
  fi
  if [ -n "$conflict" ]; then
    IFS=$'\t' read -r child_id child_home <<EOF
$conflict
EOF
    echo "REFUSED: unsafe $label removal target $home contains registered secondmate home $child_home for $child_id" >&2
    return 1
  fi
  for bundle in "$abs_home_path"/data/*/preserved-bundles/*.bundle; do
    [ -e "$bundle" ] || [ -L "$bundle" ] || continue
    stored+=("$bundle")
  done
  if [ "${#stored[@]}" -gt 0 ]; then
    echo "REFUSED: $label $abs_home_path holds bundle-preserved commits that only its data/ keeps:" >&2
    printf '  %s\n' "${stored[@]}" >&2
    echo "Remove each stored bundle once its land-or-drop call is answered, or move it to a durable location outside this home and update data/<task>/preservation-bundles.tsv; then retry teardown." >&2
    return 1
  fi
  printf '%s\n' "$abs_home_path"
}

remove_firstmate_home() {
  local home=$1 label=$2 expected_id=$3 registry=$4 abs_home_path process_event_backup
  [ -n "$home" ] || return 0
  [ -e "$home" ] || return 0
  abs_home_path=$(validate_firstmate_home_for_removal "$home" "$label" "$expected_id" "$registry") || return 1
  [ -n "$abs_home_path" ] || return 0
  process_event_backup=$(snapshot_firstmate_home_process_events "$abs_home_path" "$label") || return 1
  if ! cleanup_firstmate_home_process_events "$abs_home_path" "$label"; then
    restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
    return 1
  fi
  # Read-only strip dirs sit at state/<id>.git-hooks, and a remote secondmate's
  # own one under state/parent-route/, so search the whole state tree.
  find "$abs_home_path/state" -type d -name '*.git-hooks' -exec chmod u+w {} + 2>/dev/null || true
  if firstmate_home_has_treehouse_slot "$abs_home_path"; then
    fm_treehouse_available || {
      echo "error: treehouse command not found; cannot return $label $abs_home_path" >&2
      restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
      return 1
    }
    TEARDOWN_HOLDERS_RUNNER_HOME=$abs_home_path teardown_treehouse_return "$abs_home_path" "$FM_ROOT" "$label" "$expected_id" || {
      echo "error: treehouse return failed for $label $abs_home_path; lease may still be held" >&2
      restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
      return 1
    }
    [ -z "$process_event_backup" ] || rm -rf -- "$process_event_backup"
    return 0
  fi
  if safe_rm_rf "$abs_home_path" "$label"; then
    [ -z "$process_event_backup" ] || rm -rf -- "$process_event_backup"
    return 0
  fi
  restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
  return 1
}

firstmate_home_has_process_events() {
  local home=$1 path owner claim_root
  for path in "$home/state/procevent"/*.source "$home/state/procevent"/*.runner; do
    if [ -e "$path" ] || [ -L "$path" ]; then
      return 0
    fi
  done
  claim_root=${FM_PROCEVENT_CLAIM_ROOT:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/procevent-claims}
  for path in "$claim_root"/*.claim; do
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    IFS= read -r owner < "$path" 2>/dev/null || continue
    [ "$owner" = "$home" ] && return 0
  done
  return 1
}

snapshot_firstmate_home_process_events() {
  local home=$1 label=$2 backup path
  if ! firstmate_home_has_process_events "$home"; then
    printf '\n'
    return 0
  fi
  backup=$(umask 077; mktemp -d "${home%/*}/.fm-procevent-restore.XXXXXX") || {
    echo "REFUSED: cannot stage recoverable process-event state for $label $home" >&2
    return 1
  }
  for path in "$home/state/procevent"/*.source; do
    [ -e "$path" ] || continue
    if [ ! -f "$path" ] || [ -L "$path" ] || ! cp -p -- "$path" "$backup/"; then
      rm -rf -- "$backup"
      echo "REFUSED: cannot preserve process-event registrations for $label $home" >&2
      return 1
    fi
  done
  printf '%s\n' "$backup"
}

restore_firstmate_home_process_events() {
  local home=$1 label=$2 backup=$3 reg source tmp runner
  [ -n "$backup" ] || return 0
  [ -d "$backup" ] && [ ! -L "$backup" ] || {
    echo "error: process-event restoration failed for $label $home; recovery backup is unavailable at $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  reg="$home/state/procevent"
  (umask 077; mkdir -p "$reg") || {
    echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  [ -d "$reg" ] && [ ! -L "$reg" ] || {
    echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  for source in "$backup"/*.source; do
    [ -e "$source" ] || continue
    [ -f "$source" ] && [ ! -L "$source" ] || {
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    }
    tmp=$(umask 077; mktemp "$reg/.restore.XXXXXX") || {
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    }
    if ! cp -- "$source" "$tmp" || ! chmod 0600 "$tmp" || ! mv -f -- "$tmp" "$reg/${source##*/}"; then
      rm -f -- "$tmp"
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    fi
  done
  runner="$home/bin/fm-procevent.sh"
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    runner="$SCRIPT_DIR/fm-procevent.sh"
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$FM_ROOT" "$runner" reconcile >/dev/null; then
    echo "error: process-event restoration could not rearm $label $home; active waits may remain retired; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  fi
  rm -rf -- "$backup"
}

cleanup_firstmate_home_process_events() {
  local home=$1 label=$2 runner="$1/bin/fm-procevent.sh"
  firstmate_home_has_process_events "$home" || return 0
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    echo "REFUSED: $label $home has process-event state but no sweep-capable bin/fm-procevent.sh; restore the home script and rerun teardown" >&2
    return 1
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$home" "$runner" sweep-home; then
    echo "REFUSED: process-event cleanup is incomplete for $label $home; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
  if firstmate_home_has_process_events "$home"; then
    echo "REFUSED: process-event state remains for $label $home after its bounded sweep; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
}

preflight_firstmate_home_process_events() {
  local home=$1 label=$2 runner="$1/bin/fm-procevent.sh"
  firstmate_home_has_process_events "$home" || return 0
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    echo "REFUSED: $label $home has process-event state but no sweep-capable bin/fm-procevent.sh; restore the home script and rerun teardown" >&2
    return 1
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$home" "$runner" sweep-home --preflight >/dev/null; then
    echo "REFUSED: process-event cleanup cannot safely proceed for $label $home; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
}

preflight_firstmate_home_process_event_tree() {
  local home=$1 label=$2 sub_state child_meta child_kind child_home child_wt child_id
  sub_state="$home/state"
  if [ -d "$sub_state" ]; then
    for child_meta in "$sub_state"/*.meta; do
      [ -e "$child_meta" ] || continue
      child_kind=$(meta_value "$child_meta" kind)
      [ "$child_kind" = secondmate ] || continue
      child_id=$(basename "$child_meta" .meta)
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      preflight_firstmate_home_process_event_tree "$child_home" "child firstmate home for $child_id" || return 1
    done
  fi
  preflight_firstmate_home_process_events "$home" "$label"
}

collect_descendant_task_locks() {
  local home=$1 sub_state child_meta child_id child_kind child_wt child_home task_set_lock registry_lock
  local -a child_ids
  sub_state="$home/state"
  if [ -L "$sub_state" ]; then
    echo "REFUSED: secondmate home $home has a symbolic-link state path at $sub_state; forced teardown changed nothing" >&2
    return 1
  fi
  if [ -e "$sub_state" ] && [ ! -d "$sub_state" ]; then
    echo "REFUSED: secondmate home $home has a non-directory state path at $sub_state; forced teardown changed nothing" >&2
    return 1
  fi
  if ! mkdir -p -- "$sub_state"; then
    echo "REFUSED: secondmate home $home state directory could not be established at $sub_state; forced teardown changed nothing" >&2
    return 1
  fi
  if [ -L "$sub_state" ] || [ ! -d "$sub_state" ]; then
    echo "REFUSED: secondmate home $home state path is not a safe directory at $sub_state; forced teardown changed nothing" >&2
    return 1
  fi
  # Freeze this home's task SET before reading it. Everything below locks the
  # tasks that exist right now, but the later cleanup re-enumerates, so without
  # this a fresh spawn could publish a record into the gap and be mutated
  # without ever having been lifecycle-locked (bin/fm-wake-lib.sh's
  # fm_task_set_lock_path owns why). Taken per home, parent before child, and
  # held until this teardown exits.
  task_set_lock=$(fm_task_set_lock_path "$sub_state") || {
    echo "REFUSED: secondmate home $home has an invalid task-set lock path; forced teardown changed nothing" >&2
    return 1
  }
  if ! fm_lock_try_acquire "$task_set_lock"; then
    echo "REFUSED: secondmate home $home is publishing a task right now (task-set lock is held); forced teardown changed nothing" >&2
    return 1
  fi
  if ! fm_lock_set_role "$task_set_lock" forced-teardown; then
    fm_lock_release "$task_set_lock" || true
    echo "REFUSED: secondmate home $home could not record its task-set lock holder; forced teardown changed nothing" >&2
    return 1
  fi
  DESCENDANT_LOCK_PATHS+=("$task_set_lock")
  registry_lock=$(secondmate_registry_lock_path "$sub_state")
  if ! fm_lock_try_acquire "$registry_lock"; then
    echo "REFUSED: secondmate home $home is updating its registry right now; forced teardown changed nothing" >&2
    return 1
  fi
  DESCENDANT_LOCK_PATHS+=("$registry_lock")
  child_ids=()
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_ids+=("$(basename "$child_meta" .meta)")
  done
  [ "${#child_ids[@]}" -gt 0 ] || return 0
  while IFS= read -r child_id; do
    child_meta="$sub_state/$child_id.meta"
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_home=
    if [ "$child_kind" = secondmate ]; then
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
    fi
    DESCENDANT_TASK_STATES+=("$sub_state")
    DESCENDANT_TASK_IDS+=("$child_id")
    DESCENDANT_TASK_KINDS+=("$child_kind")
    DESCENDANT_TASK_HOMES+=("$child_home")
    [ "$child_kind" != secondmate ] \
      || collect_descendant_task_locks "$child_home" \
      || return 1
  done < <(printf '%s\n' "${child_ids[@]}" | LC_ALL=C sort)
}

preflight_descendant_task_locks() {
  local home=$1 i state task_id meta control_lock meta_lock kind child_wt child_home
  DESCENDANT_TASK_STATES=()
  DESCENDANT_TASK_IDS=()
  DESCENDANT_TASK_KINDS=()
  DESCENDANT_TASK_HOMES=()
  DESCENDANT_TREEHOUSE_LOCK_PATHS=()
  collect_descendant_task_locks "$home" || return 1
  # Acquisition order, which every other holder of these locks must match so
  # they cannot cycle: each home's task-set lock first (parent home before child
  # home, during collection above), then per-task locks in that same
  # parent-before-child preorder, sorted by id within each home, each control
  # lock before its matching metadata lock. No child lock holder ever reaches
  # back for a parent lock. A secondmate spawn in bin/fm-spawn.sh takes the same
  # task-set lock before its own per-task locks when it publishes a fresh
  # record. A worker spawn takes its own control and spawn-task locks first,
  # then the shared project lock, then the task-set lock; the task-set and
  # per-task locks are all single tries, so that order cannot wait in a cycle.
  for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
    state=${DESCENDANT_TASK_STATES[$i]}
    task_id=${DESCENDANT_TASK_IDS[$i]}
    meta="$state/$task_id.meta"
    control_lock="$state/.control-$task_id.lock"
    meta_lock=$(fm_meta_lock_path "$meta") || {
      echo "REFUSED: descendant task $task_id has an invalid metadata lock path; forced teardown changed nothing" >&2
      return 1
    }
    if ! fm_lock_try_acquire "$control_lock"; then
      echo "REFUSED: descendant task $task_id has a lifecycle action in flight (control lock is held); forced teardown changed nothing" >&2
      return 1
    fi
    DESCENDANT_LOCK_PATHS+=("$control_lock")
    if ! fm_lock_try_acquire "$meta_lock"; then
      echo "REFUSED: descendant task $task_id has a metadata update in flight (metadata lock is held); forced teardown changed nothing" >&2
      return 1
    fi
    DESCENDANT_LOCK_PATHS+=("$meta_lock")
    [ -f "$meta" ] || {
      echo "REFUSED: descendant task $task_id changed while forced teardown acquired its locks; forced teardown changed nothing" >&2
      return 1
    }
    kind=$(meta_value "$meta" kind)
    [ -n "$kind" ] || kind=ship
    [ "$kind" = "${DESCENDANT_TASK_KINDS[$i]}" ] || {
      echo "REFUSED: descendant task $task_id changed kind while forced teardown acquired its locks; forced teardown changed nothing" >&2
      return 1
    }
    if [ "$kind" = secondmate ]; then
      child_wt=$(meta_value "$meta" worktree)
      child_home=$(meta_value "$meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      [ "$child_home" = "${DESCENDANT_TASK_HOMES[$i]}" ] || {
        echo "REFUSED: descendant task $task_id changed home while forced teardown acquired its locks; forced teardown changed nothing" >&2
        return 1
      }
    fi
  done
}

preflight_descendant_treehouse_slots() {
  local i j state task_id meta kind backend target worktree project lock_path held owner_rc
  local LC_ALL=C
  local -a project_locks=() project_tasks=()
  local -a reserve_slots=() reserve_projects=() reserve_tasks=() superseded=() superseded_names=()
  for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
    state=${DESCENDANT_TASK_STATES[$i]}
    task_id=${DESCENDANT_TASK_IDS[$i]}
    meta="$state/$task_id.meta"
    kind=$(meta_value "$meta" kind)
    [ -n "$kind" ] || kind=ship
    backend=$(fm_backend_of_meta "$meta")
    worktree=$(meta_value "$meta" worktree)
    project=$(meta_value "$meta" project)
    if [ "$kind" = secondmate ] || [ "$backend" = orca ]; then
      continue
    fi
    if ! fm_treehouse_pool_slot "$project" "$worktree"; then
      continue
    fi
    lock_path=$(fm_treehouse_project_lock_path "$project") || {
      echo "REFUSED: cannot resolve the shared Treehouse project lock for child $task_id; forced teardown changed nothing" >&2
      return 1
    }
    held=0
    [ "$TREEHOUSE_PROJECT_LOCK_HELD" != 1 ] || [ "$TREEHOUSE_PROJECT_LOCK" != "$lock_path" ] || held=1
    for target in "${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]+"${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]}"}"; do
      [ "$target" != "$lock_path" ] || held=1
    done
    for target in "${project_locks[@]+"${project_locks[@]}"}"; do
      [ "$target" != "$lock_path" ] || held=1
    done
    if [ "$held" = 0 ]; then
      # Global byte order, not child enumeration order: two unrelated local
      # homes may enumerate the same projects in opposite orders. Each holding
      # the one the other tries next would otherwise refuse both.
      j=${#project_locks[@]}
      while [ "$j" -gt 0 ] && [[ "${project_locks[$((j - 1))]}" > "$lock_path" ]]; do
        project_locks[j]=${project_locks[$((j - 1))]}
        project_tasks[j]=${project_tasks[$((j - 1))]}
        j=$((j - 1))
      done
      project_locks[j]=$lock_path
      project_tasks[j]=$task_id
    fi
  done
  for ((i=0; i < ${#project_locks[@]}; i++)); do
    lock_path=${project_locks[$i]}
    task_id=${project_tasks[$i]}
    fm_project_lock_try "$lock_path" "teardown $ID child $task_id" || {
      echo "REFUSED: another Treehouse slot allocation or return is in progress for child $task_id; forced teardown changed nothing" >&2
      return 1
    }
    DESCENDANT_TREEHOUSE_LOCK_PATHS+=("$lock_path")
  done
  for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
    state=${DESCENDANT_TASK_STATES[$i]}
    task_id=${DESCENDANT_TASK_IDS[$i]}
    meta="$state/$task_id.meta"
    kind=$(meta_value "$meta" kind)
    [ -n "$kind" ] || kind=ship
    backend=$(fm_backend_of_meta "$meta")
    worktree=$(meta_value "$meta" worktree)
    project=$(meta_value "$meta" project)
    if [ "$kind" = secondmate ] || [ "$backend" = orca ]; then
      continue
    fi
    if ! fm_treehouse_pool_slot "$project" "$worktree"; then
      continue
    fi
    fm_backend_validate_task_endpoint "$meta" "$task_id" || return 1
    require_exclusive_worktree_slot_record "$meta" "$task_id" "$state" "$worktree" || return 1
    owner_rc=0
    require_owned_worktree_slot_record "$task_id" "$worktree" || owner_rc=$?
    case "$owner_rc" in
      0)
        require_registered_slot_copies "$task_id" "$worktree" || return 1
        reserve_slots+=("$worktree")
        reserve_projects+=("$project")
        reserve_tasks+=("$task_id")
        ;;
      "$TEARDOWN_SLOT_REASSIGNED_RC") ;;
      *) return 1 ;;
    esac
  done
  for ((i=0; i < ${#reserve_slots[@]}; i++)); do
    teardown_reserve_pool_slot "${reserve_slots[$i]}" "${reserve_projects[$i]}" "${reserve_tasks[$i]}" || return 1
    teardown_mark_return_pending "${reserve_slots[$i]}" "${reserve_tasks[$i]}" || return 1
    [ "$TEARDOWN_SLOT_SUPERSEDED" != 1 ] || { superseded+=("$i"); superseded_names[i]=$TEARDOWN_SLOT_SUPERSEDED_NAME; }
    if [ "$TEARDOWN_SLOT_CUSTODY" = project ]; then
      DESCENDANT_LEGACY_CUSTODY=1
    else
      DESCENDANT_LEASED_SLOTS+=("$(cd "${reserve_slots[$i]}" && pwd -P)")
    fi
  done
  for i in ${superseded[@]+"${superseded[@]}"}; do
    teardown_release_misdirected_leases "${reserve_projects[$i]}" "${reserve_tasks[$i]}" "${superseded_names[$i]}"
  done
  TEARDOWN_SLOT_SUPERSEDED=
  [ "$DESCENDANT_LEGACY_CUSTODY" = 1 ] || teardown_release_descendant_project_locks
}

teardown_release_descendant_project_locks() {
  local lock_path
  for lock_path in "${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]+"${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]}"}"; do
    fm_project_lock_release "$lock_path" || return 1
  done
  DESCENDANT_TREEHOUSE_LOCK_PATHS=()
}

validate_firstmate_home_children_removal() {
  local home=$1 removal_root=${2:-$1} sub_state child_meta child_id child_wt child_proj child_kind child_home child_backend child_copy_mode child_keep_copy
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    fm_backend_validate_task_endpoint "$child_meta" "$child_id" || return 1
    validate_pr_poll_cleanup "$sub_state" "$child_id" || return 1
    child_wt=$(meta_value "$child_meta" worktree)
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_backend=$(fm_backend_of_meta "$child_meta")
    child_proj=$(meta_value "$child_meta" project)
    child_keep_copy=0
    if teardown_preserves_reassociated_copy "$child_meta" "$child_kind" "$child_backend" "$child_proj" "$child_wt"; then
      child_keep_copy=1
    fi
    child_copy_mode=1
    [ "$child_kind" != secondmate ] || child_copy_mode=home
    if [ "$child_kind" != secondmate ] && [ "$child_backend" != orca ] \
       && fm_treehouse_pool_slot "$child_proj" "$child_wt"; then
      require_exclusive_worktree_slot_record "$child_meta" "$child_id" "$sub_state" "$child_wt" || return 1
    else
      require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$child_wt" "$child_copy_mode" || return 1
    fi
    require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$removal_root" home || return 1
    teardown_require_backend_prerequisites "$child_backend" "$child_id" || return 1
    if [ "$child_kind" = secondmate ]; then
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$child_home" home || return 1
      validate_firstmate_home_for_removal "$child_home" "child firstmate home" "$child_id" "$home/data/secondmates.md" >/dev/null || return 1
      if fm_treehouse_pool_slot "$FM_ROOT" "$child_home"; then
        require_registered_slot_copies "$child_id" "$child_home" || return 1
      fi
      validate_firstmate_home_children_removal "$child_home" "$removal_root" || return 1
    elif [ "$child_backend" = orca ]; then
      require_orca_worktree_id "$child_meta" >/dev/null || return 1
      if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
      fi
    elif [ "$child_keep_copy" != 1 ] && [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
      validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
    fi
  done
}

TEARDOWN_HERDR_LOCK_RECORDS=
TEARDOWN_HERDR_ADMITTED_METAS=()
TEARDOWN_HERDR_ADMITTED_IDENTITIES=()
TEARDOWN_HERDR_ADMITTED_LOCK_PATHS=()
teardown_release_herdr_locks() {
  local lock_session lock_path
  [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ] || return 0
  while IFS=$'\t' read -r lock_session lock_path; do
    [ -n "$lock_path" ] || continue
    fm_lock_release "$lock_path" || true
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  TEARDOWN_HERDR_LOCK_RECORDS=
}

teardown_herdr_session_lock_held() {  # <session>
  local session=$1 lock_session lock_path
  [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ] || return 1
  while IFS=$'\t' read -r lock_session lock_path; do
    [ "$lock_session" != "$session" ] || return 0
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  return 1
}

teardown_herdr_require_prerequisites() {  # <task-id>
  local task_id=$1 prerequisite
  teardown_require_backend_prerequisites herdr "$task_id" || return 1
  for prerequisite in \
    fm_backend_herdr_parse_target \
    fm_backend_herdr_pane_presence_state \
    fm_backend_herdr_workspace_presence_state \
    fm_backend_herdr_endpoint_confirmed_gone \
    fm_backend_herdr_explicit_close_pane_confirmed \
    fm_backend_herdr_presentation_session_lock_path; do
    if ! declare -F "$prerequisite" >/dev/null 2>&1; then
      echo "error: herdr teardown prerequisites are unavailable for $task_id; retaining its durable records - restore the adapter and rerun teardown" >&2
      return 1
    fi
  done
  if ! declare -F fm_lock_try_acquire >/dev/null 2>&1; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
  fi
  if ! declare -F fm_lock_try_acquire >/dev/null 2>&1 \
    || ! declare -F fm_lock_release >/dev/null 2>&1; then
    echo "error: herdr teardown lock machinery is unavailable for $task_id; retaining its durable records - restore the lock support and rerun teardown" >&2
    return 1
  fi
}

teardown_herdr_preflight_target() {  # <target> <task-id>
  local target=$1 task_id=$2 expected_lock_path=${3-} session pane lock_path verified_lock_path lock_session held_path attempt
  teardown_herdr_require_prerequisites "$task_id" || return 1
  if ! fm_backend_herdr_parse_target "$target"; then
    echo "error: herdr endpoint $target for $task_id could not be parsed exactly; retaining its durable records - repair the endpoint metadata and rerun teardown" >&2
    return 1
  fi
  session=$FM_BACKEND_HERDR_SESSION
  pane=$FM_BACKEND_HERDR_PANE
  if ! lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session"); then
    echo "error: herdr session presentation lock could not be resolved for $task_id; retaining its durable records - rerun teardown once the session is reachable and unambiguous" >&2
    return 1
  fi
  if [ -n "$expected_lock_path" ] && [ "$lock_path" != "$expected_lock_path" ]; then
    echo "error: herdr session identity changed after admission for $task_id; retaining its durable records" >&2
    return 1
  fi
  if [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ]; then
    while IFS=$'\t' read -r lock_session held_path; do
      if [ "$lock_session" = "$session" ]; then
        if [ "$held_path" != "$lock_path" ]; then
          echo "error: herdr session presentation lock changed during preflight for $task_id; retaining its durable records - rerun teardown once session identity is stable" >&2
          return 1
        fi
        teardown_herdr_presence_admit "$session" "$pane" "$task_id"
        return $?
      fi
    done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  fi
  attempt=0
  while [ "$attempt" -lt 50 ]; do
    if fm_lock_try_acquire "$lock_path"; then
      if ! verified_lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session") \
        || [ "$verified_lock_path" != "$lock_path" ]; then
        fm_lock_release "$lock_path" || true
        echo "error: herdr session presentation lock changed during preflight for $task_id; retaining its durable records - rerun teardown once session identity is stable" >&2
        return 1
      fi
      if [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ]; then
        TEARDOWN_HERDR_LOCK_RECORDS="$TEARDOWN_HERDR_LOCK_RECORDS
$session	$lock_path"
      else
        TEARDOWN_HERDR_LOCK_RECORDS="$session	$lock_path"
      fi
      teardown_herdr_presence_admit "$session" "$pane" "$task_id"
      return $?
    fi
    sleep 0.1
    attempt=$((attempt + 1))
  done
  echo "error: herdr session presentation lock is contended for $task_id; retaining its durable records - rerun teardown once the contention clears" >&2
  return 1
}

teardown_herdr_presence_admit() {
  local session=$1 pane=$2 task_id=$3 presence
  presence=$(fm_backend_herdr_pane_presence_state "$session" "$pane")
  case "$presence" in
    dead|present) return 0 ;;
  esac
  echo "error: herdr endpoint $session:$pane for $task_id has ambiguous structured presence; retaining its durable records" >&2
  return 1
}

teardown_herdr_meta_identity() {
  local meta=$1 task_id=$2 state=$3 key value
  fm_backend_validate_task_endpoint "$meta" "$task_id" || return 1
  [ "$FM_BACKEND_VALIDATED_BACKEND" = herdr ] || return 1
  for key in backend window worktree project endpoint_task_id \
      herdr_session herdr_workspace_id herdr_tab_id herdr_pane_id; do
    value=$(fm_backend_meta_exact_value "$meta" "$key") || return 1
    printf '%s=%s\n' "$key" "$value"
  done
  fm_backlog_meta_spawn_gen_optional "$meta" "$state" || {
    echo "error: herdr task $task_id has ambiguous spawn generation ($FM_BACKLOG_TRANSITION_ERROR); retaining its durable records" >&2
    return 1
  }
  printf 'spawn_gen=%s\nkind=%s\nhome=%s\n' "$FM_BACKLOG_META_SPAWN_GEN" \
    "$(meta_value "$meta" kind)" "$(meta_value "$meta" home)"
}

teardown_herdr_admit_meta() {
  local meta=$1 task_id=$2 state=$3 identity target session lock_path lock_session held_path i
  fm_backend_validate_task_endpoint "$meta" "$task_id" || return 1
  [ "$FM_BACKEND_VALIDATED_BACKEND" = herdr ] || return 1
  target=$FM_BACKEND_VALIDATED_TARGET
  for ((i=0; i < ${#TEARDOWN_HERDR_ADMITTED_METAS[@]}; i++)); do
    [ "${TEARDOWN_HERDR_ADMITTED_METAS[$i]}" != "$meta" ] \
      || { teardown_herdr_reacquire_meta "$meta" "$task_id" "$state"; return $?; }
  done
  teardown_herdr_preflight_target "$target" "$task_id" || return 1
  identity=$(teardown_herdr_meta_identity "$meta" "$task_id" "$state") || return 1
  fm_backend_herdr_parse_target "$target" || return 1
  session=$FM_BACKEND_HERDR_SESSION
  lock_path=
  while IFS=$'\t' read -r lock_session held_path; do
    [ "$lock_session" != "$session" ] || lock_path=$held_path
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  [ -n "$lock_path" ] || return 1
  TEARDOWN_HERDR_ADMITTED_METAS+=("$meta")
  TEARDOWN_HERDR_ADMITTED_IDENTITIES+=("$identity")
  TEARDOWN_HERDR_ADMITTED_LOCK_PATHS+=("$lock_path")
}

teardown_herdr_reacquire_meta() {
  local meta=$1 task_id=$2 state=$3 identity target i
  for ((i=0; i < ${#TEARDOWN_HERDR_ADMITTED_METAS[@]}; i++)); do
    [ "${TEARDOWN_HERDR_ADMITTED_METAS[$i]}" = "$meta" ] || continue
    fm_backend_validate_task_endpoint "$meta" "$task_id" || return 1
    [ "$FM_BACKEND_VALIDATED_BACKEND" = herdr ] || return 1
    target=$FM_BACKEND_VALIDATED_TARGET
    teardown_herdr_preflight_target "$target" "$task_id" \
      "${TEARDOWN_HERDR_ADMITTED_LOCK_PATHS[$i]}" || return 1
    identity=$(teardown_herdr_meta_identity "$meta" "$task_id" "$state") || return 1
    if [ "$identity" != "${TEARDOWN_HERDR_ADMITTED_IDENTITIES[$i]}" ]; then
      echo "error: herdr endpoint metadata or spawn generation changed after admission for $task_id; retaining its durable records" >&2
      return 1
    fi
    return 0
  done
  echo "error: herdr task $task_id was not admitted; retaining its durable records" >&2
  return 1
}

preflight_firstmate_home_herdr_children() {  # <home>
  local home=$1 sub_state child_meta child_id child_backend child_kind child_home child_wt
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    fm_backend_validate_task_endpoint "$child_meta" "$child_id" || return 1
    child_backend=$FM_BACKEND_VALIDATED_BACKEND
    if [ "$child_backend" = herdr ]; then
      teardown_herdr_admit_meta "$child_meta" "$child_id" "$sub_state" || return 1
    fi
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    if [ "$child_kind" = secondmate ]; then
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      preflight_firstmate_home_herdr_children "$child_home" || return 1
    fi
  done
}

# endpoint_close_refusal: the one report for an endpoint close that could not
# do its job, wherever a close is attempted, and the one decision about what
# that costs. Reporting such a close as a completed cleanup does not merely
# leave a stray session behind, it STRANDS one: the durable metadata removed
# below is the only record of which endpoint belongs to this task, so nothing
# is left on disk naming what survived. The default is therefore to stop
# without removing the task's records, exactly as the Herdr confirmed-gone
# gates already do for the same hazard. What each backend can actually prove
# about its own close is bin/fm-backend.sh's fm_backend_kill contract.
#
# Returns 0 when the caller must continue anyway and 1 when it must stop.
# <honors-force> is 1 at exactly one site, the generic non-Herdr/non-Orca
# close, where --force is the operator's existing authority to discard this
# task's records deliberately AND continuing is actually reachable: ordinary
# pool return needs Treehouse, not the endpoint backend that could not close.
# Non-pool return may already have completed by then.
# It is 0 everywhere else. The Orca site refuses under --force too, because
# the step immediately after it removes the Orca worktree through the same CLI
# whose absence is the only thing that arm ever reports, so a forced continue
# would die there having removed nothing while this message claimed otherwise.
# The two forced secondmate child sites refuse because that path is only ever
# reached under --force, so honoring force would delete the refusal rather
# than override it, and would contradict the adjacent Herdr child gate that
# stops forced cleanup for this same hazard.
#
# What is retained is this run's records, not a durable guarantee: a task
# carrying a backlog transition already wrote its pending-close marker, and the
# next session start replays that marker and removes the retained record. The
# message says so rather than promising a retention teardown does not own.
endpoint_close_refusal() {  # <subject> <backend> <target> <honors-force>
  local subject=$1 backend=$2 target=$3 honors_force=$4
  echo "error: the $backend endpoint $target for $subject could not be closed, so it may still be live." >&2
  if [ "$honors_force" = 1 ] && [ "$FORCE" = "--force" ]; then
    echo "error: --force authorizes continuing past a close that failed, so this cleanup proceeds toward removing the task's records; reconcile $target yourself, because nothing here can still be relied on to name it." >&2
    return 0
  fi
  echo "error: stopping this cleanup without removing the task's records, so the record naming $target is still here to reconcile from." >&2
  echo "error: that retention is not durable across a session start: if this task carries a backlog transition, the next session replays its pending close and removes the retained record, so reconcile the surviving endpoint yourself rather than trusting the retention." >&2
  if [ "$honors_force" = 1 ]; then
    echo "error: rerun teardown once the close can succeed, or rerun with --force to discard this task's records deliberately." >&2
  fi
  return 1
}

cleanup_firstmate_home_children() {
  local home=$1 sub_state child_meta child_id child_t child_wt child_proj child_kind child_home child_backend child_orca_worktree_id child_return_rc child_busy_gen child_owner_rc child_admission_i child_copy_mode child_route child_pool_return child_project_lock child_leased child_pool_slot
  local scan_limit scan_end
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  # This walk of the child records changes each child in turn. When it starts under a project lock (the
  # child locks a Treehouse without the lease command keeps through the whole cleanup) it is bounded like
  # every other walk under a lock: checked before each child, so past the deadline it refuses before that
  # child's first step. The children before it are cleaned up, as after any refusal in this loop; this
  # child and the ones after it, their reservations and their return-pending records are kept for the retry.
  teardown_scan_window_to scan_limit scan_end
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    teardown_scan_deadline_check "$scan_end" "$scan_limit" "the child cleanup walk of $home"
    child_id=$(basename "$child_meta" .meta)
    for ((child_admission_i=0; child_admission_i < ${#TEARDOWN_HERDR_ADMITTED_METAS[@]}; child_admission_i++)); do
      [ "${TEARDOWN_HERDR_ADMITTED_METAS[$child_admission_i]}" = "$child_meta" ] || continue
      teardown_herdr_reacquire_meta "$child_meta" "$child_id" "$sub_state" || return 1
      break
    done
    child_wt=$(meta_value "$child_meta" worktree)
    child_proj=$(meta_value "$child_meta" project)
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_backend=$(fm_backend_of_meta "$child_meta")
    child_pool_return=0
    child_copy_mode=1
    [ "$child_kind" != secondmate ] || child_copy_mode=home
    if [ "$child_kind" != secondmate ] && [ "$child_backend" != orca ] \
       && fm_treehouse_pool_slot "$child_proj" "$child_wt"; then
      require_exclusive_worktree_slot_record "$child_meta" "$child_id" "$sub_state" "$child_wt" || return 1
    else
      require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$child_wt" "$child_copy_mode" || return 1
    fi
    if [ "$child_backend" = orca ]; then
      child_t=$(meta_value "$child_meta" terminal)
    else
      child_t=$(fm_backend_target_of_meta "$child_meta")
    fi
    if [ "$child_backend" = orca ] && [ "$child_kind" != secondmate ]; then
      child_orca_worktree_id=$(require_orca_worktree_id "$child_meta") || return 1
      if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
      fi
    fi
    teardown_child_copy_route "$child_meta" "$child_id" "$child_kind" "$child_backend" "$child_proj" "$child_wt" || return 1
    child_route=$TEARDOWN_CHILD_ROUTE
    child_owner_rc=$TEARDOWN_CHILD_OWNER_RC
    if [ -n "$child_t" ]; then
      if [ "$child_backend" = herdr ]; then
        fm_backend_herdr_parse_target "$child_t" || return 1
        if ! teardown_herdr_session_lock_held "$FM_BACKEND_HERDR_SESSION"; then
          echo "error: herdr session presentation lock is not held for child $child_id; retaining that child's durable identity records and stopping forced cleanup" >&2
          return 1
        fi
        fm_backend_herdr_kill_serialized "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE" 2>/dev/null || true
        if ! fm_backend_herdr_endpoint_confirmed_gone "$child_t"; then
          echo "error: herdr pane $child_t for child $child_id is not confirmed gone; retaining that child's durable identity records and stopping forced cleanup" >&2
          return 1
        fi
        teardown_release_herdr_locks
      elif [ "$child_backend" = zellij ]; then
        # Zellij titles are scoped by the owning home tag, so forced secondmate
        # cleanup must verify child tabs as that child home, not the parent.
        ( unset FM_ROOT_OVERRIDE; FM_HOME=$home FM_ROOT=$home fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" ) \
          || { endpoint_close_refusal "child $child_id" "$child_backend" "$child_t" 0; return 1; }
      else
        fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" \
          || { endpoint_close_refusal "child $child_id" "$child_backend" "$child_t" 0; return 1; }
      fi
    fi
    if [ "$child_kind" = secondmate ]; then
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$child_home" home || return 1
    fi
    if [ "$child_owner_rc" -eq "$TEARDOWN_SLOT_REASSIGNED_RC" ]; then
      teardown_docker_stacks "$child_id" "$child_meta" "$sub_state" 1 || return 1
    else
      teardown_docker_stacks "$child_id" "$child_meta" "$sub_state" 0 || return 1
    fi
    case "$child_route" in
      home)
        if [ -n "$child_home" ] && [ -d "$child_home" ]; then
          cleanup_firstmate_home_children "$child_home" || return $?
          remove_firstmate_home "$child_home" "child firstmate home" "$child_id" "$home/data/secondmates.md" || return $?
        fi
        remove_secondmate_registry_entry "$child_id" "$home/data/secondmates.md" || return 1
        ;;
      orca)
        if [ -n "$child_wt" ] && [ -d "$child_wt" ]; then
          validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
          rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" \
            "$child_wt/.fm-grok-turnend" "$child_wt/.fm-kimi-turnend"
          fm_backend_remove_worktree "$child_backend" "$child_orca_worktree_id" || return 1
        fi
        ;;
      pool)
        child_pool_return=1
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" \
          "$child_wt/.opencode/plugins/fm-busy-state.js" \
          "$child_wt/.fm-grok-turnend" "$child_wt/.fm-kimi-turnend"
        ;;
      return|remove)
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" \
          "$child_wt/.opencode/plugins/fm-busy-state.js" \
          "$child_wt/.fm-grok-turnend" "$child_wt/.fm-kimi-turnend"
        if [ "$child_route" = return ]; then
          teardown_scrub_scratch_copy "$child_wt" "$child_id" || return $?
          child_pool_slot=0
          fm_treehouse_pool_slot "$child_proj" "$child_wt" && child_pool_slot=1
          if teardown_treehouse_return "$child_wt" "$child_proj" "child worktree" "$child_id"; then
            [ "$child_pool_slot" = 0 ] || teardown_note_dirty_return "$child_wt"
            fm_treehouse_slot_owner_release "$child_wt" "$child_id"
          else
            child_return_rc=$?
            if [ "$child_return_rc" -eq "$TEARDOWN_TREEHOUSE_LOCK_REFUSED" ] \
               || [ "$child_return_rc" -eq "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED" ]; then
              return "$child_return_rc"
            fi
            safe_rm_rf_child_worktree "$child_wt" "$child_proj" "$child_id" || return 1
          fi
        else
          safe_rm_rf_child_worktree "$child_wt" "$child_proj" "$child_id" || return 1
        fi
        ;;
      # A reassociated copy stays. A child slot reassigned to another task is
      # not this child's to end, reset, or return, so only its records are
      # cleaned up, and this records-only route still returns nothing after
      # the project custody has been released.
      keep|reassigned|none) ;;
    esac
    remove_grok_turnend_auth "$sub_state" "$child_id" || return 1
    remove_kimi_turnend_auth "$sub_state" "$child_id" || return 1
    remove_pr_poll_artifacts "$sub_state" "$child_id" || return 1
    child_busy_gen=$(meta_value "$child_meta" busy_gen)
    if [ -z "$child_busy_gen" ]; then
      child_busy_gen=$(cat "$sub_state/$child_id.busy-gen" 2>/dev/null || true)
    fi
    retire_busy_state "$sub_state" "$child_id" "$child_busy_gen" || return 1
    status_retire_presentation_task "$sub_state" "$child_id" || return 1
    fm_wake_queue_prune_task "$sub_state" "$child_id" "$child_t" 2>/dev/null || true
    if [ "$child_pool_return" = 1 ]; then
      teardown_mark_return_pending "$child_wt" "$child_id" || return 1
      if [ "$DESCENDANT_LEGACY_CUSTODY" != 1 ]; then
        child_project_lock=$(fm_treehouse_project_lock_path "$child_proj") || return 1
        # This child's endpoint is already closed, so wait in the FIFO queue
        # rather than strand its reserved slot. Project holders refuse rather
        # than wait for the task-set locks this cleanup holds.
        teardown_project_lock_wait "$child_project_lock" "teardown $ID return child $child_id" || return $?
        DESCENDANT_TREEHOUSE_LOCK_PATHS+=("$child_project_lock")
      fi
      child_owner_rc=0
      require_owned_worktree_slot_record "$child_id" "$child_wt" || child_owner_rc=$?
      case "$child_owner_rc" in
        0|"$TEARDOWN_SLOT_REASSIGNED_RC") ;;
        *) return 1 ;;
      esac
    fi
    if [ "$child_pool_return" = 1 ] && [ "$child_owner_rc" != "$TEARDOWN_SLOT_REASSIGNED_RC" ]; then
      require_exclusive_worktree_slot_record "$child_meta" "$child_id" "$sub_state" "$child_wt" || return 1
      require_registered_slot_copies "$child_id" "$child_wt" || return 1
      child_leased=0
      ! teardown_descendant_slot_leased "$child_wt" || child_leased=1
      if [ "$child_leased" = 1 ]; then
        FM_TASK_COPY_POOL_STATE_FILE=
        FM_TASK_COPY_POOL_STATE_ENTRIES=
        fm_task_copy_pool_slot_held "$child_wt" || {
          echo "REFUSED: child $child_id pool slot is no longer durably reserved; retaining its task record and contents" >&2
          return 1
        }
      fi
      if fm_treehouse_available; then
        # A forced secondmate teardown scrubs every child copy it returns and
        # checks that return for residue, exactly as the parent's own return
        # and the non-pool child return above do; a dirty or unverifiable
        # return is a lost pool slot (exit 4 after cleanup).
        teardown_scrub_scratch_copy "$child_wt" "$child_id" || return $?
        if teardown_treehouse_return "$child_wt" "$child_proj" "child worktree" "$child_id"; then
          teardown_note_dirty_return "$child_wt"
          fm_treehouse_slot_owner_release "$child_wt" "$child_id" || return 1
        else
          child_return_rc=$?
          if [ "$child_return_rc" -eq "$TEARDOWN_TREEHOUSE_LOCK_REFUSED" ] \
             || [ "$child_return_rc" -eq "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED" ]; then
            return "$child_return_rc"
          fi
          if [ "$child_leased" = 1 ]; then
            echo "REFUSED: child $child_id pool slot is durably leased and its return failed; retaining the slot, its task record and the pending-return record for a retry" >&2
            return 1
          fi
          safe_rm_rf_child_worktree "$child_wt" "$child_proj" "$child_id" || return 1
        fi
      else
        if [ "$child_leased" = 1 ]; then
          echo "REFUSED: child $child_id pool slot is durably leased and treehouse is not installed to return it; retaining the slot, its task record and the pending-return record for a retry" >&2
          return 1
        fi
        safe_rm_rf_child_worktree "$child_wt" "$child_proj" "$child_id" || return 1
      fi
    fi
    fm_backlog_atomic_transition remove "$sub_state/$child_id.meta" "task record" "$sub_state" || return 1
    [ "$DESCENDANT_LEGACY_CUSTODY" = 1 ] || teardown_release_descendant_project_locks || return 1
    rm -f "$sub_state/$child_id.turn-ended" "$sub_state/$child_id.progress" \
      "$(fm_wake_signal_seen_path "$sub_state" "$sub_state/$child_id.turn-ended")" \
      "$sub_state/$child_id.pi-ext.ts" "$sub_state/$child_id.omp-ext.ts" "$sub_state/$child_id.omp-fallback.yml" \
      "$sub_state/$child_id.live-model" \
      "$sub_state/$child_id.omp-session.json" "$sub_state/$child_id.reboot-notice" \
      "$sub_state/$child_id.write-confinement.sb" \
      "$sub_state/$child_id.grok-turnend-token" "$sub_state/$child_id.kimi-turnend-token" \
      "$sub_state/$child_id.muse-session" "$sub_state/$child_id.muse-session-current" \
      "$sub_state/$child_id.cursor-session" "$sub_state/$child_id.reconcile-nudged" \
      "$sub_state/$child_id.claude-settings.json" "$sub_state/$child_id.devin-config.json" \
      "$sub_state/.$child_id.branch-outcome-index" "$sub_state/.$child_id.wait-identity"
    chmod u+w "$sub_state/$child_id.git-hooks" 2>/dev/null || true
    rm -rf "$sub_state/$child_id.git-hooks"
  done
}

remove_secondmate_registry_entry() {
  local id=$1 reg=$2 tmp
  [ -f "$reg" ] || return 0
  tmp="$reg.tmp.$$"
  grep -vE "^- $id( |$)" "$reg" > "$tmp" || true
  mv "$tmp" "$reg"
}

teardown_launch_home_token() {
  local home=$1 root hash
  root=$(cd "$home" 2>/dev/null && pwd -P) || root=$home
  if command -v shasum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | shasum -a 256 | awk '{print $1}')
  elif command -v sha256sum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | sha256sum | awk '{print $1}')
  else
    return 1
  fi
  case "$hash" in
    *[!0-9a-fA-F]*|'') return 1 ;;
  esac
  printf '%s' "$hash"
}
LAUNCH_HOME_TOKEN=$(teardown_launch_home_token "$FM_HOME") || LAUNCH_HOME_TOKEN=
# An unresolvable durable parent binding refuses by name before the custody
# walks below, which climb the same parent records and would only report a
# home they cannot resolve.
if [ "$FORCE" != "--force" ] && [ "$PUBLIC_FOLLOWUP_PARENT_UNRESOLVED" = 1 ]; then
  echo "REFUSED: cannot resolve the primary home for marked secondmate $SECOND_MATE_ID; refusing cleanup without its durable parent binding." >&2
  exit 1
fi
require_cleanup_copy_clearance "$META" "$ID" "$STATE" "$TASK_TMP" || exit 1
if [ -n "$LAUNCH_HOME_TOKEN" ]; then
  require_cleanup_copy_clearance "$META" "$ID" "$STATE" "/tmp/fm-$ID+$LAUNCH_HOME_TOKEN" || exit 1
fi

teardown_acquire_project_lock || exit $?
require_owned_task_worktree_slot || exit 1
require_shared_task_worktree_slot || exit 1
if teardown_owns_worktree; then
  require_exclusive_task_worktree_slot || exit 1
fi
teardown_release_project_lock || exit 1
if [ "$KIND" != secondmate ] && teardown_owns_worktree \
   && ! fm_treehouse_pool_slot "$PROJ" "$WT"; then
  require_exclusive_worktree_slot_record "$META" "$ID" "$STATE" "$WT" || exit 1
fi
# Shared custody permits leaving the root intact, not signalling a nested
# copy another record also owns. Use the same per-copy clearance as the
# ordinary route before any run, launch-agent or process cleanup.
if [ "$KIND" != secondmate ] && [ "$TEARDOWN_SLOT_SHARED" = 1 ] \
    && [ -d "$WT" ] && [ "$(fm_task_copy_canonical_dir "$WT")" != "$TEARDOWN_SHARED_SLOT" ]; then
  require_exclusive_worktree_slot_record "$META" "$ID" "$STATE" "$WT" || exit 1
fi
teardown_nested_slot prove || exit 1
[ "$KIND" = secondmate ] || teardown_prove_slot_manifest "${TEARDOWN_ENCLOSING_SLOT:-$WT}"

validate_pr_poll_cleanup "$STATE" "$ID" || exit 1

if [ "$KIND" = secondmate ]; then
  LOCAL_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$LOCAL_REGISTRY_LOCK" || exit 1
  LOCAL_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
  fm_lock_acquire_wait "$LOCAL_HANDOFF_LOCK" || exit 1
  [ -n "$HOME_PATH" ] || HOME_PATH=$WT
  validate_firstmate_home_for_removal "$HOME_PATH" "secondmate home" "$ID" "$SECONDMATE_REG" >/dev/null || exit 1
  if fm_treehouse_pool_slot "$FM_ROOT" "$HOME_PATH"; then
    require_registered_slot_copies "$ID" "$HOME_PATH" || exit 1
  fi
  if [ "$FORCE" = "--force" ]; then
    preflight_descendant_task_locks "$HOME_PATH" || exit 1
    validate_firstmate_home_children_removal "$HOME_PATH" || exit 1
    require_cleanup_copy_clearance "$META" "$ID" "$STATE" "$HOME_PATH" home || exit 1
    require_cleanup_copy_clearance "$META" "$ID" "$STATE" "$WT" home || exit 1
    if [ "$BACKEND" = herdr ]; then
      teardown_herdr_admit_meta "$META" "$ID" "$STATE" || exit 1
    fi
    preflight_firstmate_home_herdr_children "$HOME_PATH" || exit 1
  fi
  if [ "$FORCE" != "--force" ]; then
    require_cleanup_copy_clearance "$META" "$ID" "$STATE" "$HOME_PATH" 1 || exit 1
    require_cleanup_copy_clearance "$META" "$ID" "$STATE" "$WT" 1 || exit 1
  fi
  handoff_wake_retire_stage_recover "$HOME_PATH" || exit 1
  handoff_wake_retire_validate || exit 1
  pending_replies_recovery_validate initial || exit 1
fi

if [ "$KIND" = secondmate ] && [ "$FORCE" != "--force" ]; then
  SUB_STATE="$HOME_PATH/state"
  if [ -d "$SUB_STATE" ]; then
    for child_meta in "$SUB_STATE"/*.meta; do
      [ -e "$child_meta" ] || continue
      echo "REFUSED: secondmate $ID still has in-flight work in $SUB_STATE." >&2
      echo "Found $(basename "$child_meta"). Let that home finish or explicitly discard with --force." >&2
      exit 1
    done
  fi
  secondmate_unresolved_pending_replies_refuse || exit 1
fi

if [ "$KIND" = secondmate ]; then
  preflight_firstmate_home_process_event_tree "$HOME_PATH" "secondmate home" || exit 1
fi

if [ "$KIND" = secondmate ]; then
  [ "$FORCE" != "--force" ] || preflight_descendant_treehouse_slots || exit 1
  teardown_decide_before_any_close || exit "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED"
fi
if [ "$KIND" = secondmate ] && [ "$FORCE" = "--force" ]; then
  teardown_release_herdr_locks
  cleanup_firstmate_home_children "$HOME_PATH" || exit $?
fi

if [ "$KIND" = scout ] && [ "$FORCE" != "--force" ]; then
  REPORT="$DATA/$ID/report.md"
  if [ ! -f "$REPORT" ] || [ -L "$REPORT" ] || [ ! -s "$REPORT" ]; then
    echo "REFUSED: scout task $ID has no report at $REPORT." >&2
    echo "The report is the work product. Have the crewmate write it, or use --force after explicit discard approval." >&2
    exit 1
  fi
  if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-captain-hold.sh" verify "$ID" >/dev/null; then
    echo "REFUSED: scout task $ID has not passed the captain-call completion gate." >&2
    echo "Inventory its report and any visual review through bin/fm-captain-hold.sh before teardown." >&2
    exit 1
  fi
fi

# A public commitment is not kept until its final reply lands in the ORIGINAL
# thread, and this cleanup removes the task records that make the promise
# reconcilable. Refuse while this home still owes a public reply for exactly this
# work. Both gates live in bin/fm-public-followup-lib.sh, so a home that never
# opted into the myfirstmate relay runs one [ -f ] test and nothing else here.
# The unresolved-parent refusal ran before the custody walks above.
if [ "$FORCE" != "--force" ] \
  && [ -n "$PUBLIC_FOLLOWUP_STATE" ] \
  && [ "$PUBLIC_FOLLOWUP_RELAY_ACTIVE" = 1 ] \
  && fm_pf_has_registrations "$PUBLIC_FOLLOWUP_STATE"; then
  if ! PUBLIC_FOLLOWUP_BLOCKING=$(FM_HOME="$PUBLIC_FOLLOWUP_HOME" FM_STATE_OVERRIDE="$PUBLIC_FOLLOWUP_STATE" \
      "$SCRIPT_DIR/fm-public-followup.sh" guard-work "$PUBLIC_FOLLOWUP_WORK_HOME" "$ID" 2>/dev/null); then
    echo "REFUSED: task $ID still owes a public reply through the myfirstmate relay." >&2
    printf '%s\n' "$PUBLIC_FOLLOWUP_BLOCKING" >&2
    echo "Deliver it with bin/fm-public-followup.sh deliver <obligation-id>, waive it with bin/fm-tasks-axi.sh public-followup waive, or use --force after explicit discard approval." >&2
    exit 1
  fi
fi

# Non-blocking: a delivered public loop is not a teardown refusal (guard-work
# already passed), but tearing down a ship whose PR merged while a loop is still
# open with nothing owed is the moment the drop is detectable.
if [ "$KIND" = ship ] && [ -n "$PR_URL" ] \
    && [ -n "$PUBLIC_FOLLOWUP_STATE" ] \
    && [ "${PUBLIC_FOLLOWUP_RELAY_ACTIVE:-0}" = 1 ] \
    && fm_pf_has_delivered_open_loops "$PUBLIC_FOLLOWUP_STATE"; then
  echo "warning: an open public loop with nothing owed is still recorded in the consent-holding home while cleaning up ship task $ID. Hand it on with bin/fm-public-followup.sh rechain or close it with retire --reason." >&2
fi

# Non-blocking: the legacy Relay link is not guarded as a refusal.
X_REQUEST=$(grep '^x_request=' "$META" 2>/dev/null | tail -1 | cut -d= -f2- || true)
if [ -n "$X_REQUEST" ]; then
  echo "warning: task $ID still carries an unreconciled Relay request link ($X_REQUEST) on its task record." >&2
fi

require_worktree_teardown_safety
case "$KIND" in
  secondmate|scout) ;;
  *)
    if [ "$FORCE" = --force ]; then
      "$SCRIPT_DIR/fm-guard-event.sh" teardown-unlanded bypass --rule landed-work --task "$ID" --override --cleared-by force 2>/dev/null || true
    fi
    ;;
esac

TEARDOWN_HERDR_SESSION=
TEARDOWN_HERDR_PANE=
if [ "$BACKEND" = herdr ]; then
  teardown_herdr_admit_meta "$META" "$ID" "$STATE" || exit 1
  fm_backend_herdr_parse_target "$T" || exit 1
  TEARDOWN_HERDR_SESSION=$FM_BACKEND_HERDR_SESSION
  TEARDOWN_HERDR_PANE=$FM_BACKEND_HERDR_PANE
fi
teardown_release_herdr_locks
# Every refusal the state at entry decides, in one pass that leaves no
# persistent change (it creates and removes its private run directory), before
# the first protected mutation (teardown_entry_preflight).
if ! teardown_entry_preflight; then
  [ -z "$TEARDOWN_PREFLIGHT_ERROR" ] \
    || echo "REFUSED: $TEARDOWN_PREFLIGHT_ERROR; nothing was changed and every task record is retained. Fix what is named and re-run." >&2
  exit 1
fi
# Prepare the non-authoritative close record and retire any previous marker
# outside presentation custody. The EXIT trap retires this stage on refusal;
# the legacy stamp and authoritative publication wait for exact reacquisition.
if teardown_is_dropping; then
  TEARDOWN_DROPPING=1
fi
BACKLOG_CLOSED=0
BACKLOG_TRANSITION=$TEARDOWN_BACKLOG_TRANSITION
BACKLOG_TRANSITION_FLAGS=()
[ "$BACKLOG_TRANSITION" = close ] || BACKLOG_TRANSITION_FLAGS=(--retain)
BACKLOG_SKIP_REASON=
if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  backlog_done_args || {
    echo "error: the pending backlog $BACKLOG_TRANSITION for $ID is not replayable; refusing destructive teardown" >&2
    exit 1
  }
  BACKLOG_CLOSE_MARKER=$(fm_backlog_close_marker_path "$STATE" "$ID") || exit 1
  if ! fm_backlog_close_marker_stage "$TEARDOWN_RUN_DIR/backlog-close" \
      "$ID" "$DATA" "$TEARDOWN_META_SPAWN_GEN" "$STATE" 0 \
      "${BACKLOG_TRANSITION_FLAGS[@]+"${BACKLOG_TRANSITION_FLAGS[@]}"}" \
      "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"; then
    echo "error: the pending backlog $BACKLOG_TRANSITION for $ID could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); retaining every durable task record" >&2
    exit 1
  fi
  BACKLOG_CLOSE_STAGE="$TEARDOWN_RUN_DIR/backlog-close"
else
  if [ "$CLEANUP_RECOVERY" = orca ]; then
    BACKLOG_SKIP_REASON="Orca cleanup recovery is not a launched backlog worker"
  else
    BACKLOG_SKIP_REASON=$TEARDOWN_BACKLOG_SKIP_REASON
  fi
fi

# Every landed/discard-work refusal above has now passed (or --force skipped
# them). Fix 1, Fix 3, and Fix 2 (see script header) run here, unconditionally on
# --force, and before ANY destructive step below - a still-parked run, loaded
# private agent, or leaked process can own live work in this exact worktree. Not for
# kind=secondmate: a secondmate home's own runtime lifecycle is owned by the
# dedicated process-event and firstmate-home removal machinery further below,
# not by task-worktree cleanup.
# Every refusal above leaves the slot as it found it. Reserve it under fresh
# project custody only now, immediately before the first destructive step. A peer
# slot is never reserved, because nothing slot-wide is returned. A held slot is
# reserved the same way and must end up durably leased, because it is never
# returned and a later treehouse get could otherwise reset it over the foreign
# copies it holds; a slot in a superseded pool folder is leased by its exact
# path. This task's misdirected leases are released after the reservation and
# the held-copy record checks below.
if [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ] && teardown_owns_worktree && [ -z "$TEARDOWN_PEER_SLOT" ]; then
  teardown_acquire_project_lock || exit $?
  if ! TEARDOWN_RESERVED_SLOT=$(teardown_live_slot_path); then
    TEARDOWN_RESERVED_SLOT=$(teardown_record_enclosing_slot "$META" "$PROJ" "$WT") || exit 1
    fm_treehouse_slot_owner_state "$TEARDOWN_RESERVED_SLOT" "$ID"
    case "$FM_TREEHOUSE_SLOT_OWNER" in
      mine) ;;
      absent) teardown_release_enclosing_slot || exit 1 ;;
      *) require_owned_task_worktree_slot "$TEARDOWN_RESERVED_SLOT" || exit 1 ;;
    esac
  else
    require_owned_task_worktree_slot "$TEARDOWN_RESERVED_SLOT" || exit 1
  fi
  if [ -n "$TEARDOWN_RESERVED_SLOT" ]; then
    require_exclusive_worktree_slot_record "$META" "$ID" "$STATE" "$TEARDOWN_RESERVED_SLOT" || exit 1
    if ! teardown_reserve_pool_slot "$TEARDOWN_RESERVED_SLOT" \
        || { [ -n "$TEARDOWN_HELD_SLOT" ] && [ "$TEARDOWN_SLOT_CUSTODY" != lease ] \
          && { [ "$TEARDOWN_SLOT_SUPERSEDED" != 1 ] \
            || ! { teardown_lease_slot_by_path "$TEARDOWN_RESERVED_SLOT" "$PROJ" "$ID" && TEARDOWN_SLOT_CUSTODY=lease; }; }; }; then
      [ -z "$TEARDOWN_HELD_SLOT" ] || echo "REFUSED: pool slot $TEARDOWN_RESERVED_SLOT could not be durably leased, and a held close never leaves a pool slot without a durable lease, since a later treehouse get could reset it over the foreign copies it holds; nothing was removed." >&2
      exit 1
    fi
    teardown_mark_return_pending "$TEARDOWN_RESERVED_SLOT" || exit 1
  fi
  [ "$TEARDOWN_SLOT_CUSTODY" = project ] || [ "$TEARDOWN_SLOT_SUPERSEDED" = 1 ] || teardown_release_project_lock || exit 1
  teardown_owns_worktree || teardown_reprove_reassigned_slot
fi
if [ "$KIND" != secondmate ] && [ "$TEARDOWN_SLOT_SHARED" = 1 ]; then
  if [ -n "$TEARDOWN_SHARED_LEASE_HOLDER" ]; then
    teardown_acquire_project_lock || exit $?
    FM_TASK_COPY_POOL_STATE_FILE=
    FM_TASK_COPY_POOL_STATE_ENTRIES=
    if ! fm_task_copy_pool_slot_held "$TEARDOWN_SHARED_SLOT" \
        && ! teardown_lease_slot_by_path "$TEARDOWN_SHARED_SLOT" "$PROJ" "$TEARDOWN_SHARED_LEASE_HOLDER"; then
      echo "REFUSED: shared pool slot $TEARDOWN_SHARED_SLOT is in a superseded Treehouse pool folder and keeps copies, so it must be leased by its exact path, and a durable lease for task $TEARDOWN_SHARED_LEASE_HOLDER could not be proved, so another allocation could reset the remaining copies before reassociation; nothing was removed. Hold it in place by its exact path without touching its contents: (cd '$PROJ' && treehouse lease --path '$TEARDOWN_SHARED_SLOT' --lease-holder '$TEARDOWN_SHARED_LEASE_HOLDER')" >&2
      exit 1
    fi
    teardown_release_project_lock || exit 1
  fi
  fm_treehouse_slot_owner_state "$TEARDOWN_SHARED_SLOT" "$ID"
  [ "$FM_TREEHOUSE_SLOT_OWNER" != mine ] || teardown_mark_return_pending "$TEARDOWN_SHARED_SLOT" || exit 1
fi
# The captain's words are retained only now: after the preflight and the
# reservation's refusals, and before the first step that discards anything.
if [ "$FORCE" = "--force" ] && [ -n "$DROP_FILE" ] && [ "$KIND" != secondmate ]; then
  fm_backlog_drop_record "$DATA" "$ID" "$DROP_FILE" "$TEARDOWN_RUN_DIR" || {
    echo "REFUSED: cannot retain the captain's words for $ID; nothing was discarded." >&2
    exit 1
  }
fi
[ "$KIND" = secondmate ] || teardown_held_copies_record_or_refuse || exit 1
if [ "$TEARDOWN_SLOT_SUPERSEDED" = 1 ]; then
  teardown_release_misdirected_leases "$PROJ" "$ID" "$TEARDOWN_SLOT_SUPERSEDED_NAME"
  [ "$TEARDOWN_SLOT_CUSTODY" = project ] || teardown_release_project_lock || exit 1
fi
# The previous pending-close record is retired only now, after the reservation
# and held-copy refusals above, so a refusal that is decidable from the state at
# entry leaves its bytes as they were.
if ! fm_backlog_close_marker_clear "$STATE" "$ID"; then
  echo "error: the previous pending backlog $BACKLOG_TRANSITION for $ID could not be cleared ($FM_BACKLOG_TRANSITION_ERROR); refusing process cleanup" >&2
  exit 1
fi
[ "$KIND" = secondmate ] || teardown_decide_before_any_close || exit 1
if [ "$KIND" != secondmate ] && teardown_owns_worktree; then
  teardown_nested_slot retire
elif [ "$KIND" != secondmate ] && [ "$TEARDOWN_SLOT_SHARED" = 1 ] \
    && [ -d "$WT" ] && [ "$(fm_task_copy_canonical_dir "$WT")" != "$TEARDOWN_SHARED_SLOT" ]; then
  # Shared custody protects the slot root, not this retiring task's own
  # nested runtime. The ordinary identity proofs stay on this copy only, and
  # teardown_decide_before_any_close above decided every scan before anything
  # is aborted or signalled.
  conclude_task_no_mistakes_run "$WT" || exit 1
  reap_task_worktree_processes worktree "$WT" "$TASK_TMP" || exit 1
  require_worktree_teardown_safety
elif [ "$KIND" != secondmate ]; then
  # The task owns no copy here: teardown_tasktmp_only_decision above decided
  # whether an unproven tasktmp holder is named and left running (Fix 2 header).
  if ! reap_task_worktree_processes tasktmp "$TASK_TMP"; then
    teardown_tasktmp_only_decision || exit 1
    echo "teardown: leaving the tasktmp process(es) named above running in $TASK_TMP and continuing; nothing there was signalled after the refusal" >&2
  fi
fi
# Fix 4 (see script header): keep task identity records and the worktree until
# Docker cleanup succeeds, so a partial removal can be retried.
if [ "$KIND" != secondmate ] && ! teardown_docker_stacks "$ID" "$META" "$STATE" "$TEARDOWN_SLOT_REASSIGNED"; then
  echo "error: stopping this cleanup without removing the task's records, so the Docker objects still named for $ID can be reconciled and a rerun can retry." >&2
  exit 1
fi

if [ "$BACKEND" = herdr ]; then
  teardown_herdr_reacquire_meta "$META" "$ID" "$STATE" || {
    echo "error: teardown stopped before pane mutation; owned task processes may already have stopped, but no pending backlog transition was published" >&2
    exit 1
  }
fi

if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
# Roll the accepted legacy incarnation's stamp back to the record's exact
# pre-stamp bytes. Uses perl - already in the teardown lifecycle's curated PATH
# (truncate is not, and is absent on stock macOS) - and verifies the restored
# size before reporting success, so a rollback that cannot be proven complete
# is reported as not rolled back.
teardown_legacy_stamp_rollback() {
  [ "$TEARDOWN_LEGACY_PRESTAMP_SIZE" -gt 0 ] 2>/dev/null || return 1
  perl -e 'truncate($ARGV[0], $ARGV[1]) or exit 1' -- \
    "$META" "$TEARDOWN_LEGACY_PRESTAMP_SIZE" || return 1
  [ "$(wc -c < "$META" | tr -d ' ')" = "$TEARDOWN_LEGACY_PRESTAMP_SIZE" ] || return 1
  teardown_refresh_return_pending
}

  if [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ] && [ -z "$TEARDOWN_LEGACY_RETAINED_STAMP" ]; then
    TEARDOWN_LEGACY_PRESTAMP_SIZE=$(wc -c < "$META" | tr -d ' ')
    TEARDOWN_LEGACY_STAMP_FAILED=
    if [ -s "$META" ] && [ -n "$(tail -c 1 -- "$META" 2>/dev/null)" ]; then
      printf '\n' >> "$META" || TEARDOWN_LEGACY_STAMP_FAILED=newline
    fi
    if [ -z "$TEARDOWN_LEGACY_STAMP_FAILED" ]; then
      printf 'spawn_gen=%s\n' "$TEARDOWN_META_SPAWN_GEN" >> "$META" \
        || TEARDOWN_LEGACY_STAMP_FAILED=append
    fi
    if [ -z "$TEARDOWN_LEGACY_STAMP_FAILED" ] \
       && ! fm_backlog_meta_spawn_gen "$META" "$STATE"; then
      TEARDOWN_LEGACY_STAMP_FAILED=validate
    fi
    if [ -n "$TEARDOWN_LEGACY_STAMP_FAILED" ]; then
      teardown_legacy_stamp_rollback \
        || echo "error: the legacy incarnation stamp on $ID's record could not be rolled back; re-run teardown with --legacy-record after reconciling its endpoint" >&2
      if [ "$TEARDOWN_LEGACY_STAMP_FAILED" = validate ]; then
        echo "error: the stamped legacy incarnation does not validate for $ID ($FM_BACKLOG_TRANSITION_ERROR); refusing destructive teardown" >&2
      else
        echo "error: could not stamp the accepted legacy incarnation into task $ID's record; refusing destructive teardown" >&2
      fi
      exit 1
    fi
    teardown_refresh_return_pending || exit 1
  fi
  if ! fm_backlog_atomic_transition publish "$BACKLOG_CLOSE_STAGE" "$BACKLOG_CLOSE_MARKER" \
      "pending-close record" "$STATE"; then
    if [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ] && [ -z "$TEARDOWN_LEGACY_RETAINED_STAMP" ] \
       && teardown_legacy_stamp_rollback; then
      echo "error: the pending backlog $BACKLOG_TRANSITION for $ID could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); the accepted legacy incarnation was rolled back, retaining every durable task record" >&2
    else
      echo "error: the pending backlog $BACKLOG_TRANSITION for $ID could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); retaining every durable task record" >&2
      if [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ] && [ -z "$TEARDOWN_LEGACY_RETAINED_STAMP" ]; then
        echo "error: the legacy incarnation stamp on $ID's record could not be rolled back; re-run teardown with --legacy-record after reconciling its endpoint" >&2
      fi
    fi
    exit 1
  fi
  BACKLOG_CLOSE_STAGE=
  BACKLOG_CLOSED=1
fi

HERDR_PRESENTATION_JOURNAL="$STATE/$ID.herdr-presentation"
# teardown_herdr_journal_orphaned: true when the task's own journal names
# nothing the session-start sweep could still close - a version 1 attempt whose
# token-bearing projected workspace is confirmed gone, or a version 2 binding of
# exactly the recorded pane this teardown proves gone. Unreadable, malformed, or
# otherwise-bound journals, and a version 1 workspace still present or
# unreadable, are not orphans.
teardown_herdr_journal_orphaned() {
  fm_backend_source herdr || return 1
  fm_backend_herdr_projection_journal_snapshot "$HERDR_PRESENTATION_JOURNAL" "$ID" || return 1
  if [ "$FM_BACKEND_HERDR_JOURNAL_VERSION" = 1 ]; then
    fm_backend_herdr_projection_token_workspace_gone \
      "$TEARDOWN_HERDR_SESSION" "$HERDR_PRESENTATION_JOURNAL" "$ID"
  else
    [ "$FM_BACKEND_HERDR_JOURNAL_SESSION:$FM_BACKEND_HERDR_JOURNAL_PANE_ID" = "$T" ]
  fi
}
HERDR_PRESENTATION_RETIRE_CANDIDATE=0
HERDR_PRESENTATION_SESSION=
HERDR_PRESENTATION_PANE=
if [ "$BACKEND" = herdr ] \
   && { [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; }; then
  fm_backend_source herdr || true
  HERDR_PRESENTATION_SESSION=$(meta_value "$META" herdr_session)
  HERDR_PRESENTATION_WORKSPACE=$(meta_value "$META" herdr_workspace_id)
  HERDR_PRESENTATION_PANE=$(meta_value "$META" herdr_pane_id)
  if [ -n "$HERDR_PRESENTATION_SESSION" ] \
     && [ -n "$HERDR_PRESENTATION_WORKSPACE" ] \
     && [ -n "$HERDR_PRESENTATION_PANE" ] \
     && [ "$T" = "$HERDR_PRESENTATION_SESSION:$HERDR_PRESENTATION_PANE" ] \
     && fm_backend_herdr_projection_endpoint_matches_journal \
       "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_WORKSPACE" \
       "$HERDR_PRESENTATION_JOURNAL" "$ID"; then
    HERDR_PRESENTATION_RETIRE_CANDIDATE=1
  fi
fi

if [ "$HERDR_PRESENTATION_RETIRE_CANDIDATE" = 1 ]; then
  if teardown_herdr_session_lock_held "$HERDR_PRESENTATION_SESSION"; then
    # stderr is deliberately NOT discarded here. This is the highest-frequency
    # projected-close call site, and the helper's only stderr output is a real
    # warning - unverifiable workspace.move support, a refused focus-unsafe
    # close, an unconfirmed repositioned-workspace removal, or a failed exact
    # restore.
    # Swallowing them left a wrong active workspace with no operator-visible
    # signal at all. The close stays non-fatal exactly as before: the presence
    # gate below is what decides whether any durable record may be removed.
    fm_backend_herdr_projection_close_pane_focus_preserving \
      "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_PANE" || true
  else
    echo "warning: herdr presentation focus lock unavailable; refusing a concurrent focus-unsafe pane close" >&2
  fi
elif [ "$BACKEND" = herdr ]; then
  if teardown_herdr_session_lock_held "$TEARDOWN_HERDR_SESSION"; then
    fm_backend_herdr_kill_serialized "$TEARDOWN_HERDR_SESSION" "$TEARDOWN_HERDR_PANE" 2>/dev/null || true
  else
    echo "warning: herdr session presentation lock path is unavailable; skipping the pane close rather than closing unlocked" >&2
  fi
fi
if [ "$HERDR_PRESENTATION_RETIRE_CANDIDATE" = 1 ]; then
  if [ "$(fm_backend_herdr_pane_agent_state "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_PANE")" = dead ]; then
    rm -f "$HERDR_PRESENTATION_JOURNAL"
  else
    echo "warning: exact herdr task-pane close could not be confirmed for $ID; retaining the presentation journal and attempting no workspace cleanup" >&2
  fi
elif [ "$BACKEND" = herdr ] \
     && { [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; }; then
  echo "warning: herdr presentation journal for $ID was not retired by its close; no workspace cleanup was attempted" >&2
fi
teardown_release_herdr_locks

# Only now, after ordinary landing and runtime cleanup passed, consider this
# task's recovery archives. Forced discard never counts as archive landing.
reap_task_archive_branches

# Best-effort: drop the local task branch so the shared repo does not accumulate refs.
if [ "$BACKEND" = orca ] && [ "$KIND" != secondmate ]; then
  if teardown_owns_worktree && [ -d "$WT" ]; then
    branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
    teardown_retire_slot_manifest "$WT" || {
      "$SCRIPT_DIR/fm-guard-event.sh" teardown-unlanded deny --rule landed-work --task "$ID" --source-ok true 2>/dev/null || true
      exit 1
    }
    if [ "$branch" != "HEAD" ]; then
      if git -C "$WT" checkout --detach -q 2>/dev/null; then
        git -C "$WT" branch -D "$branch" >/dev/null 2>&1 || true
        fm_restore_branch_ref_dirs "$WT" "$(basename "$PROJ")" "$branch"
      fi
    fi
    rm -f "$WT/.claude/settings.local.json" "$WT/.opencode/plugins/fm-turn-end.js" \
      "$WT/.opencode/plugins/fm-busy-state.js" \
      "$WT/.fm-grok-turnend" "$WT/.fm-kimi-turnend"
  fi
  if [ -n "$T_ORCA" ]; then
    fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" \
      || { endpoint_close_refusal "$ID" "$BACKEND" "$T" 0; exit 1; }
  fi
  if teardown_owns_worktree && [ -d "$WT" ]; then
    fm_backend_remove_worktree "$BACKEND" "$ORCA_WORKTREE_ID"
  fi
elif [ "$KIND" != secondmate ] && ! teardown_owns_worktree; then
  if [ "$TEARDOWN_SLOT_SHARED" = 1 ]; then
    TEARDOWN_DEFERRED_POOL_CLEANUP=shared
  fi
elif [ "$KIND" != secondmate ] && { [ -n "$TEARDOWN_PEER_SLOT" ] || [ -n "$TEARDOWN_HELD_SLOT" ]; }; then
  if [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ]; then
    TEARDOWN_DEFERRED_POOL_CLEANUP=peers
  else
    teardown_nested_slot return
  fi
elif [ "$TEARDOWN_KEEP_COPY" = 1 ] && [ -z "$TEARDOWN_ENCLOSING_SLOT" ]; then
  :
elif { [ -d "$WT" ] || [ -n "$TEARDOWN_ENCLOSING_SLOT" ]; } && [ "$KIND" != secondmate ]; then
  # Admission can need pool custody for a nested copy even when this task
  # owns no slot to return. Only a proved return slot takes the reserved route.
  if [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ] && [ -n "$TEARDOWN_RETURN_SLOT" ]; then
    TEARDOWN_DEFERRED_POOL_CLEANUP='return'
  else
    teardown_nested_slot return
  fi
fi

if [ "$BACKEND" != herdr ] && [ "$BACKEND" != orca ] && [ "$TEARDOWN_WINDOWLESS" != 1 ]; then
  fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" \
    || endpoint_close_refusal "$ID" "$BACKEND" "$T" 1 || exit 1
fi
# A refused, skipped, or failed Herdr close must never erase a live task's
# durable endpoint identity: unless the exact pane is confirmed gone, retain
# every record and stop before any removal below so a later rerun can retry
# the locked close. Only a structured not-found proves the pane gone; unknown
# presence, missing or malformed endpoint identity, and missing confirmation
# machinery all refuse.
if [ "$BACKEND" = herdr ]; then
  fm_backend_source herdr || true
  if ! declare -F fm_backend_herdr_endpoint_confirmed_gone >/dev/null 2>&1; then
    echo "error: herdr endpoint confirmation is unavailable for $ID; retaining every durable task record" >&2
    exit 1
  fi
  if ! fm_backend_herdr_endpoint_confirmed_gone "$T"; then
    echo "error: herdr pane $T for $ID is not confirmed gone after its close was refused, skipped, or failed; retaining every durable task record - rerun teardown once the close can run under the session lock" >&2
    exit 1
  fi
fi
if [ "$KIND" != secondmate ]; then
  REPORT_RC=0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    "$SCRIPT_DIR/fm-inactive-reconcile.sh" report "$ID" ${FORCE:+"$FORCE"} || REPORT_RC=$?
  if [ "$REPORT_RC" -eq "$FM_PROJECT_LOCK_BUSY_EXIT" ]; then
    echo "UNKNOWN: the no-mistakes daemon went silent, so whether $ID's final outcome is accepted is unknown; every durable task record is kept, retry teardown." >&2
    exit "$FM_PROJECT_LOCK_BUSY_EXIT"
  elif [ "$REPORT_RC" -ne 0 ]; then
    echo "error: $ID's final outcome has not reached the parent channel; retaining every durable task record so a rerun can retry the delivery" >&2
    exit 1
  fi
fi
if [ "$KIND" = secondmate ]; then
  [ -n "$HOME_PATH" ] || HOME_PATH=$WT
  handoff_wake_retire_stage \
    || { echo "error: receiver wake cleanup could not be staged; preserving the secondmate home and route" >&2; exit 1; }
  pending_replies_recovery_validate recheck \
    || { echo "error: local pending-reply recovery paths changed; preserving the secondmate home and route" >&2; exit 1; }
  if remove_firstmate_home "$HOME_PATH" "secondmate home" "$ID" "$SECONDMATE_REG"; then
    :
  else
    rc=$?
    handoff_wake_retire_stage_restore \
      || echo "error: receiver wake restoration failed; recovery state remains at $HANDOFF_WAKE_RETIRE_STAGE" >&2
    exit "$rc"
  fi
  handoff_wake_retire_stage_commit \
    || { echo "error: receiver wake cleanup failed; preserving the secondmate route for retry" >&2; exit 1; }
  if [ "$PENDING_REPLIES_DIR_PRESENT" -eq 1 ]; then
    pending_replies_cleanup_for_task "$STATE/pending-replies" "$PENDING_REPLIES_DIR_REAL" \
      || { echo "error: local pending-reply cleanup failed; preserving the secondmate route for retry" >&2; exit 1; }
  fi
  remove_secondmate_registry_entry "$ID" "$SECONDMATE_REG" || exit 1
fi
remove_grok_turnend_auth "$STATE" "$ID" || exit 1
remove_kimi_turnend_auth "$STATE" "$ID" || exit 1
fm_backend_clear_transition "$BACKEND" "$STATE" "$T" || true
# Remove the per-task temp root (/tmp/fm-<id>/, incl. its gotmp/) recorded by spawn.
# Read before the state-file rm below; empty (pre-fix tasks without tasktmp=) is a no-op.
[ -n "$TASK_TMP" ] && rm -rf "$TASK_TMP"
# Retire only this Firstmate home's launch namespace. Its never-reused per-spawn
# files leave the equal task-id namespace of every other home untouched.
if [ -n "$LAUNCH_HOME_TOKEN" ]; then
  rm -rf "/tmp/fm-$ID+$LAUNCH_HOME_TOKEN"
fi
remove_pr_poll_artifacts "$STATE" "$ID" || exit 1
retire_busy_state "$STATE" "$ID" "$BUSY_GEN" || exit 1
# Opt-in fleet activity ledger (docs/fleet-ledger.md), before the status log is
# retired so its last lines are captured; off costs one file test.
[ ! -e "$CONFIG/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-fleet-ledger.sh" cleaned_up "$ID" || true
status_retire_presentation_task "$STATE" "$ID" "$TEARDOWN_RUN_DIR" || exit 1
fm_wake_queue_prune_task "$STATE" "$ID" "$T" 2>/dev/null || true
teardown_task_runtime_paths
rm -f "${TEARDOWN_RUNTIME_PATHS[@]}"
# The steering inbox (bin/fm-task-inbox-lib.sh) is runtime state for the
# retired endpoint; teardown only runs after landing is confirmed, so any
# leftover unhandled steer here is moot rather than unlanded work.
# state/<id>.git-hooks is the spawn-owned commit-msg strip directory, left
# read-only by its installer.
chmod u+w "$STATE/$ID.git-hooks" 2>/dev/null || true
rm -rf "$STATE/$ID.inbox" "$STATE/$ID.git-hooks" "$STATE/.nm-read-cache-$ID" "$STATE/$ID.dsh" "$STATE/$ID.skill-picker"
# A presentation journal the close path left behind is orphaned once the
# recorded pane is proven gone (the Herdr gate above) unless it still names a
# live projected workspace - a version 2 binding of some other pane, or a
# version 1 attempt whose token-bearing workspace is still present - which the
# session-start sweep alone may judge (header).
if [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; then
  if teardown_herdr_journal_orphaned; then
    rm -f "$HERDR_PRESENTATION_JOURNAL"
  else
    echo "warning: retaining herdr presentation journal for $ID; it still names a projected workspace the session-start sweep owns, not the closed endpoint" >&2
  fi
fi
# Slow endpoint, reporting and status work is complete. Return the reserved
# slot and retire its record in one pool critical section: publishing an
# available slot while its old record still names it would let the next holder
# see a false shared-slot collision. Backlog completion and clone sync need
# only task custody and run after project custody is released.
if [ -n "$TEARDOWN_DEFERRED_POOL_CLEANUP" ]; then
  teardown_mark_return_pending "${TEARDOWN_RETURN_SLOT:-${TEARDOWN_PEER_SLOT:-$TEARDOWN_SHARED_SLOT}}" || exit 1
  if [ "$TEARDOWN_DEFERRED_POOL_CLEANUP" = return ] || [ "$TEARDOWN_DEFERRED_POOL_CLEANUP" = peers ]; then
    TEARDOWN_PROOF_OUTCOME="earlier cleanup steps already ran, but nothing was removed and the slot keeps its contents; --force does not waive this proof"
    teardown_reprove_same_route || exit 1
    if [ "$TEARDOWN_DEFERRED_POOL_CLEANUP" = peers ] && [ -n "$TEARDOWN_PEER_SLOT" ]; then
      # As in teardown_nested_slot return, the claim moves before any copy
      # goes, so a handoff that refuses leaves every copy in place.
      [ ! -d "$WT" ] || require_worktree_teardown_safety
      teardown_peer_claim_handoff
    fi
    teardown_foreign_copies_release || exit 1
    [ ! -d "$WT" ] || require_worktree_teardown_safety
    teardown_own_locked_copies_release || exit 1
  fi
  [ "$TREEHOUSE_PROJECT_LOCK_HELD" = 1 ] || teardown_acquire_project_lock wait || exit $?
  if [ "$TEARDOWN_DEFERRED_POOL_CLEANUP" = shared ]; then
    # Drop only this task's claim, never the remaining task's durable lease.
    fm_treehouse_slot_owner_release "$TEARDOWN_SHARED_SLOT" "$ID"
    fm_treehouse_slot_owner_state "$TEARDOWN_SHARED_SLOT" "$ID"
    if [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] || [ "$FM_TREEHOUSE_SLOT_OWNER" = unsafe ]; then
      echo "error: could not release task $ID's shared-slot claim; retaining its task record for a retry" >&2
      exit 1
    fi
  elif [ "$TEARDOWN_DEFERRED_POOL_CLEANUP" = peers ]; then
    # Dirt or HEAD may change while the final pool admission queues; repeat the
    # local proof under custody, as the return does, before the copy goes.
    [ ! -d "$WT" ] || validate_worktree_teardown_safety || exit 1
    teardown_nested_slot return
  else
    TEARDOWN_DEFERRED_RETURN_SLOT=$TEARDOWN_RETURN_SLOT
    require_owned_task_worktree_slot "$TEARDOWN_RETURN_SLOT" || exit 1
    if ! teardown_owns_worktree; then
      teardown_reprove_reassigned_slot
    elif [ -n "$TEARDOWN_DEFERRED_RETURN_SLOT" ] && [ -z "$TEARDOWN_RETURN_SLOT" ]; then
      :
    else
      require_exclusive_worktree_slot_record "$META" "$ID" "$STATE" "$TEARDOWN_RETURN_SLOT" || exit 1
      if [ "$TEARDOWN_SLOT_CUSTODY" != project ]; then
        FM_TASK_COPY_POOL_STATE_FILE=
        FM_TASK_COPY_POOL_STATE_ENTRIES=
        fm_task_copy_pool_slot_held "$TEARDOWN_RETURN_SLOT" || {
          if [ -n "$TEARDOWN_RETURN_SLOT" ]; then
            echo "REFUSED: reserved pool slot $TEARDOWN_RETURN_SLOT lost its durable lease; retaining the task record and contents" >&2
          else
            echo "REFUSED: no pool slot was resolved for task $ID's return, so no durable lease can be proved; retaining the task record and contents" >&2
          fi
          exit 1
        }
      fi
      # Dirt or HEAD may change while the final pool admission queues. Repeat
      # the local proof under custody; an uncached HEAD refuses without fetching
      # and an index lock refuses without sleeping or retrying here.
      [ ! -d "$WT" ] || validate_worktree_teardown_safety || exit 1
      teardown_nested_slot return
    fi
  fi
  teardown_owed_slot_settled || exit 1
  fm_backlog_atomic_transition remove "$META" "task record" "$STATE" || exit 1
  TEARDOWN_META_REMOVED=1
  teardown_release_project_lock || exit 1
fi
[ -z "$TEARDOWN_HELD_SLOT" ] || ! teardown_owns_worktree || teardown_held_copies_report
# The record is gone, so the backlog must not still show this task in flight
# when teardown reports success. Still under this task's meta lock, so a steer
# racing the same id stays serialized exactly as it was before. A captain-held
# row takes the retain transition here instead of the close: same record, same
# ordering, the row returns to Queued with its deliverable recorded.
if ! teardown_owed_slot_settled; then
  fm_lock_release "$META_LOCK"
  META_LOCK_HELD=0
  exit 1
fi
TEARDOWN_CLOSE_META=$META
[ "$TEARDOWN_META_REMOVED" != 1 ] || TEARDOWN_CLOSE_META=
if [ "$BACKLOG_CLOSED" = 1 ]; then
  if ! fm_backlog_atomic_transition "$BACKLOG_TRANSITION" "$TEARDOWN_CLOSE_META" "$BACKLOG_CLOSE_MARKER" \
      "$DATA" "$ID" "$STATE" "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"; then
    fm_lock_release "$META_LOCK"
    META_LOCK_HELD=0
    if [ "$BACKLOG_TRANSITION" = retain ]; then
      echo "error: $ID's endpoint and local copy are cleaned up, but its captain-held backlog item could not be returned to Queued atomically ($FM_BACKLOG_TRANSITION_ERROR); the pending retention is recorded and the next session start retries it" >&2
    else
      echo "error: $ID's endpoint and local copy are cleaned up, but its backlog item could not be closed atomically ($FM_BACKLOG_TRANSITION_ERROR); the pending close is recorded and the next session start retries it" >&2
    fi
    exit 1
  fi
elif [ "$KIND" = secondmate ] && [ ! -e "$STATE" ] && [ ! -L "$STATE" ]; then
  # A nested remote retirement can keep its route record inside the home being
  # removed. remove_firstmate_home above already performed that physical
  # deletion; do not turn its confirmed absence into a false cleanup failure.
  :
else
  if ! fm_backlog_atomic_transition remove "$STATE/$ID.meta" "task record" "$STATE"; then
    fm_lock_release "$META_LOCK"
    META_LOCK_HELD=0
    echo "error: $ID's endpoint and local copy are cleaned up, but its task record could not be removed ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
fi
# The close is complete: the record of each kept own copy is marked with it, so a retry of
# this task is told it is already closed.
teardown_retained_mark_closed
fm_lock_release "$META_LOCK"
META_LOCK_HELD=0
case "$KIND:$FORCE" in
  secondmate:*|scout:*|*:--force) ;;
  *) "$SCRIPT_DIR/fm-guard-event.sh" teardown-unlanded allow --rule landed-work --task "$ID" 2>/dev/null || true ;;
esac
# Opt-in fleet activity ledger (docs/fleet-ledger.md): the item is now Done, so
# record when it closed and on what evidence. A retained (captain-held) item
# returned to Queued is not a completion and writes nothing. A close the next
# session start replays is recorded there instead (bin/fm-backlog-transition-lib.sh).
if [ "$BACKLOG_CLOSED" = 1 ] && [ "$BACKLOG_TRANSITION" = close ]; then
  fm_backlog_ledger_closed "$STATE" "$CONFIG" "$ID" "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"
fi
rm -f "$STATE/$ID.teardown-return-pending"
[ "$TEARDOWN_POOL_SLOT_LOST" != 0 ] || teardown_friction_outcome completed
if [ "$KIND" != scout ] && [ "$KIND" != secondmate ] && [ "$MODE" != local-only ] \
    && teardown_owns_worktree; then
  "$FM_ROOT/bin/fm-fleet-sync.sh" "$PROJ" || true
fi
# A secondmate retirement may remove the home containing an overridden control
# state directory. Do not let the side-band refresh recreate that retired home.
if [ -d "$STATE" ]; then
  "$SCRIPT_DIR/fm-home-summary-refresh.sh" --detach || true
fi
if [ "$TEARDOWN_POOL_SLOT_LOST" = 1 ]; then
  echo "teardown $ID finished its cleanup and removed its task record, but a returned pool slot did not come back clean (see the warning above); clear those paths so the pool can reuse the slot" >&2
elif [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ]; then
  echo "teardown $ID complete (window ${T:-none}, worktree $WT, legacy record accepted without spawn_gen: endpoint $TEARDOWN_LEGACY_ENDPOINT, incarnation $TEARDOWN_META_SPAWN_GEN)"
elif [ "$TEARDOWN_SLOT_SHARED" = 1 ]; then
  echo "teardown $ID complete (window ${T:-none}; shared pool slot $TEARDOWN_SHARED_SLOT and every copy inside it left untouched; only this task's own slot claim, if present, released)"
elif [ -n "$TEARDOWN_HELD_SLOT" ] && [ "${#TEARDOWN_RETAINED[@]}" -gt 0 ] && teardown_owns_worktree; then
  echo "teardown $ID complete (window ${T:-none}; the task's own work is landed and its record is closed, but own nested copy ${TEARDOWN_RETAINED[0]} was kept by Vernant's closeout driver and stays untouched in pool slot $TEARDOWN_HELD_SLOT, reserved under a durable lease and unreturned; retained record: $(teardown_retained_receipt "$DATA" "${TEARDOWN_RETAINED[0]}"))"
elif [ -n "$TEARDOWN_HELD_SLOT" ] && teardown_owns_worktree; then
  echo "teardown $ID complete (window ${T:-none}; the task's own work is landed and its record is closed, but pool slot $TEARDOWN_HELD_SLOT is reserved under a durable lease and unreturned, with every foreign copy in it exactly as it was)"
elif [ -n "$TEARDOWN_PEER_SLOT" ] && teardown_owns_worktree; then
  echo "teardown $ID complete (window ${T:-none}; nested reassociated worktree $WT removed; pool slot $TEARDOWN_PEER_SLOT left in place, since task ${TEARDOWN_PEER_IDS[*]} still works in it)"
elif [ -n "$TEARDOWN_ENCLOSING_SLOT" ] && teardown_owns_worktree; then
  echo "teardown $ID complete (window ${T:-none}; nested reassociated worktree $WT removed and its pool slot $TEARDOWN_ENCLOSING_SLOT returned)"
elif [ "$TEARDOWN_KEEP_COPY" = 1 ] && [ -n "$TEARDOWN_RECORD_SLOT" ] && [ ! -d "$WT" ]; then
  echo "teardown $ID complete (window ${T:-none}; nested reassociated worktree $WT was already removed by an earlier teardown, and its pool slot $TEARDOWN_RECORD_SLOT is no longer this task's, so it was left alone)"
elif [ "$TEARDOWN_KEEP_COPY" = 1 ]; then
  echo "teardown $ID complete (window ${T:-none}; reassociated worktree $WT left in place, since it is not a pool slot)"
elif teardown_owns_worktree; then
  echo "teardown $ID complete (window ${T:-none}, worktree $WT)"
else
  echo "teardown $ID complete (window ${T:-none}; pool slot $WT left to task $TEARDOWN_SLOT_REASSIGNED_TO${TEARDOWN_SLOT_REASSIGNED_HOME:+ (home $TEARDOWN_SLOT_REASSIGNED_HOME)}, which it was reassigned to)"
fi
for teardown_prior_copy in ${TEARDOWN_PRIOR_COPIES[@]+"${TEARDOWN_PRIOR_COPIES[@]}"}; do
  echo "notice: $ID's prior copy $teardown_prior_copy (from a reassociation) was left untouched; return or remove it only after confirming its contents are landed or unwanted"
done
[ "$KIND" = secondmate ] || teardown_skipped_copies || true
backlog_refresh_reminder
[ "$TEARDOWN_POOL_SLOT_LOST" = 0 ] || exit "$TEARDOWN_LOST_SLOT_EXIT"
