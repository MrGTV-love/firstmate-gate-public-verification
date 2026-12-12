#!/usr/bin/env bash
# Record a PR-ready task: store one validated canonical pr=<url> and the forge's
# exact pr_head=<sha> when available, then atomically arm a static merge poll.
# The poll also wakes when a ready pull request or merge request degrades
# after its ready report - a failing check on GitHub, a failed head pipeline
# on GitLab (the readable trace of a merge train dropping the merge request) -
# one wake per head/pipeline transition naming the failed jobs, the forge's
# failure reasons, and the pipeline or check URL, so the worker can be steered
# to fix it; the merged wake itself is unchanged.
# Refuses when bin/fm-dod-lib.sh will not accept the named head as reachable
# outside the worker's disposable copy; in no-mistakes mode a forge-reported
# head is that named head and is already stored on the forge.
# Registration is the gate caller that refreshes the copy's remote-tracking refs
# before it refuses (FM_DOD_REFRESH_REMOTES), because a no-mistakes pipeline
# pushes from its own gate clone and nothing else fetches that push into the
# copy; the fetch also leaves the refs that the gate's other callers read. The
# merge-time re-record (FM_PR_CHECK_MERGE=1) refreshes the same way.
# A merge call (FM_PR_CHECK_MERGE=1) on a GitHub task that owns several pull
# requests (bin/fm-dod-lib.sh fm_dod_task_owns_several_prs) is judged on the
# forge's head for the PR it names instead, because the worker copy's HEAD
# rests on a different PR or a local tip. That head is held by the forge, and
# bin/fm-pr-merge.sh's live checks still refuse a red or unreported head and
# merge only the exact head it verified. A head the forge did not report, a
# single-PR task, and a plain registration stay judged on the copy's HEAD.
# The published check is a byte-for-byte copy of bin/fm-pr-poll.sh bound by its
# own registration, so a later repository update does not invalidate it; task and
# PR data live only in a private sidecar and are never interpolated into shell
# source.
# A GitHub pull request URL, a GitLab merge request URL, and a Gerrit change URL
# are all accepted, including a merge request or change on a self-hosted
# instance.
# A GitHub pull request the forge reports as a draft is refused, naming the draft
# state and recording and arming nothing: a draft cannot be merged, so a poll armed on it
# would wait for an event that cannot occur while nobody is asked to act.
# Mark the pull request ready for review, then arm again; a lane that keeps a
# draft on purpose declares a wait instead of reporting done. An unreadable
# draft state does not refuse, matching how the head read below is optional.
# bin/fm-pr-merge.sh records through this script with FM_PR_CHECK_MERGE=1 and
# skips this refusal, because its own merge-time draft refusal is authoritative.
# That merge-time re-record also skips the degraded baseline read below, so it
# makes no forge read the merge's own live reads would duplicate.
# The recorded pr= also frees the task's place in a declared project capacity
# (bin/fm-project-capacity-lib.sh).
# Usage: fm-pr-check.sh <task-id> <pr-url>
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DEGRADED_WATCH_ENABLED=0
[ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/pr-degraded-watch" ] || DEGRADED_WATCH_ENABLED=1

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

if [ "$#" -ne 2 ]; then
  echo "error: invalid PR check request" >&2
  exit 2
fi
ID=$1
RAW_URL=$2
if ! fm_pr_task_id_valid "$ID" || ! fm_pr_url_parse "$RAW_URL"; then
  echo "error: invalid PR check request" >&2
  exit 2
fi
URL=$FM_PR_URL
PROVIDER=$FM_PR_PROVIDER
HOST=$FM_PR_HOST
PROJECT_PATH=$FM_PR_PATH
NUMBER=$FM_PR_NUMBER

# Task-derived paths are constructed only after the canonical ID validation.
META="$STATE/$ID.meta"
if [ ! -f "$META" ] || [ -L "$META" ] || [ "$(fm_pr_file_link_count "$META")" != 1 ]; then
  echo "error: task metadata is unavailable" >&2
  exit 1
fi
META_TMP=
BASELINE_BACKUP=
BASELINE_BACKUP_COMPLETE=0
META_LOCK=
META_LOCK_HELD=0
PR_POLL_PUBLISH_LOCK=
PR_POLL_PUBLISH_LOCK_HELD=0
CONTROL_LOCK=
CONTROL_LOCK_HELD=0
pr_check_cleanup() {
  if [ -n "$BASELINE_BACKUP" ] && [ -d "$BASELINE_BACKUP" ] \
    && declare -F restore_baselines >/dev/null; then
    if restore_baselines; then
      rm -rf -- "$BASELINE_BACKUP"
      BASELINE_BACKUP=
    else
      echo "error: could not restore previous PR poll registration; backup retained at $BASELINE_BACKUP" >&2
    fi
  fi
  fm_pr_poll_cleanup
  [ -z "$META_TMP" ] || rm -f -- "$META_TMP"
  if [ "$PR_POLL_PUBLISH_LOCK_HELD" = 1 ]; then
    fm_lock_release "$PR_POLL_PUBLISH_LOCK" || true
    PR_POLL_PUBLISH_LOCK_HELD=0
  fi
  if [ "$CONTROL_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CONTROL_LOCK" || true
    CONTROL_LOCK_HELD=0
  fi
  if [ "$META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$META_LOCK" || true
    META_LOCK_HELD=0
  fi
}
trap pr_check_cleanup EXIT
trap 'exit 1' HUP INT TERM
META_LOCK=$(fm_meta_lock_path "$META") || exit 1
fm_lock_acquire_wait "$META_LOCK"
META_LOCK_HELD=1
[ -f "$META" ] && [ ! -L "$META" ] && [ "$(fm_pr_file_link_count "$META")" = 1 ] \
  || { echo "error: task metadata is unavailable" >&2; exit 1; }
WT=$(grep '^worktree=' "$META" | tail -1 | cut -d= -f2- || true)
BRANCH=$(grep '^branch=' "$META" | tail -1 | cut -d= -f2- || true)
MODE=$(grep '^mode=' "$META" | tail -1 | cut -d= -f2- || true)
PROJECT=$(grep '^project=' "$META" | tail -1 | cut -d= -f2- || true)
KIND=$(grep '^kind=' "$META" | tail -1 | cut -d= -f2- || true)
fm_lock_release "$META_LOCK" || exit 1
META_LOCK_HELD=0

# A secondmate is a persistent worker, not a delivery lane: it never owns a
# pull request of its own. A URL reported on its routed status channel belongs
# to a task inside the mate's own home, which records and watches it there;
# arming a merge watch here would queue the mate itself for teardown as landed
# work once that pull request merges.
if [ "$KIND" = secondmate ]; then
  echo "error: $ID is a secondmate, not a delivery lane - $URL was reported on its status channel but belongs to a task in the mate's own home, which arms its own merge watch" >&2
  exit 1
fi

# A prior exact merged result may have queued its durable wake immediately
# before interruption.
# Finish only its identity-bound receipt before publishing a replacement poll.
fm_pr_poll_retirement_recover_one "$STATE" "$ID" "$SCRIPT_DIR/fm-pr-poll.sh" || {
  echo "error: pending PR poll retirement could not be validated" >&2
  exit 1
}

# Refuse to arm a watch with no CLI on PATH to read it. The poll is silent on
# every error by design, so a missing CLI would be indistinguishable from a
# change that is never merged. Arming is the one point where that can be
# reported, so the absent tool stops the watch here instead of watching nothing.
# The Gerrit poll also needs jq, because Gerrit's status has to be read out of a
# structured record rather than off a rendered line: the tool's own table prints
# a change's subject before its status, and a subject is free text.
if [ "$PROVIDER" = gitlab ] && ! command -v glab >/dev/null 2>&1; then
  echo "error: watching a GitLab merge request requires glab on PATH" >&2
  exit 1
fi
# The GitLab poll reads the merge request as JSON (glab -F json), the same
# read the merge path makes, because its head pipeline state - the readable
# trace of a merge train dropping the merge request - exists only there. A
# missing jq would leave the poll silent on every read, so arming refuses for
# the same reason it refuses without glab.
if [ "$PROVIDER" = gitlab ] && [ "$DEGRADED_WATCH_ENABLED" = 1 ] && ! command -v jq >/dev/null 2>&1; then
  echo "error: watching a GitLab merge request requires jq on PATH" >&2
  exit 1
fi
if [ "$PROVIDER" = gerrit ]; then
  if ! command -v gerrit-axi >/dev/null 2>&1; then
    echo "error: watching a Gerrit change requires gerrit-axi on PATH" >&2
    exit 1
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "error: watching a Gerrit change requires jq on PATH" >&2
    exit 1
  fi
fi

# Refuse to arm a Forgejo watch with no tea or jq on PATH, for the same reason
# as the GitLab and Gerrit cases above. tea also addresses a repo by slug only, resolving the
# host from a named "tea login" rather than from the URL the way gh and glab
# do, so a poll can only ever succeed when exactly one registered login
# matches this host; refuse now rather than watch something that can never
# resolve. This duplicates bin/fm-pr-poll.sh's own login match deliberately:
# that script is a static, standalone watcher body with no sourced
# dependency, so it re-derives the same match at every poll instead of
# trusting a name recorded here.
if [ "$PROVIDER" = forgejo ]; then
  if ! command -v tea >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    echo "error: watching a Forgejo pull request requires tea and jq on PATH" >&2
    exit 1
  fi
  fm_pr_forgejo_login "$HOST" >/dev/null || {
    echo "error: watching a Forgejo pull request at $HOST requires exactly one 'tea login' registered for that host (see 'tea login list')" >&2
    exit 1
  }
fi

# The draft state is read before anything is recorded or armed. Only a positive
# draft reading refuses, because an unreadable one must not block arming.
if [ "$PROVIDER" = github ] && [ "${FM_PR_CHECK_MERGE:-}" != 1 ] && command -v gh >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  DRAFT_JSON=$(gh pr view "$URL" --json isDraft 2>/dev/null || true)
  if [ "$(fm_pr_json_draft_state "$DRAFT_JSON")" = true ]; then
    echo "error: $URL is a draft pull request; a draft cannot be merged, so merge monitoring would wait for an event that cannot occur - mark it ready for review and arm again, or declare a wait instead of done if the draft is deliberate" >&2
    exit 1
  fi
fi

"$FM_ROOT/bin/fm-guard.sh" || true

# pr_head is recorded only when the forge's CLI can supply it. gh exposes the
# head commit as a selectable field; plain glab exposes it only inside its JSON
# output, which would need a JSON processor firstmate does not require, and
# tea's single-PR view ignores field selection entirely, so neither a GitLab
# nor a Forgejo task records a pr_head here, and neither does a Gerrit task: a
# Gerrit revision names one patch set, every amend or rebase is a new patch set,
# and bin/fm-review-diff.sh has no Gerrit path to resolve a current head with,
# so a recorded revision would silently become the reviewed content. Both
# consumers already treat it as optional:
# bin/fm-teardown.sh reads the head from the forge at teardown rather than from
# metadata and falls back to its provider-agnostic content check, and
# bin/fm-review-diff.sh fetches a pull request head from the remote when none is
# recorded and otherwise diffs the local branch, which is the current content.
# bin/fm-pr-merge.sh reads a GitLab or Forgejo head live at merge time for the
# same reason, and treats a recorded value that disagrees as stale rather than
# authoritative.
PR_HEAD=
if [ "$PROVIDER" = github ] && [ -n "$WT" ] && [ -d "$WT" ] && command -v gh >/dev/null 2>&1; then
  if REMOTE_HEAD=$(cd "$WT" && gh pr view "$URL" --json headRefOid -q .headRefOid 2>/dev/null) \
    && fm_pr_head_valid "$REMOTE_HEAD"; then
    PR_HEAD=$REMOTE_HEAD
  fi
fi

# The gate is asked about the ready report this task's worker was told to give;
# on a Gerrit change both publishing modes report the same published line.
case "$PROVIDER:$MODE" in
  gerrit:*) DONE_LINE="done: PR $URL published for review" ;;
  *:no-mistakes|*:) DONE_LINE="done: PR $URL checks green" ;;
  *) DONE_LINE="done: PR $URL" ;;
esac
if { [ -z "$PR_HEAD" ] || ! fm_dod_forge_head_is_named_head "$MODE"; }; then
  # A merge call on a task that owns several PRs names one PR, and the forge
  # holds that PR's head: the worker copy's HEAD may rest on another PR, on a
  # local tip carrying several PRs' content, or on a PR that already merged and
  # lost its branch, so it is not the head being merged. Judge the named PR's
  # forge head instead. The live checks in bin/fm-pr-merge.sh still refuse a red
  # head or an unreported required check and bind the merge to that exact head.
  # A head the forge did not report keeps the gate on the copy's HEAD, and a
  # single-PR task or a plain registration is judged on that HEAD as before.
  if [ "${FM_PR_CHECK_MERGE:-}" = 1 ] && [ -n "$PR_HEAD" ] \
    && fm_dod_task_owns_several_prs "$STATE" "$ID" "$META" "$URL"; then
    :
  else
    # Registration refreshes the copy's remote-tracking refs before it refuses.
    FM_DOD_REFRESH_REMOTES=1
    GATE_RC=0
    GATE_REASON=$(fm_dod_accept_ship_done "${KIND:-ship}" "$MODE" "$WT" "$PROJECT" "$DONE_LINE" "$STATE" "$ID" "$META") || GATE_RC=$?
    if [ "$GATE_RC" -ne 0 ]; then
      echo "error: $GATE_REASON" >&2
      # 75 (EX_TEMPFAIL): the run did not answer, so nothing was refused; callers
      # that retry on a later pass (bin/fm-pr-ready-reconcile.sh) key on it.
      [ "$GATE_RC" -ne 2 ] || exit 75
      exit 1
    fi
  fi
fi

fm_pr_poll_prepare "$STATE" "$ID" "$PROVIDER" "$URL" "$HOST" "$PROJECT_PATH" "$NUMBER" "$SCRIPT_DIR/fm-pr-poll.sh" \
  || { echo "error: could not prepare PR poll" >&2; exit 1; }

# The degraded dedupe baseline is the poll's own reading at the ready report:
# a change already degraded is not news, and a merge request already on its
# merge train arms the wake for its drop. It is read first, under the task's
# control lock the watcher holds while it reads and dedupes, and before the
# metadata is rewritten: a stalled or failed read fails registration with the
# task metadata and the previously published poll unchanged. Lock order is
# control -> meta -> publish. A merge-time re-record neither takes the lock
# (bin/fm-pr-merge.sh already holds it) nor reads or rewrites the baseline: it
# records before any forge call, and the marker it leaves is keyed to the PR
# identity, so it can only ever match the PR it was written for.
if [ "${FM_PR_CHECK_MERGE:-}" != 1 ] && [ "$DEGRADED_WATCH_ENABLED" = 1 ]; then
  CONTROL_LOCK="$STATE/.control-$ID.lock"
  fm_lock_acquire_wait "$CONTROL_LOCK" || exit 1
  CONTROL_LOCK_HELD=1
  # The read runs under the control lock the watcher waits on, so it is
  # bounded by the watcher's own check bound.
  BASELINE_RC=0
  BASELINE=$(fm_run_timed "${FM_CHECK_TIMEOUT:-30}" "$SCRIPT_DIR/fm-pr-poll.sh" --baseline "$PROVIDER" "$URL" "$HOST" "$PROJECT_PATH" "$NUMBER" 2>/dev/null) || BASELINE_RC=$?
  if [ "$BASELINE_RC" != 0 ] && [ "$BASELINE_RC" != 3 ]; then
    if [ "$BASELINE_RC" = 124 ]; then
      echo "error: baseline read of the PR poll timed out" >&2
    else
      echo "error: baseline read of the PR poll failed" >&2
    fi
    exit 1
  fi
  BASELINE_TRAIN=0
  BASELINE_TRAIN_UNKNOWN=0
  BASELINE_DEGRADED=
  while IFS= read -r baseline_line; do
    case $baseline_line in
      ontrain) BASELINE_TRAIN=1 ;;
      train=unknown) BASELINE_TRAIN_UNKNOWN=1 ;;
      'degraded head='*|'degraded pipeline='*)
        BASELINE_DEGRADED=${baseline_line#degraded }
        BASELINE_DEGRADED=${BASELINE_DEGRADED%% *}
        ;;
    esac
  done <<EOF
$BASELINE
EOF
  if [ "$BASELINE_TRAIN_UNKNOWN" = 1 ]; then
    echo "error: merge-train baseline read was inconclusive" >&2
    exit 1
  fi
fi

META_LOCK=$(fm_meta_lock_path "$META") || exit 1
fm_lock_acquire_wait "$META_LOCK"
META_LOCK_HELD=1
[ -f "$META" ] && [ ! -L "$META" ] && [ "$(fm_pr_file_link_count "$META")" = 1 ] \
  || { echo "error: task metadata is unavailable" >&2; exit 1; }
CURRENT_WT=$(grep '^worktree=' "$META" | tail -1 | cut -d= -f2- || true)
CURRENT_BRANCH=$(grep '^branch=' "$META" | tail -1 | cut -d= -f2- || true)
if [ "$CURRENT_WT" != "$WT" ] || [ "$CURRENT_BRANCH" != "$BRANCH" ]; then
  echo "error: task worktree or branch changed while preparing PR registration; refusing" >&2
  exit 1
fi
META_DEVICE=$(fm_pr_file_device "$META") || exit 1
STATE_DEVICE=$(fm_pr_file_device "$STATE") || exit 1
[ "$META_DEVICE" = "$STATE_DEVICE" ] || { echo "error: task metadata is unavailable" >&2; exit 1; }
META_TMP=$(mktemp "$STATE/.fm-pr-meta.XXXXXX") || exit 1
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    pr=*|pr_head=*) ;;
    *) printf '%s\n' "$line" >> "$META_TMP" || exit 1 ;;
  esac
done < "$META"
printf 'pr=%s\n' "$URL" >> "$META_TMP" || exit 1
[ -z "$PR_HEAD" ] || printf 'pr_head=%s\n' "$PR_HEAD" >> "$META_TMP" || exit 1
chmod 0600 "$META_TMP" || exit 1
fm_pr_private_file_valid "$META_TMP" 600 "$STATE_DEVICE" || exit 1
fm_pr_metadata_identity_parse "$META_TMP" || exit 1
[ "$FM_PR_META_PROVIDER" = "$PROVIDER" ] && [ "$FM_PR_META_URL" = "$URL" ] \
  && [ "$FM_PR_META_HOST" = "$HOST" ] && [ "$FM_PR_META_PATH" = "$PROJECT_PATH" ] \
  && [ "$FM_PR_META_NUMBER" = "$NUMBER" ] || exit 1
fm_pr_regular_destination_on_device_or_absent "$META" "$STATE_DEVICE" || exit 1

# Keep the current registration recoverable until all replacement files commit.
if [ "${FM_PR_CHECK_MERGE:-}" != 1 ] && [ "$DEGRADED_WATCH_ENABLED" = 1 ]; then
  BASELINE_BACKUP=$(mktemp -d "$STATE/.fm-pr-baseline.XXXXXX") || exit 1
  restore_baselines() {
    local artifact backup
    for artifact in "$META" "$STATE/$ID.pr-poll-degraded" "$STATE/$ID.pr-poll-train" \
      "$STATE/$ID.check.sh" "$STATE/$ID.pr-poll" "$STATE/$ID.pr-poll-registration"; do
      backup="$BASELINE_BACKUP/$(basename "$artifact")"
      if [ -e "$backup" ]; then
        rm -f -- "$artifact" || return 1
        mv -- "$backup" "$artifact" || return 1
      elif [ "$BASELINE_BACKUP_COMPLETE" = 1 ]; then
        rm -f -- "$artifact" || return 1
      fi
    done
  }
  baseline_failure() {
    exit 1
  }
  for artifact in "$META" "$STATE/$ID.pr-poll-degraded" "$STATE/$ID.pr-poll-train" \
    "$STATE/$ID.check.sh" "$STATE/$ID.pr-poll" "$STATE/$ID.pr-poll-registration"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    [ -f "$artifact" ] && [ ! -L "$artifact" ] \
      && [ "$(fm_pr_file_device "$artifact")" = "$STATE_DEVICE" ] \
      && [ "$(fm_pr_file_link_count "$artifact")" = 1 ] || { rm -rf -- "$BASELINE_BACKUP"; exit 1; }
  done
  for artifact in "$META" "$STATE/$ID.pr-poll-degraded" "$STATE/$ID.pr-poll-train"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    mv -- "$artifact" "$BASELINE_BACKUP/$(basename "$artifact")" || baseline_failure
  done
fi
mv -f -- "$META_TMP" "$META" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
META_TMP=
fm_pr_private_file_valid "$META" 600 "$STATE_DEVICE" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
fm_pr_metadata_identity_parse "$META" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
[ "$FM_PR_META_PROVIDER" = "$PROVIDER" ] && [ "$FM_PR_META_URL" = "$URL" ] \
  && [ "$FM_PR_META_HOST" = "$HOST" ] && [ "$FM_PR_META_PATH" = "$PROJECT_PATH" ] \
  && [ "$FM_PR_META_NUMBER" = "$NUMBER" ] || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
PR_POLL_PUBLISH_LOCK="$STATE/.pr-poll-publish-$ID.lock"
fm_lock_acquire_wait "$PR_POLL_PUBLISH_LOCK" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
PR_POLL_PUBLISH_LOCK_HELD=1
if [ -n "${BASELINE_BACKUP:-}" ]; then
  for artifact in "$STATE/$ID.check.sh" "$STATE/$ID.pr-poll" "$STATE/$ID.pr-poll-registration"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    mv -- "$artifact" "$BASELINE_BACKUP/$(basename "$artifact")" || baseline_failure
  done
  BASELINE_BACKUP_COMPLETE=1
  if [ -n "$BASELINE_DEGRADED" ]; then
    fm_pr_poll_degraded_mark_notified "$STATE" "$ID" \
      "$PROVIDER" "$HOST" "$PROJECT_PATH" "$NUMBER" "$BASELINE_DEGRADED" || baseline_failure
  else
    rm -f -- "$STATE/$ID.pr-poll-degraded" || baseline_failure
  fi
  if [ "${BASELINE_TRAIN:-0}" = 1 ]; then
    fm_pr_poll_degraded_mark_notified "$STATE" "$ID" \
      "$PROVIDER" "$HOST" "$PROJECT_PATH" "$NUMBER" train=on || baseline_failure
  else
    rm -f -- "$STATE/$ID.pr-poll-train" || baseline_failure
  fi
fi
if fm_pr_poll_publish_prepared; then
  fm_lock_release "$PR_POLL_PUBLISH_LOCK" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
  PR_POLL_PUBLISH_LOCK_HELD=0
else
  fm_lock_release "$PR_POLL_PUBLISH_LOCK" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
  PR_POLL_PUBLISH_LOCK_HELD=0
  echo "error: could not publish PR poll" >&2
  [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure
  exit 1
fi
fm_lock_release "$META_LOCK" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
META_LOCK_HELD=0
if [ "$CONTROL_LOCK_HELD" = 1 ]; then
  fm_lock_release "$CONTROL_LOCK" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
  CONTROL_LOCK_HELD=0
fi
if [ -n "${BASELINE_BACKUP:-}" ]; then
  OBSOLETE_BASELINE_BACKUP=$BASELINE_BACKUP
  BASELINE_BACKUP=
  BASELINE_BACKUP_COMPLETE=0
  rm -rf -- "$OBSOLETE_BASELINE_BACKUP"
fi
# Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
# The merge-time re-record is not a new review-ready PR, so it writes nothing.
[ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/fleet-ledger" ] || [ "${FM_PR_CHECK_MERGE:-}" = 1 ] \
  || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-fleet-ledger.sh" pr_ready "$ID" "$URL" || true
# The contribution observer uses the same authenticated check mechanism and
# owns verdict freshness, required actors and external feedback separately from
# the exact merged-state poll. Registration is local and performs no forge read.
if command -v jq >/dev/null 2>&1; then
  "$SCRIPT_DIR/fm-contributions.sh" arm >/dev/null \
    || printf 'contributions: observation not armed; coverage is unconfirmed\n' >&2
else
  printf 'contributions: jq unavailable; coverage is unconfirmed\n' >&2
fi
# In a secondmate home the registration itself is a captain-facing fact:
# publish the child's PR-ready line with the canonical URL just recorded, so it
# reaches the parent whether or not the mate model appends anything
# (bin/fm-parent-channel-lib.sh). A main home has no channel and this is a
# silent no-op there. The poll is armed either way; a channel that cannot be
# written is reported as actionable, and bin/fm-inactive-reconcile.sh still
# delivers the child's own ready line on the next supervision poll.
READY_LINE="done [key=child-pr-$ID]: child $ID PR ready: $URL"
PR_MODE=$(grep '^mode=' "$META" | tail -1 | cut -d= -f2- || true)
PR_YOLO=$(grep '^yolo=' "$META" | tail -1 | cut -d= -f2- || true)
[ -z "$PR_MODE" ] || READY_LINE="$READY_LINE mode=$(fm_parent_channel_clean_note "$PR_MODE")"
[ -z "$PR_YOLO" ] || READY_LINE="$READY_LINE yolo=$(fm_parent_channel_clean_note "$PR_YOLO")"
READY_RC=0
fm_parent_channel_report "$FM_HOME" "$STATE" "$READY_LINE" || READY_RC=$?
case "$READY_RC" in
  0|1) ;;
  *) printf 'actionable: PR %s is registered but its ready line did not reach the parent channel (rc=%s)\n' "$URL" "$READY_RC" >&2 ;;
esac
printf 'armed: state/%s.check.sh\n' "$ID"
