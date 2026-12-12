#!/usr/bin/env bash
# fm-task-inbox-lib.sh - the per-task steering inbox: durable records plus a
# bounded record-specific doorbell.
#
# ONE owner of the steering-inbox contract: the record format, sequence
# allocation, the idempotent re-enqueue dedup, the handled/ acknowledgement,
# the self-describing doorbell line, and the watcher's re-ring ladder policy.
# bin/fm-send.sh writes and rings locally, the host-local remote steer leg
# (bin/fm-remote-secondmate-control.sh cmd_send) writes idempotently and rings
# on the remote host, bin/fm-watch.sh polls and re-rings, and the brief
# scaffold (bin/fm-brief.sh) tells the worker how to read and acknowledge;
# none of them restates the format.
#
# Design (captain-adopted, data/fm-send-reliability-reframe-s1/report.md): the
# payload moves to the filesystem, which is reliable; the terminal carries only
# a short doorbell naming the inbox and exact record, never its payload. While
# the endpoint remains available, ringing that same record again is free.
# A duplicate doorbell is a no-op when its named record is already handled;
# a swallowed doorbell is detected by the absence of acknowledgement and
# re-rung on a bounded schedule.
# A positively dead or missing endpoint bypasses that schedule without being
# typed into, and its unhandled record surfaces through the ordinary stale wake
# into stuck-crewmate-recovery.
# Each doorbell requests only its named record, after earlier records have
# been acknowledged. At checkpoints, workers list the inbox but read only
# announced records and report unannounced survivors for re-delivery.
# Launch and relaunch prompts announce surviving records individually in
# numeric order.
#
# Layout under <state-dir>:
#   <task>.inbox/NNN.msg       one durable steer, numeric sequence, atomic rename
#   <task>.inbox/handled/      the worker's `mv` here IS the acknowledgement
#   <task>.inbox/.seq.lock     serializes sequence allocation across writers
#                              (the session and the away daemon)
#   <task>.inbox/.ring-state   watcher re-ring ladder: "<msg>\t<count>\t<epoch>"
#   <task>.inbox/.busy-state   consecutive busy deferrals: "<msg>\t<count>"
#   <task>.inbox/.escalated    oldest-message name already surfaced as stale,
#                              so later polls suppress another escalation
#   <task>.inbox/.retry-ring   record names still owed one fire-and-forget retry
#                              ring, one name per line (fm_task_inbox_mark_retry)
#
# Record format (fm_task_inbox_write / fm_task_inbox_body):
#   schema=fm-task-inbox.v1
#   at=<utc timestamp>
#   delivery=fire-and-forget   present only when the re-ring ladder must ignore it
#                              (it still gets one retry ring; see below)
#   --
#   <exact message text; newlines are legal; a marked secondmate request keeps
#    its from-firstmate marker and corr token verbatim in this body>
#
# Sequence numbers are never reused within a task: allocation scans both the
# inbox root and handled/, so a message is processed at most once per worker
# lifetime even if every doorbell is duplicated. Concurrent writers serialize
# on .seq.lock; the worst racing outcome is ordering, never loss.
#
# Re-ring ladder (fm_task_inbox_due_action): an unhandled message older than
# FM_TASK_INBOX_GRACE_SECS is due one delivery attempt per grace period; an
# attempt may ring or be skipped to protect another draft in a proven pending
# composer; an unsubmitted copy of this doorbell is retried. After
# FM_TASK_INBOX_RING_MAX attempts without an acknowledgement it escalates. The
# caller owns the busy and recovery-grade endpoint checks: due actions deferred
# by a busy pane consume a separate durable consecutive-poll budget,
# FM_TASK_INBOX_BUSY_MAX. At that bound the same escalation path surfaces a
# stuck-busy reason without typing. A non-busy due check or acknowledgement resets
# this budget. Fire-and-forget retries remain outside escalation. A positively
# dead or missing endpoint skips delivery and the ladder and escalates directly.
# This library owns the schedule, durable budgets, and escalation marker.
# If delivery-attempt or busy-deferral bookkeeping fails while the record remains unhandled,
# the caller surfaces that failure instead of retrying silently; a concurrently
# removed inbox is a quiet no-op. Escalation deliberately queues the wake before
# writing the deduplication marker: normal polls surface a message once, while a
# crash or marker failure may produce a rare duplicate rather than silently lose
# a wake.
#
# Retry ring (fm_task_inbox_mark_retry): unless config/wait-no-turns-off is
# present. A fire-and-forget record never enters the ladder, but when
# fm-send's ring at enqueue did not land
# (fm_task_inbox_ring returned 1 or 2) it marks the record, and one grace after
# that record's publication the due action is `retry`: once the worker has no open decision of its own,
# the watcher rings once more and spends the mark
# whatever the result, so the record never rings a third time and never
# escalates. A waiting worker does not poll its inbox (bin/fm-brief.sh), so
# without this retry a missed doorbell leaves the record unannounced until
# explicit re-delivery or launch/relaunch. Retries and ordinary records ring
# in numeric order, and an acknowledged record drops its mark. The remote
# steer leg has no watcher ladder and owes no retry.
#
# Inbox names containing bytes outside printable ASCII are unsupported. The
# doorbell refuses them rather than sending terminal control bytes to a pane.
#
# fm_task_inbox_ring requires bin/fm-backend.sh's dispatch (sourced below); the
# other helpers are dependency-light. Sourced by bin/fm-send.sh, bin/fm-watch.sh,
# and tests. No side effects on source beyond its sourced libraries.
#
# Tunables (env):
#   FM_TASK_INBOX_GRACE_SECS   default 90; delivery-attempt grace and spacing
#   FM_TASK_INBOX_RING_MAX     default 3; delivery attempts before escalation
#   FM_TASK_INBOX_BUSY_MAX     default 2; consecutive busy-deferred due polls before escalation

_FM_TASK_INBOX_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
# These dependencies are canonical lint roots in their own right. Keep them as
# analysis boundaries here so ShellCheck's external-source traversal does not
# recursively duplicate the full backend graph for every inbox consumer.
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-backend.sh"

FM_TASK_INBOX_SCHEMA='fm-task-inbox.v1'
FM_TASK_INBOX_GRACE_DEFAULT=90
FM_TASK_INBOX_RING_MAX_DEFAULT=3
FM_TASK_INBOX_BUSY_MAX_DEFAULT=2
FM_TASK_INBOX_LOCK_WAIT_DEFAULT=5

fm_task_inbox_grace_secs() {
  local g=${FM_TASK_INBOX_GRACE_SECS:-$FM_TASK_INBOX_GRACE_DEFAULT}
  case "$g" in ''|*[!0-9]*) g=$FM_TASK_INBOX_GRACE_DEFAULT ;; esac
  printf '%s' "$g"
}

fm_task_inbox_ring_max() {
  local m=${FM_TASK_INBOX_RING_MAX:-$FM_TASK_INBOX_RING_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_RING_MAX_DEFAULT ;; esac
  printf '%s' "$m"
}

fm_task_inbox_busy_max() {
  local m=${FM_TASK_INBOX_BUSY_MAX:-$FM_TASK_INBOX_BUSY_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT ;; esac
  # Check the length before numeric comparison so oversized input cannot overflow.
  if [ "${#m}" -gt 9 ] || [ "$m" -eq 0 ]; then
    m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT
  fi
  printf '%s' "$m"
}

# Persist before returning the new count, so a fresh watcher continues the same
# bounded wait. A removed or acknowledged record is a quiet no-op.
fm_task_inbox_record_busy() {  # <state-dir> <task-id> <record-path>
  local dir base previous count
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  { IFS=$(printf '\t') read -r previous count < "$dir/.busy-state"; } 2>/dev/null || true
  [ "${previous:-}" = "$base" ] || count=0
  case "${count:-}" in ''|*[!0-9]*) count=0 ;; esac
  [ -f "$3" ] || { printf '0'; return 0; }
  count=$((count + 1))
  if ! { printf '%s\t%s\n' "$base" "$count" > "$dir/.busy-state"; } 2>/dev/null; then
    [ -f "$3" ] || { printf '0'; return 0; }
    return 1
  fi
  printf '%s' "$count"
}

fm_task_inbox_clear_busy() {  # <state-dir> <task-id>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  rm -f "$dir/.busy-state" 2>/dev/null
}

fm_task_inbox_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox' "$1" "$2"
}

fm_task_inbox_handled_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox/handled' "$1" "$2"
}

# Numeric sequence of one record basename, or fail for a non-record name.
fm_task_inbox_seq_of() {  # <basename>
  local n=${1%.msg}
  [ "$n" != "$1" ] || return 1
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$((10#$n))"
}

# Next unused sequence, scanning the inbox root AND handled/ so an
# acknowledged sequence is never reissued. Caller must hold .seq.lock.
fm_task_inbox_next_seq() {  # <inbox-dir>
  # No command substitution per record: a long-lived secondmate inbox holds
  # well over a thousand records, so a per-record subshell dominated .seq.lock
  # hold time. Keep the exact fm_task_inbox_seq_of stem rule inline.
  local dir=$1 max=0 d f n
  for d in "$dir" "$dir/handled"; do
    for f in "$d"/*.msg; do
      [ -e "$f" ] || continue
      n=${f##*/}
      n=${n%.msg}
      case "$n" in ''|*[!0-9]*) continue ;; esac
      n=$((10#$n))
      [ "$n" -le "$max" ] || max=$n
    done
  done
  printf '%03d' "$((max + 1))"
}

fm_task_inbox_lock_acquire() {  # <lock-path>
  local lock=$1 wait=${FM_TASK_INBOX_LOCK_WAIT_SECS:-$FM_TASK_INBOX_LOCK_WAIT_DEFAULT}
  local deadline probe
  case "$wait" in ''|*[!0-9]*) wait=$FM_TASK_INBOX_LOCK_WAIT_DEFAULT ;; esac
  probe=$(mktemp "${lock%/*}/.lock-probe.XXXXXX") || return 1
  rm -f "$probe" || return 1
  if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    fm_lock_try_create "$lock" && return 0
  fi
  deadline=$(( $(date +%s) + wait ))
  while ! fm_lock_try_acquire "$lock"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.1
  done
}

# Write one record into the next sequence slot: temp-write, then atomic
# rename. Prints the record path. Caller must hold .seq.lock.
_fm_task_inbox_write_record_locked() {  # <inbox-dir> <text> [delivery-mode]
  local dir=$1 text=$2 delivery_mode=${3:-} seq tmp rec status=0
  seq=$(fm_task_inbox_next_seq "$dir")
  rec="$dir/$seq.msg"
  tmp=$(mktemp "$dir/.staging.XXXXXX") || return 1
  {
    printf 'schema=%s\n' "$FM_TASK_INBOX_SCHEMA"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    [ "$delivery_mode" != fire-and-forget ] || printf 'delivery=fire-and-forget\n'
    printf -- '--\n'
    printf '%s' "$text"
  } > "$tmp" || status=1
  if [ "$status" -ne 0 ] || ! mv "$tmp" "$rec"; then
    rm -f "$tmp"
    return 1
  fi
  printf '%s' "$rec"
}

# Durably enqueue one steer: temp-write, then atomic rename into the next
# sequence slot. Prints the record path. Fails without a partial record.
fm_task_inbox_write() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock rec status=0
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# Append NUL-terminated paths of direct .msg files in <dir> containing
# <first-line> as a fixed byte string; return 2 on any grep error.
_fm_task_inbox_grep_dir() {  # <dir> <first-line> <out-file>
  local d=$1 first=$2 out=$3 f r rc=0 chunk=()
  for f in "$d"/*.msg; do
    [ -e "$f" ] || continue
    chunk+=("$f")
    if [ "${#chunk[@]}" -ge 500 ]; then
      LC_ALL=C grep -lFa --null -e "$first" -- "${chunk[@]}" >> "$out" 2>/dev/null; r=$?
      [ "$r" -le 1 ] || rc=2
      chunk=()
    fi
  done
  if [ "${#chunk[@]}" -gt 0 ]; then
    LC_ALL=C grep -lFa --null -e "$first" -- "${chunk[@]}" >> "$out" 2>/dev/null; r=$?
    [ "$r" -le 1 ] || rc=2
  fi
  return "$rc"
}

# Candidate records for the dedup scan, inbox root first and handled/ second,
# each in name order. A record can equal <text> only if it holds <text>'s first
# line, so fixed-string grep narrows a thousand-record history to matching
# files before the exact in-process byte check runs. Reading inbox root before
# handled/ in two separate passes, together with handled/ fallback in the mode
# and body readers, preserves visibility when a worker moves a record into
# handled/ without .seq.lock during the scan. Any grep or scratch-file failure,
# or an empty first line, falls back to all direct .msg records in both
# directories.
# Paths travel as array elements and NUL-delimited records so state paths
# containing newlines stay intact.
_fm_task_inbox_dedup_candidates() {  # <inbox-dir> <text> <scratch-file>
  local dir=$1 scratch=$3 first=${2%%$'\n'*} f
  _fm_task_inbox_cands=()
  if [ -n "$first" ]; then
    if { : > "$scratch"; } 2>/dev/null \
      && _fm_task_inbox_grep_dir "$dir" "$first" "$scratch" \
      && _fm_task_inbox_grep_dir "$dir/handled" "$first" "$scratch"; then
      while IFS= read -r -d '' f; do
        _fm_task_inbox_cands+=("$f")
      done < "$scratch"
      return 0
    fi
    _fm_task_inbox_cands=()
  fi
  for f in "$dir"/*.msg "$dir/handled"/*.msg; do
    case "${f##*/}" in '*.msg') [ -e "$f" ] || continue ;; esac
    _fm_task_inbox_cands+=("$f")
  done
}

# Compare the bytes of <file> against <want-text> with builtins only (0 exact
# match, 1 mismatch or NUL byte).
_fm_task_inbox_file_equals() {  # <file> <want-text>
  local got LC_ALL=C
  if IFS= read -r -d '' got < "$1"; then
    return 1
  fi
  [ "$got" = "$2" ]
}

# Durably enqueue one steer at most once: when a record with the exact same
# body already exists - unhandled or already acknowledged in handled/ - no new
# record is written and the existing record's path is printed instead.
# This is the enqueue primitive for a transport that can fail with completion
# unknown (the remote steer leg over ssh): the caller's safe recovery is to run
# the same enqueue again, and this dedup is what makes the re-run land on the
# same record instead of a duplicate the worker would act on twice. Two
# distinct logical requests never collapse in practice because a marked
# secondmate request embeds a per-request correlation token in its body. The
# local plane keeps plain fm_task_inbox_write: its outcome is synchronous, so
# a repeated identical local steer is a deliberate new instruction.
fm_task_inbox_write_idempotent() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock cand have f rec='' frc brc status=0
  local _fm_task_inbox_skip_nul=1 _fm_task_inbox_cands
  _fm_task_inbox_cands=()
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  if cand=$(mktemp "$dir/.dedup.XXXXXX") && have=$(mktemp "$dir/.dedup.XXXXXX"); then
    _fm_task_inbox_dedup_candidates "$dir" "$text" "$cand"
    for f in ${_fm_task_inbox_cands[@]+"${_fm_task_inbox_cands[@]}"}; do
      [ -n "$f" ] || continue
      if [ ! -e "$f" ]; then
        [ "${f%/*}" = "$dir" ] || continue
        f="$dir/handled/${f##*/}"
        [ -e "$f" ] || continue
      fi
      frc=0
      fm_task_inbox_is_fire_and_forget "$f" || frc=$?
      [ "$frc" -le 1 ] || continue
      if [ "$delivery_mode" = fire-and-forget ]; then
        [ "$frc" -eq 0 ] || continue
      else
        [ "$frc" -eq 1 ] || continue
      fi
      brc=0
      fm_task_inbox_body "$f" > "$have" 2>/dev/null || brc=$?
      [ "$brc" -ne 3 ] || continue
      if [ "$brc" -ne 0 ]; then
        [ "${f%/*}" = "$dir" ] || continue
        f="$dir/handled/${f##*/}"
        brc=0
        fm_task_inbox_body "$f" > "$have" 2>/dev/null || brc=$?
        [ "$brc" -eq 0 ] || continue
      fi
      _fm_task_inbox_file_equals "$have" "$text" || continue
      [ ! -e "$dir/handled/${f##*/}" ] || f="$dir/handled/${f##*/}"
      rec=$f
      break
    done
    rm -f "$cand" "$have"
  else
    rm -f "${cand:-}" "${have:-}" 2>/dev/null || true
    status=1
  fi
  if [ "$status" -eq 0 ] && [ -z "$rec" ]; then
    rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fi
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# The exact enqueued text back out of a record, read with builtins when the
# body holds no NUL byte so the idempotent scan launches no process per record.
# A NUL-bearing body falls back to cat for external callers, but returns 3 when
# _fm_task_inbox_skip_nul is set so fm_task_inbox_write_idempotent skips it.
fm_task_inbox_body() {  # <record-path>
  local rec=$1 line body sep=0 nul=0 LC_ALL=C
  [ -f "$rec" ] || return 1
  {
    while IFS= read -r line; do
      if [ "$line" = -- ]; then
        sep=1
        if IFS= read -r -d '' body; then
          nul=1
        fi
        break
      fi
    done
  } 2>/dev/null < "$rec" || return 1
  [ "$sep" -eq 1 ] || return 1
  if [ "$nul" -eq 1 ]; then
    [ -z "${_fm_task_inbox_skip_nul:-}" ] || return 3
    _fm_task_inbox_body_with_nul "$rec"
    return $?
  fi
  printf '%s' "$body"
}

_fm_task_inbox_body_with_nul() {  # <record-path>
  local line
  while IFS= read -r line; do
    if [ "$line" = -- ]; then
      cat
      return 0
    fi
  done < "$1"
  return 1
}

# The self-describing doorbell names one exact record.
# Its omp hint selects full-byte, unrendered reads.
# It names the inbox by the literal "$FM_TASK_INBOX", which bin/fm-spawn.sh
# exports into every launch as the inbox's absolute path, so the worker can
# resolve it from its own environment even after losing its brief context.
# The `<task>.inbox/NNN.msg` reference comes first and remains usable with the
# brief's full inbox path for a worker launched before that export (see
# bin/fm-dod-lib.sh and bin/fm-brief.sh). No absolute path is printed,
# so the line's length never grows with the home's depth: a long line wraps
# past what a harness composer read can prove, and a Herdr submit then reports
# it did not reach the pane on every re-ring. The leading `: ` is the POSIX
# shell no-op, so the same line typed into a pane whose agent has exited (a
# bare shell) runs nothing; see the dead-pane note in the header. A
# non-printable inbox name fails without output so terminal controls never
# reach the pane's line discipline.
fm_task_inbox_doorbell_line() {  # <record-path>
  local dir=${1%/*} abs name quoted record=${1##*/} LC_ALL=C
  fm_task_inbox_seq_of "$record" >/dev/null || return 1
  abs=$(cd "$dir" 2>/dev/null && pwd) || abs=$dir
  abs=${abs%/handled}
  name=${abs##*/}
  case "$name" in
    ''|*[![:print:]]*) return 1 ;;
  esac
  quoted=$(printf '%s' "$name" | sed "s/'/'\\\\''/g")
  printf ": Firstmate instruction waiting: '%s/%s' in \"\$FM_TASK_INBOX\" - after earlier acks read only it, omp :raw - act, mv handled/." \
    "$quoted" "$record"
}

fm_task_inbox_doorbells() {  # <state-dir> <task-id>
  local dir f
  dir=$(fm_task_inbox_dir "$1" "$2")
  for f in "$dir"/*.msg; do
    [ -f "$f" ] || continue
    fm_task_inbox_seq_of "${f##*/}" >/dev/null || continue
    printf '%s\n' "${f##*/}"
  done | sort -n | while IFS= read -r f; do
    fm_task_inbox_doorbell_line "$dir/$f" || return 1
    printf '\n'
  done
}

# Ring the doorbell, best-effort: one endpoint-liveness pre-check, one advisory
# composer pre-check, then the backend's submit machinery with a minimal retry
# budget, verdict discarded.
# Returns 0 rang, 1 skipped because pending text or identified draft risk
# prevents submission (the watcher re-rings later), 2 the backend send failed,
# 3 skipped because the endpoint is positively dead or missing (nothing typed;
# recovery owns the record). No return value is delivery proof; the
# acknowledgement move is the only delivery signal.
# `pending-unproven` and ordinary `unknown` still ring: an unrecognized idle
# screen is advisory, while `unknown-draft` defers without typing.
# A pending composer holding exactly our own doorbell line is a previous ring
# whose Enter never landed, so on an agent not reported busy it is submitted
# rather than skipped; skipping it would block every later ring. On both paths
# a lost first Enter gets one confirmed retry.
fm_task_inbox_ring() {  # <backend> <target> <record-path> [expected-label]
  local backend=$1 target=$2 rec=$3 label=${4:-} line cstate verdict
  case "$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)" in
    dead|missing) return 3 ;;
  esac
  if ! line=$(fm_task_inbox_doorbell_line "$rec"); then
    return 2
  fi
  cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
  case "$cstate" in
    unknown-draft) return 1 ;;
    pending)
      fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" \
        && [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" != busy ] \
        || return 1
      fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || return 2
      sleep 0.3
      fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" || return 0
      fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || return 2
      return 0
      ;;
  esac
  # Accepted residual race: terminal input and Enter are separate delivery
  # steps, so an agent exiting after the liveness check could leave a bare
  # shell only a suffix; the `: ` prefix protects complete lines only. Do not
  # add process-bound atomic delivery here unless an incident reopens this.
  if ! verdict=$(fm_backend_send_text_submit "$backend" "$target" "$line" 2 0.4 0.3 "$label" 2>/dev/null); then
    return 2
  fi
  # The verdict is read only to report a failed keystroke; every other value
  # (empty, pending, unknown, ...) is deliberately ignored, never proof.
  [ "$verdict" != send-failed ] || return 2
  return 0
}

# Whether the composer's content, ignoring line wrapping, is exactly <line>.
fm_task_inbox_composer_holds() {  # <backend> <target> <line> [expected-label]
  local cap held
  fm_backend_source "$1" || return 1
  cap=$(fm_backend_capture "$1" "$2" "$FM_COMPOSER_CAPTURE_LINES" "${4:-}" 2>/dev/null) || return 1
  held=$(fm_composer_extract_selected_content styled=0 "$cap") || return 1
  [ -n "$held" ] && [ "$(printf '%s' "$held" | tr -d '[:space:]')" = "$(printf '%s' "$3" | tr -d '[:space:]')" ]
}

# Check whether <record-path> (or its handled/ twin if an unhandled record moved
# before or at open) carries delivery=fire-and-forget in its header. Returns 0
# when fire-and-forget, 1 when ordinary, and 2 when neither path could be opened.
fm_task_inbox_is_fire_and_forget() {  # <record-path>
  local target=$1 parent=${1%/*} cand line found
  for cand in "$target" "$parent/handled/${target##*/}"; do
    [ ! -d "$cand" ] || continue
    found=1
    if {
      while IFS= read -r line || [ -n "$line" ]; do
        [ "$line" != -- ] || break
        [ "$line" != delivery=fire-and-forget ] || found=0
      done
    } 2>/dev/null < "$cand"; then
      return "$found"
    fi
    [ "${parent##*/}" != handled ] || break
  done
  return 2
}

# Oldest escalation-tracked unhandled record, or fail when none is due.
fm_task_inbox_oldest_unhandled() {  # <state-dir> <task-id>
  local dir best='' best_n=0 f n
  dir=$(fm_task_inbox_dir "$1" "$2")
  for f in "$dir"/*.msg; do
    [ -e "$f" ] || continue
    fm_task_inbox_is_fire_and_forget "$f" && continue
    n=$(fm_task_inbox_seq_of "${f##*/}") || continue
    if [ -z "$best" ] || [ "$n" -lt "$best_n" ]; then
      best=$f
      best_n=$n
    fi
  done
  [ -n "$best" ] || return 1
  printf '%s' "$best"
}

fm_task_inbox_mark_retry() {  # <state-dir> <task-id> <record-path>
  local dir status=0
  dir=$(fm_task_inbox_dir "$1" "$2")
  fm_task_inbox_lock_acquire "$dir/.seq.lock" || return 1
  { printf '%s\n' "${3##*/}" >> "$dir/.retry-ring"; } 2>/dev/null || status=1
  fm_lock_release "$dir/.seq.lock"
  return "$status"
}

fm_task_inbox_clear_retry() {  # <state-dir> <task-id> <record-path>
  local dir base tmp status=0
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -e "$dir/.retry-ring" ] || return 0
  fm_task_inbox_lock_acquire "$dir/.seq.lock" || return 1
  if [ ! -e "$dir/.retry-ring" ]; then
    fm_lock_release "$dir/.seq.lock"
    return 0
  fi
  if tmp=$(mktemp "$dir/.retry-ring.XXXXXX"); then
    while IFS= read -r base; do
      [ "$base" = "${3##*/}" ] || printf '%s\n' "$base" || { status=1; break; }
    done < "$dir/.retry-ring" > "$tmp" || status=1
    if [ "$status" -ne 0 ]; then
      rm -f "$tmp"
    elif [ -s "$tmp" ]; then
      if ! mv "$tmp" "$dir/.retry-ring"; then
        rm -f "$tmp"
        status=1
      fi
    else
      rm -f "$tmp" "$dir/.retry-ring" || status=1
    fi
  else
    status=1
  fi
  fm_lock_release "$dir/.seq.lock"
  return "$status"
}

# The re-ring ladder decision for one task. Prints exactly one of:
#   quiet                     nothing due (healthy, within grace or spacing,
#                             or already escalated for the current oldest)
#   ring <record-path>        one doorbell re-ring is due
#   escalate <record-path> <count>   attempt budget spent; surface as stale
#   retry <record-path>       a fire-and-forget record's one retry ring is due
# An empty inbox also resets the ladder bookkeeping so the next message starts
# a fresh ladder.
fm_task_inbox_due_action() {  # <state-dir> <task-id>
  local dir oldest base now grace max ladder rec_base count last retry='' retry_n=0 n
  dir=$(fm_task_inbox_dir "$1" "$2")
  oldest=$(fm_task_inbox_oldest_unhandled "$1" "$2") || oldest=''
  if [ -z "$oldest" ]; then
    rm -f "$dir/.ring-state" "$dir/.escalated" "$dir/.busy-state" 2>/dev/null || true
  fi
  if [ ! -e "${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}/wait-no-turns-off" ] && [ -f "$dir/.retry-ring" ]; then
    while IFS= read -r base; do
      n=$(fm_task_inbox_seq_of "$base") || continue
      if [ ! -f "$dir/$base" ]; then
        fm_task_inbox_clear_retry "$1" "$2" "$dir/$base" || return 1
      elif [ -z "$retry" ] || [ "$n" -lt "$retry_n" ]; then
        retry=$base
        retry_n=$n
      fi
    done < "$dir/.retry-ring"
  fi
  if [ -n "$retry" ] && { [ -z "$oldest" ] || [ "$retry_n" -lt "$(fm_task_inbox_seq_of "${oldest##*/}")" ]; }; then
    if [ "$(fm_path_age "$dir/$retry")" -ge "$(fm_task_inbox_grace_secs)" ]; then
      printf 'retry %s' "$dir/$retry"
    else
      printf 'quiet'
    fi
    return 0
  fi
  if [ -z "$oldest" ]; then
    printf 'quiet'
    return 0
  fi
  base=${oldest##*/}
  grace=$(fm_task_inbox_grace_secs)
  if [ "$(fm_path_age "$oldest")" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  count=0
  last=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last <<EOF
$ladder
EOF
  if [ -n "$rec_base" ] && [ "$rec_base" != "$base" ]; then
    count=0
    last=0
  fi
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$(cat "$dir/.escalated" 2>/dev/null || true)" = "$base" ]; then
    printf 'quiet'
    return 0
  fi
  max=$(fm_task_inbox_ring_max)
  if [ "$count" -ge "$max" ]; then
    printf 'escalate %s %s' "$oldest" "$count"
    return 0
  fi
  now=$(date +%s)
  if [ "$((now - last))" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  printf 'ring %s' "$oldest"
}

# Advance the ladder after a delivery attempt. A failed ring or a composer-
# protected skip still consumes budget so neither an unreadable pane nor a
# permanently blocked composer can retry silently forever. A positively dead or
# missing endpoint never enters the ladder: the watcher escalates it directly.
# A concurrently removed inbox is a successful no-op; otherwise failure means
# the caller must surface the unwritable ladder while the record remains
# unhandled.
fm_task_inbox_record_ring() {  # <state-dir> <task-id> <record-path>
  local dir base ladder rec_base count last
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  count=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last <<EOF
$ladder
EOF
  [ "$rec_base" = "$base" ] || count=0
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  [ -d "$dir" ] || return 0
  if ! { printf '%s\t%s\t%s\n' "$base" "$((count + 1))" "$(date +%s)" > "$dir/.ring-state"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

# Mark the current oldest as escalated after its stale wake is durably queued,
# suppressing another wake on later polls. Wake-before-marker ordering favors
# at-least-once recovery: a crash or marker failure can cause a rare duplicate;
# stuck-crewmate-recovery owns the message from here.
fm_task_inbox_record_escalated() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -d "$dir" ] || return 0
  if ! { printf '%s\n' "${3##*/}" > "$dir/.escalated"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}
