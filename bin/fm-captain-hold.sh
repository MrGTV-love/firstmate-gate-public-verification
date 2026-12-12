#!/usr/bin/env bash
# fm-captain-hold.sh - deterministic mechanics for tasks held for the captain.
#
# The semantic policy is owned once by
# .agents/skills/captain-hold-lifecycle/SKILL.md. This script never reads
# report, visual-review, chat, or terminal prose to guess whether the captain
# owes an answer. The invoking agent decides what is genuinely waiting on the
# captain; this script supplies guarded creation, a durable record of what the
# captain actually said, the investigation completion gate, and the one
# keyed-answer intake every channel feeds.
#
# There is no separate decision type. A captain call is an ordinary backlog
# task held for the captain through this script's mandatory `hold` subcommand,
# and its identity is simply the task id. Older installs created derived
# `<origin>-decision-<key>` identities through a since-removed decision command;
# those rows are already plain task ids, so they keep working here unchanged, and
# the legacy inputs noted below resolve them without a migration.
# All backlog reads and mutations address the active home's configured data
# directory the way bin/fm-backlog-transition-lib.sh does, which keeps main-home
# and secondmate-home ownership aligned with the work that discovered the call.
#
# Usage:
#   fm-captain-hold.sh hold <task-id> --reason <reason> \
#     --boundary <name> --if-no <action> [--title <title>] [--repo <repo>] [--origin <origin-id>] [--until YYYY-MM-DD] \
#     [--owner captain] [--recommendation <exact-answer-text>]
#   fm-captain-hold.sh withdraw <task-id> --evidence-file <path> --ruling <ruling-task-id>
#   fm-captain-hold.sh freeze <task-id> --project <project>
#   fm-captain-hold.sh frozen <task-id>
#   fm-captain-hold.sh answer <task-id> --decision-file <path> [--release]
#   fm-captain-hold.sh answers [<legacy-origin> | --any-origin] --source <provenance>   (keyed answers on stdin)
#   fm-captain-hold.sh reconcile-requests --source-id <source-id> --source <provenance>   (task ids on stdin)
#   fm-captain-hold.sh bind <source-id> [<legacy-origin> | --any-origin]
#   fm-captain-hold.sh unbind <source-id>
#   fm-captain-hold.sh binding <source-id>
#   fm-captain-hold.sh complete <origin-id> (--none | <task-id>...)
#   fm-captain-hold.sh verify <origin-id>
#   fm-captain-hold.sh open <task-id> [--identity] [--distinguish-absent]
#   fm-captain-hold.sh open-bound <source-id> <card-key>
#   fm-captain-hold.sh diverged
#   fm-captain-hold.sh reconcile list
#   fm-captain-hold.sh reconcile close <task-id> --evidence-file <path> \
#     [--verified-outcome answered|moot]
#   fm-captain-hold.sh reconcile close-key <owner-id> --key <key> \
#     --verified-outcome answered|moot --evidence-file <path>
#   fm-captain-hold.sh reconcile note <task-id> --note-file <path>
#
# `hold` places an existing task under an active captain hold, or creates the
# task first when no work item exists to hold (--title required to create; the
# optional --origin records provenance in the new task's body and supplies the
# default repo from that origin's metadata). Prefer holding the work item the
# question gates over minting a new row. Creating a missing row uses
# `tasks-axi add --kind captain`: that kind is backlog metadata, and the Beads
# adapter maps it to native issue type `task`. Captain holds have no due
# semantics (`--until` is the optional hold deferral), so the create waives
# Beads `due.required` through `BD_DUE_REQUIRED` rather than inventing a due
# date or registering a `types.custom` captain issue type. The command records
# a UTC `Captain hold set:` timestamp in the task body: repeating an active
# hold preserves the existing timestamp, while re-holding released work starts
# a new lifecycle. A task already closed is refused rather than reopened.
# `--origin` also records the origin on a `Captain hold origin:` body line, which
# `complete` and `verify` check. The reason may hold parentheses and line breaks:
# tasks-axi refuses them, so `hold` escapes them where it writes the reason and
# readers decode them (bin/fm-hold-reason-lib.sh owns the encoding).
# New holds require --boundary to be exactly credential, spend, destructive,
# irreversible, tool-denial, or owner-rule-change, and --if-no must contain a
# non-whitespace action the fleet would take if the answer were no. Otherwise
# Main decides: the call is not the captain's to hold. The header stores
# `Captain hold boundary:` and `Captain hold if-no:` (a JSON string preserving
# the action verbatim); tasks-axi show <id> --full reads them back. The name is
# the filing agent's assertion, not proof that the boundary applies.
# An unresolved captain hold, including a legacy hold without these fields,
# may be re-held or deferred without supplying them and retains its fields.
# A released/resolved task starts a new hold and must supply the new fields.
# Optional --recommendation records the exact answer value as a JSON string on
# a `Captain hold recommendation:` header line, never inferred from card prose.
# Re-holds keep it; a released task's new hold does not inherit it. An answer
# whose payload equals that value after trimming surrounding whitespace records
# one delay mistake in the owning home's data/error-log.jsonl. Each JSON line
# has exactly kind="delay", hold_id, hours_open (answer time minus hold-set time
# in hours, rounded to two decimals), answer (verbatim first 200 characters),
# and at (UTC ISO answer time). Keyed answers use the answer value, not its
# display label or provenance wrapper. No recorded recommendation means no log.
# The resolution retains its planned delay record so an exact answer retry can
# finish an interrupted append without duplicating it; it is not a new answer.
# `--until` records the captain's own deferral date through `tasks-axi hold
# --until`, so a "revisit later" answer is stored as a date instead of a live
# card.
#
# WHO OWNS THE CALL. `hold` is for captain calls only. A call the main firstmate
# owns is never held: a secondmate home routes it to Main as a needs-decision
# status line on its parent channel and keeps working where it can, and Main's
# answer lets the work continue. Every hold records its owner as a fact written
# at filing. In a main home the owner is the captain and no `--owner` is needed.
# In a secondmate home `--owner captain` is required, because the home's parent
# channel is its only addressee, so each hold must say it waits on the captain's
# own words; any other owner is refused with the routing above.
#
# `withdraw` is the honest release of a captain-kind hold that a recorded
# captain ruling made moot. It never writes the captain's words and never
# completes unfinished work: it lifts the hold, or, like `answer` without
# `--release`, closes a row no worker owns that is question-shaped (a `captain`-kind row) or finished work
# teardown retained with its deliverable, so neither a moot question nor
# finished work returns as dispatchable work. It records the basis, the owner
# the hold was filed with, the home role it ran from, and the evidence file, and
# marks the record `Not a captain answer.`. The one eligibility fact is
# `--ruling <id>`: a closed captain call in this home (live or archived) that
# carries the captain's recorded words, whose title, hold reason (its question),
# or recorded captain answer text names the withdrawn task id, and whose answer
# was recorded after this hold was set. Origin, owner, and other metadata lines
# never count, and neither does a name written only at withdraw time, such as in
# the evidence file. Because the ruling must postdate the current hold-set
# stamp, a ruling made before this hold, including one an earlier withdrawal of
# this task cited, cannot release it. A hold-set stamp that records only a date
# needs a ruling dated a later day, because the same day cannot show the order.
# It works on any captain hold whatever its
# recorded owner, because the captain has already ruled on it, and nothing else
# releases a captain call without his words. A mate home reaches the captain
# only through its parent channel, so a call's delivery to that channel proves
# nothing about whose it is, and no weaker basis exists. Every other captain
# hold, including a legacy hold filed before owners were recorded, stays the
# captain's and is released only by his recorded words or a recorded ruling.
#
# `freeze` declares the one project an open captain hold freezes: a
# `Captain hold freezes project: <project>` line in the hold's header block (the
# lines under the hold-set stamp, up to the first blank line), recorded by the
# captain's own command and never inferred from a task name or the hold's repo.
# A second `freeze` replaces the project. An open hold is any captain-kind row
# that is not done, as `open` reads it, so a freeze outlives the hold's
# `--until` revisit date: re-holding that still-open call keeps the line, and
# only a release (`answer`, `withdraw`, or `reconcile close`) ends
# it. Re-holding released work starts a new lifecycle with no freeze: the line
# lives only in the header block, which every resolution record moves under it.
# `frozen` is the read-only owner predicate behind "is this task frozen by an
# open captain hold": exit 0 prints the freezing hold's id when an open captain
# hold declares the project named by the task's `project=` metadata, 1 means no
# open hold declares it, and 2 means
# the answer could not be established, which a mechanical closer must treat as
# frozen. It reads this home's backlog and, in a local secondmate home, the
# backlog of every local home above it, walking the parent bindings its parent
# channel uses (fm_local_home_chain in bin/fm-secondmate-parent-lib.sh), so the
# captain's home declares a freeze once for every local home below it; a
# binding, a link, or a backlog that cannot be read, a home on the walk with
# the secondmate marker but no binding, a cycle, or a chain past the walk's
# bound is exit 2 naming the failed link. The walk stops at a remote
# binding: a remote parent has no home on this machine to read, so a freeze
# above it is not seen. The idle reaper (bin/fm-idle-reap-lib.sh)
# asks it before any automatic teardown. docs/captain-hold-lifecycle.md owns
# the lifecycle.
#
# `answer` records the captain's exact words and resolves the call in the same
# act. It requires a non-empty captain decision file of at most 8192 bytes and
# writes a resolution block while preserving the leading hold-set stamp until
# the close succeeds (the previous body is preserved and archived through
# tasks-axi --archive-body). It closes a question with `tasks-axi done` (and then clears
# the finished id from every other item's blocked-by list, as `withdraw` and
# `reconcile close` do too) - or,
# with `--release`, lifts the hold with `tasks-axi unhold` so a captain-gated
# WORK item resumes without closing - and restores resolution-first body
# ordering. A release is attended-only: while the away-posture record exists
# (state/.afk-contract, or the daemon flag state/.afk, read as away; a quiet
# record is a present captain) `--release`, and an `--auto-release` that would
# release a live work item, are refused before anything is written, so an
# unattended supervisor cannot free held work with its own words and then
# steer it; the captain releases the hold in an attended session. A closing
# answer is not gated by posture. For direct callers, an exact retry also completes unfinished ordering
# normalization and requires the requested close mode to match the newest record;
# a changed decision or a mode mismatch is rejected. A re-held task may record
# a new answer on top. On a task already closed outside this script,
# `answer` records the missing resolution block (the old `repair` path) only
# when the task still carries the captain-hold provenance tasks-axi preserves
# through a close, so an ordinary finished task cannot be dressed up as an
# answered captain call. A hold that expired by date (`--until` in the past) is
# still answerable: the surviving hold annotations, not tasks-axi's live
# `held:` bit, prove the captain owned it.
#
# ONE KEYED-ANSWER INTAKE, FED BY EVERY CHANNEL.
# "A keyed answer resolves its matching captain-held task" is a single
# capability, owned here and nowhere else. `answers` reads
# `<task-id>\t<answer>\t<label>[\t<mode>]` lines on stdin and resolves each named
# task through the very same `answer` path above, so every guard applies
# identically no matter which channel the answer arrived on. The key IS the
# task id - no identity arithmetic. The optional fourth field selects the close:
# empty or `done` selects automatic resolution through the internal
# `answer --auto-release` path; `release` explicitly lifts the hold so held work
# resumes; anything else is skipped. A `release` line while the away-posture
# record exists is reported as `refused:` under the same attended-only rule as
# `answer --release` and feeds nothing. Automatic resolution never completes work
# still owned by a worker. docs/captain-hold-lifecycle.md#answer-time-resolution
# owns fresh-state selection, interrupted-release recovery, and replay safety.
# A successful resolution, including a release or compatible replay, is reported
# as `closed:`. An exact released-record replay is compatible on an unheld open
# task in either mode, and on a Done task only in automatic mode. Other Done
# replays require an automatic mode and a compatible recorded close. Missing,
# unheld, or already-closed keys outside those replay cases, and incompatible
# replays, are reported as `skipped:` and feed nothing. These Done/unheld replay
# paths preserve the recorded decision and task state but can finish parent
# publication and pending reconcile-request retirement. The command exits nonzero when any key was
# skipped. `--source` is provenance text recorded in the
# durable decision, never a behavior switch: this command has no per-channel
# branch and no knowledge of chat, review decks, or any transport. It only
# labels the record's `Answered by:` line, from two exact prefixes that
# bin/fm-answered-by-lib.sh owns; the label changes nothing else.
# Legacy input: an optional positional origin (or a stored concrete-origin
# binding) makes a key that names no task fall back to the old
# `<origin>-decision-<key>` identity, so an in-flight pre-collapse channel
# keeps closing its rows; `--any-origin` and the stored `(any)` marker mean
# what an absent origin means and are accepted for the same reason.
#
# RECONCILE IS RESERVED AT THIS INTAKE, NOT FILTERED IN A CHANNEL.
# The exact answer value `reconcile` means "go re-check reality", never "the
# captain answered". `answers` matches it before it reads the close mode,
# visibly refuses it, and never passes it to `answer`, so no channel and no
# card-declared mode can turn it into a close, release, or request. A separate
# `reconcile-requests` intake verifies a captured source's binding before it
# records a durable request under `state/reconcile-requests/`.
#
# `reconcile` is the verify-then-decide half. `close` normally requires a
# pending request created by the captain's board selection. An operator who
# has verified existing recorded answers or a moot premise may instead pass
# --verified-outcome answered|moot without a board request. The required
# non-empty evidence file (at most 8192 bytes) must identify the recorded-answer
# source or the facts making the choice moot, establishing that NO unanswered
# captain choice remains. The outcome is an explicit semantic attestation,
# never an inference from prose; active/unanswered/reconcile are not outcomes.
# It records the evidence and any verified outcome in a `reconciled` resolution
# under `Reconciliation evidence:`, never as the captain's words. A verified
# close refuses unfinished worker-owned work. One exact-replay rule governs
# every retry of a close on every path, board request or --verified-outcome:
# after an interrupted close a retry is accepted only as an exact replay of the
# newest record, with the same evidence digest (the verified outcome is part of
# the digest), written by reconciliation, for the same hold stamp, where a
# record and a hold with no stamp match each other. It finishes parent
# publication under that hold's original opening occurrence key. A different
# digest or outcome against the newest record of the current hold is refused by
# name; it stacks no record and publishes no later key. A closed call refuses a
# different digest as well. A retry never closes a newer or reopened hold: the
# same evidence is refused there, while a different digest on a reopened open
# task is the first close of that new opening and resolves only its own key. A
# hold with no stamp and two or more records cannot identify its opening and is
# refused as legacy stacked records. Only a --verified-outcome retry may finish
# without a pending request; the default close and `note` need one in every
# state. `note` appends one dated `Captain hold reconciled:` note and leaves the
# hold in place. A normal answer also retires a pending request. `list`
# enumerates only pending board requests.
#
# `close-key` applies that explicit verified-outcome/evidence requirement to a
# status-owned operational key in THIS home's <owner-id>.status, without a
# worker send or any board request. It refuses library-reserved keys,
# captain-hold parent keys, and exact, legacy, or migrated keys backed by an
# open local captain-held task: use their owner instead. Full evidence is
# durably saved in state/reconcile-evidence/<owner-id>/<key>-<digest>.txt, bound
# to the status line that opened the call (<key>-<digest>.opening), before the
# fold-recognized resolved event is appended. Exact replay is a no-op, changed
# evidence cannot rewrite a closed key, and the same evidence cannot close a
# reopened key, whether only its staged record or its close event was written.
# Neither this command nor a reconcile selection supplies a missing answer.
# Both verified-outcome paths are decision answers under the supervision
# role partition (contract: bin/fm-lease-lib.sh): main-owned while attended,
# refused for the supervision branch, and relocated to it only under the
# away-posture record, as for fm-send --resolve-key. The board-request path
# of `close` and `answer` are not part of that guard.
# docs/captain-hold-lifecycle.md owns the mechanism; the skill owns policy.
#
# A channel's ONLY job is to turn whatever it received into those keyed lines
# and pipe them here. It must never map keys to tasks, build decision records,
# choose a close mode beyond what its card declared, or close anything itself.
#
# `bind`, `unbind`, and `binding` record that a captured-answer SOURCE feeds
# this intake, for any channel whose answers arrive detached from their origin
# (a process-event source id, for example). The binding is a private record
# under `state/decision-bindings/`; a source with no binding feeds nothing, so
# this whole path is opt-in per source and an unbound source behaves as if it
# did not exist. The Slack request path and the mirror's card posts check the binding
# and then deliver (the acknowledgement post, the selection of a request wake line for printing, a card post)
# while they hold `state/decision-bindings/` shared, and `unbind` takes it exclusive
# to remove the record: no such delivery already past its binding check is completed
# once `unbind` has returned. The write of a selected line to standard output is not
# held, so that a reader that does not read can never make an unbind wait. Other channels (the Slack answer path, process-event
# feeds) check the binding as before and are not held. `unbind` waits for a delivery
# already under way and has no time limit (no override either); after 60 seconds of
# waiting it prints one line saying so on stderr and keeps waiting. When the binding
# folder exists but cannot be examined or opened, it refuses (exit 1) and the binding
# stays as it was, so a successful `unbind` always means the record is gone.
# `bind` deliberately does not require the source to exist yet,
# so a channel can be bound BEFORE it is armed. The optional second argument
# exists only for legacy pre-collapse records and callers: a concrete origin is
# stored verbatim and used as the composition fallback above, and
# `--any-origin` stores the same `(any)` marker a plain `bind <source-id>`
# stores. `binding` prints the stored value verbatim and `answers` accepts it,
# so the process-event runner's feed seam is unchanged.
#
# `complete` is the shared investigation and visual-review completion gate.
# The originating home's supervisor runs it after reviewing the scout's
# report/status handoff and any visual review; the worker's report-ready
# status is not an attestation. `complete` records the reviewed inventory of
# captain-held tasks in the origin's supervisor-owned metadata.
# `--none` is an explicit semantic attestation that the just-reviewed surface
# has no unresolved captain call, and is refused while the origin still has an
# open keyed status decision. With a non-empty inventory, every listed task is
# verified durable (captain-held, or carrying a recorded resolution),
# is never the origin itself, and, when `hold --origin` recorded one, was held
# for this origin; a hold with no recorded origin is accepted on durability
# alone and named in the output,
# the inventory is unioned idempotently into the metadata, and every still-open
# keyed status decision is transferred to its durable owner with a
# `captain-held [key=...]` status close naming the inventory. Later review
# passes may add ids. A post-teardown visual review can complete against the
# surviving report and tasks without recreating task state.
# `verify` is read-only and is called by scout teardown, so teardown cannot
# erase a source before this gate has succeeded: every recorded inventory
# entry must still satisfy the same durability and origin checks as `complete`,
# and no keyed status decision may be open.
# Metadata compatibility: the attestation keeps the historical
# `decisions_reviewed=1` and `decision_keys=` keys, and an inventory entry that
# names no existing task resolves through the legacy `<origin>-decision-<entry>`
# identity, so pre-collapse metadata written by the removed decision command
# verifies unchanged. An entry that exists as a task id is always that task. On the
# Beads backend an attested legacy markdown id that resolves to no task is
# accepted through the migrated row fm-hold-migration produced, found by the
# authoritative evidence first: a row whose notes carry the marker line
# "migrated from data/backlog.md id <legacy id>", alone or followed by
# " on <date>". Only when no row carries that line is the legacy id tried under
# the configured beads prefix, and that name-only guess is accepted solely for
# a single row still held for the captain; two such rows refuse rather than
# attest, and `complete` names each prefix-resolved row beside its attested
# legacy id so the guess stays auditable.
# On the markdown backend, an entry that resolves to no live row is then looked
# up in the home's configured done archive (`.tasks.toml` `[markdown] archive`,
# beside the backlog when unset), because backlog retention moves a closed
# call there. tasks-axi has no supported read for archived rows, so the archive
# file is parsed directly. An archived row is accepted, with `archive` as its
# attestation evidence, only when its newest resolution record is the captain's
# recorded answer (the full record the answer path writes, with a non-empty
# `Captain decision:` text, which may follow blank lines), and it then faces the
# same origin checks as a live row. A record written by the removed decision
# command counts when it carries its full genuine shape: the
# decision digest, a non-empty `Routed identities:` line, an optional
# `Resolution mode:` of answered, repaired, routed, or declined (the oldest
# records have none), and a non-empty `Captain decision:` text. A call closed
# only by `reconcile close` evidence, or a body that merely quotes the record
# markers, is refused. When the home's `.tasks.toml` names no archive but
# `~/.tasks-axi/config.toml` does, that path is not read and the lookup refuses
# instead of falling back to the default archive file. The archive setting is
# parsed by python3 tomllib, and the gate accepts only the plain header
# (`[markdown]` or `[ markdown ]`) with a plain quoted value: a file that does
# not parse, a value that is not one non-empty string, an escape, a triple
# quote, an inline table, a quoted header, or a dotted key is refused the same
# way. A missing python3 or tomllib is refused with its own reason. `complete`
# prints `[answered and archived: <ids>]` for the keys that passed only through
# the archive.
#
# `open` is the read-only predicate a mechanical closer asks before it may
# retire a task's row: is this task still an open captain call? Exit 0 means it
# is (not Done, hold kind captain), 1 means it is not, and 2 means the answer
# could not be established, so a caller that must never close a live call can
# treat "cannot tell" as its own case instead of as a no. With
# `--distinguish-absent`, an absent local task returns 3 instead of 1; a home
# with no backlog file counts as absent, because it records no captain calls.
# It prints nothing on these predicate results and mutates nothing, unless
# `--identity` asks it to print this call's
# LIFECYCLE identity, which it does on an exit 0 only. That identity - the
# hold-set stamp and the count of recorded answers - is what distinguishes two
# successive calls on one task id: re-holding released work starts a new
# lifecycle without necessarily touching the task's status log, so a consumer
# that bounds repeated work per call cannot use the task id alone.
# bin/fm-teardown.sh asks it before its automatic
# backlog close and, on 0, returns the row to Queued with its deliverable
# recorded instead (bin/fm-backlog-transition-lib.sh owns that transition), so
# holding the very work item a question gates is safe; only `answer` with the
# captain's words or evidence-backed `reconcile close` closes the call.
# bin/fm-watch.sh asks it when an ordinary
# crew task reaches a due stale alarm - its open backlog hold need not appear in
# the task's last status line - and on a 0 bounds repeated alarms from new pane
# hashes for the decision.
#
# `open-bound` is the read-only board-key predicate. It reads the source binding
# and uses the shared answer/inventory resolver: exact task, legacy-derived task,
# then Beads migration-note or migration-prefix evidence as described above.
# Only confirmed binding-file absence is unbound; other lookup or read failures
# are uncertainty. It prints nothing on stdout and changes no task or binding.
# Exit 0 means the resolved task is an open captain call, 1 means it is known
# closed or no longer captain-held, and 2 means the key is unresolved, ambiguous,
# absent, or unreadable, including binding failures. Listener retirement may use
# only exit 1 as evidence that a card is closed.
#
# `diverged` is the read-only guard over the seam between the two records of
# one captain call. See "record divergence" beside command_diverged below.
#
# Resolution records: the block written into the body names this script, the
# decision digest, and a `Resolution mode:` of answered, released, repaired, or
# reconciled. Records written by the removed decision command (routed,
# declined, answered, repaired) are recognized everywhere a record is read, so
# nothing already closed needs rewriting.
# `Resolves hold set:` associates a resolution with its hold-set stamp.
#
# Parent channel: inside a secondmate home a task held for the captain, and its
# answer, are captain-facing facts the moment they are recorded, so `hold`
# publishes `needs-decision [key=captain-hold-<task>-<n>]` and `answer` (and
# `answers`) the matching `resolved` line on the parent channel through
# bin/fm-parent-channel-lib.sh, whether or not the mate model appends anything.
# <n> is the count of resolution records the body already carries plus one, so
# a released and re-held task opens and closes a distinct parent decision with
# no new persisted state, and an exact retry republishes the same line, which
# the channel deduplicates. A main home has no channel and publishes nothing.
# The hold or answer is already durable in the backlog, so a channel that
# cannot be written is reported as `actionable:` on stderr rather than undoing
# the record; bin/fm-inactive-reconcile.sh's diagnostics name a broken binding.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-captain-hold: %s\n' "$*" >&2
  exit 1
}

validate_slug() {  # <label> <value>
  local label=$1 value=$2
  case "$value" in
    ''|*[!A-Za-z0-9._-]*) fail "$label must be a non-empty privacy-safe slug: $value" ;;
  esac
}

# The legacy any-origin binding marker. Slug validation rejects parentheses, so
# no real origin id or task id can collide with it.
BINDING_ANY='(any)'

BINDING_DIR="$STATE/decision-bindings"
BINDING_SCHEMA=fm-decision-binding.v1

validate_source_id() {  # <source-id>
  validate_slug source-id "$1"
  [ "${#1}" -le 64 ] || fail "source-id must be at most 64 characters: $1"
}

binding_path() { printf '%s/%s.origin\n' "$BINDING_DIR" "$1"; }

# The stored binding value, or empty when the source is unbound. An unreadable
# or wrong-schema record is a hard error rather than a silent "unbound":
# feeding nothing is the safe direction only when it is a deliberate choice,
# never when it is a corrupted record.
read_binding() {  # <source-id>
  local path
  path=$(binding_path "$1")
  perl -MErrno=ENOENT -MFcntl=S_ISREG -e '
    use strict; use warnings;
    my ($path, $expected_schema, $any_origin) = @ARGV;
    my @stat = lstat $path;
    unless (@stat) {
      exit 0 if $! == ENOENT;
      die "fm-captain-hold: decision binding cannot be checked: $path: $!\n";
    }
    S_ISREG($stat[2]) or die "fm-captain-hold: decision binding is unsafe: $path\n";
    open my $file, "<", $path or do {
      exit 0 if $! == ENOENT;
      die "fm-captain-hold: decision binding cannot be read: $path: $!\n";
    };
    my ($schema, $origin);
    $! = 0;
    while (my $line = <$file>) {
      chomp $line;
      $schema = $1 if !defined($schema) && $line =~ /^schema=(.*)$/;
      $origin = $1 if !defined($origin) && $line =~ /^origin=(.*)$/;
    }
    die "fm-captain-hold: decision binding cannot be read: $path: $!\n" if $!;
    close $file or die "fm-captain-hold: decision binding cannot be read: $path: $!\n";
    defined($schema) && $schema eq $expected_schema
      or die "fm-captain-hold: decision binding has an incompatible schema: $path\n";
    defined($origin) && ($origin eq $any_origin || $origin =~ /\A[A-Za-z0-9._-]+\z/)
      or die "fm-captain-hold: decision binding has an invalid origin id: $path\n";
    print "$origin\n";
  ' "$path" "$BINDING_SCHEMA" "$BINDING_ANY" || return 2
}

command_binding() {
  local source=${1:-} origin
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  origin=$(read_binding "$source") || exit 1
  [ -n "$origin" ] || return 1
  printf '%s\n' "$origin"
}

# `binding` is a read-only lookup of one record (read_binding) and needs none of the libraries sourced below: it is answered here, before
# they load, so the check the Slack plane makes before each post of the second person (bin/fm_slack_watch.py, Watch.bound) costs one shell and
# one perl rather than the start-up of every library. It reads the same home and state as every other command.
if [ "${1:-}" = binding ]; then
  shift
  command_binding "$@"
  exit
fi

# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-lease-lib.sh"
# shellcheck source=bin/fm-afk-contract.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-afk-contract.sh"
# shellcheck source=bin/fm-answered-by-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-answered-by-lib.sh"

PARENT_HOLD_PUBLISHED=0
publish_parent_hold() {  # <task-id> <occurrence> <verb> <note>
  local id=$1 occurrence=$2 verb=$3 note=$4 rc=0
  PARENT_HOLD_PUBLISHED=0
  fm_parent_channel_report "$FM_HOME" "$STATE" \
    "$verb [key=captain-hold-$id-$occurrence]: captain hold $id: $(fm_parent_channel_clean_note "$note")" || rc=$?
  case "$rc" in
    0|1) PARENT_HOLD_PUBLISHED=1 ;;
    *) printf 'actionable: task %s is held for the captain in this home but that did not reach the parent channel (rc=%s)\n' "$id" "$rc" >&2 ;;
  esac
}

CAPTAIN_META_LOCK=
CAPTAIN_META_LOCK_HELD=0
CAPTAIN_META_TMP=
CAPTAIN_CONTROL_LOCK=
CAPTAIN_CONTROL_LOCK_HELD=0
captain_hold_cleanup() {
  if [ -n "$CAPTAIN_META_TMP" ]; then
    rm -f -- "$CAPTAIN_META_TMP" || true
  fi
  if [ "$CAPTAIN_META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CAPTAIN_META_LOCK" || true
    CAPTAIN_META_LOCK_HELD=0
  fi
  if [ "$CAPTAIN_CONTROL_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CAPTAIN_CONTROL_LOCK" || true
    CAPTAIN_CONTROL_LOCK_HELD=0
  fi
  fm_afk_contract_lock_release || true
}
trap captain_hold_cleanup EXIT

# A captain hold is released only in an attended session. The away daemon flag
# (state/.afk, bin/fm-wake-lib.sh fm_afk_mode) and the posture record
# (state/.afk-contract, bin/fm-afk-contract.sh mode) are both read: either one
# reading away refuses, a quiet record is a present captain, and no record is
# attended. The check runs before any write, so a refusal leaves the hold and
# the body untouched.
RELEASE_AWAY_REASON='the away-posture record exists, and a captain hold is released only by the captain in an attended session; retry the release after the return archives the record'
release_attended() {
  if [ -e "$STATE/.afk" ] && [ "$(fm_afk_mode "$STATE")" = away ]; then
    return 1
  fi
  ! fm_afk_contract_away_present "$STATE"
}

validate_one_line() {  # <label> <value>
  local label=$1 value=$2
  [ -n "$value" ] || fail "$label must not be empty"
  case "$value" in
    *$'\n'*|*$'\r'*) fail "$label must be one line" ;;
  esac
}

acquire_task_control_lock() {  # <task-id>
  CAPTAIN_CONTROL_LOCK="$STATE/.control-$1.lock"
  fm_lock_acquire_wait "$CAPTAIN_CONTROL_LOCK" || fail "could not acquire task control lock"
  CAPTAIN_CONTROL_LOCK_HELD=1
}

release_task_control_lock() {
  [ "$CAPTAIN_CONTROL_LOCK_HELD" = 1 ] || return 0
  fm_lock_release "$CAPTAIN_CONTROL_LOCK"
  CAPTAIN_CONTROL_LOCK_HELD=0
  CAPTAIN_CONTROL_LOCK=
}

sha256_text() {  # <text>
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  else
    fail "shasum or sha256sum is required"
  fi
}

# The legacy derived identity older installs minted for a captain call.
# Kept only to resolve pre-collapse rows, metadata entries, and channel keys.
legacy_hold_id() {  # <origin-id> <key>
  printf '%s-decision-%s' "$1" "$2"
}

DECISION_TEXT=''
DECISION_DIGEST=''
DECISION_FILE=''

load_decision() {  # <path>; sets DECISION_TEXT, DECISION_DIGEST and DECISION_FILE
  local path=$1 decision
  [ -n "$path" ] || fail "--decision-file is required"
  [ -f "$path" ] || fail "decision file does not exist: $path"
  decision=$(cat "$path")
  [ -n "$decision" ] || fail "decision file must not be empty"
  [ "$(printf '%s' "$decision" | LC_ALL=C wc -c | tr -d ' ')" -le 8192 ] \
    || fail "decision file exceeds 8192 bytes"
  DECISION_TEXT=$decision
  DECISION_FILE=$path
  DECISION_DIGEST=$(sha256_text "$decision")
}

# An explicit outcome is the operator's attestation that verification found no
# unanswered captain choice. Never infer it from evidence prose or from a board
# request. Include it in the durable evidence and digest, not only argv.
load_reconciliation_evidence() {  # <path> <verified-outcome-or-empty>
  local path=$1 outcome=$2
  case "$outcome" in
    ''|answered|moot) : ;;
    *) fail "--verified-outcome must be answered or moot; an active captain call cannot close" ;;
  esac
  [ -n "$path" ] || fail "--evidence-file is required; a call closes on evidence, never on assertion"
  load_decision "$path"
  case "$DECISION_TEXT" in
    *[![:space:]]*) : ;;
    *) fail "evidence file must contain verified facts, not only whitespace" ;;
  esac
  [ "$DECISION_TEXT" != "$RECONCILE_VALUE" ] \
    || fail "reconcile requests verification; it is not evidence that a call is settled"
  if [ -n "$outcome" ]; then
    DECISION_TEXT=$(printf 'Verified outcome: %s\n\n%s' "$outcome" "$DECISION_TEXT")
    DECISION_DIGEST=$(sha256_text "$DECISION_TEXT")
  fi
}

# Mutations address the configured data directory's backlog from its root, the
# way bin/fm-backlog-transition-lib.sh addresses every transition, so a home
# with a relocated data directory keeps one backlog. The explicit --file file
# belongs to the markdown backend only; a non-markdown backend is addressed by
# the root's own tasks-axi configuration, exactly like the transition library's
# mutate path.
tasks_axi() {
  local data file root backend
  data=$(fm_backlog_data_absolute "$DATA") || fail "data directory cannot be resolved: $DATA"
  root=$(fm_backlog_root "$data") || fail "$FM_BACKLOG_TRANSITION_ERROR"
  backend=$(fm_tasks_axi_backend "$root") || return 2
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") || fail "$FM_BACKLOG_TRANSITION_ERROR"
    (cd "$root" && "$(fm_tasks_axi_bin)" "$@" --file "$file")
  else
    (cd "$root" && "$(fm_tasks_axi_bin)" "$@")
  fi
}

require_tasks_axi() {
  fm_tasks_axi_compatible || fail "compatible tasks-axi is required"
  "$(fm_tasks_axi_bin)" hold --help 2>&1 | grep -F -- '--kind captain' >/dev/null \
    || fail "tasks-axi does not expose the captain-hold contract"
}

# Read one row into TASK_SHOW_OUTPUT; a non-zero return means the row is
# absent. A read stopped for proven no progress is NOT absence, and
# every caller below would otherwise spend it as one - minting a duplicate task,
# skipping a keyed answer, or reporting a task that exists as missing. So the
# bound's own status stops the command instead, loudly and by name, and it
# leaves 124 intact rather than collapsing to fail's 1 so a caller running this
# inside a command substitution can still tell a wedged backend from a
# genuinely unknown id.
TASK_SHOW_OUTPUT=
task_show() {  # <id>; sets TASK_SHOW_OUTPUT
  local data status=0 reason
  data=$(fm_backlog_data_absolute "$DATA") || fail "data directory cannot be resolved: $DATA"
  TASK_SHOW_OUTPUT=$(fm_backlog_row_show "$data" "$1" --full 2>/dev/null) || status=$?
  if [ "$status" -eq 124 ]; then
    reason=${TASK_SHOW_OUTPUT%%$'\n'*}
    printf 'fm-captain-hold: %s\n' \
      "${reason:-tasks-axi show $1 made no output or CPU progress within its backlog read inactivity bound}" >&2
    exit 124
  fi
  return "$status"
}

# Read one row into `show`, failing with <absence-message> only when the read
# genuinely failed; a read-bound hit (124) stops the command by name instead.
# task_show must be called in THIS shell, not inside a command substitution:
# it carries the row in TASK_SHOW_OUTPUT, which a subshell cannot hand back.
task_show_or_fail() {  # <id> <absence-message>; sets show
  task_show "$1" || {
    [ "$?" -ne 124 ] || fail "the backlog backend made no output or CPU progress reading $1"
    fail "$2"
  }
  show=$TASK_SHOW_OUTPUT
}

show_field() {  # <show-output> <field>
  local output=$1 field=$2
  printf '%s\n' "$output" | sed -n "s/^  $field: //p" | head -1
}

# A shown scalar field arrives as a JSON-encoded bare string, which decode_json
# accepts only where the installed JSON::PP defaults allow_nonref on. Older
# libraries default it off and reject the whole value as "must be object or
# array", so ask for it explicitly rather than inheriting the local default.
decode_shown_value() {  # <shown-field>
  local value=$1
  case "$value" in
    \"*\")
      printf '%s' "$value" | perl -MJSON::PP -e '
        local $/;
        my $value = JSON::PP->new->utf8->allow_nonref->decode(<STDIN>);
        binmode STDOUT, ":raw";
        utf8::encode($value) if utf8::is_utf8($value);
        print $value;
      '
      ;;
    *) printf '%s' "$value" ;;
  esac
}

# Decode show-encoded scalar fields and normalize the empty marker.
show_field_value() {  # <show-output> <field>
  local value
  value=$(decode_shown_value "$(show_field "$1" "$2")")
  [ "$value" != '-' ] || value=''
  printf '%s' "$value"
}

origin_exists_here() {  # <origin-id>
  [ -f "$STATE/$1.meta" ] && return 0
  [ -f "$DATA/$1/report.md" ] && return 0
  task_show "$1"
}

list_has_key() {  # <comma-list> <key>
  case ",$1," in
    *",$2,"*) return 0 ;;
    *) return 1 ;;
  esac
}

sorted_key_union() {  # <comma-list> <newline-or-space-separated-new-keys>
  local existing=$1 new=$2
  {
    printf '%s\n' "$existing" | tr ',' '\n'
    printf '%s\n' "$new" | tr ' ' '\n'
  } | sed '/^$/d' | LC_ALL=C sort -u | paste -sd, -
}

meta_value() {  # <meta> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

# A resolution record written by this script or by the removed decision
# command. Both carry the same leader-then-captain-decision shape.
body_has_resolution_record() {  # <task-body>
  case "$1" in
    *"Resolution recorded by fm-captain-hold."*"Captain decision:"*) return 0 ;;
    *"Resolution recorded by fm-decision-hold."*"Captain decision:"*) return 0 ;;
    *"Resolution recorded by fm-captain-hold."*"Reconciliation evidence:"*) return 0 ;;
  esac
  return 1
}

# The recorded decision digest of either record format, from the show-escaped
# body (multi-line bodies print as one quoted line with \n escapes). Records
# are prepended, so the first match is the newest record.
recorded_decision_digest() {  # <task-body>
  local rest=$1
  case "$rest" in
    *"Decision digest: "*) rest=${rest#*"Decision digest: "} ;;
    *) return 1 ;;
  esac
  rest=${rest%%\\n*}
  rest=${rest%%$'\n'*}
  printf '%s' "$rest"
}

# How many resolution records the shown body carries, in either record format.
resolution_record_count() {  # <task-body>
  local body
  body=$(decode_shown_value "$1") || return 1
  printf '%s\n' "$body" \
    | grep -Ec '^Resolution recorded by fm-(captain|decision)-hold\.$' || true
}

# The occurrence a parent hold key carries: one past the records written for
# earlier hold lifecycles, so a record stacked on the same hold still names the
# key that hold opened. A hold with no stamp matches a newest record with no
# stamp, which then names the same opening; two or more such records cannot
# say which of them belong to this hold, so the opening is refused by name.
hold_lifecycle_occurrence() {  # <task-id> <task-body> <hold-set>
  local id=$1 body count
  count=$(resolution_record_count "$2")
  if [ -z "$3" ]; then
    if [ "$count" -gt 0 ] && [ -z "$(recorded_resolved_hold_set "$2")" ]; then
      [ "$count" -lt 2 ] || fail "task $id: legacy stacked records, opening not identifiable"
      printf '%s\n' "$count"
    else
      printf '%s\n' "$((count + 1))"
    fi
    return 0
  fi
  body=$(decode_shown_value "$2") || return 1
  printf '%s\n' "$body" | awk -v want="Resolves hold set: $3" '
    /^Resolution recorded by fm-(captain|decision)-hold\.$/ { total++; inrec = 1; next }
    inrec && /^Resolution mode: / {
      inrec = 0
      if (getline > 0 && $0 == want) same++
    }
    END { print total - same + 1 }
  '
}

# The newest record's `Resolution mode:` value; empty for a record predating it.
recorded_resolution_mode() {  # <task-body>
  local rest=$1
  case "$rest" in
    *"Resolution mode: "*) rest=${rest#*"Resolution mode: "} ;;
    *) return 1 ;;
  esac
  rest=${rest%%\\n*}
  rest=${rest%%$'\n'*}
  printf '%s' "$rest"
}

recorded_resolved_hold_set() {
  local body
  body=$(decode_shown_value "$1") || return 1
  printf '%s\n' "$body" | awk '
    /^Resolution mode: / {
      if (getline > 0 && /^Resolves hold set: /) {
        sub(/^Resolves hold set: /, "")
        print
      }
      exit
    }
  '
}

closed_answer_replay_mode_compatible() {  # <mode> <task-body>
  case "$1" in
    answered|repaired|routed) return 0 ;;
  esac
  return 1
}

# The source the decision file names ("Captain answered this call through
# <source>."), empty when the file is not a keyed answer.
decision_source() {
  local first=${DECISION_TEXT%%$'\n'*}
  case "$first" in
    'Captain answered this call through '*.)
      first=${first#'Captain answered this call through '}
      printf '%s' "${first%.}"
      ;;
  esac
}

# Opt-in fleet activity ledger (docs/fleet-ledger.md): one task.answered record
# for a newly resolved hold. <source> defaults to the decision file's own; a
# reconciliation passes `reconciled`, because evidence and not a person closed
# it. A replay never reaches here, and a failed write never changes the result.
ledger_hold_answered() {  # <task-id> [<source>]
  local config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
  [ -e "$config/fleet-ledger" ] || return 0
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$config \
    "$SCRIPT_DIR/fm-fleet-ledger.sh" answered "$1" hold "$1" "${2-$(decision_source)}" || true
}

# The same ledger's task.closed record for a captain-held task this command just
# closed. The evidence is the deliverable teardown retained on the item: the
# arguments of a retention that was still pending, else the deliverable line the
# retention wrote on the row. The ledger writes a repeat of a close once, and a
# failed read or write never changes the result.
ledger_hold_closed() {  # <task-id> [<retained-done-arg>...]
  local id=$1 config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config} data out
  local -a args=("${@:2}")
  [ -e "$config/fleet-ledger" ] || return 0
  if [ "${#args[@]}" -eq 0 ] \
      && data=$(fm_backlog_data_absolute "$DATA") \
      && out=$(fm_backlog_row_show "$data" "$id" --full 2>/dev/null); then
    fm_backlog_retained_close_args "$(decode_shown_value "$(show_field "$out" body)")"
    args=("${FM_BACKLOG_RETAINED_CLOSE_ARGS[@]+"${FM_BACKLOG_RETAINED_CLOSE_ARGS[@]}"}")
  fi
  fm_backlog_ledger_closed "$STATE" "$config" "$id" "${args[@]+"${args[@]}"}"
  return 0
}

# The same ledger's task.filed record for a captain-hold item this command just
# created; tasks-axi stores no priority for it.
ledger_hold_filed() {  # <task-id> <repo>
  local config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
  [ -e "$config/fleet-ledger" ] || return 0
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$config \
    "$SCRIPT_DIR/fm-fleet-ledger.sh" filed "$1" "$2" captain '' || true
}

# The record's label is what keeps an evidence-backed reconciliation from
# reading as the captain's own words. `reconciled` closes a call that went moot
# and carries verified evidence; every other mode carries what the captain said.
# Every record states when it was written (UTC) after its optional hold-set
# line, which the occurrence and hold-set readers above expect directly after
# the mode line. A captain answer also states who answered it, derived by
# bin/fm-answered-by-lib.sh; reconciliation is evidence, not an answer.
resolution_block() {
  local label='Captain decision:'
  case "$1" in
    reconciled) label='Reconciliation evidence:' ;;
    withdrawn) label='Withdrawal evidence:' ;;
  esac
  printf 'Resolution recorded by fm-captain-hold.\nDecision digest: %s\nResolution mode: %s\n' \
    "$DECISION_DIGEST" "$1"
  [ -z "$2" ] || printf 'Resolves hold set: %s\n' "$2"
  printf 'Resolved at: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  case "$1" in
    reconciled) : ;;
    withdrawn)
      printf 'Withdrawn by: %s\nFiled owner: %s\nRun from: %s home\nNot a captain answer.\n' \
        "$WITHDRAW_BASIS" "$WITHDRAW_OWNER" "$WITHDRAW_RUN_ROLE"
      ;;
    *) printf 'Answered by: %s\n' "$(fm_answered_by "$FM_HOME" "$STATE" hold "$(decision_source)")" ;;
  esac
  [ -z "${3:-}" ] || printf 'Captain hold delay: %s\n' "$3"
  printf '\n%s\n%s\n' "$label" "$DECISION_TEXT"
}

# Durable state of one captain call: an active captain hold (annotations
# surviving even when a date gate has expired), a recorded captain answer, or a
# newest record that is a withdrawal (attributed and marked not a captain answer).
verify_hold_durable() {  # <task-id>
  local id=$1 show state hold_kind body
  task_show "$id" || fail "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  show=$TASK_SHOW_OUTPUT
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  if body_has_resolution_record "$body"; then
    return 0
  fi
  case "$(recorded_resolution_mode "$body" || true)" in
    withdrawn) return 0 ;;
  esac
  if [ "$state" != "done" ] && [ "$hold_kind" = captain ]; then
    return 0
  fi
  fail "captain-held task $id is neither held for the captain nor closed with a recorded captain answer"
}

# --- migrated legacy-id resolution on the Beads backend ---------------------
#
# A home that moved its backlog from markdown to Beads no longer carries the
# legacy hold ids a scout report attested: the migration rehomed every held
# row under a prefixed fm- id and recorded its markdown identity in the row's
# notes as "migrated from data/backlog.md id <legacy id>", alone or followed by
# " on <date>" (fm-hold-migration wrote the dated form on 2026-09-04). When an
# attested legacy id resolves to no task, the beads backend accepts the row the
# migration produced, found by scanning the configured graph's notes for either
# form of that marker line, and only when no row carries the marker by
# prepending the configured prefix to the legacy id - a name-only guess, so it
# is accepted solely for a row still held for the captain and only when it is
# the single such row. A markdown home keeps its legacy rows verbatim, so its
# exact-id resolution is unchanged.

CAPTAIN_MIGRATION_SCAN_LOADED=0
CAPTAIN_MIGRATION_SCAN_JSON=
NL_SEP=$'\n'

# Section-aware [beads] extraction from a .tasks.toml: only keys inside the
# [beads] section, comments stripped. Prints "<key> <value>" lines.
captain_beads_toml_entries() {  # <toml-file>
  [ -f "$1" ] || return 0
  LC_ALL=C awk '
    function trim(v) { sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v); return v }
    BEGIN { inbeads = 0 }
    {
      line = $0
      sub(/[[:space:]]*#.*/, "", line)
      line = trim(line)
      if (line ~ /^\[[^]]+\]$/) { inbeads = (line == "[beads]"); next }
      if (!inbeads) next
      if (line ~ /^(prefix|path|binary)[[:space:]]*=/) {
        key = line
        sub(/[[:space:]]*=.*/, "", key)
        sub(/^[^=]*=[[:space:]]*/, "", line)
        gsub(/^"|"$/, "", line); gsub(/^'\''|'\''$/, "", line)
        printf "%s %s\n", key, line
      }
    }
  ' "$1"
}

captain_beads_setting() {  # <entries-output> <setting>
  printf '%s\n' "$1" | sed -n "s/^$2 //p" | head -1
}

# Read the configured beads graph's row listing for a migration-note scan.
# The listing is deliberately re-read per unresolvable key: the cache below
# lives and dies with the command-substitution subshell every resolve_entry
# call site runs in, so it cannot persist across keys - bounded by a scout
# report's handful of attested ids. Returns 0 when the listing loads, and 2
# with the reason on stderr when the graph cannot be read.
captain_migration_scan_load() {  # <resolved-data-dir>
  local data=$1 root entries bd_bin bd_path backend
  [ "$CAPTAIN_MIGRATION_SCAN_LOADED" = 1 ] && return 0
  root=$(fm_backlog_root "$data") || {
    printf 'fm-captain-hold: the configured data directory cannot be resolved for a migration scan: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return 2
  }
  backend=$(fm_tasks_axi_backend "$root") || return 2
  if [ "$backend" != beads ]; then
    CAPTAIN_MIGRATION_SCAN_LOADED=1
    return 0
  fi
  entries=$(captain_beads_toml_entries "$root/.tasks.toml")
  bd_bin=$(captain_beads_setting "$entries" binary)
  bd_path=$(captain_beads_setting "$entries" path)
  bd_bin=${bd_bin:-bd}
  if [ -z "$bd_path" ]; then
    printf 'fm-captain-hold: the beads backend carries no graph path in %s, so a migrated hold cannot be found\n' "$root/.tasks.toml" >&2
    return 2
  fi
  # A relative [beads] path resolves against the backlog root, the same rule
  # every other .tasks.toml path consumer uses, never against the process CWD.
  case "$bd_path" in
    /*) ;;
    *) bd_path="$root/$bd_path" ;;
  esac
  command -v "$bd_bin" >/dev/null 2>&1 || {
    printf 'fm-captain-hold: the beads binary %s is not on PATH, so a migrated hold cannot be found\n' "$bd_bin" >&2
    return 2
  }
  command -v jq >/dev/null 2>&1 || {
    printf 'fm-captain-hold: jq is required to scan the beads graph for a migrated hold\n' >&2
    return 2
  }
  local bd_err
  bd_err=$(mktemp "${TMPDIR:-/tmp}/fm-captain-hold-bd.XXXXXX") || {
    printf 'fm-captain-hold: cannot stage the beads graph read diagnostics\n' >&2
    return 2
  }
  if ! CAPTAIN_MIGRATION_SCAN_JSON=$(BEADS_DIR="$bd_path" "$bd_bin" list --all --json 2>"$bd_err"); then
    printf 'fm-captain-hold: reading the beads graph at %s failed (%s), so a migrated hold cannot be found\n' \
      "$bd_path" "$(sanitize_field "$(head -c 200 "$bd_err" | tr '\n' ' ')")" >&2
    rm -f "$bd_err"
    return 2
  fi
  rm -f "$bd_err"
  CAPTAIN_MIGRATION_SCAN_LOADED=1
  return 0
}

# Resolve one attested legacy id to the migrated row that carries it on the
# beads backend. Prints "<row id> <how>" and returns 0 when exactly one
# migration matches, returns 1 when none does, and returns 2 with the reason on
# stderr when the scan itself cannot run or is ambiguous. The marker note is the
# authoritative evidence and is scanned first; the bare configured prefix is a
# guess, so it only runs when no marker line matches any identity and it accepts
# a row solely when that row is itself still held for the captain.
resolve_migrated_entry() {  # <origin-or-empty> <entry>
  local origin=$1 entry=$2 data root entries prefix derived backend
  local candidate candidate_matches prefixed matches count prefixed_matches prefixed_count
  data=$(fm_backlog_data_absolute "$DATA") || {
    printf 'fm-captain-hold: the migrated hold of %s cannot be resolved: %s\n' \
      "$entry" "${FM_BACKLOG_TRANSITION_ERROR:-the configured data directory $DATA cannot be resolved}" >&2
    return 2
  }
  root=$(fm_backlog_root "$data") || {
    printf 'fm-captain-hold: the migrated hold of %s cannot be resolved: %s\n' \
      "$entry" "${FM_BACKLOG_TRANSITION_ERROR:-the configured data directory $DATA cannot be resolved}" >&2
    return 2
  }
  backend=$(fm_tasks_axi_backend "$root") || return 2
  [ "$backend" = beads ] || return 1
  # Every identity this entry could have been migrated under: the raw entry,
  # and - for a pre-collapse channel key - the derived legacy identity its
  # origin would have minted, because fm-hold-migration recorded the DERIVED
  # id in each migrated row's marker note.
  CAPTAIN_MIGRATION_IDENTITIES=$entry
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    derived=$(legacy_hold_id "$origin" "$entry")
    if [ "$derived" != "$entry" ]; then
      CAPTAIN_MIGRATION_IDENTITIES="$CAPTAIN_MIGRATION_IDENTITIES $derived"
    fi
  fi
  captain_migration_scan_load "$data" || return 2
  matches=
  if [ -n "$CAPTAIN_MIGRATION_SCAN_JSON" ]; then
    for candidate in $CAPTAIN_MIGRATION_IDENTITIES; do
      candidate_matches=$(printf '%s\n' "$CAPTAIN_MIGRATION_SCAN_JSON" | jq -r \
        --arg exact "migrated from data/backlog.md id $candidate" \
        --arg dated "migrated from data/backlog.md id $candidate on " \
        '.[] | select(((.notes // "") | split("\n")) | any(. == $exact or startswith($dated))) | .id' 2>/dev/null) || {
        printf 'fm-captain-hold: the beads graph scan for the migrated hold of %s could not be parsed\n' "$candidate" >&2
        return 2
      }
      matches="${matches}${matches:+$NL_SEP}${candidate_matches}"
    done
    count=$(printf '%s\n' "$matches" | sed '/^$/d' | wc -l | tr -d ' ')
    case "$count" in
      0) : ;;
      1) printf '%s migrated-note' "$(printf '%s\n' "$matches" | sed '/^$/d' | sed -n 1p)"; return 0 ;;
      *)
        printf 'fm-captain-hold: the migrated hold of %s is ambiguous: %s rows carry its marker line (identities tried: %s)\n' \
          "$entry" "$count" "$(printf '%s' "$CAPTAIN_MIGRATION_IDENTITIES" | tr ' ' ',')" >&2
        return 2
        ;;
    esac
  fi
  # No marker line anywhere: a mechanical migration keeps the legacy id under
  # the configured prefix, but that name alone is evidence of nothing, so only
  # a row still held for the captain - and only one of them - is accepted.
  entries=$(captain_beads_toml_entries "$root/.tasks.toml")
  prefix=$(captain_beads_setting "$entries" prefix)
  [ -n "$prefix" ] || return 1
  prefixed_matches=
  for candidate in $CAPTAIN_MIGRATION_IDENTITIES; do
    case "$prefix" in
      *-) prefixed="$prefix$candidate" ;;
      *) prefixed="$prefix-$candidate" ;;
    esac
    if ! fm_backlog_row_probe "$data" "$prefixed"; then
      [ "$FM_BACKLOG_ROW_SHOW_WEDGED" != 1 ] || return 124
      [ "$FM_BACKLOG_ROW_RESULT" = not_found ] || {
        printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_ROW_ERROR" >&2
        return 2
      }
      continue
    fi
    [ "$FM_BACKLOG_ROW_HOLD_KIND" = captain ] || continue
    prefixed_matches="${prefixed_matches}${prefixed_matches:+$NL_SEP}$prefixed"
  done
  prefixed_count=$(printf '%s\n' "$prefixed_matches" | sed '/^$/d' | wc -l | tr -d ' ')
  case "$prefixed_count" in
    0) return 1 ;;
    1) printf '%s migrated-prefix' "$prefixed_matches"; return 0 ;;
  esac
  printf 'fm-captain-hold: the migrated hold of %s is ambiguous: %s captain-held rows carry the configured prefix (identities tried: %s)\n' \
    "$entry" "$prefixed_count" "$(printf '%s' "$CAPTAIN_MIGRATION_IDENTITIES" | tr ' ' ',')" >&2
  return 2
}

# --- archived closed calls on the markdown backend --------------------------
#
# Backlog retention moves a closed row out of the backlog into the archive file
# tasks-axi writes: a `## Archived <date>` section whose rows start at column 0
# as `- [x] <id> - <title> ...` and whose body lines are indented two spaces.
# tasks-axi has no read for archived rows, so the gate parses that file. The
# file is named by `.tasks.toml`'s `[markdown] archive` key, resolved against
# the backlog root, and sits beside the backlog when the key is unset. An archive
# path set only in ~/.tasks-axi/config.toml is not read: the lookup refuses.

ARCHIVE_ROW_BODY=
ARCHIVE_ROW_HEADER=

# [markdown] archive value from a .tasks.toml or ~/.tasks-axi/config.toml. The
# gate trusts only the one plain form tasks-axi reads literally, a header line
# [markdown] or [ markdown ] followed by archive = "plain text" (or 'plain text')
# with no escape and no triple quote; every other form refuses. python3's tomllib
# parses the file. Prints nothing when the key is unset. Returns 3, printing
# nothing, for a file that does not parse (duplicate tables included), a value
# that is not a non-empty string without control characters, and any form
# outside the allowlist. Returns 4, printing nothing, when python3 or its
# tomllib (3.11 or newer) is missing.
captain_markdown_archive_setting() {  # <toml-file>
  [ -f "$1" ] || return 0
  python3 -I - "$1" <<'PY' || { [ $? -eq 3 ] && return 3; return 4; }
import re
import sys
try:
    import tomllib
except ImportError:
    raise SystemExit(4)
try:
    with open(sys.argv[1], "rb") as config:
        raw = config.read()
    document = tomllib.loads(raw.decode("utf-8"))
    section = document.get("markdown")
    if section is None:
        raise SystemExit(0)
    if not isinstance(section, dict):
        raise SystemExit(3)
    if "archive" not in section:
        raise SystemExit(0)
    value = section["archive"]
    if not isinstance(value, str) or not value or any(ord(c) < 32 or ord(c) == 127 for c in value):
        raise SystemExit(3)
    header = rb"^[ \t]*\[[ \t]*markdown[ \t]*\][ \t]*(#[^\n]*)?\r?$"
    if not re.search(header, raw, re.M):
        raise SystemExit(3)
    quote = b"([\"'])"
    literal = (rb"^[ \t]*archive[ \t]*=[ \t]*" + quote + re.escape(value.encode("utf-8"))
               + rb"\1[ \t]*(#[^\n]*)?\r?$")
    if not re.search(literal, raw, re.M):
        raise SystemExit(3)
    sys.stdout.write(value + "\n")
except SystemExit:
    raise
except Exception:
    raise SystemExit(3)
PY
}

# The refusal for an archive setting the gate cannot read exactly, or (status 4)
# for a host without python3 and its tomllib.
archive_setting_unreadable() {  # <toml-file> <reader-status>
  if [ "$2" -eq 4 ]; then
    printf 'fm-captain-hold: reading the done archive setting in %s needs python3 with tomllib (3.11 or newer); resolve the archived call by hand\n' "$1" >&2
  else
    printf 'fm-captain-hold: the done archive setting in %s uses syntax the gate cannot read exactly; resolve the archived call by hand\n' "$1" >&2
  fi
}

# Look <id> up in the configured archive. Returns 0 and sets ARCHIVE_ROW_BODY to
# the row's dedented body lines and ARCHIVE_ROW_HEADER to its `- [x] <id> ...`
# line when an archived row carries that id, 1 when the
# archive does not (or does not exist), and 2 with the reason on stderr when the
# archive cannot be read. The newest row wins when an id was archived twice.
archive_row_lookup() {  # <resolved-data-dir> <id>
  local data=$1 id=$2 root archive outside found
  ARCHIVE_ROW_BODY=
  ARCHIVE_ROW_HEADER=
  root=$(fm_backlog_root "$data") || {
    printf 'fm-captain-hold: the configured data directory cannot be resolved for an archive lookup: %s\n' \
      "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return 2
  }
  archive=$(captain_markdown_archive_setting "$root/.tasks.toml") || {
    archive_setting_unreadable "$root/.tasks.toml" "$?"
    return 2
  }
  if [ -z "$archive" ] && [ -n "${HOME:-}" ]; then
    # tasks-axi takes the archive from ~/.tasks-axi/config.toml when the home's
    # .tasks.toml names none. That path is not read here, and the default file
    # beside the backlog may be an older archive, so naming it would pass a
    # stale answer for a row that was archived somewhere else.
    outside=$(captain_markdown_archive_setting "$HOME/.tasks-axi/config.toml") || {
      archive_setting_unreadable "$HOME/.tasks-axi/config.toml" "$?"
      return 2
    }
    if [ -n "$outside" ]; then
      printf 'fm-captain-hold: the done archive path is set outside this home'\''s .tasks.toml, in %s/.tasks-axi/config.toml, and is not read; resolve the archived call by hand\n' \
        "$HOME" >&2
      return 2
    fi
  fi
  case "$archive" in
    '') archive="$data/done-archive.md" ;;
    /*) ;;
    *) archive="$root/$archive" ;;
  esac
  [ -e "$archive" ] || return 1
  if [ ! -f "$archive" ] || [ ! -r "$archive" ]; then
    printf 'fm-captain-hold: the done archive at %s cannot be read\n' "$archive" >&2
    return 2
  fi
  found=$(LC_ALL=C awk -v id="$id" '
    function flush() { if (inrow) { last = body; lasthead = head; seen = 1 } }
    /^- \[.\] / {
      flush()
      rowid = substr($0, 7)
      sub(/ .*/, "", rowid)
      inrow = (rowid == id)
      head = $0
      body = ""
      next
    }
    /^## / { flush(); inrow = 0; next }
    inrow { line = $0; sub(/^  /, "", line); body = body line "\n" }
    END { flush(); if (seen) { printf "%s\n%s", lasthead, last } else exit 3 }
  ' "$archive" 2>/dev/null)
  case $? in
    0)
      ARCHIVE_ROW_HEADER=${found%%$'\n'*}
      ARCHIVE_ROW_BODY=${found#"$ARCHIVE_ROW_HEADER"}
      ARCHIVE_ROW_BODY=${ARCHIVE_ROW_BODY#$'\n'}
      return 0
      ;;
    3) return 1 ;;
  esac
  printf 'fm-captain-hold: the done archive at %s could not be parsed\n' "$archive" >&2
  return 2
}

# Whether an archived body's newest resolution record is the captain's recorded
# answer: the exact record the answer path writes, with every line anchored at
# its line start (the mode line, then optionally the hold-set, `Resolved at:`,
# and `Answered by:` lines in that order) and a non-empty answer text under
# `Captain decision:`. The
# removed decision command's leader counts only with its own full shape. A record
# of mode `reconciled` is evidence, never an answer, and prose that merely
# quotes the marker strings is no record. A `withdrawn` record is a durable
# resolution that is not a captain answer: its mode line, its key-value lines
# through `Not a captain answer.`, a blank line, its `Withdrawal evidence:`
# label, and non-empty text. Returns 0 for an answer, 4 for an evidence-only
# record, 5 for a withdrawal,
# 1 for anything else. Only archived rows use this check;
# body_has_resolution_record keeps its broader meaning for live rows.
archived_answer_state() {  # <dedented-archived-body>
  local state
  state=$(printf '%s\n' "$1" | LC_ALL=C awk '
    function verdict(v) { print v; decided = 1; exit }
    function is_leader(l) {
      return l == "Resolution recorded by fm-captain-hold." \
          || l == "Resolution recorded by fm-decision-hold."
    }
    BEGIN { st = 0; decided = 0 }
    st == 0 {
      if ($0 == "Resolution recorded by fm-captain-hold.") { retired = 0; st = 1 }
      else if ($0 == "Resolution recorded by fm-decision-hold.") { retired = 1; st = 1 }
      next
    }
    st == 1 {
      if (substr($0, 1, 17) == "Decision digest: " && length($0) == 17 + 64 \
          && substr($0, 18) ~ /^[0-9a-f]+$/) { st = (retired ? 2 : 3); next }
      verdict("none")
    }
    st == 2 {
      if (substr($0, 1, 19) == "Routed identities: " && length($0) > 19) { st = 3; next }
      verdict("none")
    }
    st == 3 {
      if ($0 == "Resolution mode: reconciled") verdict("evidence")
      if ($0 == "Resolution mode: answered" || $0 == "Resolution mode: repaired" \
          || $0 == "Resolution mode: routed") { st = 4; next }
      if (!retired && $0 == "Resolution mode: released") { st = 4; next }
      if (!retired && $0 == "Resolution mode: withdrawn") { st = 7; next }
      if (retired && $0 == "Resolution mode: declined") { st = 4; next }
      if (retired && $0 == "") { st = 5; next }
      verdict("none")
    }
    st == 4 {
      if (!retired && !holdset && !resolvedat && !answeredby \
          && substr($0, 1, 19) == "Resolves hold set: " && length($0) > 19) {
        holdset = 1; next
      }
      if (!retired && !resolvedat && !answeredby && substr($0, 1, 13) == "Resolved at: " && length($0) > 13) {
        resolvedat = 1; next
      }
      if (!retired && !answeredby && substr($0, 1, 13) == "Answered by: " && length($0) > 13) {
        answeredby = 1; next
      }
      if ($0 == "") { st = 5; next }
      verdict("none")
    }
    st == 5 { if ($0 == "Captain decision:") { st = 6; next } verdict("none") }
    st == 6 {
      if ($0 !~ /[^[:space:]]/) next
      if (is_leader($0) || (retired && $0 == "Routed work:")) verdict("none")
      verdict("answer")
    }
    st == 7 {
      if ($0 == "Not a captain answer.") { st = 8; next }
      if ($0 ~ /^[A-Z][A-Za-z ]*: [^[:space:]]/) next
      verdict("none")
    }
    st == 8 { if ($0 == "") { st = 9; next } verdict("none") }
    st == 9 {
      if ($0 == "Withdrawal evidence:") { st = 10; next }
      verdict("none")
    }
    st == 10 {
      if ($0 !~ /[^[:space:]]/) next
      if (is_leader($0)) verdict("none")
      verdict("resolved")
    }
    END { if (!decided) print "none" }
  ') || return 1
  case "$state" in
    answer) return 0 ;;
    evidence) return 4 ;;
    resolved) return 5 ;;
  esac
  return 1
}

# Resolve an entry that no live row carries to the closed call backlog retention
# archived. Prints "<id> archive" and returns 0 when an archived row carries a
# recorded captain answer, prints "<id> archive-resolved" and returns 0 when its
# newest record is a withdrawal (never a captain answer, so no ruling), returns 1 when the archive holds no such row (or the
# backend keeps no markdown archive), returns 2 with the reason on stderr when
# the archive cannot be read, and returns 3 after naming an archived row that
# carries no recorded answer, which no archive entry may stand in for.
resolve_archived_entry() {  # <origin-or-empty> <entry>
  local origin=$1 entry=$2 data root backend candidate candidates rc
  data=$(fm_backlog_data_absolute "$DATA") || return 2
  root=$(fm_backlog_root "$data") || return 2
  backend=$(fm_tasks_axi_backend "$root") || return 2
  [ "$backend" = markdown ] || return 1
  candidates=$entry
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    candidates="$candidates $(legacy_hold_id "$origin" "$entry")"
  fi
  for candidate in $candidates; do
    rc=0
    archive_row_lookup "$data" "$candidate" || rc=$?
    case "$rc" in
      0)
        rc=0
        archived_answer_state "$ARCHIVE_ROW_BODY" || rc=$?
        case "$rc" in
          0)
            printf '%s archive' "$candidate"
            return 0
            ;;
          5)
            printf '%s archive-resolved' "$candidate"
            return 0
            ;;
          4)
            printf 'fm-captain-hold: captain-held task %s is archived with only reconciliation evidence, not a recorded captain answer; resolve the entry by hand\n' "$candidate" >&2
            ;;
          *)
            printf 'fm-captain-hold: captain-held task %s is archived without a recorded captain answer\n' "$candidate" >&2
            ;;
        esac
        return 3
        ;;
      2) return 2 ;;
    esac
  done
  return 1
}

# Resolve one inventory entry or channel key to the task that carries it: the
# exact task id when it exists, else the legacy derived identity, else - on the
# beads backend - the migrated row the markdown-to-beads hold migration wrote.
# Prints "<resolved id> <how>", where <how> is exact, legacy, migrated-note,
# migrated-prefix or archive, so a caller can record which evidence carried the
# attestation. A third argument of `archive` lets the completion gate fall back to
# a closed, answered call that backlog retention moved to the done archive; every
# other caller keeps the live-backlog meaning.
resolve_entry() {  # <origin-or-empty> <entry> [archive]; prints "<id> <how>" or fails
  local origin=$1 entry=$2 allow_archive=${3:-} legacy migrated rc data archived
  data=$(fm_backlog_data_absolute "$DATA") || return 2
  if fm_backlog_row_probe "$data" "$entry"; then
    printf '%s exact' "$entry"
    return 0
  fi
  [ "$FM_BACKLOG_ROW_SHOW_WEDGED" != 1 ] || return 124
  [ "$FM_BACKLOG_ROW_RESULT" = not_found ] || {
    printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_ROW_ERROR" >&2
    return 2
  }
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    legacy=$(legacy_hold_id "$origin" "$entry")
    if fm_backlog_row_probe "$data" "$legacy"; then
      printf '%s legacy' "$legacy"
      return 0
    fi
    [ "$FM_BACKLOG_ROW_SHOW_WEDGED" != 1 ] || return 124
    [ "$FM_BACKLOG_ROW_RESULT" = not_found ] || {
      printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_ROW_ERROR" >&2
      return 2
    }
  fi
  rc=0
  migrated=$(resolve_migrated_entry "$origin" "$entry") || rc=$?
  case "$rc" in
    0) printf '%s' "$migrated"; return 0 ;;
    2) return 2 ;;
    124) return 124 ;;
  esac
  if [ "$allow_archive" = archive ]; then
    rc=0
    archived=$(resolve_archived_entry "$origin" "$entry") || rc=$?
    case "$rc" in
      0) printf '%s' "$archived"; return 0 ;;
      2|3) return "$((rc == 3 ? 1 : rc))" ;;
    esac
  fi
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    legacy=$(legacy_hold_id "$origin" "$entry")
    fail "no captain-held task $entry and no migrated hold for it in this home's configured backlog (data directory $DATA); the nearest legacy identity $legacy also resolves to nothing"
  fi
  fail "no captain-held task $entry and no migrated hold for it in this home's configured backlog (data directory $DATA)"
}

body_hold_set_timestamp() {  # <decoded-task-body>
  printf '%s\n' "$1" \
    | sed -n \
      -e '1s/^Captain hold set: \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z\)$/\1/p' \
      -e '1s/^Captain hold set: \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)$/\1/p' \
    | head -1
}

write_hold_set_stamp() {  # <task-id> <shown-body> <timestamp> <preserve-existing-0-or-1> [<kept-freeze-project>]
  local id=$1 body=$2 hold_set=$3 preserve=$4 freeze=${5:-} existing new_body tmp
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  existing=$(body_hold_set_timestamp "$body")
  if [ "$preserve" = 1 ] && [ -n "$existing" ]; then
    return 0
  fi
  if [ -n "$existing" ]; then
    body=${body#"Captain hold set: $existing"}
    case "$body" in
      $'\n\n'*) body=${body#$'\n\n'} ;;
      $'\n'*) body=${body#$'\n'} ;;
    esac
  fi
  new_body=$(printf 'Captain hold set: %s' "$hold_set")
  if [ -n "$freeze" ]; then
    body=$(printf '%s\n' "$body" | awk '
      BEGIN { header = 1 }
      header && NF == 0 { header = 0 }
      header && /^Captain hold freezes project: / { next }
      NF || started { started = 1; print }
    ')
    new_body=$(printf '%s\nCaptain hold freezes project: %s' "$new_body" "$freeze")
  fi
  if [ -n "$body" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$body")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-stamp.XXXXXX") \
    || fail "cannot stage the hold-set stamp"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the hold-set stamp for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the hold-set stamp on $id"
  fi
  rm -f -- "$tmp"
}

# The origin a hold was recorded for lives in the held task's own body, on a
# line of its own, so `complete` can tell a call held for this origin from one
# held for another. Omitting --origin leaves any existing association intact.
body_hold_origin() {  # <decoded-task-body>
  printf '%s\n' "$1" | sed -n 's/^Captain hold origin: \(.*\)$/\1/p' | head -1
}

# WHO OWNS A HOLD. A hold records, on a line of its own in its header block
# (the lines under the hold-set stamp, up to the first blank line, as the freeze
# reads it), the owner of the decision it waits on: `captain`, because only calls
# that need the captain's own words are held. The owner is a fact written at
# filing, never inferred from the reason text. A hold filed before owners were
# recorded has no line: in a main home that is the captain, because no parent
# exists, and in a secondmate home it is `unrecorded`, because the home's
# parent channel was its only addressee and the record cannot say more.
body_decision_owner() {  # <decoded-task-body>
  printf '%s\n' "$1" | awk '
    NR == 1 { if ($0 !~ /^Captain hold set: /) exit; next }
    NF == 0 { exit }
    /^Decision owner: / { sub(/^Decision owner: /, ""); print; exit }
  '
}

# main when this home has no parent firstmate, mate otherwise. An unusable
# identity marker is a mate shape: it must never be read as a main home.
home_decision_scope() {
  local rc=0
  fm_parent_channel_home_id "$FM_HOME" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 1 ]; then printf 'main'; else printf 'mate'; fi
}

effective_decision_owner() {  # <decoded-task-body>
  local owner
  owner=$(body_decision_owner "$1")
  if [ -n "$owner" ]; then
    printf '%s' "$owner"
  elif [ "$(home_decision_scope)" = main ]; then
    printf 'captain'
  else
    printf 'unrecorded'
  fi
}

# Writes the owner line directly beneath the stamp, keeping every other line of
# the header block in it.
write_decision_owner() {  # <task-id> <shown-body> <owner>
  local id=$1 body=$2 owner=$3 stamp after header rest new_body tmp
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  stamp=$(printf '%s\n' "$body" | sed -n 1p)
  [ -n "$(body_hold_set_timestamp "$body")" ] \
    || fail "task $id lost its hold-set stamp before its owner was recorded"
  after=$(printf '%s\n' "$body" | sed 1d)
  header=$(printf '%s\n' "$after" | awk 'NF == 0 { exit } !/^Decision owner: / { print }')
  rest=$(printf '%s\n' "$after" | awk 'found { print; next } NF == 0 { found = 1 }' \
    | awk 'NF || started { started = 1; print }')
  new_body=$(printf '%s\nDecision owner: %s' "$stamp" "$owner")
  if [ -n "$header" ]; then
    new_body=$(printf '%s\n%s' "$new_body" "$header")
  fi
  if [ -n "$rest" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$rest")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-owner.XXXXXX") \
    || fail "cannot stage the hold owner"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the hold owner for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the hold owner on $id"
  fi
  rm -f -- "$tmp"
}

task_identity() {
  local id=$1
  if task_show "$id"; then
    id=$(show_field_value "$TASK_SHOW_OUTPUT" id)
    validate_slug backend-task-id "$id"
  elif ! printf '%s\n' "$TASK_SHOW_OUTPUT" | grep -q '^code: NOT_FOUND$'; then
    fail "could not resolve the backend identity of $id"
  fi
  printf '%s' "$id"
}

write_hold_origin() {  # <task-id> <shown-body> <origin-or-empty>
  local id=$1 body=$2 origin=$3 stamp owner freeze filing rest new_body tmp
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  stamp=$(printf '%s\n' "$body" | sed -n 1p)
  [ -n "$(body_hold_set_timestamp "$body")" ] \
    || fail "task $id lost its hold-set stamp before its origin was recorded"
  owner=$(body_decision_owner "$body")
  freeze=$(body_hold_freeze_project "$body")
  filing=$(printf '%s\n' "$body" | awk '
    NR == 1 { next }
    NF == 0 { exit }
    /^Captain hold (boundary|if-no|recommendation): / { print }
  ')
  rest=$(printf '%s\n' "$body" | sed 1d | awk '
      BEGIN { header = 1 }
      header && NF == 0 { header = 0 }
      /^Captain hold origin: / { next }
      header && /^Captain hold freezes project: / { next }
      header && /^Decision owner: / { next }
      header && /^Captain hold (boundary|if-no|recommendation): / { next }
      { print }
    ' | awk 'NF || started { started = 1; print }')
  new_body=$stamp
  if [ -n "$owner" ]; then
    new_body=$(printf '%s\nDecision owner: %s' "$new_body" "$owner")
  fi
  if [ -n "$origin" ]; then
    new_body=$(printf '%s\nCaptain hold origin: %s' "$new_body" "$origin")
  fi
  if [ -n "$freeze" ]; then
    new_body=$(printf '%s\nCaptain hold freezes project: %s' "$new_body" "$freeze")
  fi
  if [ -n "$filing" ]; then
    new_body=$(printf '%s\n%s' "$new_body" "$filing")
  fi
  if [ -n "$rest" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$rest")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-origin.XXXXXX") \
    || fail "cannot stage the hold origin"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the hold origin for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the hold origin on $id"
  fi
  rm -f -- "$tmp"
}

# The project a hold freezes is declared in the hold's header block: the lines
# under the hold-set stamp, up to the first blank line. An answer moves the old
# header under its resolution record, so a freeze never survives into a later
# hold of the same task.
body_hold_freeze_project() {  # <decoded-task-body>
  printf '%s\n' "$1" | awk '
    NR == 1 { if ($0 !~ /^Captain hold set: /) exit; next }
    NF == 0 { exit }
    /^Captain hold freezes project: [A-Za-z0-9._-]+$/ {
      sub(/^Captain hold freezes project: /, "")
      print
      exit
    }
  '
}

write_hold_freeze() {  # <task-id> <shown-body> <project>
  local id=$1 body=$2 project=$3 stamp after header rest new_body tmp
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  [ -n "$(body_hold_set_timestamp "$body")" ] \
    || fail "task $id lost its hold-set stamp before its freeze was recorded"
  stamp=$(printf '%s\n' "$body" | sed -n 1p)
  after=$(printf '%s\n' "$body" | sed 1d)
  header=$(printf '%s\n' "$after" | awk 'NF == 0 { exit } !/^Captain hold freezes project: / { print }')
  rest=$(printf '%s\n' "$after" | awk 'found { print; next } NF == 0 { found = 1 }' \
    | awk 'NF || started { started = 1; print }')
  new_body=$stamp
  if [ -n "$header" ]; then
    new_body=$(printf '%s\n%s' "$new_body" "$header")
  fi
  new_body=$(printf '%s\nCaptain hold freezes project: %s' "$new_body" "$project")
  if [ -n "$rest" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$rest")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-freeze.XXXXXX") \
    || fail "cannot stage the hold freeze"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the hold freeze for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the hold freeze on $id"
  fi
  rm -f -- "$tmp"
}

refuse_self_inventory() {
  local origin=$1 entry=$2 meta="$STATE/$1.meta"
  if list_has_key "$(meta_value "$meta" decision_keys)" "$entry"; then
    fail "origin $origin cannot be its own captain-call inventory entry; historical decision_keys in $meta still contains $entry; hold a separate captain task with --origin $origin, replace only $entry in the final decision_keys= line with that task id while preserving all other entries, then re-run complete $origin <task-id>"
  fi
  fail "origin $origin cannot be its own captain-call inventory entry; hold a separate captain task for the call and list that task"
}

# Resolve one entry and verify the row it names is durably captain-held. A
# resolution failure that is not the read bound keeps resolve_entry's own
# status - its stderr already named the entry; 124 means the backend never
# answered, which is not the same as an unknown entry and must not be spent
# as absence. The result carries the attestation evidence and whether an
# origin was recorded, so completion can disclose the legacy fallback.
verify_entry_durable() {  # <origin-or-empty> <entry>; prints "<id> <how> <origin-state>"
  local origin=$1 entry=$2 resolved resolve_status=0 id how stored origin_state=unrecorded origin_id stored_id
  local archived_rc
  # The origin task is never its own captain-call inventory: it is the work the
  # calls were found in, so accepting it would let a refused hold look recorded.
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ] && [ "$entry" = "$origin" ]; then
    refuse_self_inventory "$origin" "$entry"
  fi
  resolved=$(resolve_entry "$origin" "$entry" archive) || resolve_status=$?
  if [ "$resolve_status" -ne 0 ]; then
    [ "$resolve_status" -ne 124 ] \
      || fail "the backlog backend exceeded its read bound resolving $entry"
    exit "$resolve_status"
  fi
  id=${resolved%% *}
  how=${resolved##* }
  if [ "$how" = archive ] || [ "$how" = archive-resolved ]; then
    # The archived row holds the same body a live closed row would show, so the
    # origin it was held for is read from it; its identity is the archived id.
    archive_row_lookup "$(fm_backlog_data_absolute "$DATA")" "$id" \
      || fail "archived task $id could not be read again after it resolved"
    archived_rc=0
    archived_answer_state "$ARCHIVE_ROW_BODY" || archived_rc=$?
    [ "$archived_rc" = 0 ] || [ "$archived_rc" = 5 ] \
      || fail "captain-held task $id is archived without a recorded captain answer"
    validate_slug backend-task-id "$id"
    stored=$(body_hold_origin "$ARCHIVE_ROW_BODY")
  else
    verify_hold_durable "$id"
    id=$(show_field_value "$TASK_SHOW_OUTPUT" id)
    validate_slug backend-task-id "$id"
    stored=$(body_hold_origin "$(decode_shown_value "$(show_field "$TASK_SHOW_OUTPUT" body)")")
  fi
  origin_id=$origin
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    origin_id=$(task_identity "$origin") || exit $?
    [ "$id" != "$origin_id" ] || refuse_self_inventory "$origin" "$entry"
  fi
  if [ -n "$stored" ]; then
    if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
      stored_id=$(task_identity "$stored") || exit $?
      if [ "$stored_id" != "$origin_id" ]; then
        fail "captain-held task $id was held for origin $stored, not $origin; hold a task for $origin or list the right one"
      fi
    fi
    origin_state=recorded
  fi
  printf '%s %s %s\n' "$id" "$how" "$origin_state"
}

validate_hold_boundary() {  # <boundary> <if-no>
  case "$1" in
    credential|spend|destructive|irreversible|tool-denial|owner-rule-change) : ;;
    *) fail "Main decides: a new captain hold requires --boundary credential, spend, destructive, irreversible, tool-denial, or owner-rule-change" ;;
  esac
  printf '%s' "$2" | perl -MEncode=decode -e '
    local $/;
    my $value = decode("UTF-8", <STDIN> // "");
    exit($value =~ /\S/ ? 0 : 1);
  ' || fail "Main decides: a captain hold requires a nonempty --if-no action"
}

write_hold_filing_fields() {  # <id> <shown-body> <boundary-or-empty> <if-no> <recommendation-given> <recommendation>
  local id=$1 body tmp
  body=$(decode_shown_value "$2") || fail "could not decode the existing body for $id"
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-fields.XXXXXX") \
    || fail "cannot stage the hold filing fields"
  if ! printf '%s' "$body" | perl -MJSON::PP -MEncode=decode -0777 -e '
    binmode STDIN, ":encoding(UTF-8)";
    binmode STDOUT, ":encoding(UTF-8)";
    my ($boundary, $if_no, $recommendation_given, $recommendation) = map { decode("UTF-8", $_) } @ARGV;
    my $json = JSON::PP->new->allow_nonref->ascii;
    my ($header, $rest) = split /\n\n/, <STDIN>, 2;
    $header =~ /^Captain hold set: / or die "missing hold-set stamp\n";
    $header = join "\n", grep {
      !(length($boundary) && /^Captain hold (?:boundary|if-no): /)
        && !($recommendation_given && /^Captain hold recommendation: /)
    } split /\n/, $header;
    print "$header\n";
    print "Captain hold boundary: $boundary\nCaptain hold if-no: ", $json->encode($if_no), "\n" if length($boundary);
    print "Captain hold recommendation: ", $json->encode($recommendation), "\n" if $recommendation_given;
    print "\n$rest\n" if defined($rest) && length($rest);
  ' "$3" "$4" "$5" "$6" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the hold filing fields for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the hold filing fields on $id"
  fi
  rm -f -- "$tmp"
}

command_hold() {
  local id=${1:-} title='' reason='' repo='' origin='' until='' show state existing_title body='' hold_kind hold_set occurrence
  local existing_hold_kind='' existing_held='' preserve_hold_set=0 existing_freeze='' stored_reason previous_origin='' hold_status=0 resolved_hold_set
  local owner='' scope boundary='' if_no='' boundary_given=0 if_no_given=0 recommendation='' recommendation_given=0
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --title) shift; title=${1:-} ;;
      --reason) shift; reason=${1:-} ;;
      --repo) shift; repo=${1:-} ;;
      --origin) shift; origin=${1:-} ;;
      --until) shift; until=${1:-} ;;
      --owner) shift; owner=${1:-} ;;
      --boundary)
        [ "$#" -ge 2 ] || fail "Main decides: --boundary requires a named authority boundary"
        shift; boundary=$1; boundary_given=1
        ;;
      --if-no)
        [ "$#" -ge 2 ] || fail "Main decides: --if-no requires the action a no answer would cause"
        shift; if_no=$1; if_no_given=1
        ;;
      --recommendation)
        [ "$#" -ge 2 ] || fail "--recommendation requires an exact answer value"
        shift; recommendation=$1; recommendation_given=1
        ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  scope=$(home_decision_scope)
  case "$scope:$owner" in
    main:|main:captain|mate:captain) : ;;
    main:*)
      fail "this home has no parent firstmate and hold files captain calls only; omit --owner or pass --owner captain: $owner"
      ;;
    *)
      fail "--owner is required in a secondmate home and must be captain, because hold files only calls that need the captain's own words (got: ${owner:-<none>}); a call the main firstmate owns is never held: route it to Main as a needs-decision status line and keep working where you can"
      ;;
  esac
  [ -n "$reason" ] || fail "reason must not be empty"
  if [ "$boundary_given" = 1 ] || [ "$if_no_given" = 1 ]; then
    validate_hold_boundary "$boundary" "$if_no"
  fi
  # bin/fm-hold-reason-lib.sh owns the storage constraint and reversible encoding.
  stored_reason=$(fm_hold_reason_encode "$reason") || fail "could not encode the hold reason"
  if [ -n "$origin" ]; then
    validate_slug origin-id "$origin"
  fi
  if [ -n "$until" ]; then
    case "$until" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
      *) fail "--until must be a YYYY-MM-DD date: $until" ;;
    esac
  fi
  acquire_task_control_lock "$id"
  hold_set=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  case "$hold_set" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) : ;;
    *) fail "FM_CAPTAIN_HOLD_NOW must be a UTC YYYY-MM-DDTHH:MM:SSZ timestamp" ;;
  esac
  require_tasks_axi
  if task_show "$id"; then
    show=$TASK_SHOW_OUTPUT
    state=$(show_field "$show" state)
    [ "$state" != "done" ] \
      || fail "task $id is already closed; a new captain call needs its own task"
    existing_hold_kind=$(show_field_value "$show" hold_kind)
    existing_held=$(show_field_value "$show" held)
    if [ "$existing_hold_kind" = captain ] && [ "$existing_held" = yes ]; then
      preserve_hold_set=1
    elif [ "$existing_hold_kind" = captain ]; then
      # Date-gated holds retain captain provenance after tasks-axi reports them
      # unheld. They are still the same unresolved call, not new authority.
      body=$(show_field_value "$show" body)
      resolved_hold_set=$(recorded_resolved_hold_set "$(show_field "$show" body)")
      if { [ -n "$(body_hold_set_timestamp "$body")" ] \
          && [ "$(body_hold_set_timestamp "$body")" != "$resolved_hold_set" ]; } \
        || ! body_has_resolution_record "$(show_field "$show" body)"; then
        preserve_hold_set=1
      else
        existing_freeze=$(body_hold_freeze_project "$body")
      fi
    fi
    if [ "$preserve_hold_set" = 0 ] && [ "$boundary_given" = 0 ]; then
      validate_hold_boundary "$boundary" "$if_no"
    fi
    if [ -n "$title" ]; then
      existing_title=$(show_field_value "$show" title)
      [ "$existing_title" = "$title" ] || fail "existing task $id has a different title"
    fi
  else
    [ "$boundary_given" = 1 ] || validate_hold_boundary "$boundary" "$if_no"
    [ -n "$title" ] || fail "--title is required to create task $id"
    validate_one_line title "$title"
    if [ -z "$repo" ] && [ -n "$origin" ] && [ -f "$STATE/$origin.meta" ]; then
      repo=$(meta_value "$STATE/$origin.meta" project)
      repo=${repo%/}
      repo=${repo##*/}
    fi
    [ -n "$repo" ] || repo=firstmate
    validate_one_line repo "$repo"
    [ -z "$origin" ] || body=$(printf 'Origin: %s' "$origin")
    # tasks-axi add never passes --due. Beads due.required would refuse this
    # create, and captain holds have no due semantics, so waive it for this
    # call only. --kind captain stays metadata; Beads native type is task.
    if [ -n "$body" ]; then
      BD_DUE_REQUIRED=false tasks_axi add "$id" "$title" --kind captain --repo "$repo" --body "$body" >/dev/null \
        || fail "could not create task $id"
    else
      BD_DUE_REQUIRED=false tasks_axi add "$id" "$title" --kind captain --repo "$repo" >/dev/null \
        || fail "could not create task $id"
    fi
    ledger_hold_filed "$id" "$repo"
  fi
  # Publish the timestamp before the captain-hold annotation. A concurrent
  # snapshot may see the harmless stamp by itself, but can never see a newly
  # held task without the timestamp that defines this hold lifecycle's age.
  task_show_or_fail "$id" "task $id disappeared before recording its hold-set stamp"
  if [ "$preserve_hold_set" = 0 ] \
    || [ -z "$(body_hold_set_timestamp "$(show_field_value "$show" body)")" ]; then
    resolved_hold_set=$(recorded_resolved_hold_set "$(show_field "$show" body)")
    while [ "$hold_set" = "$resolved_hold_set" ]; do
      [ -z "${FM_CAPTAIN_HOLD_NOW:-}" ] \
        || fail "FM_CAPTAIN_HOLD_NOW collides with the newest resolved hold for task $id; choose a later timestamp"
      sleep 1
      hold_set=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    done
  fi
  write_hold_set_stamp "$id" "$(show_field "$show" body)" "$hold_set" "$preserve_hold_set" "$existing_freeze"
  task_show_or_fail "$id" "task $id disappeared while recording its hold-set stamp"
  [ -n "$(body_hold_set_timestamp "$(show_field_value "$show" body)")" ] \
    || fail "task $id did not retain its hold-set stamp"
  if [ -n "$owner" ] \
    && [ "$(body_decision_owner "$(decode_shown_value "$(show_field "$show" body)")")" != "$owner" ]; then
    write_decision_owner "$id" "$(show_field "$show" body)" "$owner"
    task_show_or_fail "$id" "task $id disappeared while recording its owner"
  fi
  if [ -n "$origin" ]; then
    origin=$(task_identity "$origin") || exit $?
    previous_origin=$(body_hold_origin "$(show_field_value "$show" body)")
    write_hold_origin "$id" "$(show_field "$show" body)" "$origin" || exit $?
  fi
  if [ "$boundary_given" = 1 ] || [ "$recommendation_given" = 1 ]; then
    task_show_or_fail "$id" "task $id disappeared before recording its filing fields"
    write_hold_filing_fields "$id" "$(show_field "$show" body)" "$boundary" "$if_no" "$recommendation_given" "$recommendation"
  fi
  if [ -n "$until" ]; then
    tasks_axi hold "$id" --reason "$stored_reason" --kind captain --until "$until" >/dev/null \
      || hold_status=$?
  else
    tasks_axi hold "$id" --reason "$stored_reason" --kind captain >/dev/null \
      || hold_status=$?
  fi
  if [ "$hold_status" -ne 0 ]; then
    # A refused re-hold must not associate the previous hold or answer with a
    # new origin. Restore the old line verbatim, without resolving it again.
    if [ -n "$origin" ]; then
      write_hold_origin "$id" "$(show_field "$show" body)" "$previous_origin" || exit $?
    fi
    fail "could not hold task $id for the captain"
  fi
  task_show "$id" || fail "task $id disappeared while holding it"
  show=$TASK_SHOW_OUTPUT
  hold_kind=$(show_field_value "$show" hold_kind)
  [ "$hold_kind" = captain ] || fail "task $id did not retain its captain hold"
  occurrence=$(( $(resolution_record_count "$(show_field "$show" body)") + 1 ))
  [ -n "$(body_hold_set_timestamp "$(show_field_value "$show" body)")" ] \
    || fail "task $id lost its hold-set stamp while being held"
  publish_parent_hold "$id" "$occurrence" needs-decision "$reason"
  printf '%s\n' "$id"
}

# Prepare accounting from the active hold header only, never from recommendation
# prose or historical headers. The raw file preserves direct answers byte-for-
# character after UTF-8 decoding; keyed files contribute only their Answer value.
build_delay_record() {  # <id> <mode> <decoded-body>
  case "$2" in answered|released|repaired) : ;; *) return 0 ;; esac
  case "$3" in *"Captain hold recommendation: "*) : ;; *) return 0 ;; esac
  printf '%s' "$3" | perl -MJSON::PP -MTime::HiRes=time -MTime::Local=timegm -MPOSIX=strftime -e '
    use strict;
    use warnings;
    binmode STDIN, ":encoding(UTF-8)";
    binmode STDOUT, ":encoding(UTF-8)";
    local $/;
    my $body = <STDIN>;
    my ($header) = split /\n\n/, $body, 2;
    exit 0 unless $header =~ /^Captain hold set: (\d{4})-(\d{2})-(\d{2})(?:T(\d{2}):(\d{2}):(\d{2})Z)?\n/;
    my $opened = timegm($6 // 0, $5 // 0, $4 // 0, $3, $2 - 1, $1);
    exit 0 unless $header =~ /^Captain hold recommendation: (.+)$/m;
    my $json = JSON::PP->new->allow_nonref->ascii->canonical;
    my $recommendation = $json->decode($1);
    die "recommendation is not a string\n" if ref($recommendation) || !defined($recommendation);
    open my $answer_file, "<:encoding(UTF-8)", $ARGV[1] or die "answer input: $!\n";
    my $answer = <$answer_file>;
    close $answer_file or die "answer input: $!\n";
    if ($answer =~ /\ACaptain answered this call through [^\n]*\nTask: [^\n]+\nAnswer: ([^\n]*)\n/) {
      $answer = $1;
    }
    my $trimmed = $answer;
    $trimmed =~ s/^\s+|\s+$//g;
    $recommendation =~ s/^\s+|\s+$//g;
    exit 0 unless $trimmed eq $recommendation;
    my $now = time;
    my $seconds = int($now);
    my $at = strftime("%Y-%m-%dT%H:%M:%S", gmtime($seconds)) . sprintf(".%06dZ", int(($now - $seconds) * 1000000));
    print $json->encode({kind => "delay", hold_id => $ARGV[0],
      hours_open => 0 + sprintf("%.2f", ($now - $opened) / 3600),
      answer => substr($answer, 0, 200), at => $at});
  ' "$1" "$DECISION_FILE" || fail "could not prepare delay accounting for $1"
}

# The planned line lives in the newest resolution header, so the existing exact
# answer retry can finish an append interrupted after the answer became durable.
# The native microsecond event time identifies that immutable line; the log lock
# serializes different tasks in the same home without a second state store.
append_recorded_delay() {  # <id> <shown-body>
  local id=$1 body record
  case "$2" in *"Captain hold delay: "*) : ;; *) return 0 ;; esac
  body=$(decode_shown_value "$2") || fail "could not read delay accounting for $id"
  record=$(printf '%s\n' "$body" | awk '
    NR == 1 && /^Captain hold set: / { next }
    !started && NF == 0 { next }
    !started && /^Resolution recorded by fm-captain-hold\.$/ { started = 1; next }
    !started || NF == 0 { exit }
    /^Captain hold delay: / { sub(/^Captain hold delay: /, ""); print; exit }
  ')
  [ -n "$record" ] || return 0
  mkdir -p "$FM_HOME/data" || fail "could not create the delay log directory for $id"
  printf '%s' "$record" | perl -MJSON::PP -MFcntl=:DEFAULT,:flock -e '
    use strict;
    use warnings;
    my $json = JSON::PP->new->utf8->canonical;
    local $/;
    my $record = $json->decode(<STDIN>);
    die "delay record belongs to another task\n" unless $record->{hold_id} eq $ARGV[1] && $record->{kind} eq "delay";
    my $line = $json->encode($record);
    sysopen(my $log, $ARGV[0], O_RDWR | O_CREAT | O_APPEND, 0600) or die "delay log: $!\n";
    flock($log, LOCK_EX) or die "delay log lock: $!\n";
    seek($log, 0, 0) or die "delay log seek: $!\n";
    local $/ = "\n";
    my $separator = "";
    while (my $existing = <$log>) {
      $separator = $existing =~ /\n\z/ ? "" : "\n";
      my $row = eval { $json->decode($existing) };
      next unless ref($row) eq "HASH";
      next unless ($row->{kind} // "") eq "delay" && ($row->{hold_id} // "") eq $record->{hold_id} && ($row->{at} // "") eq $record->{at};
      die "conflicting delay event\n" unless $json->encode($row) eq $line;
      close $log or die "delay log close: $!\n";
      exit 0;
    }
    print {$log} "$separator$line\n" or die "delay log append: $!\n";
    close $log or die "delay log close: $!\n";
  ' "$FM_HOME/data/error-log.jsonl" "$id" || fail "could not append delay accounting for $id"
}

# Record a resolution block beneath any leading active hold-set stamp,
# preserving the previous body below it and archiving the pristine original.
# Successful closure removes the stamp to restore resolution-first ordering.
write_resolution_record() {  # <task-id> <mode> <shown-body>
  local id=$1 mode=$2 body=$3 new_body tmp hold_set delay_record
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  hold_set=$(body_hold_set_timestamp "$body")
  delay_record=$(build_delay_record "$id" "$mode" "$body")
  new_body=$(resolution_block "$mode" "$hold_set" "$delay_record")
  if [ -n "$hold_set" ]; then
    body=${body#"Captain hold set: $hold_set"}
    case "$body" in
      $'\n\n'*) body=${body#$'\n\n'} ;;
      $'\n'*) body=${body#$'\n'} ;;
    esac
    new_body=$(printf 'Captain hold set: %s\n\n%s' "$hold_set" "$new_body")
  fi
  if [ -n "$body" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$body")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-body.XXXXXX") \
    || fail "cannot stage the resolution record"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the resolution record for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the captain decision on $id"
  fi
  rm -f -- "$tmp"
}

report_retained_artifact_failure() {  # <task-id> <marker-path>
  printf 'fm-captain-hold: cannot apply the artifact recorded for %s in %s: %s\n' \
    "$1" "$2" "${FM_BACKLOG_TRANSITION_ERROR:-no reason reported}" >&2
}

apply_pending_retained_artifact() {  # <task-id>
  local id=$1 marker
  local -a args=()
  RETAINED_CLOSE_ARGS=()
  RETAINED_ARTIFACT_ARGS=()
  marker=$(fm_backlog_close_marker_path "$STATE" "$id") || return 1
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  fm_backlog_close_marker_validate "$marker" "$DATA" "$id" "$STATE" \
    || { report_retained_artifact_failure "$id" "$marker"; return 1; }
  [ "$FM_BACKLOG_CLOSE_VALIDATED_MODE" = retain ] || return 0
  args=("${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]+"${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]}"}")
  RETAINED_ARTIFACT_ARGS=("${args[@]+"${args[@]}"}")
  case "${args[0]-}" in
    --pr|--report)
      if [ "${args[0]}" = --pr ] && fm_backlog_pr_is_gerrit_change "${args[1]-}"; then
        RETAINED_CLOSE_ARGS=(--note "Gerrit change ${args[1]}")
        return 0
      fi
      fm_backlog_row_artifact_supported "$id" "${args[@]}" || return 0
      fm_backlog_mutate "$DATA" update "$id" "${args[@]}" \
        || { report_retained_artifact_failure "$id" "$marker"; return 1; }
      ;;
  esac
}

# True while a worker still owns the work item: its runtime record exists or the
# backlog still lists it In flight. Completing such an item would record a
# landing that has not happened, so a keyed answer only ever releases it.
live_work_item() {  # <task-id> <backlog-state>
  [ "$2" = in_flight ] || [ -f "$STATE/$1.meta" ]
}

# True when a withdrawal closes the row rather than
# lifting its hold: no worker owns it, and it is either a question-shaped row or
# finished work teardown retained with its deliverable. Lifting the hold on
# either would return a row with nothing left to do to the dispatchable queue.
closes_on_decision() {  # <task-id> <backlog-state> <kind> <shown-body>
  live_work_item "$1" "$2" && return 1
  [ "$3" = captain ] && return 0
  fm_backlog_retained_close_args "$(decode_shown_value "$4")"
  [ "${#FM_BACKLOG_RETAINED_CLOSE_ARGS[@]}" -gt 0 ]
}

close_answered() {  # <task-id> <release-0-or-1> [<answer-source>]
  if [ "$2" = 1 ]; then
    tasks_axi unhold "$1" >/dev/null || return $?
  else
    apply_pending_retained_artifact "$1" || return 1
    tasks_axi "done" "$1" "${RETAINED_CLOSE_ARGS[@]+"${RETAINED_CLOSE_ARGS[@]}"}" >/dev/null || return $?
    fm_backlog_unblock_dependents "$DATA" "$1" >&2
    ledger_hold_closed "$1" "${RETAINED_ARTIFACT_ARGS[@]+"${RETAINED_ARTIFACT_ARGS[@]}"}"
  fi
  ledger_hold_answered "$1" ${3+"$3"}
}

remove_interrupted_answer_stamp() {  # <task-id>
  local id=$1 show body existing tmp
  task_show_or_fail "$id" "task $id disappeared after closing"
  body=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the closed body for $id"
  existing=$(body_hold_set_timestamp "$body")
  [ -n "$existing" ] || return 0
  body=${body#"Captain hold set: $existing"}
  case "$body" in
    $'\n\n'*) body=${body#$'\n\n'} ;;
    $'\n'*) body=${body#$'\n'} ;;
  esac
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-normalize.XXXXXX") \
    || fail "cannot stage the closed body for $id"
  if ! printf '%s\n' "$body" > "$tmp" \
    || ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not restore the resolution record ordering for $id"
  fi
  rm -f -- "$tmp"
}

command_answer() {
  local id=${1:-} decision_file='' release=0 auto_release=0 show state hold_kind body outcome recorded_mode occurrence
  local cur resolved_hold_set
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --decision-file) shift; decision_file=${1:-} ;;
      --release) release=1 ;;
      --auto-release) auto_release=1 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  if [ "$release" = 1 ] && ! release_attended; then
    fail "task $id stays held: $RELEASE_AWAY_REASON"
  fi
  load_decision "$decision_file"
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show "$id" || fail "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  show=$TASK_SHOW_OUTPUT
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  if [ "$auto_release" = 1 ] && [ "$state" != "done" ] \
    && { live_work_item "$id" "$state" \
      || { [ "$hold_kind" != captain ] \
        && [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
        && [ "$(recorded_resolution_mode "$body" || true)" = released ]; }; }; then
    release=1
  fi
  # Recheck under the away-record lock, held through the release write, so an
  # away posture entered while this answer waited on the task lock still refuses.
  if [ "$release" = 1 ]; then
    fm_afk_contract_lock_hold "$STATE" || fail "task $id stays held: the away-posture record is locked"
    release_attended || fail "task $id stays held: $RELEASE_AWAY_REASON"
  fi
  if [ "$release" = 1 ]; then outcome=released; else outcome=answered; fi
  # The occurrence the parent line names: the record about to be written is
  # one past those already in the body, and a retry names the newest one.
  occurrence=$(( $(resolution_record_count "$body") + 1 ))

  if [ "$state" = "done" ]; then
    if body_has_resolution_record "$body"; then
      # An exact compatible retry finishes pending accounting idempotently;
      # drift is rejected.
      [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
        || fail "captain-held task $id records a different captain decision"
      recorded_mode=$(recorded_resolution_mode "$body" || true)
      { closed_answer_replay_mode_compatible "$recorded_mode" "$body" \
        || { [ "$auto_release" = 1 ] && [ "$recorded_mode" = released ]; }; } \
        || fail "task $id records this resolution with mode ${recorded_mode:-unknown}; it is not a captain-answer replay"
      [ "$release" = 0 ] \
        || fail "task $id records this answer with mode ${recorded_mode:-unknown}; --release cannot reopen a closed task"
      remove_interrupted_answer_stamp "$id"
      append_recorded_delay "$id" "$body"
      case "$recorded_mode" in
        repaired) publish_parent_resolution_then_retire "$id" $((occurrence - 1)) "answered (repaired)" ;;
        released) publish_parent_resolution_then_retire "$id" $((occurrence - 1)) released ;;
        *) publish_parent_resolution_then_retire "$id" $((occurrence - 1)) answered ;;
      esac
      printf 'answered: %s\n' "$id"
      return 0
    fi
    [ "$release" = 0 ] || fail "task $id is already closed; --release cannot reopen it"
    # Closed outside this script: record the captain's answer retroactively.
    # tasks-axi keeps hold_kind through a close, so it is the surviving proof
    # this really was the captain's item rather than ordinary finished work.
    [ "$hold_kind" = captain ] \
      || fail "task $id was never held for the captain; nothing to record an answer on"
    write_resolution_record "$id" repaired "$body"
    ledger_hold_closed "$id"
    ledger_hold_answered "$id"
    remove_interrupted_answer_stamp "$id"
    task_show "$id" || fail "task $id disappeared while recording the answer"
    show=$TASK_SHOW_OUTPUT
    [ "$(show_field "$show" state)" = "done" ] || fail "recording the answer reopened closed task $id"
    body_has_resolution_record "$(show_field "$show" body)" \
      || fail "captain-held task $id did not retain its durable resolution record"
    append_recorded_delay "$id" "$(show_field "$show" body)"
    publish_parent_resolution_then_retire "$id" "$occurrence" "answered (repaired)"
    printf 'repaired: %s\n' "$id"
    return 0
  fi

  if [ "$hold_kind" = captain ]; then
    cur=$(body_hold_set_timestamp "$(decode_shown_value "$body")")
    resolved_hold_set=$(recorded_resolved_hold_set "$body")
    if body_has_resolution_record "$body" \
      && [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
      && { [ -z "$resolved_hold_set" ] \
        || { [ -n "$cur" ] && [ "$resolved_hold_set" = "$cur" ]; }; }; then
      recorded_mode=$(recorded_resolution_mode "$body" || true)
      case "$recorded_mode" in
        released)
          if [ "$release" = 0 ]; then
            [ "$auto_release" = 1 ] || fail "task $id records this answer as a release; retry with --release"
            if [ -z "$resolved_hold_set" ]; then
              fail "task $id records this answer as a release; close it with reconcile or a direct answer"
            fi
          fi
          ;;
        answered|routed) [ "$release" = 0 ] || fail "task $id records this answer as a close; retry without --release" ;;
        *) fail "task $id records this resolution with mode ${recorded_mode:-unknown}; it is not a captain-answer replay" ;;
      esac
      if ! close_answered "$id" "$release"; then
        fail "could not close answered captain-held task $id"
      fi
      remove_interrupted_answer_stamp "$id"
      append_recorded_delay "$id" "$body"
      case "$recorded_mode" in
        released) publish_parent_resolution_then_retire "$id" $((occurrence - 1)) released ;;
        *) publish_parent_resolution_then_retire "$id" $((occurrence - 1)) "$outcome" ;;
      esac
      printf '%s: %s\n' "$outcome" "$id"
      return 0
    fi
    write_resolution_record "$id" "$outcome" "$body"
    if ! close_answered "$id" "$release"; then
      fail "could not close answered captain-held task $id"
    fi
    remove_interrupted_answer_stamp "$id"
    task_show "$id" || fail "task $id disappeared after closing"
    show=$TASK_SHOW_OUTPUT
    body_has_resolution_record "$(show_field "$show" body)" \
      || fail "captain-held task $id did not retain its durable resolution record"
    append_recorded_delay "$id" "$(show_field "$show" body)"
    publish_parent_resolution_then_retire "$id" "$occurrence" "$outcome"
    printf '%s: %s\n' "$outcome" "$id"
    return 0
  fi

  # Not held and not closed: only an already-recorded release replays cleanly.
  if body_has_resolution_record "$body"; then
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
      || fail "task $id records a different captain decision with mode ${recorded_mode:-unknown}"
    [ "$recorded_mode" = released ] && [ "$release" = 1 ] \
      || fail "task $id records this answer with mode ${recorded_mode:-unknown}; replay requires matching --release"
    remove_interrupted_answer_stamp "$id"
    append_recorded_delay "$id" "$body"
    publish_parent_resolution_then_retire "$id" $((occurrence - 1)) released
    printf 'released: %s\n' "$id"
    return 0
  fi
  fail "task $id is not held for the captain; hold it first or name the right task"
}

# --- decisions the captain does not own ---------------------------------------

WITHDRAW_BASIS=''
WITHDRAW_OWNER=''
WITHDRAW_RUN_ROLE=''

# The text of a stored hold reason (bin/fm-hold-reason-lib.sh owns the encoding).
stored_hold_reason_text() {  # <stored-reason>
  case "$1" in
    fm-hold-v1:*) printf '%s' "${1#fm-hold-v1:}" | perl -MMIME::Base64=decode_base64 -0777 -ne 'print decode_base64($_)' ;;
    *) printf '%s' "$1" ;;
  esac
}

# Sets RULING_RECORDS to a ruling's title, its question (hold reason), and the
# text of its newest captain answer, found in the body as the block under
# `Captain decision:` whose digest matches the record's own, so the origin and
# owner lines after it never count; and RULING_RESOLVED_AT to when that answer
# was recorded.
set_ruling_records() {  # <title> <stored-hold-reason> <decoded-body>
  local answer
  answer=$(printf '%s' "$3" | perl -MDigest::SHA=sha256_hex -e '
    local $/;
    my $t = <STDIN> // "";
    my ($digest) = $t =~ /^Decision digest: ([0-9a-f]{64})$/m or exit 0;
    my ($rest) = $t =~ /^Captain decision:\n(.*)\z/ms or exit 0;
    $rest =~ s/\n+\z//;
    my $pos = 0;
    while (1) {
      my $cut = index($rest, "\n\n", $pos);
      my $text = $cut < 0 ? $rest : substr($rest, 0, $cut);
      if (sha256_hex($text) eq $digest) { print $text; exit 0 }
      last if $cut < 0;
      $pos = $cut + 1;
    }
  ')
  RULING_RECORDS=$(printf '%s\n%s\n%s' "$1" "$(stored_hold_reason_text "$2")" "$answer")
  RULING_RESOLVED_AT=$(printf '%s\n' "$3" | sed -n 's/^Resolved at: //p' | head -1)
}

# True when <ruling-id> is a closed captain call carrying the captain's recorded
# words, found in the live backlog or, failing that, the done archive. Sets the
# ruling's records through set_ruling_records.
ruling_is_recorded_captain_answer() {  # <ruling-id>
  local rid=$1 rbody mode resolved rc=0 header
  RULING_RECORDS=
  RULING_RESOLVED_AT=
  if task_show "$rid"; then
    [ "$(show_field "$TASK_SHOW_OUTPUT" state)" = "done" ] || return 1
    rbody=$(show_field "$TASK_SHOW_OUTPUT" body)
    mode=$(recorded_resolution_mode "$rbody" || true)
    case "$mode" in answered|routed|repaired) : ;; *) return 1 ;; esac
    case "$rbody" in *"Captain decision:"*) : ;; *) return 1 ;; esac
    set_ruling_records "$(show_field_value "$TASK_SHOW_OUTPUT" title)" \
      "$(show_field_value "$TASK_SHOW_OUTPUT" hold_reason)" "$(decode_shown_value "$rbody")"
    return 0
  fi
  resolved=$(resolve_entry "" "$rid" archive 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || return 1
  case "$resolved" in *' archive') : ;; *) return 1 ;; esac
  archive_row_lookup "$(fm_backlog_data_absolute "$DATA")" "$rid" || return 1
  case "$(recorded_resolution_mode "$ARCHIVE_ROW_BODY" || true)" in answered|routed|repaired) : ;; *) return 1 ;; esac
  header=${ARCHIVE_ROW_HEADER#"- ["?"] $rid - "}
  set_ruling_records "${header%% (*}" \
    "$(printf '%s\n' "$ARCHIVE_ROW_HEADER" | sed -n 's/.* (hold: \([^)]*\)).*/\1/p')" "$ARCHIVE_ROW_BODY"
  return 0
}

# True when <text> names <task-id> as a whole id, not as part of a longer one.
text_names_task() {  # <text> <task-id>
  printf '%s' "$1" | FM_NAMED_ID=$2 perl -e \
    'local $/; my $t = <STDIN> // ""; exit($t =~ /(?<![A-Za-z0-9._-])\Q$ENV{FM_NAMED_ID}\E(?![A-Za-z0-9_-]|\.[A-Za-z0-9_-])/ ? 0 : 1)'
}

# An honest release of a hold that was never the captain's. It never writes the
# captain's words and never completes unfinished work; it lifts the hold
# (closing a question-shaped row or retained finished work, as answer does),
# records who decided and why, and marks
# the record as not a captain answer.
command_withdraw() {
  local id=${1:-} evidence_file='' ruling='' show state hold_kind body owner occurrence hold_set replay=0 ruling_at
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --evidence-file) shift; evidence_file=${1:-} ;;
      --ruling) shift; ruling=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  [ -n "$ruling" ] \
    || fail "a withdrawal needs a recorded basis: --ruling <task-id>, a closed captain call that makes this one moot; nothing else releases a captain call without the captain's words"
  validate_slug ruling-id "$ruling"
  [ -n "$evidence_file" ] || fail "--evidence-file is required; a withdrawal records who decided and why, never an assertion"
  load_decision "$evidence_file"
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show "$id" || fail "task $id is absent from this home's configured backlog (data directory $DATA)"
  show=$TASK_SHOW_OUTPUT
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  owner=$(effective_decision_owner "$(decode_shown_value "$body")")
  hold_set=$(body_hold_set_timestamp "$(decode_shown_value "$body")")
  if [ "$(recorded_resolution_mode "$body" || true)" = withdrawn ]; then
    if [ -z "$hold_kind" ] || [ "$state" = "done" ]; then
      if [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ]; then
        occurrence=$(hold_lifecycle_occurrence "$id" "$body" "$(recorded_resolved_hold_set "$body")") || exit 1
        remove_interrupted_answer_stamp "$id"
        reconcile_request_retire "$id"
        publish_parent_hold "$id" "$occurrence" resolved \
          "withdrawn, not a captain answer: $(decode_shown_value "$body" | sed -n 's/^Withdrawn by: //p' | head -1)"
        printf 'withdrawn: %s\n' "$id"
        return 0
      fi
    elif [ -n "$hold_set" ] && [ "$(recorded_resolved_hold_set "$body")" = "$hold_set" ]; then
      replay=1
    fi
  fi
  [ "$state" != "done" ] || fail "task $id is already closed; a withdrawal releases an open hold"
  if [ "$hold_kind" != captain ]; then
    fail "task $id is not held for the captain; nothing to withdraw"
  fi
  [ "$ruling" != "$id" ] || fail "a hold cannot be moot by its own record"
  ruling_is_recorded_captain_answer "$ruling" \
    || fail "$ruling is not a recorded captain ruling in this home (a closed captain call carrying the captain's words); refusing to withdraw $id"
  text_names_task "$RULING_RECORDS" "$id" \
    || fail "ruling $ruling does not name $id in its title, its hold reason, or its recorded captain answer, so nothing shows the captain ruled on this hold; origin and owner lines, and a name written only at withdraw time, never count; refusing to withdraw $id"
  [ -n "$hold_set" ] \
    || fail "task $id carries no hold-set stamp, so no ruling can be shown to postdate this hold; refusing to withdraw $id"
  occurrence=$(hold_lifecycle_occurrence "$id" "$body" "$hold_set") || exit 1
  case "$hold_set" in
    *T*) ruling_at=$RULING_RESOLVED_AT ;;
    *) ruling_at=${RULING_RESOLVED_AT%%T*} ;;
  esac
  [ -n "$RULING_RESOLVED_AT" ] && [[ "$ruling_at" > "$hold_set" ]] \
    || fail "ruling $ruling was recorded at ${RULING_RESOLVED_AT:-an unrecorded time}, not after this hold was set at $hold_set; a ruling made before this hold, including one an earlier withdrawal cited, does not make it moot; refusing to withdraw $id"
  WITHDRAW_BASIS="moot under the recorded captain ruling $ruling"
  WITHDRAW_OWNER=$owner
  WITHDRAW_RUN_ROLE=$(fm_answered_by_home_role "$FM_HOME" "$STATE")
  if [ "$replay" = 1 ]; then
    WITHDRAW_BASIS=$(decode_shown_value "$body" | sed -n 's/^Withdrawn by: //p' | head -1)
  else
    write_resolution_record "$id" withdrawn "$body"
  fi
  if closes_on_decision "$id" "$state" "$(show_field_value "$show" kind)" "$body"; then
    apply_pending_retained_artifact "$id" || fail "could not apply the retained artifact for withdrawn task $id"
    tasks_axi "done" "$id" "${RETAINED_CLOSE_ARGS[@]+"${RETAINED_CLOSE_ARGS[@]}"}" >/dev/null \
      || fail "could not close withdrawn task $id"
    fm_backlog_unblock_dependents "$DATA" "$id" >&2
    ledger_hold_closed "$id" "${RETAINED_ARTIFACT_ARGS[@]+"${RETAINED_ARTIFACT_ARGS[@]}"}"
  else
    tasks_axi unhold "$id" >/dev/null || fail "could not release withdrawn task $id"
  fi
  remove_interrupted_answer_stamp "$id"
  reconcile_request_retire "$id"
  publish_parent_hold "$id" "$occurrence" resolved "withdrawn, not a captain answer: $WITHDRAW_BASIS"
  printf 'withdrawn: %s\n' "$id"
}

# --- the one keyed-answer intake, and the source bindings that feed it --------

command_bind() {
  local source=${1:-} origin=${2:-} dest tmp
  [ "$#" -ge 1 ] && [ "$#" -le 2 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  if [ -z "$origin" ] || [ "$origin" = --any-origin ]; then
    origin=$BINDING_ANY
  else
    validate_slug legacy-origin "$origin"
  fi
  (umask 077; mkdir -p "$BINDING_DIR") || fail "cannot create $BINDING_DIR"
  [ -d "$BINDING_DIR" ] && [ ! -L "$BINDING_DIR" ] || fail "decision binding dir is unsafe: $BINDING_DIR"
  dest=$(binding_path "$source")
  tmp=$(umask 077; mktemp "$BINDING_DIR/.origin.XXXXXX") || fail "cannot stage the decision binding"
  if ! { printf 'schema=%s\norigin=%s\n' "$BINDING_SCHEMA" "$origin" > "$tmp" \
    && chmod 0600 "$tmp" && mv -f -- "$tmp" "$dest"; }; then
    rm -f -- "$tmp"
    fail "cannot record the decision binding for $source"
  fi
  printf 'bound: %s -> %s\n' "$source" "$origin"
}

command_unbind() {
  local source=${1:-} dest
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  dest=$(binding_path "$source")
  # The Slack delivery paths hold BINDING_DIR shared across their binding check and the post or the selection of a line
  # to print that it allows (never across the write to standard output), so the removal waits for such a delivery to
  # end: none completes after this returns. Other channels are not held.
  # The wait has no time limit and no override: it ends when the delivery ends, which the operating system also
  # settles if that process dies. A slow wait is an alarm, never a cut-off: one line after 60 seconds, then it keeps
  # waiting. Nothing the delivery waits for is held by an unbind (it takes only this folder), so the wait cannot
  # become a cycle. A folder that was never made holds no binding; one that cannot be examined or opened is a refusal.
  perl -e '
    use strict; use warnings; use Fcntl qw(:flock);
    my ($dir, $path) = @ARGV;
    # A request acknowledgement under the shared hold makes at most three Slack calls, each bound by the 10 s timeout of bin/fm_slack.py, so 30 s at worst.
    # A mirror card post holds it longer: the probe child, owner_channel (it can call conversations.open), the lookup in post, chat.postMessage, and one
    # reactions.add call per option, each Slack call bound by the same 10 s timeout, so a slow Slack can pass 60 s. The alarm is only a message: the wait never ends because of it.
    my $alarm_after = 60;
    if (!stat($dir)) {
      exit 0 if $!{ENOENT};
      die "fm-captain-hold: cannot examine the decision binding folder: $dir: $!\n";
    }
    open(my $held, "<", $dir) or die "fm-captain-hold: cannot open the decision binding folder: $dir: $!\n";
    my $tries = 0;
    until (flock($held, LOCK_EX | LOCK_NB)) {
      $tries++;
      print STDERR "fm-captain-hold: unbind is slow: a delivery that began earlier is still running and holds the binding after ${alarm_after}s; it keeps waiting, and the binding is unchanged until that delivery ends\n" if $tries == $alarm_after * 10;
      select(undef, undef, undef, 0.1);
    }
    unlink($path) or $!{ENOENT} or die "fm-captain-hold: cannot remove the decision binding: $path: $!\n";
  ' "$BINDING_DIR" "$dest" || fail "cannot unbind $source"
  printf 'unbound: %s\n' "$source"
}

# The durable captain decision one keyed answer records. Pure function of its
# inputs, so the same answer delivered twice is idempotent rather than a
# conflicting decision.
keyed_decision_text() {  # <source> <task-id> <answer> <label>
  printf 'Captain answered this call through %s.\n' "$1"
  printf 'Task: %s\n' "$2"
  printf 'Answer: %s\n' "$3"
  [ -z "$4" ] || printf 'Answer as shown to the captain: %s\n' "$4"
}

legacy_keyed_decision_text() {  # <source> <key> <answer> <label>
  printf 'Captain answered this decision through %s.\n' "$1"
  printf 'Decision key: %s\n' "$2"
  printf 'Answer: %s\n' "$3"
  [ -z "$4" ] || printf 'Answer as shown to the captain: %s\n' "$4"
}

sanitize_field() {  # <text>
  printf '%s' "$1" | tr '\n\r\t' '   ' | LC_ALL=C tr -d '\000-\037\177' | cut -c1-512
}

sanitize_reconcile_provenance() {
  printf '%s' "$1" | tr '\n\r\t' '   ' | LC_ALL=C tr -d '\000-\037\177' | cut -c1-1024
}

command_answers() {
  local origin='' source='' row rest key answer label mode id show state hold_kind body digest legacy_digest legacy_key
  local recorded_digest recorded_mode occurrence tmp err closed=0 skipped=0 reason release_flag tab=$'\t'
  local resolve_rc
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --source) shift; source=${1:-} ;;
      --any-origin) origin=$BINDING_ANY ;;
      --*) usage >&2; exit 2 ;;
      *)
        [ -z "$origin" ] || { usage >&2; exit 2; }
        origin=$1
        ;;
    esac
    shift
  done
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    validate_slug legacy-origin "$origin"
  fi
  [ -n "$source" ] || fail "--source provenance is required so the durable decision records where the answer came from"
  source=$(sanitize_field "$source")
  require_tasks_axi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-keyed-decision.XXXXXX") || fail "cannot stage the captain decision"
  err=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-keyed-decision-err.XXXXXX") \
    || { rm -f -- "$tmp"; fail "cannot stage the captain decision diagnostics"; }
  while IFS= read -r row; do
    key=${row%%"$tab"*}
    rest=''
    case "$row" in *"$tab"*) rest=${row#*"$tab"} ;; esac
    answer=${rest%%"$tab"*}
    case "$rest" in *"$tab"*) rest=${rest#*"$tab"} ;; *) rest='' ;; esac
    label=${rest%%"$tab"*}
    case "$rest" in *"$tab"*) mode=${rest#*"$tab"} ;; *) mode='' ;; esac
    [ -n "${key:-}" ] || continue
    case "$key" in *[!A-Za-z0-9._-]*) continue ;; esac
    [ "${#key}" -le 128 ] || continue
    answer=$(sanitize_field "${answer:-}")
    [ -n "$answer" ] || continue
    label=$(sanitize_field "${label:-}")
    if [ "$answer" = "$RECONCILE_VALUE" ]; then
      printf 'refused: %s (reconcile requests require a bound captured source)\n' "$key"
      skipped=$((skipped + 1))
      continue
    fi
    release_flag=--auto-release
    case "${mode:-}" in
      ''|done) : ;;
      release) release_flag=--release ;;
      *)
        printf 'skipped: %s (unknown close mode %s)\n' "$key" "$(sanitize_field "$mode")"
        skipped=$((skipped + 1))
        continue
        ;;
    esac
    if [ "$release_flag" = --release ] && ! release_attended; then
      printf 'refused: %s (%s)\n' "$key" "$RELEASE_AWAY_REASON"
      skipped=$((skipped + 1))
      continue
    fi
    resolve_rc=0
    id=$(resolve_entry "$origin" "$key" 2>"$err") || resolve_rc=$?
    id=${id%% *}
    if [ "$resolve_rc" = 2 ]; then
      reason=$(tr -d '\n' < "$err")
      printf 'skipped: %s (migrated-hold scan refused%s)\n' "$key" "${reason:+: $reason}"
      skipped=$((skipped + 1))
      continue
    fi
    if [ "$resolve_rc" -ne 0 ]; then
      [ "$resolve_rc" -ne 124 ] \
        || fail "the backlog backend exceeded its read bound resolving $key"
      printf 'skipped: %s (no captain-held task with that id)\n' "$key"
      skipped=$((skipped + 1))
      continue
    fi
    keyed_decision_text "$source" "$id" "$answer" "$label" > "$tmp" \
      || fail "cannot stage the captain decision for $id"
    digest=$(sha256_text "$(cat "$tmp")")
    legacy_digest=''
    if [ "$id" != "$key" ]; then
      legacy_key=$key
    elif { [ -z "$origin" ] || [ "$origin" = "$BINDING_ANY" ]; } \
      && [ "${id#*-decision-}" != "$id" ]; then
      legacy_key=${id#*-decision-}
    else
      legacy_key=''
    fi
    if [ -n "$legacy_key" ]; then
      legacy_digest=$(sha256_text "$(legacy_keyed_decision_text "$source" "$legacy_key" "$answer" "$label")")
    fi
    task_show "$id" || { printf 'skipped: %s (absent)\n' "$id"; skipped=$((skipped + 1)); continue; }
    show=$TASK_SHOW_OUTPUT
    state=$(show_field "$show" state)
    hold_kind=$(show_field_value "$show" hold_kind)
    body=$(show_field "$show" body)
    recorded_digest=$(recorded_decision_digest "$body" || true)
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    if body_has_resolution_record "$body" \
      && { [ "$recorded_digest" = "$digest" ] \
        || { case "$body" in *"Resolution recorded by fm-decision-hold."*) true ;; *) false ;; esac \
          && [ -n "$legacy_digest" ] && [ "$recorded_digest" = "$legacy_digest" ]; }; }; then
      if { [ "$release_flag" = --auto-release ] && [ "$state" = "done" ] \
          && { closed_answer_replay_mode_compatible "$recorded_mode" "$body" \
            || [ "$recorded_mode" = released ]; }; } \
        || { [ "$state" != "done" ] && [ "$hold_kind" != captain ] \
          && [ "$recorded_mode" = released ]; }; then
        acquire_task_control_lock "$id"
        if ! task_show "$id"; then
          release_task_control_lock || fail "cannot release task control for $id"
          printf 'skipped: %s (absent)\n' "$id"
          skipped=$((skipped + 1))
          continue
        fi
        show=$TASK_SHOW_OUTPUT
        state=$(show_field "$show" state)
        hold_kind=$(show_field_value "$show" hold_kind)
        if [ "$(show_field "$show" body)" != "$body" ] \
          || ! { { [ "$release_flag" = --auto-release ] && [ "$state" = "done" ] \
              && { closed_answer_replay_mode_compatible "$recorded_mode" "$body" \
                || [ "$recorded_mode" = released ]; }; } \
            || { [ "$state" != "done" ] && [ "$hold_kind" != captain ] \
              && [ "$recorded_mode" = released ]; }; }; then
          release_task_control_lock || fail "cannot release task control for $id"
          printf 'skipped: %s (task changed before answer replay)\n' "$id"
          skipped=$((skipped + 1))
          continue
        fi
        occurrence=$(resolution_record_count "$body")
        append_recorded_delay "$id" "$body"
        case "$recorded_mode" in
          repaired) publish_parent_resolution_then_retire "$id" "$occurrence" "answered (repaired)" ;;
          released) publish_parent_resolution_then_retire "$id" "$occurrence" released ;;
          *) publish_parent_resolution_then_retire "$id" "$occurrence" answered ;;
        esac
        release_task_control_lock || fail "cannot release task control for $id"
        printf 'closed: %s\n' "$id"
        closed=$((closed + 1))
        continue
      fi
    fi
    if [ "$state" = "done" ]; then
      printf 'skipped: %s (already closed)\n' "$id"
      skipped=$((skipped + 1))
      continue
    fi
    if [ "$hold_kind" != captain ]; then
      printf 'skipped: %s (not held for the captain)\n' "$id"
      skipped=$((skipped + 1))
      continue
    fi
    if "$0" answer "$id" --decision-file "$tmp" "$release_flag" </dev/null >/dev/null 2>"$err"; then
      # A parent-channel delivery problem is reported on stderr by the answer
      # path even when the close succeeded; keep it visible.
      [ ! -s "$err" ] || cat "$err" >&2
      printf 'closed: %s\n' "$id"
      closed=$((closed + 1))
    else
      reason=$(tr -d '\n' < "$err" | sed 's/^fm-captain-hold: //')
      printf 'skipped: %s (%s)\n' "$id" "$reason"
      skipped=$((skipped + 1))
    fi
  done
  rm -f -- "$tmp" "$err"
  printf 'answers: closed=%s skipped=%s\n' "$closed" "$skipped"
  [ "$skipped" -eq 0 ]
}

# --- reconcile: verify latest state, then close with evidence or annotate ----
#
# The semantics are owned by docs/captain-hold-lifecycle.md; this section owns
# the durable record and the two terminal operations that retire it. Nothing
# here closes a captain call on the strength of a reconcile alone: `close`
# demands the evidence that made the call moot, and `note` leaves it open.

RECONCILE_DIR="$STATE/reconcile-requests"
RECONCILE_SCHEMA=fm-reconcile-request.v1
RECONCILE_VALUE=reconcile

reconcile_request_path() { printf '%s/%s.request\n' "$RECONCILE_DIR" "$1"; }

# Idempotent per task: a repeated reconcile keeps the one request and its
# original timestamp, so a re-delivered board answer never resets the clock on
# an obligation that is already open.
reconcile_request_record() {  # <task-id> <provenance>
  local id=$1 source=$2 path tmp
  path=$(reconcile_request_path "$id")
  [ ! -e "$path" ] || return 0
  (umask 077; mkdir -p "$RECONCILE_DIR") || return 1
  [ -d "$RECONCILE_DIR" ] && [ ! -L "$RECONCILE_DIR" ] || return 1
  tmp=$(umask 077; mktemp "$RECONCILE_DIR/.request.XXXXXX") || return 1
  if {
    printf 'schema=%s\n' "$RECONCILE_SCHEMA"
    printf 'task=%s\n' "$id"
    printf 'requested=%s\n' "${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
    printf 'source=%s\n' "$(sanitize_reconcile_provenance "$source")"
  } > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$path"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

reconcile_request_read() {  # <task-id>; sets RECONCILE_REQUESTED/RECONCILE_SOURCE
  local id=$1 path schema task
  path=$(reconcile_request_path "$id")
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  schema=$(sed -n 's/^schema=//p' "$path" | head -1)
  [ "$schema" = "$RECONCILE_SCHEMA" ] || fail "reconcile request has an incompatible schema: $path"
  task=$(sed -n 's/^task=//p' "$path" | head -1)
  [ "$task" = "$id" ] || fail "reconcile request names a different task: $path"
  RECONCILE_REQUESTED=$(sed -n 's/^requested=//p' "$path" | head -1)
  RECONCILE_SOURCE=$(sed -n 's/^source=//p' "$path" | head -1)
}

reconcile_request_retire() {  # <task-id>
  rm -f -- "$(reconcile_request_path "$1")" \
    || fail "could not retire the pending reconcile request for $1"
}

publish_parent_resolution_then_retire() {  # <task-id> <occurrence> <note>
  local id=$1 occurrence=$2 note=$3 request
  request=$(reconcile_request_path "$id")
  publish_parent_hold "$id" "$occurrence" resolved "$note"
  if [ -e "$request" ] && [ "$PARENT_HOLD_PUBLISHED" != 1 ]; then
    fail "could not publish the answered captain-held task $id to its parent"
  fi
  reconcile_request_retire "$id"
}

command_reconcile_requests() {
  local source_id='' source='' origin row id note provenance show show_status=0 created=0 skipped=0 tab=$'\t'
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --source-id) shift; source_id=${1:-} ;;
      --source) shift; source=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_source_id "$source_id"
  [ -n "$source" ] || fail "--source provenance is required"
  origin=$(read_binding "$source_id") || fail "cannot verify the binding for source $source_id"
  [ -n "$origin" ] || fail "source $source_id is not bound; no reconcile requests were created"
  require_tasks_axi
  while IFS= read -r row; do
    id=${row%%"$tab"*}
    note=''
    case "$row" in *"$tab"*) note=${row#*"$tab"} ;; esac
    [ -n "$id" ] || continue
    case "$id" in
      *[!A-Za-z0-9._-]*) printf 'refused: %s (invalid task id)\n' "$id"; skipped=$((skipped + 1)); continue ;;
    esac
    [ "${#id}" -le 128 ] \
      || { printf 'refused: %s (task id is too long)\n' "$id"; skipped=$((skipped + 1)); continue; }
    acquire_task_control_lock "$id"
    show_status=0
    show=''
    task_show "$id" || show_status=$?
    [ "$show_status" -ne 0 ] || show=$TASK_SHOW_OUTPUT
    if [ "$show_status" -eq 124 ]; then
      fail "the backlog backend exceeded its read bound reading $id"
    fi
    if [ -z "$show" ]; then
      printf 'refused: %s (absent)\n' "$id"
      skipped=$((skipped + 1))
    elif [ "$(show_field "$show" state)" = "done" ]; then
      printf 'refused: %s (already closed)\n' "$id"
      skipped=$((skipped + 1))
    elif [ "$(show_field_value "$show" hold_kind)" != captain ]; then
      printf 'refused: %s (not held for the captain)\n' "$id"
      skipped=$((skipped + 1))
    else
      provenance=$source
      [ -z "$note" ] || provenance="$source; captain note: $(sanitize_field "$note")"
      if reconcile_request_record "$id" "$provenance"; then
        printf 'reconcile: %s\n' "$id"
        created=$((created + 1))
      else
        printf 'refused: %s (cannot record the reconcile request)\n' "$id"
        skipped=$((skipped + 1))
      fi
    fi
    release_task_control_lock || fail "cannot release task control for $id"
  done
  printf 'reconcile-requests: created=%s skipped=%s\n' "$created" "$skipped"
  [ "$skipped" -eq 0 ]
}

command_reconcile() {
  local action=${1:-}
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  case "$action" in
    list)    reconcile_list "$@" ;;
    close)   reconcile_close "$@" ;;
    close-key) reconcile_close_key "$@" ;;
    note)    reconcile_note "$@" ;;
    *) usage >&2; exit 2 ;;
  esac
}

reconcile_list() {
  local path id count=0
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  [ -d "$RECONCILE_DIR" ] || { printf 'reconcile-requests: 0\n'; return 0; }
  for path in "$RECONCILE_DIR"/*.request; do
    [ -e "$path" ] || continue
    id=${path##*/}; id=${id%.request}
    RECONCILE_REQUESTED=''
    RECONCILE_SOURCE=''
    reconcile_request_read "$id" || continue
    printf '%s\trequested=%s\tsource=%s\n' "$id" "$RECONCILE_REQUESTED" "$RECONCILE_SOURCE"
    count=$((count + 1))
  done
  printf 'reconcile-requests: %s\n' "$count"
}

# The moot outcome. The evidence is what closes the call, and the `reconciled`
# resolution mode is what keeps the record from claiming the captain answered.
# The one exact-replay rule for an evidence close of a task. A record replays
# only when it carries this close's evidence digest (the verified outcome is in
# the digest), was written by reconciliation, and names the hold in front of the
# command; no stamp on both sides matches. Returns 0 on an exact replay, 1 when
# no record carries this digest, and 2 with the named reason in REPLAY_REFUSAL.
REPLAY_REFUSAL=
reconcile_replay_check() {  # <task-id> <shown-body> <hold-set> <task-state>
  local id=$1 body=$2 cur=$3 state=$4 mode
  REPLAY_REFUSAL=
  body_has_resolution_record "$body" || return 1
  [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] || return 1
  mode=$(recorded_resolution_mode "$body" || true)
  if [ "$mode" != reconciled ]; then
    if [ "$state" = "done" ]; then
      REPLAY_REFUSAL="task $id was not closed by reconciliation"
    else
      REPLAY_REFUSAL="task $id records this resolution with mode ${mode:-unknown}; it is not a reconciliation retry"
    fi
    return 2
  fi
  [ "$cur" = "$(recorded_resolved_hold_set "$body")" ] \
    || { [ "$state" = "done" ] && [ -z "$cur" ]; } \
    || { REPLAY_REFUSAL="task $id has a newer or unidentifiable hold; old evidence cannot resolve it"; return 2; }
  return 0
}

reconcile_close() {
  local id=${1:-} evidence_file='' verified_outcome='' show state hold_kind body occurrence replay
  local has_request=0 request cur
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --evidence-file) shift; evidence_file=${1:-} ;;
      --verified-outcome) shift; verified_outcome=${1:-}; [ -n "$verified_outcome" ] || fail "--verified-outcome requires answered or moot" ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  if [ -n "$verified_outcome" ]; then
    fm_lease_forbid_branch "decision answer (captain-hold reconcile close)" --away-relocated
  fi
  validate_slug task-id "$id"
  load_reconciliation_evidence "$evidence_file" "$verified_outcome"
  acquire_task_control_lock "$id"
  request=$(reconcile_request_path "$id")
  if reconcile_request_read "$id"; then
    has_request=1
  elif [ -e "$request" ] || [ -L "$request" ]; then
    fail "cannot read the pending reconcile request for $id"
  fi
  require_tasks_axi
  task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  [ "$has_request" = 1 ] || [ -n "$verified_outcome" ] \
    || fail "task $id has no pending board-created reconcile request; verify the recorded answers or moot premise and supply --verified-outcome answered|moot"
  cur=$(body_hold_set_timestamp "$(decode_shown_value "$body")")
  if [ "$state" = "done" ]; then
    # An exact retry finishes an interrupted close and stays idempotent; a
    # different evidence text on an already closed call is refused.
    body_has_resolution_record "$body" \
      || fail "task $id is already closed with no resolution record; use answer to record what closed it"
    replay=0
    reconcile_replay_check "$id" "$body" "$cur" "$state" || replay=$?
    [ "$replay" -ne 2 ] || fail "$REPLAY_REFUSAL"
    [ "$replay" -eq 0 ] \
      || fail "task $id records a different resolution; it cannot be reconciled again"
    occurrence=$(hold_lifecycle_occurrence "$id" "$body" "$(recorded_resolved_hold_set "$body")") || exit 1
    remove_interrupted_answer_stamp "$id"
    publish_parent_hold "$id" "$occurrence" resolved reconciled
    [ "$PARENT_HOLD_PUBLISHED" = 1 ] \
      || fail "could not publish the reconciled captain-held task $id to its parent"
    reconcile_request_retire "$id"
    printf 'reconciled: %s\n' "$id"
    return 0
  fi
  [ "$hold_kind" = captain ] \
    || fail "task $id is not held for the captain; there is no captain call to reconcile"
  if [ -n "$verified_outcome" ] && live_work_item "$id" "$state"; then
    fail "task $id still owns unfinished work; use answer --release with the captain's words rather than completing it"
  fi
  occurrence=$(hold_lifecycle_occurrence "$id" "$body" "$cur") || exit 1
  replay=0
  reconcile_replay_check "$id" "$body" "$cur" "$state" || replay=$?
  [ "$replay" -ne 2 ] || fail "$REPLAY_REFUSAL"
  if [ "$replay" -eq 1 ]; then
    if body_has_resolution_record "$body" && [ "$cur" = "$(recorded_resolved_hold_set "$body")" ]; then
      fail "task $id records a different resolution for this hold; an interrupted close retries only with the same evidence and verified outcome"
    fi
    write_resolution_record "$id" reconciled "$body"
  fi
  close_answered "$id" 0 reconciled || fail "could not close reconciled captain-held task $id"
  remove_interrupted_answer_stamp "$id"
  task_show_or_fail "$id" "task $id disappeared after closing"
  body_has_resolution_record "$(show_field "$show" body)" \
    || fail "captain-held task $id did not retain its durable resolution record"
  publish_parent_hold "$id" "$occurrence" resolved reconciled
  [ "$PARENT_HOLD_PUBLISHED" = 1 ] \
    || fail "could not publish the reconciled captain-held task $id to its parent"
  reconcile_request_retire "$id"
  printf 'reconciled: %s\n' "$id"
}

# The status-stream line number of the line that opened <key>'s current call,
# found with the fold's own readers; empty when the key is not open. Status
# logs are append-only, so the number names one opening for the life of the log.
# The log is read whole and exactly (bin/fm-status-cap-lib.sh read limit), never a
# clipped copy, so the number is the same whatever the log's size; a log past the
# read limit is refused on stderr and the result is empty, which every caller fails on.
key_opening_line() {  # <status-file> <key>
  local f=$1 key=$2 line verb open='' kind resolve held n=0 row tab=$'\t'
  _fm_status_kind "$f" '' kind
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  # grep -n keeps each line's number and only the lines that hold a decision verb, so the
  # fold walks those alone.
  while IFS= read -r line || [ -n "$line" ]; do
    n=${line%%:*}
    line=${line#*:}
    status_line_verb "$line" verb
    case "$verb" in
      needs-decision|blocked|spec-conflict|done|failed|"$resolve"|"$held")
        _fm_decision_fold_line_into "$open" "$line" "$resolve" "$held" "$kind" open "$n"
        ;;
    esac
  done < <(fm_status_cat "$f" | LC_ALL=C grep -naF -e needs-decision -e blocked -e spec-conflict -e 'done' -e failed -e "$resolve" -e "$held")
  while IFS= read -r row; do
    case "$row" in
      "$key$tab"*) row=${row#*"$tab"}; printf '%s' "${row#*"$tab"}"; return 0 ;;
    esac
  done <<OPEN_SET
$open
OPEN_SET
}

# Persist full evidence outside the capped status event. The digest includes
# the attested outcome, so a retry cannot silently change either claim. The
# evidence is staged beside the line number of the opening it was verified
# against (<key>-<digest>.opening), written first, so a staged record that was
# never appended can only resume on that same opening. An empty opening replays
# a close whose event is already recorded, which needs no binding.
record_key_evidence() {  # <owner-id> <key> <opening-line-or-empty>; sets KEY_EVIDENCE_PATH
  local base="$STATE/reconcile-evidence" dir tmp binding
  dir="$base/$1"
  KEY_EVIDENCE_PATH="$dir/$2-$DECISION_DIGEST.txt"
  binding="$dir/$2-$DECISION_DIGEST.opening"
  [ ! -L "$base" ] && [ ! -L "$dir" ] \
    || fail "reconciliation evidence directory must not be a symlink"
  (umask 077; mkdir -p "$dir") || fail "cannot create the reconciliation evidence directory"
  [ -d "$base" ] && [ -d "$dir" ] || fail "invalid reconciliation evidence directory"
  if [ -e "$KEY_EVIDENCE_PATH" ] || [ -L "$KEY_EVIDENCE_PATH" ]; then
    [ -f "$KEY_EVIDENCE_PATH" ] && [ ! -L "$KEY_EVIDENCE_PATH" ] \
      && [ "$(cat "$KEY_EVIDENCE_PATH")" = "$DECISION_TEXT" ] \
      || fail "recorded reconciliation evidence is unreadable or changed: $KEY_EVIDENCE_PATH"
    [ -z "$3" ] || { [ -f "$binding" ] && [ ! -L "$binding" ] && [ "$(cat "$binding")" = "$3" ]; } \
      || fail "staged evidence for key $2 was recorded against an earlier or unidentifiable opening of the key; it cannot close this call"
    return 0
  fi
  if [ -n "$3" ]; then
    tmp=$(umask 077; mktemp "$dir/.opening.XXXXXX") || fail "cannot stage the evidence opening"
    if ! printf '%s\n' "$3" > "$tmp" || ! mv -- "$tmp" "$binding"; then
      rm -f -- "$tmp"
      fail "cannot record the evidence opening"
    fi
  fi
  tmp=$(umask 077; mktemp "$dir/.evidence.XXXXXX") || fail "cannot stage reconciliation evidence"
  if ! printf '%s\n' "$DECISION_TEXT" > "$tmp" || ! mv -- "$tmp" "$KEY_EVIDENCE_PATH"; then
    rm -f -- "$tmp"
    fail "cannot record reconciliation evidence"
  fi
}

# This home's status-owned operational keys have no backlog row to close.
# Captain-held and library-owned calls must keep using their existing owner.
reconcile_close_key() {
  local owner=${1:-} key='' evidence_file='' outcome='' file open line note limit probe id probe_rc append_rc=0
  local ids migrated migrated_rc=0 opening
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --key) shift; key=${1:-} ;;
      --evidence-file) shift; evidence_file=${1:-} ;;
      --verified-outcome) shift; outcome=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  fm_lease_forbid_branch "decision answer (captain-hold reconcile close)" --away-relocated
  validate_slug owner-id "$owner"
  validate_slug key "$key"
  case "$owner" in .|..) fail "owner-id must name a local status stream" ;; esac
  [ "${#owner}" -le 128 ] && [ "${#key}" -le 128 ] || fail "owner-id and key must be at most 128 characters"
  [ -n "$outcome" ] || fail "--verified-outcome answered|moot is required; an unanswered call cannot close"
  load_reconciliation_evidence "$evidence_file" "$outcome"
  case "$key" in captain-hold-*) fail "key $key belongs to a captain-held task; reconcile that task in its owning home" ;; esac
  note="reconciled: outcome=$outcome evidence-sha256=$DECISION_DIGEST"
  _fm_decision_key_transition_allowed "$key" "$note" \
    || fail "key $key is reserved for its owning library"
  line="resolved [key=$key]: $note"
  limit=$((FM_LINE_CAP_DEFAULT - $(status_stamp_width)))
  fm_cap_line_var "$line" "$limit"
  probe=$FM_LINE_CAP_LINE
  [ "$probe" = "$line" ] || fail "key $key exceeds the status-line cap; nothing was closed"
  acquire_task_control_lock "$owner"
  file="$STATE/$owner.status"
  [ -f "$file" ] && [ -r "$file" ] && [ ! -L "$file" ] \
    || fail "owner $owner has no readable local regular status file"
  require_tasks_axi
  ids="$key $(legacy_hold_id "$owner" "$key")"
  migrated=$(resolve_migrated_entry "$owner" "$key") || migrated_rc=$?
  case "$migrated_rc" in
    0) ids="$ids ${migrated%% *}" ;;
    1) : ;;
    *) fail "cannot establish whether key $key belongs to a migrated captain-held task; nothing was closed" ;;
  esac
  for id in $ids; do
    probe_rc=0
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      "$0" open "$id" --distinguish-absent || probe_rc=$?
    case "$probe_rc" in
      0) fail "key $key belongs to captain-held task $id; reconcile that task instead" ;;
      1|3) : ;;
      *) fail "cannot establish whether key $key belongs to captain-held task $id; nothing was closed" ;;
    esac
  done
  open=$(status_open_decisions "$file") \
    || fail "cannot read $owner's status log, which is past the status read limits, so its open decisions are unknown; nothing was closed"
  if status_event_recorded "$file" "$line"; then
    ! _fm_open_set_has "$open" "$key" \
      || fail "key $key was reopened; old evidence cannot resolve a new call"
    record_key_evidence "$owner" "$key" ''
    printf 'reconciled-key: %s %s (already closed)\nevidence: %s\n' "$owner" "$key" "$KEY_EVIDENCE_PATH"
    return 0
  fi
  _fm_open_set_has "$open" "$key" \
    || fail "key $key is not open in $owner; no matching evidence-backed close to replay"
  opening=$(key_opening_line "$file" "$key")
  [ -n "$opening" ] || fail "cannot establish the opening of key $key in $owner; nothing was closed"
  record_key_evidence "$owner" "$key" "$opening"
  fm_wake_status_append_self_announced "$STATE" "$file" "$line" || append_rc=$?
  [ "$append_rc" -ne 2 ] || fail "could not append the reconciliation for $owner key $key; retry with the same evidence"
  open=$(status_open_decisions "$file") \
    || fail "the close of key $key was appended, but $owner's status log is past the status read limits, so whether it closed cannot be verified"
  ! _fm_open_set_has "$open" "$key" \
    || fail "key $key remains open in $owner; it may have reopened concurrently"
  printf 'reconciled-key: %s %s\nevidence: %s\n' "$owner" "$key" "$KEY_EVIDENCE_PATH"
}

# The still-active outcome. The hold survives, so the call stays the captain's
# and stays on Captain's Call, now carrying what the re-check found.
reconcile_note() {
  local id=${1:-} note_file='' note show body stamp tmp note_digest marker
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --note-file) shift; note_file=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  [ -n "$note_file" ] || fail "--note-file is required; leaving a call open records what the re-check found"
  [ -f "$note_file" ] || fail "note file does not exist: $note_file"
  note=$(cat "$note_file")
  [ -n "$note" ] || fail "note file must not be empty"
  [ "$(printf '%s' "$note" | LC_ALL=C wc -c | tr -d ' ')" -le 8192 ] \
    || fail "note file exceeds 8192 bytes"
  acquire_task_control_lock "$id"
  reconcile_request_read "$id" \
    || fail "task $id has no pending board-created reconcile request"
  require_tasks_axi
  command_open "$id" \
    || fail "task $id is not an open captain call; a note cannot keep a closed call open"
  task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  body=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the existing body for $id"
  note_digest=$(sha256_text "$note")
  marker="Reconcile request: $RECONCILE_REQUESTED | $RECONCILE_SOURCE | note digest: $note_digest"
  case "$body" in
    *"$marker"*)
      reconcile_request_retire "$id" \
        || fail "could not retire the applied reconcile request for $id"
      command_open "$id" || fail "recording the reconcile note released captain-held task $id"
      printf 'still-open: %s\n' "$id"
      return 0
      ;;
  esac
  stamp=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-note.XXXXXX") \
    || fail "cannot stage the reconcile note"
  if ! printf '%s\n\nCaptain hold reconciled: %s\n%s\n%s\n' "$body" "$stamp" "$marker" "$note" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the reconcile note for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the reconcile note on $id"
  fi
  rm -f -- "$tmp"
  reconcile_request_retire "$id" \
    || fail "could not retire the applied reconcile request for $id"
  command_open "$id" || fail "recording the reconcile note released captain-held task $id"
  printf 'still-open: %s\n' "$id"
}

command_complete() {
  local origin=${1:-} meta previous='' supplied='' keys='' entry key line status_file open has_meta=0 transfer_rc transfers=() resolved
  local resolved_how attested_by_prefix='' attested_by_archive='' attested_by_archive_resolved='' origin_state unrecorded_origin=''
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  shift
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] && has_meta=1
  if [ "$has_meta" = 1 ]; then
    CAPTAIN_META_LOCK=$(fm_meta_lock_path "$meta") || fail "could not resolve task metadata lock"
    fm_lock_acquire_wait "$CAPTAIN_META_LOCK" || fail "could not acquire task metadata lock"
    CAPTAIN_META_LOCK_HELD=1
    [ -f "$meta" ] || fail "task metadata disappeared while recording completion"
  fi
  require_tasks_axi
  origin_exists_here "$origin" || fail "origin $origin is not owned by the active home $FM_HOME"
  if [ "$#" -eq 1 ] && [ "$1" = --none ]; then
    supplied=''
  else
    while [ "$#" -gt 0 ]; do
      [ "$1" != --none ] || fail "--none cannot be combined with task ids"
      validate_slug task-id "$1"
      supplied="${supplied}${supplied:+ }$1"
      shift
    done
  fi
  if [ "$has_meta" = 1 ]; then
    previous=$(meta_value "$meta" decision_keys)
  fi
  keys=$(sorted_key_union "$previous" "$supplied")
  if [ -n "$keys" ]; then
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      resolved=$(verify_entry_durable "$origin" "$entry") || exit $?
      origin_state=${resolved##* }
      resolved=${resolved% *}
      resolved_how=${resolved##* }
      resolved=${resolved%% *}
      if [ "$origin_state" = unrecorded ]; then
        unrecorded_origin="${unrecorded_origin}${unrecorded_origin:+ }$resolved"
      fi
      if [ "$resolved_how" = migrated-prefix ]; then
        attested_by_prefix="${attested_by_prefix}${attested_by_prefix:+ }$entry=$resolved"
      fi
      if [ "$resolved_how" = archive ]; then
        attested_by_archive="${attested_by_archive}${attested_by_archive:+ }$resolved"
      fi
      if [ "$resolved_how" = archive-resolved ]; then
        attested_by_archive_resolved="${attested_by_archive_resolved}${attested_by_archive_resolved:+ }$resolved"
      fi
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi

  status_file="$STATE/$origin.status"
  open=$(status_open_decisions "$status_file") \
    || fail "cannot read origin $origin's status stream, which is past the status read limits, so its open captain decisions are unknown"
  if [ -n "$open" ] && [ -z "$supplied" ]; then
    fail "origin $origin still has open captain decisions in its status stream; hold a captain task for what remains, or answer them, before attesting --none"
  fi

  if [ "$has_meta" = 1 ]; then
    if [ "$(meta_value "$meta" decisions_reviewed)" != 1 ] || [ "$previous" != "$keys" ]; then
      CAPTAIN_META_TMP=$(umask 077; mktemp "$STATE/.fm-captain-meta.XXXXXX") \
        || fail "cannot attest completion in $meta; have the originating home's supervisor run complete after reviewing the report and any open decisions"
      # Use the existing metadata publication pattern: refreshed fields first,
      # remaining fields in their original order, then a rename under the same
      # metadata lock as PR registration. In particular, never append inventory
      # fields after the PR identity footer or move an unknown trailing field
      # ahead of it: the managed poll must keep enforcing that boundary.
      printf 'decisions_reviewed=1\ndecision_keys=%s\n' "$keys" > "$CAPTAIN_META_TMP" \
        || fail "cannot attest completion in $meta; have the originating home's supervisor run complete after reviewing the report and any open decisions"
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          decisions_reviewed=*|decision_keys=*) ;;
          *) printf '%s\n' "$line" >> "$CAPTAIN_META_TMP" \
            || fail "cannot preserve task metadata while recording the reviewed inventory" ;;
        esac
      done < "$meta" || fail "cannot read task metadata while recording the reviewed inventory"
      if ! chmod 0600 "$CAPTAIN_META_TMP"; then
        fail "cannot attest completion in $meta; have the originating home's supervisor run complete after reviewing the report and any open decisions"
      fi
      if ! mv -f -- "$CAPTAIN_META_TMP" "$meta"; then
        fail "cannot attest completion in $meta; have the originating home's supervisor run complete after reviewing the report and any open decisions"
      fi
      CAPTAIN_META_TMP=
    fi
    fm_lock_release "$CAPTAIN_META_LOCK"
    CAPTAIN_META_LOCK_HELD=0

    # Transfer every still-open status decision to the durable captain-held
    # inventory so the live status fold does not duplicate the same Captain's
    # Call item. The transfer lines are this home's own bookkeeping closes,
    # written by the turn that just reviewed the inventory, so they go through
    # ONE guarded self-announced append (bin/fm-wake-lib.sh) and do not wake
    # this same session; an append failure still fails this command loudly.
    if [ -n "$keys" ]; then
      while IFS=$'\t' read -r key _verb _summary; do
        [ -n "$key" ] || continue
        transfers+=("captain-held [key=$key]: tracked by $keys")
      done <<EOF
$open
EOF
      if [ "${#transfers[@]}" -gt 0 ]; then
        transfer_rc=0
        fm_wake_status_append_self_announced "$STATE" "$status_file" "${transfers[@]}" || transfer_rc=$?
        [ "$transfer_rc" -ne 2 ] || fail "cannot append the captain-held transfer for $origin"
      fi
    fi
  fi
  printf 'complete: %s captain-call inventory reviewed%s%s%s%s%s\n' "$origin" "${keys:+ ($keys)}" \
    "${attested_by_prefix:+ [attested through the configured prefix: $attested_by_prefix]}" \
    "${attested_by_archive:+ [answered and archived: $attested_by_archive]}" \
    "${attested_by_archive_resolved:+ [withdrawn, not a captain answer, and archived: $attested_by_archive_resolved]}" \
    "${unrecorded_origin:+ [no recorded origin on: $unrecorded_origin; not checked against $origin]}"
}

command_verify() {
  local origin=${1:-} meta reviewed keys entry key open resolved
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] || fail "origin metadata is absent: $meta"
  require_tasks_axi
  reviewed=$(meta_value "$meta" decisions_reviewed)
  [ "$reviewed" = 1 ] || fail "origin $origin has no completed captain-call inventory"
  keys=$(meta_value "$meta" decision_keys)
  if [ -n "$keys" ]; then
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      verify_entry_durable "$origin" "$entry" >/dev/null
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi
  open=$(status_open_decisions "$STATE/$origin.status") \
    || fail "cannot read origin $origin's status stream, which is past the status read limits, so its open captain decisions are unknown"
  while IFS=$'\t' read -r key _verb _summary; do
    [ -n "$key" ] || continue
    fail "open captain decision $origin/$key is not transferred to the captain-held inventory; re-run complete"
  done <<EOF
$open
EOF
  printf 'verified: %s captain-call inventory\n' "$origin"
}

# --- record divergence ------------------------------------------------------
#
# A captain call can be written down twice, and until now nothing said when
# those two records disagreed. A `resolved [key=...]` line closes the status-log
# fold outright; the structured captain-held task is closed by a SEPARATE act
# (`answer` above). Closing only on the status side therefore looks complete
# there while the durable record still says the captain owes an answer and
# keeps resurfacing it. The defect was never the separation; it was the silence.
#
# `diverged` is a read-only report of that contradiction and nothing else. It
# closes NOTHING. A captain call closed wrongly disappears without review, which
# is strictly worse than the noise this prints, so reconciling a divergence stays
# a human-owned act - and it runs in either direction: record what the captain
# actually said with `answer`, or re-open the status decision when that
# resolution was not the captain's word.
#
# What it flags, and only this: a task that is still open and still carries the
# captain-hold annotations, whose key was closed on the status side by the
# RESOLVE verb. The other closing verb is not a divergence: a `captain-held`
# close is the VERIFIED transfer to that very task, written by command_complete
# only after verifying it, so the structured row staying open behind it is the
# correct state. Neither is a still-open status decision - the OPEN DECISIONS
# fold already owns that one.
#
# Routed work is deliberately irrelevant. When the decision IS the deliverable
# there is nothing to route, so the test is only whether the status side already
# declared this task's key resolved.
# Nor does the report interpret why that resolution exists. A call can turn out
# not to be a captain arbitration at all - a premise can dissolve, or a question
# of fact can prove its first reading wrong - so the report says only that the
# two records disagree and names both reconciliation directions above.
#
# Cost stays flat on a healthy home: one `tasks-axi list`, one key scan per
# status log, and the precise per-key fold only for a key that already names a
# still-open task. If tasks-axi is unavailable or its listing cannot be parsed,
# the guard cannot read the structured record and prints nothing.
#
# Output: one `<task-id>\t<origin>\t<key>\t<title>` line per divergence, in
# status-log then key order; nothing when the two records agree.

# Every still-open task id in this home's backlog, one per line. Only the first
# two comma-separated listing fields are read - both are slugs that precede any
# quoted title - so a title containing commas or quotes cannot shift them.
open_task_ids() {
  local data
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  fm_backlog_row_list "$data" 2>/dev/null | awk -F, '
    /^  [A-Za-z0-9._-]+,/ {
      id = $1
      sub(/^ +/, "", id)
      if ($2 != "done") print id
    }
  '
}

# Every key token stated anywhere in a status log. A cheap candidate scan: it
# over-includes tokens that are only prose, and status_key_closing_verb below is
# what actually decides what the stream says about a key. The log is read through the
# byte read limit (bin/fm-status-cap-lib.sh), so a log past it yields no tokens.
status_log_key_tokens() {  # <status-file>
  fm_status_cat "$1" 2>/dev/null | grep -o '\[key=[A-Za-z0-9._-]*\]' |
    sed 's/^\[key=//; s/\]$//' | LC_ALL=C sort -u
}

list_has_line() {  # <newline-separated-list> <value>
  case $'\n'"$1"$'\n' in
    *$'\n'"$2"$'\n'*) return 0 ;;
    *) return 1 ;;
  esac
}

command_diverged() {
  local ids resolve f origin tokens id keys key show title
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  # Both records must belong to the SAME home or the comparison is meaningless:
  # tasks-axi reads $FM_HOME's backlog, so a state dir pointed somewhere else
  # would report one home's status logs against another home's tasks. Every
  # production caller pairs the two; a mismatch stays silent rather than
  # inventing a cross-home divergence.
  [ "$STATE" = "$FM_HOME/state" ] || return 0
  # A read-only listing on a per-wake path, so it skips the mutation-oriented
  # compatibility floor and its extra probes: a listing this parser cannot read
  # simply yields no candidates and the report stays silent.
  fm_tasks_axi_resolved_bin >/dev/null 2>&1 || return 0
  ids=$(open_task_ids) || return 0
  [ -n "$ids" ] || return 0
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  for f in "$STATE"/*.status; do
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || continue
    origin=$(basename "$f"); origin=${origin%.status}
    tokens=$(status_log_key_tokens "$f")
    [ -n "$tokens" ] || continue
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      # The keys that could name this task in THIS log: the collapsed identity
      # (the key IS the task id) and, for a pre-collapse row, the legacy derived
      # one this origin would have minted.
      keys=$id
      case "$id" in
        "$origin-decision-"?*) keys="$keys"$'\n'"${id#"$origin-decision-"}" ;;
      esac
      while IFS= read -r key; do
        list_has_line "$tokens" "$key" || continue
        [ "$(status_key_closing_verb "$f" "$key")" = "$resolve" ] || continue
        task_show "$id" || continue
        show=$TASK_SHOW_OUTPUT
        [ "$(show_field "$show" state)" != "done" ] || continue
        [ "$(show_field_value "$show" hold_kind)" = captain ] || continue
        # The title is the only free-text field here, and the report is
        # TAB-separated, so it goes through the same sanitizer every other
        # emitted field uses rather than being trusted to stay one clean line.
        title=$(sanitize_field "$(show_field_value "$show" title)")
        printf '%s\t%s\t%s\t%s\n' "$id" "$origin" "$key" "$title"
        break
      done <<INNER
$keys
INNER
    done <<EOF
$ids
EOF
  done
}

# Still an open captain call? Exit 0 yes, 1 no, 2 cannot tell (see the header).
# A row this home does not carry is 3 when the caller requests the distinction,
# and so is a home with no backlog file at all, because a backlog that does not
# exist holds nothing. Every read failure over a record that DOES exist is a 2,
# printed to stderr, because a mechanical closer must never read "cannot tell"
# as permission to close.
command_open() {  # <task-id> [--identity] [--distinguish-absent]
  local id='' identity=0 distinguish_absent=0 data state root file backend show shown_body
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --identity) identity=1 ;;
      --distinguish-absent) distinguish_absent=1 ;;
      -*) usage >&2; exit 2 ;;
      *)
        [ -z "$id" ] || { usage >&2; exit 2; }
        id=$1
        ;;
    esac
    shift
  done
  case "$id" in
    ''|*[!A-Za-z0-9._-]*)
      printf 'fm-captain-hold: task id must be a non-empty privacy-safe slug: %s\n' "$id" >&2
      exit 2
      ;;
  esac
  data=$(fm_backlog_data_absolute "$DATA") \
    || { printf 'fm-captain-hold: data directory cannot be resolved: %s\n' "$DATA" >&2; exit 2; }
  root=$(fm_backlog_root "$data") \
    || { printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 2; }
  if ! backend=$(fm_tasks_axi_backend_resolve "$root"); then
    exit 2
  fi
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") \
      || { printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 2; }
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then
      # No backlog file at all: this home records no captain calls, so the task
      # is absent from it rather than held. A record that EXISTS but cannot be
      # read is a different state and still leaves by the exit 2 paths below,
      # because that one may hide a live hold.
      [ "$distinguish_absent" = 0 ] || return 3
      return 1
    fi
  fi
  fm_tasks_axi_compatible || { printf 'fm-captain-hold: compatible tasks-axi is required\n' >&2; exit 2; }
  if fm_backlog_row_probe "$data" "$id"; then
    state=${FM_BACKLOG_ROW_STATE%% *}
    if [ "$state" != "done" ] && [ "$FM_BACKLOG_ROW_HOLD_KIND" = captain ]; then
      if [ "$identity" -eq 1 ]; then
        task_show "$id" || {
          printf 'fm-captain-hold: captain call %s is open but its record could not be read\n' "$id" >&2
          exit 2
        }
        show=$TASK_SHOW_OUTPUT
        shown_body=$(show_field "$show" body)
        printf '%s#%s\n' \
          "$(body_hold_set_timestamp "$(decode_shown_value "$shown_body")")" \
          "$(resolution_record_count "$shown_body")"
      fi
      return 0
    fi
    return 1
  fi
  if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
    [ "$distinguish_absent" = 0 ] || return 3
    return 1
  fi
  printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_ROW_ERROR" >&2
  exit 2
}

# Declare the project an already-open captain hold freezes (see the header).
command_freeze() {
  local id=${1:-} project='' have_project=0 show state
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --project) shift; project=${1:-}; have_project=1 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  [ "$have_project" = 1 ] || { usage >&2; exit 2; }
  validate_slug task-id "$id"
  validate_slug project "$project"
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show_or_fail "$id" "task $id does not exist; hold it for the captain first"
  state=$(show_field "$show" state)
  [ "$state" != "done" ] \
    && [ "$(show_field_value "$show" hold_kind)" = captain ] \
    || fail "task $id is not an open captain hold; hold it for the captain first"
  write_hold_freeze "$id" "$(show_field "$show" body)" "$project"
  printf '%s\n' "$id"
}

# Print the first open captain call in the backlog of <data-dir> that declares
# <project> frozen; 1 means none declares it, and 2, with the reason on stderr,
# means that could not be established. An open call is any captain-kind row
# that is not done, as `open` reads it. It lists every row once and reads each
# open call's own record, so a body that only quotes the declaration line below
# its header block, or a closed or released row, freezes nothing.
backlog_freeze_hold() {  # <data-dir> <project>
  local data root backend file listing rows expected hold state hold_kind show body declared
  data=$(fm_backlog_data_absolute "$1") \
    || { printf 'fm-captain-hold: data directory cannot be resolved: %s\n' "$1" >&2; return 2; }
  root=$(fm_backlog_root "$data") \
    || { printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2; return 2; }
  backend=$(fm_tasks_axi_backend_resolve "$root") || return 2
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") \
      || { printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2; return 2; }
    # A home with no backlog file records no captain holds.
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then
      return 1
    fi
  fi
  fm_tasks_axi_compatible || { printf 'fm-captain-hold: compatible tasks-axi is required\n' >&2; return 2; }
  listing=$(fm_backlog_row_list "$data" --fields hold_kind) || {
    printf 'fm-captain-hold: could not list the backlog rows in %s\n' "$data" >&2
    return 2
  }
  expected=$(printf '%s\n' "$listing" | sed -n 's/^count: \([0-9][0-9]*\)$/\1/p' | head -1)
  rows=$(printf '%s\n' "$listing" | awk '
    /^tasks\[[0-9]+\]\{id,state,.*,hold_kind\}:$/ { in_tasks = 1; next }
    in_tasks && /^  / {
      row = substr($0, 3)
      id = row; sub(/,.*/, "", id); gsub(/"/, "", id)
      state = row; sub(/^[^,]*,/, "", state); sub(/,.*/, "", state)
      kind = row; sub(/.*,/, "", kind); gsub(/"/, "", kind)
      print id " " state " " kind
      next
    }
    { in_tasks = 0 }
  ')
  # A listing that cannot vouch for every row must not read as "none freeze".
  if [ -z "$expected" ] || [ "$(printf '%s' "$rows" | grep -c .)" -ne "$expected" ]; then
    printf 'fm-captain-hold: could not list every backlog row in %s\n' "$data" >&2
    return 2
  fi
  while read -r hold state hold_kind; do
    [ -n "$hold" ] || continue
    [ "$state" != "done" ] && [ "$hold_kind" = captain ] || continue
    case "$hold" in
      .*|*[!A-Za-z0-9._-]*)
        printf 'fm-captain-hold: backlog row id is not a slug: %s\n' "$hold" >&2
        return 2
        ;;
    esac
    show=$(fm_backlog_row_show "$data" "$hold" --full) || {
      printf 'fm-captain-hold: captain call %s could not be read\n' "$hold" >&2
      return 2
    }
    [ "$(show_field "$show" state)" != "done" ] || continue
    hold_kind=$(decode_shown_value "$(show_field "$show" hold_kind)") || {
      printf 'fm-captain-hold: the hold kind of captain call %s could not be decoded\n' "$hold" >&2
      return 2
    }
    [ "$hold_kind" = captain ] || continue
    body=$(decode_shown_value "$(show_field "$show" body)") || {
      printf 'fm-captain-hold: the body of captain call %s could not be decoded\n' "$hold" >&2
      return 2
    }
    declared=$(body_hold_freeze_project "$body")
    if [ "$declared" = "$2" ]; then
      printf '%s\n' "$hold"
      return 0
    fi
  done <<EOF
$rows
EOF
  return 1
}

# Is this task's project frozen by an open captain hold? Exit 0 prints the
# freezing hold's id, 1 means none declares it, 2 means it could not be
# established (the header owns the contract).
command_frozen() {
  local id=${1:-} meta project hold chain ancestor rc=0
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  case "$id" in
    ''|*[!A-Za-z0-9._-]*)
      printf 'fm-captain-hold: task id must be a non-empty privacy-safe slug: %s\n' "$id" >&2
      exit 2
      ;;
  esac
  meta="$STATE/$id.meta"
  project=$(meta_value "$meta" project)
  project=${project%/}
  project=${project##*/}
  # No recorded project means no declared scope can name this task.
  [ -n "$project" ] || return 1
  hold=$(backlog_freeze_hold "$DATA" "$project") || rc=$?
  case "$rc" in
    0) printf '%s\n' "$hold"; return 0 ;;
    1) ;;
    *) exit 2 ;;
  esac
  rc=0
  fm_parent_channel_destination "$FM_HOME" "$STATE" >/dev/null || rc=$?
  case "$rc" in
    0) ;;
    1) return 1 ;;
    *)
      printf 'fm-captain-hold: the parent binding of secondmate home %s cannot be read\n' "$FM_HOME" >&2
      exit 2
      ;;
  esac
  [ "$FM_PARENT_CHANNEL_ROUTE" = local ] || return 1
  chain=$(fm_local_home_chain "$FM_HOME") || exit 2
  while IFS= read -r ancestor; do
    [ -n "$ancestor" ] || continue
    rc=0
    fm_parent_channel_destination "$ancestor" "$ancestor/state" >/dev/null || rc=$?
    case "$rc" in
      0|1) ;;
      *)
        printf 'fm-captain-hold: the parent binding of secondmate home %s cannot be read\n' "$ancestor" >&2
        exit 2
        ;;
    esac
    rc=0
    hold=$(backlog_freeze_hold "$ancestor/data" "$project") || rc=$?
    case "$rc" in
      0) printf '%s\n' "$hold"; return 0 ;;
      1) ;;
      *)
        printf 'fm-captain-hold: the captain holds of parent home %s cannot be read\n' "$ancestor" >&2
        exit 2
        ;;
    esac
  done <<EOF
$(printf '%s\n' "$chain" | sed 1d)
EOF
  return 1
}

command_open_bound() {
  local source=${1:-} key=${2:-} origin resolved rc=0
  [ "$#" -eq 2 ] || return 2
  (validate_source_id "$source"; validate_slug card-key "$key") || return 2
  origin=$(read_binding "$source") || return 2
  resolved=$(resolve_entry "$origin" "$key") || return 2
  command_open "${resolved%% *}" --distinguish-absent || rc=$?
  case "$rc" in
    0|1) return "$rc" ;;
    *) return 2 ;;
  esac
}

case "${1:-}" in
  hold) shift; command_hold "$@" ;;
  withdraw) shift; command_withdraw "$@" ;;
  answer) shift; command_answer "$@" ;;
  answers) shift; command_answers "$@" ;;
  reconcile-requests) shift; command_reconcile_requests "$@" ;;
  bind) shift; command_bind "$@" ;;
  unbind) shift; command_unbind "$@" ;;
  complete) shift; command_complete "$@" ;;
  verify) shift; command_verify "$@" ;;
  open) shift; command_open "$@" ;;
  open-bound) shift; command_open_bound "$@" ;;
  freeze) shift; command_freeze "$@" ;;
  frozen) shift; command_frozen "$@" ;;
  diverged) shift; command_diverged "$@" ;;
  reconcile) shift; command_reconcile "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
