#!/usr/bin/env bash
# fm-idle-session-reap.sh - clean up finished worker sessions whose work has landed.
#
# Usage:
#   fm-idle-session-reap.sh scan          Print one legacy row per task metadata record in this home; never run teardown, janitor, or publish the report.
#   fm-idle-session-reap.sh janitor-scan  Print pre-landing janitor disposition rows; never mutate state, endpoints, or report.
#   fm-idle-session-reap.sh reap          Scan, run bin/fm-teardown.sh on reap-ready tasks (max 3), then run bounded pre-landing janitor sweep (max FM_IDLE_JANITOR_BUDGET=3).
#
# A finished worker keeps its agent process until bin/fm-teardown.sh runs.
# This sweep makes cleanup of the unambiguous cases independent of the
# supervising model. It decides nothing about landing: bin/fm-teardown.sh is
# the sole authority, and this script only picks which tasks are worth asking
# it about. It never passes --force or bypasses teardown's safety gates.
# Its automatic admission marker excludes the attended recorded-bundle exception
# owned by bin/fm-teardown.sh's header: bundle-only preservation still refuses.
#
# A task is reap-ready only when ALL of these hold:
#   - it is an ordinary ship or scout (never a secondmate, never a remote task);
#   - its harness reports a semantic busy state of idle (unknown is never idle:
#     bin/fm-busy-lib.sh);
#   - no steering message is waiting unhandled in state/<id>.inbox/;
#   - no declared wait stands according to bin/fm-status-event-lib.sh's
#     canonical status_declared_wait_line reader and predicates;
#   - its newest status event is `done` and the keyed decision fold has nothing
#     open;
#   - the durable captain-hold `open` predicate confirms no open captain call
#     (an open call or an inconclusive read is parked, not reaped);
#   - no open captain hold in this home, or in any local home above a
#     secondmate home, declares the task's project frozen
#     (`fm-captain-hold.sh frozen`, asked last, once every other gate here
#     passes; a freeze or an inconclusive read is parked with its reason, never
#     offered to teardown, and needs no refusal memo because the next sweep
#     after the hold is answered finds it eligible);
#   - landing evidence exists locally, without any forge call: a scout needs a
#     nonempty regular data/<id>/report.md, and a ship needs the merge poll's
#     state/<id>.pr-poll-merge-notified marker for the PR recorded in its meta;
#   - both the `done` timestamp and the evidence mtime are known and at least
#     30 minutes old; an unknown or future age remains ineligible;
#   - no refusal from a recent teardown attempt still stands (see below).
# A ship that is done but has no merge marker is awaiting its pipeline or its
# merge and is reported, not reaped.
# An ordinary ship or scout whose earlier admitted teardown reserved its slot
# and was then interrupted (state/<id>.teardown-return-pending, as
# bin/fm-wake-lib.sh's fm_teardown_return_pending reads it) is reap-ready on
# that record unless its worker reads busy again or a refusal still stands:
# that teardown may already have retired the busy state and status the gates
# above read.
# Standing declared waits are PARKED with their reason before busy-state and
# steering-inbox classification, including busy, unknown, and idle workers.
# bin/fm-status-event-lib.sh owns configured wait verbs and wait retraction.
# Other latest-event parked states (blocked, needs-decision, failed) also retain
# their reasons; reporting never authorizes cleanup.
# Automatic teardown admission uses this same classifier from
# bin/fm-idle-reap-lib.sh under the task control and metadata locks, before
# destructive cleanup, so a scan verdict cannot authorize stale eligibility.
# The sweep sets the internal FM_IDLE_REAP_ADMISSION=1 marker for that check.
#
# A teardown refusal is reported, not bypassed.
# The refusal reason is recorded in state/.idle-reap/<id>.refused together with
# the status line it was made against, and the task is not offered to teardown
# again until its newest status line changes or six hours pass.
# A refusal because the other supervision actor holds the task's lease
# (FM_LEASE_REFUSE_EXIT) is transient and records nothing. So is the
# teardown's project-lock contention (FM_PROJECT_LOCK_BUSY_EXIT): before it
# closes anything, the reaper's teardown never waits in the project-lock queue,
# so that exit has closed nothing and the next sweep retries it. After closure
# its short return stage, and every admission of a retry that carries the
# task's state/<id>.teardown-return-pending record, waits in that queue with
# the same measured stall bound as every other waiter. A stalled wait exits
# FM_PROJECT_LOCK_BUSY_EXIT with that durable record kept, reported by the
# open-work ledger, and the next sweep selects the task by that record and
# retries it. So does a teardown that goes silent for the stall interval below
# while that record still stands: the wait has no total bound of its own, the
# stall interval is what ends it, and the stop records no refusal memo for it.
# A lock error is recorded as a refusal (bin/fm-teardown.sh's header owns the
# mechanics).
#
# `scan` rows are tab-separated: <class> <task-id> <kind> <age-secs> <detail>.
# Classes: reap, wait-grace, refused, parked, awaiting-pipeline, awaiting-merge,
# scout-noreport, idle-unreported, steer-pending, active, secondmate, remote.
# `reap` adds the result rows reaped, teardown-refused, teardown-timeout,
# lease-skipped, and lock-skipped, and publishes the complete row set atomically to
# state/idle-sessions.report so the parked sessions and their pause reasons
# can be read without rerunning the scan.
#
# At most 3 teardowns start per `reap` run. A teardown is stopped only when it
# prints nothing and its process tree burns no CPU for FM_IDLE_REAP_TEARDOWN_STALL_SECS
# (default: the repo-wide quiet interval of fm_progress_quiet_secs), never for taking
# long: a teardown that waits its turn in the project-lock queue or returns a pool slot
# on a loaded host has run for hours (bin/fm-duration.py recorded 6884 s), and a
# wall-clock cap would kill that healthy work and park its task behind a refusal memo.
# A home-local single-flight lock keeps overlapping sweeps from queuing.
# bin/fm-watch.sh starts `reap` detached; docs/configuration.md owns the
# FM_IDLE_REAP_INTERVAL setting and deadline behavior.
#
# Test seam: FM_IDLE_REAP_TEARDOWN_BIN replaces bin/fm-teardown.sh.
# Regression coverage: tests/fm-idle-session-reap.test.sh.
set -u
LC_ALL=C
export LC_ALL

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
REAP_DIR="$STATE/.idle-reap"
REPORT="$STATE/idle-sessions.report"
LOCK="$STATE/.idle-reap.lock"

TEARDOWN_BIN="${FM_IDLE_REAP_TEARDOWN_BIN:-$SCRIPT_DIR/fm-teardown.sh}"
TEARDOWN_STALL_SECS=${FM_IDLE_REAP_TEARDOWN_STALL_SECS:-}
NOW=0
_REAP_LIBS_LOADED=0

load_reap_libs() {
  [ "$_REAP_LIBS_LOADED" = 0 ] || return 0
  # Load libraries after state-directory preflight so fm-wake-lib never creates missing $STATE on dry-run scans.
  # shellcheck source=bin/fm-idle-reap-lib.sh
  . "$SCRIPT_DIR/fm-idle-reap-lib.sh"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  # shellcheck source=bin/fm-lease-lib.sh
  . "$SCRIPT_DIR/fm-lease-lib.sh"
  # shellcheck source=bin/fm-project-lock-lib.sh
  . "$SCRIPT_DIR/fm-project-lock-lib.sh"
  case "$TEARDOWN_STALL_SECS" in ''|*[!0-9]*|0*) TEARDOWN_STALL_SECS=$(fm_progress_quiet_secs) ;; esac
  fm_epoch_seconds_to NOW
  _REAP_LIBS_LOADED=1
}

usage() {
  sed -n '2,/^set -u$/s/^# \{0,1\}//p' "$0" | sed '$d'
}

die() {
  printf 'fm-idle-session-reap: %s\n' "$*" >&2
  exit 2
}

# Tab and newline would break the row format; a detail is also capped so one
# very long status line cannot flood the report.
clean_detail() {  # <text> -> single-line text on stdout
  local text=$1
  text=${text//$'\t'/ }
  text=${text//$'\n'/ }
  [ "${#text}" -le 240 ] || text="${text:0:240}..."
  printf '%s' "$text"
}

record_refusal() {  # <task-id> <status-line> <reason>
  local tmp
  mkdir -p "$REAP_DIR" 2>/dev/null || return 0
  tmp=$(mktemp "$REAP_DIR/.refused.XXXXXX" 2>/dev/null) || return 0
  if printf 'fm-idle-reap-refused-v1\n%s\n%s\n%s\n' "$NOW" "$2" "$(clean_detail "$3")" > "$tmp" \
    && chmod 0600 "$tmp" && mv -f -- "$tmp" "$REAP_DIR/$1.refused"; then
    :
  else
    rm -f -- "$tmp"
  fi
}

# A memo for a task whose record is gone describes nothing; drop it.
prune_refusals() {
  local memo id
  [ -d "$REAP_DIR" ] || return 0
  for memo in "$REAP_DIR"/*.refused; do
    [ -e "$memo" ] || continue
    id=${memo##*/}
    id=${id%.refused}
    [ -e "$STATE/$id.meta" ] || rm -f -- "$memo"
  done
}

ROWS=()
add_row() {  # <class> <task-id> <kind> <age> <detail>
  ROWS+=("$1"$'\t'"$2"$'\t'"$3"$'\t'"$4"$'\t'"$(clean_detail "$5")")
}

# A reap-ready row is superseded by the row for what teardown then did.
replace_reap_row() {  # <task-id>
  local row kept=()
  for row in "${ROWS[@]}"; do
    case "$row" in reap$'\t'"$1"$'\t'*) continue ;; esac
    kept+=("$row")
  done
  ROWS=()
  [ "${#kept[@]}" -eq 0 ] || ROWS=("${kept[@]}")
}

REAP_READY=()
REAP_READY_LINES=()

classify_task() {
  fm_idle_reap_classify "$FM_HOME" "$STATE" "$DATA" "$1"
  add_row "$IDLE_REAP_CLASS" "$1" "$IDLE_REAP_KIND" "$IDLE_REAP_AGE" "$IDLE_REAP_DETAIL"
  if [ "$IDLE_REAP_CLASS" = reap ]; then
    REAP_READY+=("$1")
    REAP_READY_LINES+=("$IDLE_REAP_LAST")
  fi
}

scan_all() {
  local meta id
  ROWS=()
  REAP_READY=()
  REAP_READY_LINES=()
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in
      ''|.*|*[!A-Za-z0-9._-]*) continue ;;
    esac
    classify_task "$id"
  done
}

print_rows() {
  local row
  [ "${#ROWS[@]}" -gt 0 ] || return 0
  for row in "${ROWS[@]}"; do
    printf '%s\n' "$row"
  done
}

publish_report() {
  local tmp
  mkdir -p "$REAP_DIR" 2>/dev/null || return 0
  tmp=$(mktemp "$REAP_DIR/.report.XXXXXX" 2>/dev/null) || return 0
  if { printf '# fm-idle-session-reap %s\n' "$NOW"; print_rows; } > "$tmp" \
    && chmod 0600 "$tmp" && mv -f -- "$tmp" "$REPORT"; then
    :
  else
    rm -f -- "$tmp"
  fi
}

# The first output line that names a refusal, or nothing.
first_refusal_line() {  # <teardown-output>
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      REFUSED*|error:*|refused*)
        printf '%s' "$line"
        return 0
        ;;
    esac
  done <<EOF
$1
EOF
}

reap_one() {  # <task-id> <status-line>
  local id=$1 last=$2 out rc=0 reason
  replace_reap_row "$id"
  out=$(FM_HOME="$FM_HOME" FM_IDLE_REAP_ADMISSION=1 \
    fm_run_progress "$TEARDOWN_STALL_SECS" "$TEARDOWN_BIN" "$id" </dev/null 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    rm -f -- "$REAP_DIR/$id.refused"
    add_row reaped "$id" - - "teardown completed"
    return 0
  fi
  if [ "$rc" -eq "$FM_LEASE_REFUSE_EXIT" ]; then
    add_row lease-skipped "$id" - - "another supervision actor holds the task lease"
    return 0
  fi
  if [ "$rc" -eq "$FM_PROJECT_LOCK_BUSY_EXIT" ]; then
    add_row lock-skipped "$id" - - "teardown asked to be retried: another operation holds or is queued for the task's project lock, or a no-mistakes read it needs went silent"
    return 0
  fi
  # The first line that names a refusal is the reason; fall back to the last
  # output line, then to the exit status.
  reason=$(first_refusal_line "$out")
  [ -n "$reason" ] || reason=${out##*$'\n'}
  [ -n "$reason" ] || reason="exit status $rc"
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    if fm_teardown_return_pending "$STATE" "$id"; then
      add_row teardown-timeout "$id" - - "teardown made no output or CPU progress for ${TEARDOWN_STALL_SECS}s; its pool slot return is pending and the next sweep retries it"
      return 0
    fi
    add_row teardown-timeout "$id" - - "teardown made no output or CPU progress for ${TEARDOWN_STALL_SECS}s"
  else
    add_row teardown-refused "$id" - - "$reason"
  fi
  record_refusal "$id" "$last" "$reason"
}

cmd_scan() {
  [ -d "$STATE" ] || die "state directory not found: $STATE"
  load_reap_libs
  scan_all
  print_rows
}

cmd_janitor_scan() {
  local meta id kind
  [ -d "$STATE" ] || die "state directory not found: $STATE"
  load_reap_libs
  ROWS=()
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in
      ''|.*|*[!A-Za-z0-9._-]*) continue ;;
    esac
    kind=$(fm_meta_get "$meta" kind)
    [ -n "$kind" ] || kind=ship
    fm_janitor_classify "$FM_HOME" "$STATE" "$DATA" "$id"
    add_row "$JANITOR_CLASS" "$id" "$kind" "$JANITOR_AGE" "$JANITOR_REASON"
  done
  print_rows
}

cmd_reap() {
  local i started=0 row jid jclass jdetail rest
  local -a janitor_candidates=()
  [ -d "$STATE" ] || die "state directory not found: $STATE"
  load_reap_libs
  fm_lock_try_acquire "$LOCK" || exit 0
  trap 'fm_lock_release "$LOCK"' EXIT
  prune_refusals
  scan_all
  if [ "${#REAP_READY[@]}" -gt 0 ]; then
    for i in "${!REAP_READY[@]}"; do
      [ "$started" -lt 3 ] || break
      started=$((started + 1))
      reap_one "${REAP_READY[$i]}" "${REAP_READY_LINES[$i]}"
    done
  fi
  for row in "${ROWS[@]+"${ROWS[@]}"}"; do
    case "$row" in
      awaiting-merge$'\t'*|awaiting-pipeline$'\t'*|scout-noreport$'\t'*)
        jid=${row#*$'\t'}
        jid=${jid%%$'\t'*}
        [ -n "$jid" ] && janitor_candidates+=("$jid")
        ;;
    esac
  done
  fm_janitor_sweep "$FM_HOME" "$STATE" "$DATA" ${janitor_candidates[@]+"${janitor_candidates[@]}"}
  for row in "${JANITOR_RESULTS[@]+"${JANITOR_RESULTS[@]}"}"; do
    jclass=${row%%$'\t'*}
    rest=${row#*$'\t'}
    jid=${rest%%$'\t'*}
    jdetail=${rest#*$'\t'}
    add_row "$jclass" "$jid" - - "$jdetail"
  done
  publish_report
  print_rows
}

case "${1:-}" in
  scan) [ "$#" -eq 1 ] || die "usage: fm-idle-session-reap.sh scan|janitor-scan|reap"; cmd_scan ;;
  janitor-scan) [ "$#" -eq 1 ] || die "usage: fm-idle-session-reap.sh scan|janitor-scan|reap"; cmd_janitor_scan ;;
  reap) [ "$#" -eq 1 ] || die "usage: fm-idle-session-reap.sh scan|janitor-scan|reap"; cmd_reap ;;
  -h|--help) usage ;;
  *) die "usage: fm-idle-session-reap.sh scan|janitor-scan|reap" ;;
esac
