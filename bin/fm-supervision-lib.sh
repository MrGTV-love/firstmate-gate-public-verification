# shellcheck shell=bash
# Shared "supervision needed" predicate.
# Usage: . bin/fm-supervision-lib.sh
#
# Reports whether a firstmate home needs supervision (fm_supervision_status
# below is the single owner of that condition set). It is sourced on its own by
# hosts that only ask that question (bin/fm-dsh-primary.sh, the opencode
# plugin), so it reads no watcher beacon and needs no other library.
# Whether anything is actually supervising is bin/fm-supervision-liveness-lib.sh's
# verdict.

# fm_supervision_status <state-dir>
# Populates, for the state dir at $1:
#   FM_SUP_IN_FLIGHT      count of state/*.meta (in-flight tasks)
#   FM_SUP_SOURCES        count of registered process-to-event sources, not counting the
#                         standing process pile-up detector
#   FM_SUP_CHECKS         count of registered custom checks: a state/<id>.check.sh
#                         with the state/<id>.check-trust binding that
#                         bin/fm-check-register.sh writes. Task PR polls carry no
#                         such binding and are torn down with their task, and the
#                         relay shim keeps its own trust path, so neither counts
#                         here. Presence of the binding is the whole test: whether
#                         those bytes are still the registered ones is the check
#                         sweep's call at execution time, and a home whose check
#                         no longer validates needs the watcher precisely so the
#                         sweep can report the rejection instead of going quiet.
#   FM_SUP_NEEDED         true/false - in-flight work, an X-mode relay poll, a
#                         registered event source (a source is a wait on an
#                         external process, not a task, so it has no metadata),
#                         or a registered custom check or unread wake
#   FM_SUP_QUEUE_PENDING  true/false - state/.wake-queue has unread records
# Always returns 0; callers read the vars, or use fm_supervision_needed below.
fm_supervision_status() {
  local state=$1 meta source check id adapter owner
  FM_SUP_IN_FLIGHT=0
  FM_SUP_NEEDED=false
  FM_SUP_QUEUE_PENDING=false

  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    FM_SUP_IN_FLIGHT=$((FM_SUP_IN_FLIGHT + 1))
  done
  FM_SUP_SOURCES=0
  for source in "$state"/procevent/*.source; do
    [ -e "$source" ] || continue
    # The standing process pile-up detector (bin/fm-procevent-proc.sh) restarts
    # itself and waits on nothing a session must be present for, so it alone
    # never makes an otherwise idle home need a watcher.
    adapter='' owner=''
    { IFS= read -r adapter; IFS= read -r owner; } 2>/dev/null < "$source" || :
    [ "$adapter" != adapter=proc ] || [ "$owner" = owner=extension ] || continue
    FM_SUP_SOURCES=$((FM_SUP_SOURCES + 1))
  done
  FM_SUP_CHECKS=0
  for check in "$state"/*.check.sh; do
    [ -e "$check" ] || continue
    id=${check##*/}
    id=${id%.check.sh}
    if [ "$id" = x-watch ]; then
      continue
    fi
    [ -e "$state/$id.check-trust" ] || continue
    FM_SUP_CHECKS=$((FM_SUP_CHECKS + 1))
  done
  # A terminal source can retire before its final result is handled. Unread
  # wakes still need delivery even after the last producer disappears.
  [ -s "$state/.wake-queue" ] && FM_SUP_QUEUE_PENDING=true
  if [ "$FM_SUP_IN_FLIGHT" -gt 0 ] \
    || [ -f "$state/x-watch.check.sh" ] \
    || [ "$FM_SUP_SOURCES" -gt 0 ] \
    || [ "$FM_SUP_CHECKS" -gt 0 ] \
    || [ "$FM_SUP_QUEUE_PENDING" = true ]; then
    FM_SUP_NEEDED=true
  fi

  return 0
}

# fm_agy_repair_budget_charge <state-dir>
# Charge one agy supervision repair continuation against state/.turnend-blocks.
# Exit 1 when FM_TURNEND_MAX_BLOCKS (default 3) is spent or the charge cannot be
# recorded. Requires bin/fm-wake-lib.sh for its lock.
fm_agy_repair_budget_charge() {
  local file=$1/.turnend-blocks max=${FM_TURNEND_MAX_BLOCKS:-3} spent rc=1
  case "$max" in ''|*[!0-9]*|0) max=3 ;; esac
  mkdir -p "$1" 2>/dev/null || true
  fm_lock_acquire_wait "$file.lock" || return 1
  spent=$(cat "$file" 2>/dev/null || printf '0')
  case "$spent" in ''|*[!0-9]*) spent=0 ;; esac
  if [ "$spent" -lt "$max" ] \
    && { printf '%s\n' "$(($(fm_agy_repair_budget_seq "$1") + 1))" > "$file.seq"; } 2>/dev/null \
    && { printf '%s\n' "$((spent + 1))" > "$file"; } 2>/dev/null; then
    rc=0
  fi
  fm_lock_release "$file.lock"
  return "$rc"
}

# fm_agy_repair_budget_seq <state-dir>
# Print the count of charges ever recorded. Capture it before launching an arm
# and pass it to the resets driven by that arm's output.
fm_agy_repair_budget_seq() {
  local seq
  seq=$(cat "$1/.turnend-blocks.seq" 2>/dev/null || printf '0')
  case "$seq" in ''|*[!0-9]*) seq=0 ;; esac
  printf '%s\n' "$seq"
}

# fm_agy_repair_budget_reset_when <state-dir> <predicate> [args...]
# Clear the agy repair budget when the predicate holds, evaluated while holding
# the budget lock so no charge lands between the observation and the reset.
# Requires bin/fm-wake-lib.sh for its lock.
fm_agy_repair_budget_reset_when() {
  local file=$1/.turnend-blocks
  shift
  [ -e "$file" ] || return 0
  fm_lock_acquire_wait "$file.lock" || return 0
  ! "$@" || rm -f "$file" 2>/dev/null || true
  fm_lock_release "$file.lock"
}

# fm_agy_not <predicate> [args...]
fm_agy_not() {
  ! "$@"
}

fm_agy_repair_budget_seq_is() {  # <state-dir> <seq>
  [ "$(fm_agy_repair_budget_seq "$1")" = "$2" ]
}

# fm_agy_repair_budget_reset_if_unchanged <state-dir> <seq>
# Clear the agy repair budget unless a charge landed after <seq> was captured.
# Requires bin/fm-wake-lib.sh.
fm_agy_repair_budget_reset_if_unchanged() {
  fm_agy_repair_budget_reset_when "$1" fm_agy_repair_budget_seq_is "$1" "$2"
}

# fm_agy_repair_budget_reset_if_healthy <state-dir> <watch> <grace> <home>
# Clear a charged agy repair budget when a healthy watcher is verified.
# Requires bin/fm-wake-lib.sh.
fm_agy_repair_budget_reset_if_healthy() {
  fm_agy_repair_budget_reset_when "$1" fm_watcher_healthy "$@"
}

# fm_agy_repair_budget_verify_healthy <state-dir> <watch> <grace> <home>
# Verify a healthy watcher and clear the agy repair budget in one locked step.
# Exit 1 when the watcher is not healthy, the lock is not acquired within about a
# second, or the budget cannot be cleared. Requires bin/fm-wake-lib.sh.
fm_agy_repair_budget_verify_healthy() {
  local file=$1/.turnend-blocks rc=0
  fm_lock_acquire_wait "$file.lock" 1 || return 1
  { fm_watcher_healthy "$@" && rm -f "$file" 2>/dev/null; } || rc=1
  fm_lock_release "$file.lock"
  return "$rc"
}

# fm_agy_repair_budget_reset_if_armed <state-dir> <seq> <arm-output-file>
# Clear the agy repair budget when a buffered arm output records a verified
# watcher and no charge landed since <seq>, captured before that arm launched.
# bin/fm-watch-arm.sh resets at its own verification point.
# Requires bin/fm-wake-lib.sh.
fm_agy_repair_budget_reset_if_armed() {
  grep -Eq '^watcher: (started|attached) .* \(beacon (fresh|[0-9]+s)\)' "$3" 2>/dev/null || return 0
  fm_agy_repair_budget_reset_if_unchanged "$1" "$2"
}

# fm_supervision_needed <state-dir>
# Exit 0 (true) exactly when the home needs a watcher.
fm_supervision_needed() {
  fm_supervision_status "$1"
  [ "$FM_SUP_NEEDED" = true ]
}
