#!/usr/bin/env bash
# Register this home's unrecorded ready ship PRs through fm-pr-check.sh, and step
# each registered one through the automatic review and merge sequence.
# Usage: fm-pr-ready-reconcile.sh
# Every pass admits at most eight task records it can act on, rotating after the
# last admitted record; a record it cannot act on (not a ship in a PR mode) is
# passed over without using the cap, so a home's scouts and local-only ships never
# stand between a ready ship and its registration.
# Only kind=ship with mode=no-mistakes or direct-PR is eligible: one with no
# pr= is registered, and one with a recorded pr= is handed to bin/fm-pr-auto-review.py,
# whose header owns the request, record and merge sequence (the merge poll, a static
# program that prints only `merged`, cannot request a read). That step is stopped only
# when it goes silent for this pass's stall interval, like every other read here.
# Read at most the final 64 KiB / 200 lines of each eligible status log. The
# window comes from fm-status-event-lib.sh and the ready gate from fm-dod-lib.sh,
# not a second status grammar, and the PR is the one the ready note declares as
# `PR <url>`.
# The newest ready declaration in that window wins, even when subsequent
# resolution notes follow it. For a no-mistakes ship with no ready declaration,
# use the URL from fm-crew-state.sh <id> --ready-pr, if any.
# That read searches the run's full ci log for its newest checks marker, so a green
# PR stays green however often main advances. That read, and the completion
# gate's run-status read inside it and inside fm-pr-check.sh, are stopped only when
# they go silent for this pass's stall interval; a silent read is printed as
# unknown and skipped for this pass so later records still run, and a registration
# whose run did not answer (fm-pr-check.sh exit 75) is unknown, never a refusal.
# A refusal is printed with fm-pr-check.sh's error lines as its reason, queued as
# one check wake per distinct reason, and
# retried on the next pass, so a repaired draft, restored tool, transient forge
# failure or finished pipeline registers without manual action and without a
# back-off wait. The per-task refusal marker only keeps a repeated reason from
# waking twice. fm-pr-check.sh keeps its own authority for the named
# head. fm-teardown.sh removes the task's marker.
# The watcher runs this single-flight pass detached under the same stall rule.
# Persist the cursor before each admission, so even a permanently hung forge
# call cannot keep later records behind it on the next pass. This script never
# merges, steers, or writes a status log itself; fm-pr-check.sh is the only pr= writer,
# and bin/fm-pr-auto-review.py alone starts a read, records it and calls bin/fm-pr-merge.sh.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

[ "$#" -eq 0 ] || { echo 'usage: fm-pr-ready-reconcile.sh' >&2; exit 2; }
[ -d "$STATE" ] && [ ! -L "$STATE" ] || exit 0
CACHE="$STATE/.pr-ready-reconcile"
[ ! -L "$CACHE" ] || { echo 'pr-ready: unsafe reconciliation directory' >&2; exit 1; }
umask 077
mkdir -p "$CACHE"
LOCK="$CACHE/lock"
fm_lock_try_acquire "$LOCK" || exit 0
SCRATCH=
cleanup() {
  [ -z "$SCRATCH" ] || rm -f -- "$SCRATCH"
  fm_lock_release "$LOCK" || true
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
SCRATCH=$(mktemp "$CACHE/pass.XXXXXX")
CREW_STATE_BIN=${FM_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}
AUTO_REVIEW_BIN=$SCRIPT_DIR/fm-pr-auto-review.py
# Seconds the crew-state read of one ship may go silent before it is stopped. The
# watcher hands down its own pass stall interval; a standalone run uses the
# repo-wide quiet interval. The read searches a full ci log and asks a daemon that
# can sit quiet while the host is busy, so how long it takes says nothing about
# whether it is hung; only silence does.
CREW_STATE_STALL_SECS=${FM_PR_READY_RECONCILE_TIMEOUT:-}
case "$CREW_STATE_STALL_SECS" in ''|*[!0-9]*|0*) CREW_STATE_STALL_SECS=$(fm_progress_quiet_secs) ;; esac

# The PR URL fm-crew-state.sh names in its checks-green reading, if any; 124
# when the read made no progress for its stall interval (unknown, not "no PR").
crew_state_ready_url() {  # <id>
  local url rc=0
  url=$(fm_run_progress "$CREW_STATE_STALL_SECS" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_CREW_STATE_NO_FORGE=1 FM_CREW_STATE_NM_TIMEOUT="$CREW_STATE_STALL_SECS" \
    "$CREW_STATE_BIN" "$1" --ready-pr 2>/dev/null) || rc=$?
  ! fm_timed_out "$rc" || return 124
  [ "$rc" -eq 0 ] && [ -n "$url" ] || return 1
  printf '%s' "$url"
}

# Whether a pass has anything to do with a record: it is a ship in a PR mode, or
# it cannot be read here (reconcile_one then reports it). The read starts no
# process and sources nothing.
record_can_act() {  # <meta>
  local line kind='' mode='' more=1
  { [ -f "$1" ] && [ ! -L "$1" ] && [ -r "$1" ]; } || return 0
  # Each turn clears the line first and the loop ends on the first read that
  # fails, so no read result can keep it going; the text of that last read is a
  # final line with no newline and is still parsed.
  {
    while [ "$more" -eq 1 ]; do
      line=
      IFS= read -r line || more=0
      case "$line" in
        kind=*) kind=${line#kind=} ;;
        mode=*) mode=${line#mode=} ;;
      esac
    done
  } < "$1" 2>/dev/null || return 0
  [ "$kind" = ship ] || return 1
  case "$mode" in no-mistakes|direct-PR) return 0 ;; esac
  return 1
}

# Metadata is read once, without sourcing worker-controlled bytes.
reconcile_one() {  # <meta> <id>
  local meta=$1 id=$2 line kind='' mode='' pr='' note url=''
  local ready='' refusal="$CACHE/$2.refused" output previous='' rc=0
  if [ ! -f "$meta" ] || [ -L "$meta" ] || [ ! -r "$meta" ]; then
    printf 'pr-ready: %s: unreadable task record; skipped\n' "$id"
    return 0
  fi
  if ! output=$(cat -- "$meta" 2>/dev/null); then
    printf 'pr-ready: %s: unreadable task record; skipped\n' "$id"
    return 0
  fi
  while IFS= read -r line; do
    case "$line" in
      kind=*) kind=${line#kind=} ;;
      mode=*) mode=${line#mode=} ;;
      pr=*) pr=${line#pr=} ;;
    esac
  done <<< "$output"
  [ "$kind" = ship ] || return 0
  case "$mode" in no-mistakes|direct-PR) ;; *) return 0 ;; esac
  if [ -n "$pr" ]; then
    rc=0
    fm_run_progress "$CREW_STATE_STALL_SECS" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
      "$AUTO_REVIEW_BIN" step "$id" || rc=$?
    ! fm_timed_out "$rc" || printf 'pr-ready: %s: the review step made no progress for %ss; stopped, read again next pass\n' "$id" "$CREW_STATE_STALL_SECS"
    return 0
  fi
  output=
  if [ -e "$STATE/$id.status" ] || [ -L "$STATE/$id.status" ]; then
    if [ ! -f "$STATE/$id.status" ] || [ -L "$STATE/$id.status" ] || [ ! -r "$STATE/$id.status" ] \
      || ! tail -c 65536 "$STATE/$id.status" > "$SCRATCH" 2>/dev/null; then
      printf 'pr-ready: %s: unreadable status log; skipped\n' "$id"
      return 0
    fi
    # Tail the snapshot, never ask last_status_line to widen into the real log.
    # Pipe it: uutils 0.10.0 (Ubuntu 26.04) tail -n prints nothing for a seekable
    # file of exactly 64 KiB, which is every snapshot of a large log.
    output=$(cat -- "$SCRATCH" | tail -n "$FM_CLASSIFY_EVENT_WINDOW_LINES")
  fi
  while IFS= read -r line; do
    fm_dod_should_gate_ship_done ship "$mode" "$line" || continue
    ready=$line
  done <<< "$output"
  if [ -n "$ready" ]; then
    status_line_note "$ready" note
    url=$(fm_dod_pr_url_from_done_note "$note") || return 0
  else
    [ "$mode" = no-mistakes ] || return 0
    url=$(crew_state_ready_url "$id") || rc=$?
    [ "$rc" -ne 124 ] || printf 'pr-ready: %s: run reading made no progress for %ss, so its PR is unknown; read again next pass\n' "$id" "$CREW_STATE_STALL_SECS"
    [ "$rc" -eq 0 ] || return 0
  fi
  fm_pr_url_parse "$url" || return 0
  url=$FM_PR_URL
  [ ! -f "$refusal" ] || [ -L "$refusal" ] || previous=$(cat -- "$refusal" 2>/dev/null) || previous=
  if output=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DOD_NM_STALL_SECS="$CREW_STATE_STALL_SECS" \
    "$SCRIPT_DIR/fm-pr-check.sh" "$id" "$url" 2>&1); then
    rm -f -- "$refusal"
    printf 'pr-ready: %s: registered %s\n' "$id" "$url"
  elif [ "$?" -eq 75 ]; then
    # The run did not answer, so nothing was refused: no new wake, and the last
    # refusal memo stays as it is, so a repeat of that refusal is not woken twice,
    # and the next pass reads it again.
    printf 'pr-ready: %s: the run did not answer, so registration of %s is unknown; read again next pass\n' "$id" "$url"
  else
    # Only the registrar's own error lines are the reason: the fm-guard.sh
    # banner it also prints changes from pass to pass.
    output=$(printf '%s\n' "$output" | grep '^error: ') || output=
    [ -n "$output" ] || output='fm-pr-check.sh failed without an error line'
    printf 'pr-ready: %s: registration refused: %s\n' "$id" "${output//$'\n'/; }"
    if [ "$output" = "$previous" ] \
      || fm_wake_append check "pr-ready-refused:$id" \
        "check: pr-ready $id: registration of $url refused: ${output//$'\n'/; }"; then
      printf '%s\n' "$output" > "$SCRATCH"
    else
      printf 'pr-ready: %s: refusal wake could not be queued\n' "$id"
      : > "$SCRATCH"
    fi
    mv -f -- "$SCRATCH" "$refusal"
    SCRATCH=$(mktemp "$CACHE/pass.XXXXXX")
  fi
}

# The record cap bounds local reads and forge attempts; the watcher's stall
# interval stops a pass that goes silent. Advance before calling the registrar, not after it:
# a timeout must preserve progress even when no refusal can be recorded.
CURSOR="$CACHE/cursor"
cursor=
if [ -f "$CURSOR" ] && [ ! -L "$CURSOR" ]; then
  IFS= read -r cursor < "$CURSOR" || cursor=
  fm_pr_task_id_valid "$cursor" || cursor=
fi
count=0
shopt -s nullglob
for half in after before; do
  for meta in "$STATE"/*.meta; do
    id=${meta##*/}; id=${id%.meta}
    fm_pr_task_id_valid "$id" || continue
    if [ "$half" = after ]; then
      [[ "$id" > "$cursor" ]] || continue
    else
      [[ "$id" > "$cursor" ]] && continue
    fi
    record_can_act "$meta" || continue
    [ "$count" -lt 8 ] || break 2
    printf '%s\n' "$id" > "$SCRATCH"
    mv -f -- "$SCRATCH" "$CURSOR"
    SCRATCH=$(mktemp "$CACHE/pass.XXXXXX")
    count=$((count + 1))
    reconcile_one "$meta" "$id"
  done
done
