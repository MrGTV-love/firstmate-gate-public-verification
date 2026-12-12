#!/usr/bin/env bash
# Shared durable wake queue and portable lock helpers.
# docs/watcher-continuity.md owns the recovery-episode state contract.
#
# Shared-helper locks publish diagnostic receipts as STATE/.lock-monitor.hold.*
# and .lock-monitor.wait.* files; successful release retires them, leaving the
# state tree as it found it. The watcher checks those receipts and adopts
# pre-upgrade locks in this home's state tree, without following directory links.
# A fixed 300s is the age limit for the measured fleet-ledger,
# watcher-down and wake-queue locks; every other lock reports only a dead or
# zombie owner that still blocks a live waiter on two consecutive checks
# (fm_lock_monitor_check). Each ownership episode reports once through a check
# wake. The observing watcher's own locks and the
# process-lifetime singletons state/.watch.lock and state/.supervise-daemon.lock
# are not reported; a dead or zombie owner of those is still reclaimed.
# It is an observation threshold, not permission to kill or reclaim anything.
# Alarm publication only creates uncontended queue/recovery locks; it never
# reclaims or waits for them. If those locks are unavailable, a .pending receipt
# holds the reason independently of the jammed queue and the watcher emits the
# check directly, bypassing queue-dependent pre-output callbacks. Successful
# output promotes that receipt to .alerted; interrupted output leaves it for the
# next check. Receipts retire with their ownership episode.
# A waiting acquire emits one stderr breadcrumb after 60s per observed owner;
# it has no new contention deadline. Waiter receipts count only this home's
# registered waiters; crashed waiter receipts are excluded by PID liveness.
# FM_LOCK_WAIT_TICK, when set, names a function each waiting iteration calls
# with <lock> <wait-start-SECONDS> <waiter-pid>; the watcher uses it to keep
# observing long-held locks during every lock wait it makes. An alarm that ends
# such a wait first settles any in-flight fm_wake_append row: appended if the
# queue lock is free, else (or while this process holds it) spilled to
# STATE/.wake-spill.<seq>. Every locked append replays spilled rows first, in
# order, and an append whose row was spilled mid-write replays it instead of
# writing it again, so none is dropped, duplicated or reordered.

# A caller that must never resurrect a removed or retired home's state directory
# (such as a detached refresh worker) exports FM_WAKE_REQUIRE_EXISTING_STATE=1
# before sourcing this library; sourcing then requires an existing STATE
# directory and fails closed without invoking mkdir -p.

FM_WAKE_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_WAKE_DEFAULT_ROOT="$(cd "$FM_WAKE_LIB_DIR/.." && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_WAKE_DEFAULT_ROOT}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-${STATE:-$FM_HOME/state}}"
FM_WAKE_QUEUE="${FM_WAKE_QUEUE:-$STATE/.wake-queue}"
FM_WAKE_QUEUE_LOCK="${FM_WAKE_QUEUE_LOCK:-$STATE/.wake-queue.lock}"
FM_LOCK_STALE_AFTER="${FM_LOCK_STALE_AFTER:-2}"
# shellcheck source=bin/fm-path-lib.sh
. "$FM_WAKE_LIB_DIR/fm-path-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$FM_WAKE_LIB_DIR/fm-secondmate-parent-lib.sh"
# Resolved once at source time: fm_pid_identity and fm_path_mtime run inside 0.2s
# confirm and 0.5s attach polls, and forking uname per call is a measurable cost on
# the platform (Git Bash/MSYS) that already pays the highest fork price.
_FM_UNAME=$(uname 2>/dev/null || echo unknown)
if [ "${FM_WAKE_REQUIRE_EXISTING_STATE:-0}" = 1 ]; then
  if [ ! -d "$STATE" ]; then
    printf 'fm-wake-lib: state directory is unavailable: %s\n' "$STATE" >&2
    if [ "${BASH_SOURCE[0]}" != "$0" ]; then
      return 1
    fi
    exit 1
  fi
else
  mkdir -p "$STATE"
fi

_fm_wake_require_status() {
  command -v status_observed_signature >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-status-wake-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-status-wake-lib.sh"
}

# Load the bounded-execution owner only for callers that use the presentation
# lock deadline. Most wake-library consumers need no timeout machinery.
_fm_wake_require_timeout() {
  command -v fm_run_timed >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-timeout-lib.sh"
}

# Pass a variable name to capture this frame's pid without forking it in $().
# On Bash 3.2, exec a child shell so its PPID identifies this frame, unlike $$.
fm_current_pid() {  # [output-variable]
  local fm_pid
  fm_pid=${BASHPID:-$(exec sh -c 'printf "%s\n" "$PPID"')} || return 1
  case "$fm_pid" in ''|*[!0-9]*|0) return 1 ;; esac
  if [ "$#" -gt 0 ]; then
    printf -v "$1" '%s' "$fm_pid"
  else
    printf '%s\n' "$fm_pid"
  fi
}

# Fork-free stand-in for `$(date +%s)` on the watcher, drain, and lock paths
# that read the clock every cycle.
# printf's %(...)T is a bash 4.2 builtin; stock macOS Bash 3.2 still forks date.
if [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then
  fm_epoch_seconds_to() { printf -v "$1" '%(%s)T' -1; }
else
  fm_epoch_seconds_to() { printf -v "$1" '%s' "$(date +%s)"; }
fi

fm_pid_alive() {
  local pid=$1 state proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  kill -0 "$pid" 2>/dev/null || return 1
  # kill -0 succeeds for an unreaped zombie, which cannot release its locks.
  # A Linux-compatible /proc stat names the state right after the comm field
  # without a fork; otherwise BSD and procps ps expose Z as the first stat
  # character. An absent or unreadable result is not proof of death: retain
  # the kill -0 verdict.
  if [ -r "$proc_root/$pid/stat" ]; then
    # comm may contain newlines and closing parentheses. Read through EOF,
    # not just its first physical line, and split after the final closing one.
    # The process can exit between the readability test and the read; the stat
    # then cannot be opened or read, and bash 5 leaves a declared-only variable
    # unset, which aborts a caller under set -u. Start empty, and let an empty
    # read ask kill -0 again, which says whether the process is still there.
    state=''
    { IFS= read -r -d '' state || :; } 2>/dev/null < "$proc_root/$pid/stat" || state=''
    [ -n "$state" ] || { kill -0 "$pid" 2>/dev/null; return; }
    case "$state" in *') '*) ;; *) return 0 ;; esac
    state=${state##*)}
    state=${state# }
    state=${state%% *}
  else
    state=$(ps -o stat= -p "$pid" 2>/dev/null) || return 0
    read -r state <<< "$state"
  fi
  case "$state" in Z*) return 1 ;; esac
  return 0
}

fm_lock_owner_alive() {
  local lockdir=$1 pid=$2 recorded identity
  fm_pid_alive "$pid" || return 1
  [ "${_fm_lock_identity_bound:-pid}" = identity ] || return 0
  recorded=$(cat "${3:-$lockdir/pid-identity}" 2>/dev/null) || return 1
  [ -n "$recorded" ] || return 1
  identity=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$identity" ] && [ "$identity" = "$recorded" ]
}

fm_pid_identity() {
  local pid=$1 out proc_root stat_line starttime cmdline_hex identity_key
  local -a stat_fields
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  # Prefer a Linux-compatible /proc when present: stat field 22 (starttime, clock ticks since boot) is
  # immune to the wall-clock steps that re-render the ps lstart fallback's date
  # (observed as WSL2 btime drift) and would evict a live watcher; combining the
  # full NUL-separated cmdline keeps PID reuse a mismatch even on a tick collision.
  # Git Bash/MSYS exposes these compatible files but its Cygwin ps rejects the
  # portable fallback's -o fields, so capability detection must not key on uname.
  if [ -r "$proc_root/$pid/stat" ] && [ -r "$proc_root/$pid/cmdline" ]; then
    stat_line=$(cat "$proc_root/$pid/stat" 2>/dev/null) || return 1
    # After the final comm delimiter, array index 19 is proc stat field 22.
    read -r -a stat_fields <<< "${stat_line##*)}"
    [ "${#stat_fields[@]}" -ge 20 ] || return 1
    starttime=${stat_fields[19]}
    case "$starttime" in
      ''|*[!0-9]*) return 1 ;;
    esac
    cmdline_hex=$(od -An -v -tx1 "$proc_root/$pid/cmdline" 2>/dev/null | tr -d '[:space:]') || return 1
    [ -n "$cmdline_hex" ] || return 1
    identity_key=proc-starttime
    [ "$_FM_UNAME" != Linux ] || identity_key=linux-starttime
    printf '%s=%s cmdline-hex=%s\n' "$identity_key" "$starttime" "$cmdline_hex"
    return 0
  fi
  # Pin LC_ALL=C so lstart's date format is locale-invariant: the identity is
  # written under one locale but re-read under the machine's ambient locale, which
  # would otherwise mismatch on a non-C locale (e.g. ko_KR) and reject a live watcher.
  # Pin COLUMNS wide so the command column is never cut to the ambient terminal
  # width: the identity is written from a wide shell but re-read inside a
  # narrow-COLUMNS hook, where a truncated command would likewise reject a live
  # watcher (issue #799). This mirrors fm_pending_reply_pid_identity, which pins the
  # same width for the same reason.
  # A confined worker's sandbox refuses to run setuid ps (exit 126); there
  # bin/fm-proc-info.py prints the same bytes from sysctl for this user's
  # processes, so their identities compare equal from either source. Another
  # user's argv cannot be read without setuid, so those identities differ.
  out=$(COLUMNS=10000 LC_ALL=C ps -p "$pid" -o lstart= -o command= 2>/dev/null)
  case $? in
    0) ;;
    126) out=$(python3 "$FM_WAKE_LIB_DIR/fm-proc-info.py" identity "$pid" 2>/dev/null) || return 1 ;;
    *) return 1 ;;
  esac
  [ -n "$out" ] || return 1
  # Strip each line's leading blanks in the shell instead of through a sed
  # process: this runs on every liveness probe. The loop covers a command that
  # itself holds a newline, so the result stays byte-identical to sed's.
  case "$out" in
    *$'\n'*)
      local ps_line ps_trimmed=''
      while IFS= read -r ps_line || [ -n "$ps_line" ]; do
        ps_trimmed="$ps_trimmed${ps_line#"${ps_line%%[![:space:]]*}"}"$'\n'
      done <<< "$out"
      printf '%s' "$ps_trimmed"
      ;;
    *) printf '%s\n' "${out#"${out%%[![:space:]]*}"}" ;;
  esac
}

fm_path_mtime() {
  if [ "$_FM_UNAME" = Darwin ]; then
    /usr/bin/stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

fm_path_age() {
  local path=$1 m now
  m=$(fm_path_mtime "$path") || { echo 999999; return; }
  fm_epoch_seconds_to now
  echo $(( now - m ))
}

# fm_poll_derived_grace [poll-seconds]
# Default guard-grace derivation: max(300, poll + 60).
# Defaults to $FM_POLL (fm-watch.sh's own poll env var) when no argument is
# given, so a caller with no independent notion of the poll cadence still
# derives the same default fm-watch.sh itself would use.
# docs/turnend-guard.md "Guard grace and the poll cadence" is the single owner
# of the rationale. Every FM_GUARD_GRACE default derives from this, spelled
# ${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}; bin/fm-lint.sh rejects a numeric
# grace default anywhere else in core bin/.
fm_poll_derived_grace() {
  local poll=${1:-${FM_POLL:-15}} margin=60 derived
  case "$poll" in ''|*[!0-9]*) poll=15 ;; esac
  derived=$((poll + margin))
  [ "$derived" -ge 300 ] || derived=300
  printf '%s\n' "$derived"
}

# fm_watcher_stale_grace [poll-seconds]
# How long a live watcher holder's beacon stays fresh before it reads as a slow
# cycle: FM_WATCHER_STALE_GRACE, else FM_GUARD_GRACE, else fm_poll_derived_grace.
# bin/fm-watch.sh's pre-claim check, bin/fm-watch-arm.sh and
# fm_watcher_stall_bound all read this one value, so the arm and the watcher it
# may start agree on "already running".
fm_watcher_stale_grace() {
  printf '%s\n' "${FM_WATCHER_STALE_GRACE:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace "${1:-}")}}"
}

# The watcher beacon (state/.last-watcher-beat) is touched by bin/fm-watch.sh
# every cycle. These two functions are the only readers of its age: every
# liveness decision compares through fm_watcher_beacon_fresh and every message
# prints fm_watcher_beacon_age. bin/fm-lint.sh rejects a beacon-age read
# anywhere else in core bin/.
#
# fm_watcher_beacon_fresh <state> [grace]
# True when the beacon exists, is not future-dated, and is younger than grace
# (default FM_GUARD_GRACE, else fm_poll_derived_grace).
fm_watcher_beacon_fresh() {
  local grace=${2:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}} age
  age=$(fm_path_age "$1/.last-watcher-beat")
  [ "$age" -ge 0 ] && [ "$age" -lt "$grace" ]
}

# fm_memory_health_claim <state> <interval>
# The root home's periodic host memory probe (bin/fm-mem-guard.sh probe) is due
# when now has reached the epoch in <state>/.memory-health-next; an absent or
# malformed file is due. A due claim advances that file to now + interval and
# succeeds; a call before the deadline fails and changes nothing. bin/fm-watch.sh
# and bin/fm-watchdog-check.sh are the two callers, so one deadline schedules the
# probe whether or not a session is live. The claim takes no lock: two callers
# racing within one write can both run a probe, which is harmless because the
# probe serializes its own alarm marker.
fm_memory_health_claim() {
  local file="$1/.memory-health-next" now next=0
  fm_epoch_seconds_to now
  if [ -r "$file" ]; then
    IFS= read -r next < "$file" || next=0
    case "$next" in ''|*[!0-9]*) next=0 ;; esac
  fi
  [ "$now" -ge "$next" ] || return 1
  printf '%s\n' "$((now + $2))" > "$file.tmp.$$" && mv -f "$file.tmp.$$" "$file"
}

# fm_watcher_beacon_age <state>
# Print the beacon's age in whole seconds. Prints nothing and fails when the
# beacon is absent or its mtime cannot be read.
fm_watcher_beacon_age() {
  local m now
  m=$(fm_path_mtime "$1/.last-watcher-beat") || return 1
  [ -n "$m" ] || return 1
  fm_epoch_seconds_to now
  printf '%s\n' "$((now - m))"
}

# fm_watch_poll_seconds [home] [config-dir]
# The watcher's poll interval when FM_POLL is unset (bin/fm-watch.sh applies
# FM_POLL first). A home's own config/watch-poll file wins when its first line
# is whole seconds from 1 to 240; an unreadable or out-of-range file is ignored
# rather than trusted. Otherwise a secondmate home polls every 30 seconds and
# every other home every 15. The 240 ceiling keeps poll + 60 at or under the
# 300-second guard-grace floor, so fm_poll_derived_grace (which cannot see this
# file) still derives the same grace in the guard, the arm and the watcher.
# docs/configuration.md "Watcher poll interval by home role" is the owner.
FM_WATCH_POLL_PRIMARY=15
FM_WATCH_POLL_SECONDMATE=30
FM_WATCH_POLL_CONFIG_MAX=240
fm_watch_poll_seconds() {
  local home=${1:-$FM_HOME} config=${2:-} value=
  [ -n "$config" ] || config="$home/config"
  if [ -f "$config/watch-poll" ] && [ ! -L "$config/watch-poll" ]; then
    IFS= read -r value < "$config/watch-poll" 2>/dev/null || true
    value=${value//[[:space:]]/}
    case "$value" in
      ''|*[!0-9]*) ;;
      *)
        value=$((10#$value))
        if [ "$value" -ge 1 ] && [ "$value" -le "$FM_WATCH_POLL_CONFIG_MAX" ]; then
          printf '%s\n' "$value"
          return 0
        fi
        ;;
    esac
  fi
  command -v fm_root_is_secondmate_home >/dev/null 2>&1 || {
    # shellcheck source=bin/fm-primary-scope-lib.sh
    . "$FM_WAKE_LIB_DIR/fm-primary-scope-lib.sh"
  }
  if fm_root_is_secondmate_home "$home"; then
    printf '%s\n' "$FM_WATCH_POLL_SECONDMATE"
  else
    printf '%s\n' "$FM_WATCH_POLL_PRIMARY"
  fi
}

# fm_watcher_stall_bound [poll-seconds]
# The no-progress interval for a live watcher holder: FM_WATCHER_STALL_BOUND,
# defaulting to 3x fm_watcher_stale_grace. Beacon age alone never ends a
# live, identity-matched holder; only when fm_progress_check (fm-timeout-lib.sh)
# proves its process tree and beacon made no progress for this interval does
# bin/fm-watch.sh evict that holder and bin/fm-watch-arm.sh stop following it,
# so both read this one definition.
fm_watcher_stall_bound() {
  local grace
  grace=$(fm_watcher_stale_grace "${1:-}")
  printf '%s\n' "${FM_WATCHER_STALL_BOUND:-$((grace * 3))}"
}

# fm_watcher_lock_unheld <state>
# True when the watcher lock or its symlinked owner directory is absent, or when
# the existing lock records no pid at all. Any non-empty pid remains held here;
# its syntax, liveness, ownership metadata, and identity are health concerns.
fm_watcher_lock_unheld() {
  local state=$1 lockdir pid
  lockdir="$state/.watch.lock"
  [ ! -e "$lockdir" ] && return 0
  [ ! -e "$lockdir/pid" ] && return 0
  pid=$(cat "$lockdir/pid" 2>/dev/null) || return 1
  [ -z "$pid" ]
}

FM_WATCHER_MATCHED_IDENTITY=
fm_watcher_lock_matches_pid() {
  local state=$1 watch_path=$2 pid=$3 home=${4:-$FM_HOME} lockdir lock_home lock_path lock_identity current_identity
  FM_WATCHER_MATCHED_IDENTITY=
  lockdir="$state/.watch.lock"
  lock_home=$(cat "$lockdir/fm-home" 2>/dev/null || true)
  lock_path=$(cat "$lockdir/watcher-path" 2>/dev/null || true)
  lock_identity=$(cat "$lockdir/pid-identity" 2>/dev/null || true)
  [ "$lock_home" = "$home" ] || return 1
  [ "$lock_path" = "$watch_path" ] || return 1
  [ -n "$lock_identity" ] || return 1
  current_identity=$(fm_pid_identity "$pid") || return 1
  [ "$current_identity" = "$lock_identity" ] || return 1
  FM_WATCHER_MATCHED_IDENTITY=$lock_identity
}

FM_WATCHER_HEALTHY_PID=
FM_WATCHER_HEALTHY_IDENTITY=
fm_watcher_healthy() {
  local state=$1 watch_path=$2 grace=${3:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}} home=${4:-$FM_HOME} lockdir pid identity
  FM_WATCHER_HEALTHY_PID=
  FM_WATCHER_HEALTHY_IDENTITY=
  lockdir="$state/.watch.lock"
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  fm_pid_alive "$pid" || return 1
  fm_watcher_lock_matches_pid "$state" "$watch_path" "$pid" "$home" || return 1
  identity=$FM_WATCHER_MATCHED_IDENTITY
  fm_watcher_beacon_fresh "$state" "$grace" || return 1
  # shellcheck disable=SC2034 # Read by callers after fm_watcher_healthy returns.
  FM_WATCHER_HEALTHY_PID=$pid
  # shellcheck disable=SC2034 # Read by callers after fm_watcher_healthy returns.
  FM_WATCHER_HEALTHY_IDENTITY=$identity
  return 0
}

# fm_watcher_healthy above is the PID-STRICT primitive: true only when a live,
# identity-matched watcher PROCESS holds this home's lock with a fresh beacon. The
# arm layer (bin/fm-watch-arm.sh, bin/fm-claude-stop-autoarm.sh) needs exactly
# that - it decides whether to start, attach to, or replace a real watcher
# process, so a leftover beacon must never satisfy it. It is also the watcher
# row of the owner table in bin/fm-supervision-liveness-lib.sh, whose
# fm_supervision_liveness verdict every guard and consumer reads.

# fm_supervision_model
# Print the supervision model of this home's PRIMARY harness:
#   autoarm     Claude's Stop-hook auto-arm and Cursor's stop-hook park.
#               docs/watcher-continuity.md owns Claude handling succession;
#               docs/turnend-guard.md owns the model-aware verdict's limits.
#   extension   Pi (and pi-signed): .pi/extensions/fm-primary-pi-watch.ts owns
#               continuity. It tears the watcher down on every actionable wake and
#               spawns the replacement itself, so a genuinely unheld singleton lock
#               is healthy during that hand-off only with extension ownership and a
#               fresh beacon. Any held but unhealthy lock remains down.
#   persistent  every other harness (codex foreground checkpoint, opencode/grok
#               background arm, tmux, unknown): the watcher runs as a tracked live
#               process, so a live identity-matched pid is the real liveness signal.
# FM_SUPERVISION_MODEL overrides detection (tests, and callers that already know
# the harness). Otherwise bin/fm-harness.sh is the single detection owner, so this
# stays consistent with the harness-specific repair line the guards already emit.
fm_supervision_model() {
  local harness
  case "${FM_SUPERVISION_MODEL:-}" in
    autoarm|extension|persistent) printf '%s\n' "$FM_SUPERVISION_MODEL"; return 0 ;;
  esac
  harness=$("$FM_WAKE_LIB_DIR/fm-harness.sh" 2>/dev/null || printf unknown)
  case "$harness" in
    claude|cursor|agy) printf 'autoarm\n' ;;
    pi|pi-signed|omp) printf 'extension\n' ;;
    *) printf 'persistent\n' ;;
  esac
}

# Pi primary supervision evidence. The Pi extensions record, in their state
# markers, the exact build they loaded and the session process that loaded it, so
# "a live Pi session owns supervision" is provable from durable state without a
# watcher process and without reading any vendor-rendered surface.
#
# fm_pi_extension_version <file>
# Print the marker version string the Pi extensions record for <file>. Must stay
# byte-identical to the "sha256:<hex>" digest .pi/extensions/fm-primary-pi-watch.ts
# and .pi/extensions/fm-primary-turnend-guard.ts compute for themselves; a host
# with no SHA-256 tool falls back to a form no marker can match, which keeps every
# consumer loud rather than silently satisfied.
fm_pi_extension_version() {
  local file=$1
  [ -f "$file" ] || return 1
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print "sha256:" $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print "sha256:" $1}'
  else
    cksum "$file" | awk '{print "cksum:" $1 ":" $2}'
  fi
}

# fm_pi_extension_loaded <marker> <expected-version> <session-lock> [active]
# True when <marker> records <expected-version> and names the session process in
# <session-lock>, i.e. the session holding this home loaded exactly this build.
# The Pi watcher marker additionally carries its generation phase. Requiring
# `active` rejects the handoff marker a retiring generation leaves behind, so a
# running Pi process whose replacement did not load the watcher extension can
# never vouch for an unheld watcher lock with stale load evidence.
fm_pi_extension_loaded() {
  local marker=$1 expected_version=$2 lock=$3 required_phase=${4:-} marker_version marker_pid lock_pid owner
  [ -f "$marker" ] && [ -f "$lock" ] && [ -n "$expected_version" ] || return 1
  marker_version=$(sed -n '1p' "$marker")
  marker_pid=$(sed -n '2p' "$marker")
  lock_pid=$(sed -n '1p' "$lock")
  [ -n "$marker_pid" ] || return 1
  [ "$marker_version" = "$expected_version" ] && [ "$marker_pid" = "$lock_pid" ] || return 1
  [ -z "$required_phase" ] && return 0
  owner=$(sed -n '3p' "$marker")
  case "$owner" in
    generation=*\ phase="$required_phase")
      owner=${owner#generation=}
      owner=${owner%% *}
      case "$owner" in ''|0|*[!0-9]*) return 1 ;; esac
      return 0
      ;;
    *) return 1 ;;
  esac
}

# fm_pi_extension_owns_supervision <state> <root>
# True when a LIVE Pi session owns supervision continuity for this home: both
# primary extensions are loaded at their current on-disk builds by the process
# recorded in this home's session lock, and that process is still alive.
# Requiring the turn-end guard extension too is deliberate - it is the structural
# backstop that catches a cycle the watch extension failed to restore, so a home
# missing it has no benign hand-off to tolerate.
fm_pi_extension_owns_supervision() {
  fm_extension_pair_owns_supervision "$1" "$2/.pi/extensions" \
    "fm-primary-pi-watch.ts:.pi-watch-extension-loaded:active" \
    "fm-primary-turnend-guard.ts:.pi-turnend-extension-loaded"
}

# fm_omp_extension_owns_supervision <state> <root>
# The omp (Oh My Pi) primary's proof, keyed on its own two tracked extensions
# under .omp/extensions/ and their own state markers. It is a separate proof on
# purpose: omp must never inherit the Pi tolerance by accident, and a Pi home
# never satisfies the omp markers. Both proofs bind to the pid in state/.lock,
# so a session on one harness cannot vouch for a home held by the other.
fm_omp_extension_owns_supervision() {
  fm_extension_pair_owns_supervision "$1" "$2/.omp/extensions" \
    "fm-primary-omp-watch.ts:.omp-watch-extension-loaded" \
    "fm-primary-turnend-guard.ts:.omp-turnend-extension-loaded"
}

# fm_extension_owns_supervision <state> <root>
# The extension-model proof the verdict below consults: whichever extension
# family's markers the lock-owning session recorded. Exactly one family can
# match because both bind to the same lock pid.
fm_extension_owns_supervision() {
  fm_pi_extension_owns_supervision "$1" "$2" || fm_omp_extension_owns_supervision "$1" "$2"
}

fm_extension_pair_owns_supervision() {  # <state> <extension-dir> <source:marker[:phase]>...
  local state=$1 dir=$2 lock session_pid pair source rest marker phase version
  shift 2
  lock="$state/.lock"
  for pair in "$@"; do
    source=${pair%%:*}
    rest=${pair#*:}
    marker=${rest%%:*}
    phase=
    [ "$marker" = "$rest" ] || phase=${rest#*:}
    version=$(fm_pi_extension_version "$dir/$source") || return 1
    fm_pi_extension_loaded "$state/$marker" "$version" "$lock" "$phase" || return 1
  done
  session_pid=$(sed -n '1p' "$lock" 2>/dev/null)
  fm_pid_alive "$session_pid"
}

# Away-mode supervision evidence. While state/.afk exists the away-mode daemon
# (bin/fm-supervise-daemon.sh) owns supervision: it runs bin/fm-watch.sh
# one-shot, so the watcher exits on EVERY wake and the daemon starts its
# replacement. Between those cycles no watcher process holds the watch lock,
# with nothing at all wrong - the supervisor is the daemon, and the watcher is
# its restarting child.
#
# fm_afk_daemon_owns_supervision <state>
# True when away mode is active AND a live, identity-matched daemon holds this
# home's singleton daemon lock. The identity match is the same discipline the
# watcher lock uses (fm_watcher_lock_matches_pid): a recycled pid, a lock left
# by a killed daemon, or a daemon that never recorded its identity all fail it,
# so only a daemon process that is genuinely still running counts as ownership.
# This proves an OWNER, never freshness: callers keep their own beacon test, so
# a daemon that stops restarting its watcher still fails supervision once the
# beacon passes grace.
fm_afk_daemon_owns_supervision() {
  local state=$1 lockdir pid recorded current
  [ -e "$state/.afk" ] || return 1
  lockdir="$state/.supervise-daemon.lock"
  pid=$(cat "$lockdir/pid" 2>/dev/null) || return 1
  fm_pid_alive "$pid" || return 1
  recorded=$(cat "$lockdir/pid-identity" 2>/dev/null) || return 1
  [ -n "$recorded" ] || return 1
  current=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  [ "$current" = "$recorded" ]
}

# fm_afk_mode <state>
# The single owner of reading state/.afk's declared mode. Always prints
# exactly one of "away" or "quiet" and always succeeds - every caller gets a
# definitive answer, never an error to handle. Presence/liveness stays owned
# by fm_afk_daemon_owns_supervision and the raw `-e "$state/.afk"` checks
# throughout the tree; this is the mode of an ALREADY-present flag.
# "away" (today's return-on-any-unmarked-message behavior) is the safe
# default: missing, empty, unreadable, or unrecognized content, and the
# legacy bare-epoch-timestamp content written before mode existed, all read
# as "away". Only an exact first-line "quiet" ever reads as "quiet" -
# kunchenguid/firstmate#2356's standing captain-present quiet mode, entered
# only through /quiet and exited only through an explicit /quiet off
# (AGENTS.md section 8's away-mode stub).
fm_afk_mode() {
  local state=$1 mode
  mode=$(head -n 1 "$state/.afk" 2>/dev/null) || { printf '%s\n' away; return 0; }
  case "$mode" in
    quiet) printf '%s\n' quiet ;;
    *) printf '%s\n' away ;;
  esac
}

# Diagnostic receipts are home-local, not another locking protocol. A receipt
# identifies the exact owner directory, so release/reacquisition (even by the
# same PID) starts a new alarm episode. They also cover locks outside state/.
_fm_lock_monitor_state_to() {  # <out-var>; STATE may have been function-local
  printf -v "$1" '%s' \
    "${STATE:-${FM_STATE_OVERRIDE:-${FM_HOME:-${FM_ROOT:-$FM_WAKE_DEFAULT_ROOT}}/state}}"
}

# A caller may acquire inside a function-local STATE and release after that
# scope has ended (the away-contract lock does). The owner's monitor-record,
# not the releasing shell's dynamic scope, binds the receipt to its home.
fm_lock_monitor_register() {  # <lock> <owner-directory>
  local state lock receipt
  _fm_lock_monitor_state_to state
  lock=$(fm_lock_abs_path "$1") || return 1
  receipt=$(mktemp "$state/.lock-monitor.hold.XXXXXX" 2>/dev/null) || return 1
  if ! printf '%s\n%s\n' "$lock" "$2" > "$receipt" \
    || ! printf '%s\n' "$receipt" > "$2/monitor-record"; then
    rm -f "$receipt"
    return 1
  fi
}

fm_lock_clean_known_files() {
  local lockdir=$1 record='' state=${STATE:-}
  set -- "$lockdir/monitor-record" "$lockdir/pid" \
    "$lockdir/fm-home" "$lockdir/pid-identity" "$lockdir"/reaper-*-identity \
    "$lockdir/role" "$lockdir/watcher-path"
  if [ -f "$lockdir/monitor-record" ]; then
    IFS= read -r record 2>/dev/null < "$lockdir/monitor-record" || true
    if [ -z "$state" ]; then
      case "$record" in */.lock-monitor.hold.*) state=${record%/.lock-monitor.hold.*} ;; esac
    fi
    case "$record" in
      "$state"/.lock-monitor.hold.*) set -- "$@" "$record" "$record.alerted" "$record.pending" ;;
    esac
  fi
  rm -f -- "$@" 2>/dev/null || true
}

fm_lock_set_role() {
  local lockdir=$1 role=$2 current pid back
  case "$role" in
    autoarm|terminal-check|task-spawn|forced-teardown) : ;;
    *) return 1 ;;
  esac
  fm_current_pid current || return 1
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$pid" = "$current" ] || return 1
  printf '%s\n' "$role" > "$lockdir/role" 2>/dev/null || return 1
  back=$(cat "$lockdir/role" 2>/dev/null || true)
  [ "$back" = "$role" ]
}

fm_lock_role() {
  cat "$1/role" 2>/dev/null
}

fm_lock_abs_path() {
  local path=$1 dir base
  fm_dirname_to dir "$path"
  fm_basename_to base "$path"
  dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
  printf '%s/%s\n' "$dir" "$base"
}

fm_lock_owner_dir() {
  local lockdir=$1 lock_abs
  lock_abs=$(fm_lock_abs_path "$lockdir") || return 1
  mktemp -d "${lock_abs}.owner.XXXXXX" 2>/dev/null
}

fm_lock_prepare_owner() {
  local ownerdir=$1 mypid back identity
  fm_current_pid mypid || return 1
  if [ "${_fm_lock_identity_bound:-pid}" = identity ]; then
    identity=$(fm_pid_identity "$mypid" 2>/dev/null) || return 1
    [ -n "$identity" ] || return 1
    printf '%s\n' "$identity" > "$ownerdir/pid-identity" 2>/dev/null || return 1
  fi
  printf '%s\n' "$mypid" > "$ownerdir/pid" 2>/dev/null || return 1
  back=$(cat "$ownerdir/pid" 2>/dev/null || true)
  [ "$back" = "$mypid" ]
}

fm_lock_link_owner() {
  local lockdir=$1 owner
  owner=$(readlink "$lockdir" 2>/dev/null) || return 1
  [ -n "$owner" ] || return 1
  case "$owner" in
    /*) printf '%s\n' "$owner" ;;
    *) printf '%s/%s\n' "$(dirname "$lockdir")" "$owner" ;;
  esac
}

fm_lock_points_to_owner() {
  local lockdir=$1 ownerdir=$2 actual
  actual=$(readlink "$lockdir" 2>/dev/null) || return 1
  [ "$actual" = "$ownerdir" ]
}

fm_lock_clean_stray_owner_links() {
  local dir=$1 stray
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
  for stray in "$dir"/*.owner.* "$dir"/.*.owner.*; do
    [ -L "$stray" ] && rm -f -- "$stray" 2>/dev/null || true
  done
}

fm_lock_discard_owner() {
  local ownerdir=$1
  [ -n "$ownerdir" ] || return 0
  [ -d "$ownerdir" ] && [ ! -L "$ownerdir" ] || return 0
  fm_lock_clean_known_files "$ownerdir"
  fm_lock_clean_stray_owner_links "$ownerdir"
  if ! rmdir "$ownerdir" 2>/dev/null && [ -d "$ownerdir" ] && [ ! -L "$ownerdir" ]; then
    fm_lock_clean_stray_owner_links "$ownerdir"
    rmdir "$ownerdir" 2>/dev/null || true
  fi
}

fm_lock_remove_stray_owner_link() {
  local lockdir=$1 ownerdir=$2 stray
  stray="$lockdir/$(basename "$ownerdir")"
  if [ -L "$stray" ] && [ "$(readlink "$stray" 2>/dev/null || true)" = "$ownerdir" ]; then
    rm -f "$stray" 2>/dev/null || true
  fi
}

fm_lock_claim_blocked_by_steal() {
  local lockdir=$1 allowed_steal_owner=${2:-} steal
  steal="$lockdir.steal"
  [ -e "$steal" ] || [ -L "$steal" ] || return 1
  if [ -n "$allowed_steal_owner" ] && fm_lock_points_to_owner "$steal" "$allowed_steal_owner"; then
    return 1
  fi
  return 0
}

fm_lock_claim() {
  local lockdir=$1 ownerdir=$2 allowed_steal_owner=${3:-} mypid back
  fm_current_pid mypid || return 1
  if ! { printf '%s\n' "$mypid" > "$ownerdir/pid"; } 2>/dev/null; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  back=$(cat "$ownerdir/pid" 2>/dev/null || true)
  if [ "$back" != "$mypid" ]; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ! fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
    FM_LOCK_BUSY=1
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if fm_lock_claim_blocked_by_steal "$lockdir" "$allowed_steal_owner"; then
    FM_LOCK_BUSY=1
    if fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
      rm -f "$lockdir" 2>/dev/null || true
    fi
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  return 0
}

# A failed create sets FM_LOCK_BUSY=1 when it lost to another actor: the lock
# path was a directory or link, or the claim found its link replaced or a steal
# mutex in the way. A regular-file lock is malformed, not another actor; every
# filesystem or owner error leaves the flag 0.
fm_lock_try_create() {
  local lockdir=$1 allowed_steal_owner=${2:-} ownerdir
  FM_LOCK_OWNER_DIR=
  FM_LOCK_BUSY=0
  ownerdir=$(fm_lock_owner_dir "$lockdir") || return 1
  if [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    if [ -d "$lockdir" ] || [ -L "$lockdir" ]; then
      FM_LOCK_BUSY=1
    fi
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ! fm_lock_prepare_owner "$ownerdir"; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ln -s -n "$ownerdir" "$lockdir" 2>/dev/null && fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
    if fm_lock_claim "$lockdir" "$ownerdir" "$allowed_steal_owner"; then
      FM_LOCK_OWNER_DIR=$ownerdir
      fm_lock_monitor_register "$lockdir" "$ownerdir" \
        || printf 'fm-lock: could not monitor held lock %s\n' "$lockdir" >&2 || true
      return 0
    fi
    if fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
      rm -f "$lockdir" 2>/dev/null || true
    fi
  else
    if [ -d "$lockdir" ] || [ -L "$lockdir" ]; then
      FM_LOCK_BUSY=1
    fi
    fm_lock_remove_stray_owner_link "$lockdir" "$ownerdir"
  fi
  fm_lock_discard_owner "$ownerdir"
  return 1
}

fm_lock_remove_path() {
  local lockdir=$1 ownerdir
  if [ -L "$lockdir" ]; then
    ownerdir=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
    rm -f "$lockdir" 2>/dev/null || return 1
    [ -n "$ownerdir" ] && fm_lock_discard_owner "$ownerdir"
    return 0
  fi
  fm_lock_clean_known_files "$lockdir"
  fm_lock_clean_stray_owner_links "$lockdir"
  if ! rmdir "$lockdir" 2>/dev/null; then
    [ -d "$lockdir" ] && [ ! -L "$lockdir" ] || return 1
    fm_lock_clean_stray_owner_links "$lockdir"
    rmdir "$lockdir" 2>/dev/null
  fi
}

fm_lock_mid_acquire_is_fresh() {
  local lockdir=$1 pid=$2 mid_acquire_stale
  # Only a directory can be publishing owner metadata; a fresh regular file is
  # malformed, not an in-progress lock acquisition.
  [ -d "$lockdir" ] || return 1
  case "$pid" in
    ''|*[!0-9]*)
      mid_acquire_stale=$FM_LOCK_STALE_AFTER
      [ "$mid_acquire_stale" -lt 2 ] && mid_acquire_stale=2
      [ "$(fm_path_age "$lockdir")" -lt "$mid_acquire_stale" ]
      return
      ;;
  esac
  return 1
}

# A refusal sets FM_LOCK_BUSY=1 when the lock changed hands or its owner is live
# or still publishing (contention); a lock path that is neither a link nor a
# directory leaves it 0.
fm_lock_recheck_stale_owner() {
  local lockdir=$1 expected_owner=$2 expected_pid=$3 actual_pid
  FM_LOCK_BUSY=0
  if [ -n "$expected_owner" ]; then
    fm_lock_points_to_owner "$lockdir" "$expected_owner" || { FM_LOCK_BUSY=1; return 1; }
  elif [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    [ -d "$lockdir" ] && [ ! -L "$lockdir" ] || return 1
  fi
  actual_pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$actual_pid" = "$expected_pid" ] || { FM_LOCK_BUSY=1; return 1; }
  if fm_lock_owner_alive "$lockdir" "$actual_pid"; then
    FM_LOCK_BUSY=1
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$actual_pid"; then
    FM_LOCK_BUSY=1
    return 1
  fi
  return 0
}

FM_RECOVERY_MARKER_TOKEN=
FM_RECOVERY_MARKER_ACTION='none'
FM_RECOVERY_MARKER_WRITTEN_TOKEN=
FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=

# Token grammar (one owner): <pending|announced|acked>:<handling|downtime>:<generation>
# docs/watcher-continuity.md owns the recovery-episode contract, including the
# once-per-generation announcement rule for unacknowledged downtime.
fm_recovery_marker_read() {
  local marker=$1 line extra
  FM_RECOVERY_MARKER_TOKEN=
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  # Exactly one newline byte: the first line is terminated and no second is.
  { IFS= read -r line && ! IFS= read -r extra; } < "$marker" || return 1
  case "$line" in
    pending:handling:*|pending:downtime:*|announced:handling:*|announced:downtime:*|acked:handling:*|acked:downtime:*) ;;
    *) return 1 ;;
  esac
  case "${line##*:}" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  FM_RECOVERY_MARKER_TOKEN=$line
}

_fm_atomic_replace() {
  mv -f -- "$1" "$2"
}

_fm_recovery_marker_write_locked() {
  # Mint and write with sequential assignments only: two sibling $() on one
  # command is a bash 5.2 parse-error landmine when a CHLD trap is set
  # (regression: test_recovery_mint_and_delivery_log_avoid_sibling_subst in
  # tests/fm-wake-queue.test.sh).
  # Pid/date failures stay unchecked like the pre-fix sibling assignment so a
  # grammar-valid token is still minted and the durable wake row still appends.
  local marker=$1 kind=$2 generation=${3:-} status=${4:-pending} tmp pid epoch token
  FM_RECOVERY_MARKER_WRITTEN_TOKEN=
  case "$kind" in handling|downtime) ;; *) return 1 ;; esac
  case "$status" in pending|announced|acked) ;; *) return 1 ;; esac
  tmp=$(mktemp "${marker}.tmp.XXXXXX") || return 1
  if [ -z "$generation" ]; then
    # Prefer fm_current_pid's output-var form so the pid is not itself a $().
    fm_current_pid pid
    epoch=$(date +%s)
    generation="${pid}.${epoch}.${tmp##*.}"
  fi
  token="$status:$kind:$generation"
  if ! printf '%s\n' "$token" > "$tmp" \
    || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
  FM_RECOVERY_MARKER_WRITTEN_TOKEN=$token
}

# Apply the downtime republication states owned by docs/watcher-continuity.md
# while preserving an outstanding generation-bound acknowledgement.
_fm_recovery_marker_publish() {
  local marker=$1 kind=${2:-downtime} bound=${3:-} source=${4:-watcher}
  local lock saved_token generation='' status=pending previous_append_token=''
  case "$kind" in handling|downtime) ;; *) return 1 ;; esac
  case "$source" in watcher|append) ;; *) return 1 ;; esac
  if [ "$source" = append ]; then
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
  fi
  lock="${marker}.lock"
  if [ "${_fm_lock_observation_only:-0}" = 1 ]; then
    fm_lock_try_create "$lock" || return 1
  elif [ -n "$bound" ]; then
    fm_lock_acquire_wait_max "$lock" "$bound" || return 1
  else
    fm_lock_acquire_wait "$lock" || return 1
  fi
  if [ -d "$marker" ] && [ ! -L "$marker" ]; then
    fm_lock_release "$lock"
    return 1
  fi
  if [ "$kind" = downtime ]; then
    # Read inline rather than in a command substitution: this runs inside the
    # marker-lock critical section, so it must not add a subshell fork there.
    # The token is restored because publishing owns no snapshot of its own.
    saved_token=$FM_RECOVERY_MARKER_TOKEN
    if fm_recovery_marker_read "$marker"; then
      if [ "$source" = append ]; then
        previous_append_token=$FM_RECOVERY_MARKER_TOKEN
      fi
      case "$FM_RECOVERY_MARKER_TOKEN" in
        pending:handling:*|pending:downtime:*)
          generation=${FM_RECOVERY_MARKER_TOKEN##*:}
          status=pending
          ;;
        announced:handling:*)
          generation=${FM_RECOVERY_MARKER_TOKEN##*:}
          status=pending
          ;;
        announced:downtime:*)
          if [ "$source" = watcher ]; then
            generation=${FM_RECOVERY_MARKER_TOKEN##*:}
            status=announced
          fi
          ;;
      esac
    fi
    FM_RECOVERY_MARKER_TOKEN=$saved_token
  fi
  if ! _fm_recovery_marker_write_locked "$marker" "$kind" "$generation" "$status"; then
    fm_lock_release "$lock"
    return 1
  fi
  if [ -n "$previous_append_token" ] \
    && [ "$previous_append_token" != "$FM_RECOVERY_MARKER_WRITTEN_TOKEN" ]; then
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=$previous_append_token
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=$FM_RECOVERY_MARKER_WRITTEN_TOKEN
  fi
  fm_lock_release "$lock"
}

_fm_recovery_marker_restore_token_locked() {
  local marker=$1 token=$2 status kind_and_generation kind generation
  status=${token%%:*}
  kind_and_generation=${token#*:}
  kind=${kind_and_generation%%:*}
  generation=${token##*:}
  _fm_recovery_marker_write_locked "$marker" "$kind" "$generation" "$status"
}

_fm_wake_append_recovery_restore_locked() {
  local marker="$STATE/.watcher-down" lock previous=$FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN
  [ -n "$previous" ] || return 0
  lock="${marker}.lock"
  if [ "${_fm_lock_observation_only:-0}" = 1 ]; then
    fm_lock_try_create "$lock" || return 1
  else
    fm_lock_acquire_wait "$lock" || return 1
  fi
  if ! fm_recovery_marker_read "$marker" \
    || [ "$FM_RECOVERY_MARKER_TOKEN" != "$FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN" ]; then
    fm_lock_release "$lock"
    return 1
  fi
  if ! _fm_recovery_marker_restore_token_locked "$marker" "$previous"; then
    fm_lock_release "$lock"
    return 1
  fi
  FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
  FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
  fm_lock_release "$lock"
}

_fm_recovery_marker_begin_handling() {
  local marker=$1 expected_generation=${2:-} lock line generation
  lock="${marker}.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if ! fm_recovery_marker_read "$marker"; then
    fm_lock_release "$lock"
    return 1
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  generation=${line##*:}
  if [ -n "$expected_generation" ] && [ "$generation" != "$expected_generation" ]; then
    fm_lock_release "$lock"
    return 3
  fi
  case "$line" in
    pending:handling:*|announced:handling:*) ;;
    acked:handling:*|acked:downtime:*)
      # An already-retired episode confirms as a no-op when the caller names
      # its generation: the drain acknowledged it after the successor started
      # but before the delivery confirmation ran. Without a named generation
      # there is nothing to match, so keep the rejection.
      # docs/watcher-continuity.md owns the recovery-episode contract.
      if [ -z "$expected_generation" ]; then
        fm_lock_release "$lock"
        return 1
      fi
      ;;
    pending:downtime:*)
      if ! _fm_recovery_marker_write_locked "$marker" handling "$generation"; then
        fm_lock_release "$lock"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="pending:handling:$generation"
      ;;
    announced:downtime:*)
      if ! _fm_recovery_marker_write_locked "$marker" handling "$generation" announced; then
        fm_lock_release "$lock"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="announced:handling:$generation"
      ;;
    *) fm_lock_release "$lock"; return 1 ;;
  esac
  fm_lock_release "$lock"
}

fm_recovery_marker_snapshot() {
  local marker=$1 lock
  FM_RECOVERY_MARKER_TOKEN=
  lock="${marker}.lock"
  fm_lock_acquire_wait "$lock" || return 1
  fm_recovery_marker_read "$marker" || true
  fm_lock_release "$lock"
}

_fm_recovery_marker_ack() {
  local marker=$1 expected_generation=$2 lock tmp line
  [ -n "$expected_generation" ] || return 2
  lock="${marker}.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if ! fm_recovery_marker_read "$marker" \
    || [ "${FM_RECOVERY_MARKER_TOKEN##*:}" != "$expected_generation" ]; then
    fm_lock_release "$lock"
    return 3
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  case "$line" in
    pending:*|announced:*) line="acked:${line#*:}" ;;
    acked:*) fm_lock_release "$lock"; return 0 ;;
    *) fm_lock_release "$lock"; return 1 ;;
  esac
  tmp=$(mktemp "${marker}.tmp.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  if ! printf '%s\n' "$line" > "$tmp" \
    || ! chmod 0600 "$tmp" \
    || ! mv -f -- "$tmp" "$marker"; then
    rm -f -- "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

_fm_recovery_marker_arm_check() {
  local marker=$1 lock line quarantine
  FM_RECOVERY_MARKER_ACTION='none'
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if [ ! -e "$marker" ] && [ ! -L "$marker" ]; then
    if [ -s "$FM_WAKE_QUEUE" ]; then
      if ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      FM_RECOVERY_MARKER_ACTION='recover'
    fi
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  if ! fm_recovery_marker_read "$marker"; then
    quarantine=$(mktemp -d "${marker}.invalid.XXXXXX") \
      || {
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      }
    if ! mv -- "$marker" "$quarantine/marker" \
      || ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
      rmdir "$quarantine" 2>/dev/null || true
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 1
    fi
    FM_RECOVERY_MARKER_ACTION='recover'
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  line=$FM_RECOVERY_MARKER_TOKEN
  case "$line" in
    pending:handling:*|announced:handling:*|announced:downtime:*)
      FM_RECOVERY_MARKER_ACTION='wait'
      fm_lock_release "$lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 0
      ;;
    pending:downtime:*)
      if ! _fm_recovery_marker_write_locked "$marker" downtime "${line##*:}" announced; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      FM_RECOVERY_MARKER_TOKEN="announced:downtime:${line##*:}"
      FM_RECOVERY_MARKER_ACTION='recover'
      ;;
    acked:*)
      if [ -s "$FM_WAKE_QUEUE" ]; then
        if ! _fm_recovery_marker_write_locked "$marker" downtime "" announced; then
          fm_lock_release "$lock"
          fm_lock_release "$FM_WAKE_QUEUE_LOCK"
          return 1
        fi
        # shellcheck disable=SC2034 # Output read by callers after this function returns.
        FM_RECOVERY_MARKER_ACTION='recover'
      fi
      ;;
  esac
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

# Record a pending downtime generation as announced once a queue presentation has
# delivered it. The caller holds FM_WAKE_QUEUE_LOCK. Every other state, an
# acknowledged episode included, is left as it is.
fm_recovery_marker_announce_locked() {  # <marker>
  local marker=$1 lock
  lock="${marker}.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if fm_recovery_marker_read "$marker"; then
    case "$FM_RECOVERY_MARKER_TOKEN" in
      pending:downtime:*)
        if ! _fm_recovery_marker_write_locked "$marker" downtime "${FM_RECOVERY_MARKER_TOKEN##*:}" announced; then
          fm_lock_release "$lock"
          return 1
        fi
        ;;
    esac
  fi
  fm_lock_release "$lock"
}

# Apply the owner-documented announced-episode arm transition atomically with
# the queue read. Handling successors and foreground checkpoints must not call
# this transition.
_fm_recovery_marker_reopen_announced() {
  local marker=$1 lock
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if ! fm_recovery_marker_read "$marker"; then
    fm_lock_release "$lock"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  case "$FM_RECOVERY_MARKER_TOKEN" in
    announced:*)
      if [ -s "$FM_WAKE_QUEUE" ] \
        && ! _fm_recovery_marker_write_locked "$marker" downtime ""; then
        fm_lock_release "$lock"
        fm_lock_release "$FM_WAKE_QUEUE_LOCK"
        return 1
      fi
      ;;
  esac
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

# The handover rule for a watcher stopped by bin/fm-watch-arm.sh --take-over
# (docs/watcher-continuity.md "Generation reuse" owns it). The snapshot reads
# the marker token and the queue's append sequence under both locks before the
# stop; handover-restore puts an acknowledged token back only while that
# sequence is unchanged and the marker reads the fresh pending downtime the
# stopped watcher's own close published.
FM_RECOVERY_HANDOVER_TOKEN=
FM_RECOVERY_HANDOVER_SEQ=
fm_recovery_marker_handover_snapshot() {  # <marker>
  local marker=$1 lock
  FM_RECOVERY_HANDOVER_TOKEN=
  FM_RECOVERY_HANDOVER_SEQ=
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if fm_recovery_marker_read "$marker"; then
    # shellcheck disable=SC2034 # Read by callers after this function returns.
    FM_RECOVERY_HANDOVER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
  fi
  # shellcheck disable=SC2034 # Read by callers after this function returns.
  FM_RECOVERY_HANDOVER_SEQ=$(cat "$STATE/.wake-queue.seq" 2>/dev/null || true)
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

_fm_recovery_marker_handover_restore() {
  local marker=$1 token=$2 seq=$3 lock status=0
  case "$token" in acked:*) ;; *) return 0 ;; esac
  lock="${marker}.lock"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if ! fm_lock_acquire_wait "$lock"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 1
  fi
  if [ "$(cat "$STATE/.wake-queue.seq" 2>/dev/null || true)" = "$seq" ] \
    && fm_recovery_marker_read "$marker"; then
    case "$FM_RECOVERY_MARKER_TOKEN" in
      pending:downtime:*)
        if [ "${FM_RECOVERY_MARKER_TOKEN##*:}" != "${token##*:}" ]; then
          _fm_recovery_marker_restore_token_locked "$marker" "$token" || status=1
        fi
        ;;
    esac
  fi
  fm_lock_release "$lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

fm_recovery_transition() {
  local marker=$1 action=$2 target=${3:-} value=${4:-} bound=${5:-}
  case "$action" in
    handover-restore)
      _fm_recovery_marker_handover_restore "$marker" "$target" "$value"
      ;;
    publish)
      _fm_recovery_marker_publish "$marker" "${target:-downtime}" "$bound"
      ;;
    acknowledge)
      _fm_recovery_marker_ack "$marker" "$target"
      ;;
    arm-check)
      _fm_recovery_marker_arm_check "$marker"
      ;;
    reopen-announced)
      _fm_recovery_marker_reopen_announced "$marker"
      ;;
    release-lock)
      [ -n "$target" ] || return 1
      _fm_recovery_marker_publish "$marker" "${value:-downtime}" "$bound" || return 1
      fm_lock_release "$target"
      ;;
    release-lock-existing)
      [ -n "$target" ] || return 1
      local lock="${marker}.lock"
      if [ -n "$bound" ]; then
        fm_lock_acquire_wait_max "$lock" "$bound" || return 1
      else
        fm_lock_acquire_wait "$lock" || return 1
      fi
      if ! fm_recovery_marker_read "$marker"; then
        fm_lock_release "$lock"
        return 1
      fi
      fm_lock_release "$target"
      fm_lock_release "$lock"
      ;;
    clear-stale-lock)
      [ -n "$target" ] || return 1
      _fm_recovery_marker_publish "$marker" "${value:-downtime}" "$bound" || return 1
      fm_lock_remove_path "$target"
      ;;
    *) return 2 ;;
  esac
}

fm_recovery_marker_publish() {
  fm_recovery_transition "$1" publish "${2:-downtime}"
}

fm_recovery_marker_ack() {
  fm_recovery_transition "$1" acknowledge "$2"
}

fm_recovery_marker_begin_handling() {
  _fm_recovery_marker_begin_handling "$1" "${2:-}"
}

fm_recovery_marker_arm_check() {
  fm_recovery_transition "$1" arm-check
}

fm_recovery_marker_reopen_announced() {
  fm_recovery_transition "$1" reopen-announced
}

fm_recovery_marker_handover_restore() {  # <marker> <snapshot-token> <snapshot-seq>
  fm_recovery_transition "$1" handover-restore "$2" "$3"
}

# fm_lock_reap_dead_link <lockdir>
# Remove a link lock whose owner is dead without a nested mutex. Renaming the
# dead owner directory to this process's tombstone elects exactly one reaper,
# so a competing reaper that verified the same dead owner cannot remove a
# successor's link. A reaper that died after winning leaves its tombstone; a
# later reaper re-elects itself by renaming that dead reaper's tombstone, and a
# reaper whose own election a trap interrupted resumes it from its tombstone.
fm_lock_reap_dead_link() {
  local lockdir=$1 owner pid token tomb current identity
  FM_LOCK_BUSY=0
  [ -L "$lockdir" ] || return 1
  owner=$(fm_lock_link_owner "$lockdir" 2>/dev/null) || return 1
  fm_current_pid current || return 1
  if [ -d "$owner" ]; then
    pid=$(cat "$owner/pid" 2>/dev/null || true)
    fm_lock_recheck_stale_owner "$lockdir" "$owner" "$pid" || return 1
    token=$owner
  else
    token=
    for tomb in "$owner".reaped.*; do
      [ -d "$tomb" ] || continue
      if [ "${tomb##*.reaped.}" != "$current" ]; then
        if fm_lock_owner_alive "$tomb" "${tomb##*.reaped.}" \
          "$tomb/reaper-${tomb##*.reaped.}-identity"; then
          FM_LOCK_BUSY=1
          return 1
        fi
      fi
      token=$tomb
    done
    [ -n "$token" ] || return 1
  fi
  if [ "${_fm_lock_identity_bound:-pid}" = identity ]; then
    identity=$(fm_pid_identity "$current" 2>/dev/null) || return 1
    [ -n "$identity" ] || return 1
    printf '%s\n' "$identity" > "$token/reaper-$current-identity" 2>/dev/null || return 1
  fi
  tomb="$owner.reaped.$current"
  if [ "$token" != "$tomb" ]; then
    mv -- "$token" "$tomb" 2>/dev/null || return 1
  fi
  if fm_lock_points_to_owner "$lockdir" "$owner"; then
    rm -f "$lockdir" 2>/dev/null || true
  fi
  fm_lock_discard_owner "$tomb"
}

# Acquire the short-lived steal mutex without recursively creating another
# steal mutex. A dead holder is reaped once; a dead nested steal marker left by
# the former recursive reclaim is reaped too so it cannot block the claim. A
# hold abandoned by this very process (a trap interrupted its critical section)
# is reclaimed like fm_lock_try_acquire's self-held branch.
fm_lock_try_acquire_steal_mutex() {  # <steal-lock>
  local lockdir=$1 current initial_busy
  FM_LOCK_OWNER_DIR=
  fm_lock_try_create "$lockdir" && return 0
  initial_busy=$FM_LOCK_BUSY
  fm_current_pid current || return 1
  fm_lock_reap_dead_link "$lockdir.steal" || true
  if [ "$(cat "$lockdir/pid" 2>/dev/null || true)" = "$current" ]; then
    fm_lock_remove_path "$lockdir" || true
  elif [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    if ! fm_lock_reap_dead_link "$lockdir"; then
      # A competing reclaimer can release or rename the observed steal owner
      # before our reap. Keep the first attempt's contention classification.
      [ "$initial_busy" != 1 ] || FM_LOCK_BUSY=1
      return 1
    fi
  fi
  fm_lock_try_create "$lockdir"
}

# On failure FM_LOCK_BUSY is 1 when another live or freshly publishing actor
# was observed at the refusal itself (contention), else 0 (an acquisition
# error). It is captured where the refusal happens, so a caller needs no later
# PID recheck, which a fresh publication that has no PID yet would defeat.
fm_lock_try_acquire() {
  local lockdir=$1 pid steal cur rc steal_owner primary_owner current
  local _fm_lock_identity_bound=${2:-pid}
  FM_LOCK_HELD_PID=
  FM_LOCK_OWNER_DIR=
  FM_LOCK_RECOVERED_PID=
  # shellcheck disable=SC2034 # Read by callers after fm_lock_try_acquire returns.
  FM_LOCK_BUSY=0

  if fm_lock_try_create "$lockdir"; then
    return 0
  fi
  FM_LOCK_BUSY=0

  fm_current_pid current || return 1
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  if [ -n "$pid" ] && [ "$pid" = "$current" ]; then
    # The recorded holder is THIS very process. Single-threaded bash can only
    # observe that when an interrupting trap abandoned the frame that held the
    # lock mid-critical-section (e.g. TERM inside a recovery-marker section,
    # with the EXIT path then re-acquiring the same lock), and every
    # lock-taking trap path in this repo exits rather than resuming the
    # interrupted frame. Spinning here deadlocks the exit path against itself
    # - the hang reproduced by the self-held reclaim regression in
    # tests/fm-wake-queue.test.sh - so reclaim the abandoned hold instead.
    fm_lock_remove_path "$lockdir" || true
    if fm_lock_try_create "$lockdir"; then
      return 0
    fi
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    return 1
  fi
  if fm_lock_owner_alive "$lockdir" "$pid"; then
    FM_LOCK_HELD_PID=$pid
    FM_LOCK_BUSY=1
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$pid"; then
    FM_LOCK_HELD_PID=$pid
    FM_LOCK_BUSY=1
    return 1
  fi

  steal="$lockdir.steal"
  if ! fm_lock_try_acquire_steal_mutex "$steal"; then
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    [ "$(cat "$steal/pid" 2>/dev/null || true)" != "$current" ] || FM_LOCK_HELD_PID=$current
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  steal_owner=${FM_LOCK_OWNER_DIR:-}

  cur=$(cat "$lockdir/pid" 2>/dev/null || true)
  if fm_lock_owner_alive "$lockdir" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    FM_LOCK_BUSY=1
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    FM_LOCK_BUSY=1
    return 1
  fi
  if ! fm_lock_points_to_owner "$steal" "$steal_owner"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
    # shellcheck disable=SC2034 # Read by callers after fm_lock_try_acquire returns.
    FM_LOCK_BUSY=1
    return 1
  fi

  primary_owner=
  if [ -L "$lockdir" ]; then
    primary_owner=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
  fi
  cur=$(cat "$lockdir/pid" 2>/dev/null || true)
  if ! fm_lock_recheck_stale_owner "$lockdir" "$primary_owner" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
    return 1
  fi

  if [ "$lockdir" = "$STATE/.watch.lock" ] \
    && ! _fm_recovery_marker_publish "$STATE/.watcher-down" downtime; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  fm_lock_remove_path "$lockdir" || true
  rc=1
  if fm_lock_try_create "$lockdir" "$steal_owner"; then
    rc=0
    # shellcheck disable=SC2034 # Read by sourcing callers after lock acquisition.
    FM_LOCK_RECOVERED_PID=$cur
  fi
  if [ "$rc" -ne 0 ]; then
    # shellcheck disable=SC2034 # Read by callers after fm_lock_try_acquire returns.
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
  fi
  fm_lock_release "$steal"
  [ "$rc" -eq 0 ] || [ "$(cat "$steal/pid" 2>/dev/null || true)" != "$current" ] \
    || FM_LOCK_HELD_PID=$current
  return "$rc"
}

# fm_lock_acquire_wait <lockdir>
#
# Waits without a contention deadline while the lock's parent directory exists.
# Returns 1 after that parent stays absent for five seconds, because no lock can
# be created there and retrying would leave a deleted fixture or scratch copy
# spinning indefinitely. A parent that returns inside the grace resets the wait.
# It also returns 1 at once when failed self-reclamation leaves this process
# named as the holder of the lock or its steal mutex.
# Callers must stop before entering the critical section on failure, even if the
# parent returns afterward; set held flags only on success and release any
# already-held sibling locks. tests/fm-wake-queue.test.sh covers the grace, and
# tests/fm-orphan-safety.test.sh covers failure propagation with returning state.
fm_lock_acquire_wait() {
  local lockdir=$1 parent gone_since='' current='' rc=0
  local started=$SECONDS since='' record='' absolute='' owner state monitor_state reported=$'\n'
  local seen_pid='' seen_ref=''
  local bound=${2:-} deadline=0
  [ -z "$bound" ] || deadline=$((SECONDS + bound))
  parent=${lockdir%/*}
  [ "$parent" != "$lockdir" ] || parent=.
  [ -n "$parent" ] || parent=/
  while ! fm_lock_try_acquire "$lockdir"; do
    # Failed self-reclamation cannot make progress by waiting for ourselves.
    if { [ -z "$current" ] && ! fm_current_pid current; } \
      || [ "$FM_LOCK_HELD_PID" = "$current" ]; then
      rc=1; break
    fi
    if [ -n "$bound" ] && [ "$SECONDS" -ge "$deadline" ]; then
      rc=1; break
    fi
    if [ -d "$parent" ]; then
      gone_since=
      if [ -z "$since" ]; then
        fm_epoch_seconds_to since
        absolute=$(fm_lock_abs_path "$lockdir") || absolute=$lockdir
        _fm_lock_monitor_state_to monitor_state
        record=$(mktemp "$monitor_state/.lock-monitor.wait.XXXXXX" 2>/dev/null) || record=''
        [ -z "$record" ] || printf '%s\n%s\n%s\n' "$current" "$absolute" "$since" > "$record"
      fi
    elif [ -z "$gone_since" ]; then
      gone_since=$SECONDS
    elif [ -z "$bound" ] && [ $((SECONDS - gone_since)) -ge 5 ]; then
      rc=1; break
    fi
    # measured: requested 60s breadcrumb, not an acquisition deadline.
    # The owner generation is re-read only when the pid or its pid file changes.
    if [ $((SECONDS - started)) -ge 60 ] \
      && { [ "${FM_LOCK_HELD_PID:-unknown}" != "$seen_pid" ] || [ ! "$lockdir/pid" -ef "$seen_ref" ]; }; then
      seen_pid=${FM_LOCK_HELD_PID:-unknown}
      if owner=$(readlink "$lockdir" 2>/dev/null); then
        case "$owner" in /*) seen_ref=$owner/pid ;; *) seen_ref=$parent/$owner/pid ;; esac
      else
        owner=$lockdir seen_ref=$lockdir/pid
      fi
      owner="$owner:$seen_pid"
      case "$reported" in *$'\n'"$owner"$'\n'*) ;; *)
        state=$(ps -o stat= -p "${FM_LOCK_HELD_PID:-0}" 2>/dev/null) || state=unknown
        read -r state <<< "$state"
        printf 'fm-lock: waiting lock=%s owner=%s state=%s since=%s\n' \
          "$lockdir" "${FM_LOCK_HELD_PID:-unknown}" "${state:-unknown}" "${since:-unknown}" >&2
        reported="$reported$owner"$'\n'
        ;;
      esac
    fi
    [ -z "${FM_LOCK_WAIT_TICK:-}" ] || "$FM_LOCK_WAIT_TICK" "$lockdir" "$started" "$current"
    sleep 0.1
  done
  [ -z "$record" ] || rm -f "$record"
  [ "$rc" -eq 0 ] || return 1
}

# Bounded in-process variant of fm_lock_acquire_wait for the watcher's EXIT
# cleanup: a live foreign holder must not let one TERM strand the watcher in
# its trap, so the wait gives up after <seconds> and leaves the ordinary
# stale-owner evidence for the next acquirer to reclaim.
fm_lock_acquire_wait_max() {  # <lockdir> <max-seconds>
  fm_lock_acquire_wait "$1" "$2"
}

# Acquire in the timed helper process, then transfer the lock record to the
# waiting caller before exiting. The lock's ordinary stale-owner recovery makes
# every interruption safe: before transfer the helper is the owner; after
# transfer the still-live caller is the owner.
_fm_lock_acquire_wait_handoff() {  # <lockdir> <caller-pid>
  local lockdir=$1 caller_pid=$2 ownerdir current back release_trap
  case "$caller_pid" in ''|*[!0-9]*) return 1 ;; esac
  fm_pid_alive "$caller_pid" || return 1
  # Native HUP/TERM avoids Bash 5.2's pending-trap parser bug (fm-watch.sh).
  # Freeze the quoted path so EXIT cleanup also works after locals unwind.
  trap - HUP TERM
  printf -v release_trap 'fm_lock_release %q' "$lockdir"
  # shellcheck disable=SC2064 # Expand now: the EXIT trap names this exact lock.
  trap "$release_trap" EXIT
  trap 'exit 143' INT
  fm_lock_acquire_wait "$lockdir" || return 1
  if [ -L "$lockdir" ]; then
    ownerdir=$(fm_lock_link_owner "$lockdir" 2>/dev/null) || {
      fm_lock_release "$lockdir"
      return 1
    }
  else
    ownerdir=$lockdir
  fi
  fm_current_pid current || { fm_lock_release "$lockdir"; return 1; }
  back=$(cat "$ownerdir/pid" 2>/dev/null || true)
  if [ "$back" != "$current" ] \
    || ! printf '%s\n' "$caller_pid" > "$ownerdir/pid" 2>/dev/null \
    || [ "$(cat "$ownerdir/pid" 2>/dev/null || true)" != "$caller_pid" ]; then
    fm_lock_release "$lockdir"
    return 1
  fi
  trap - EXIT INT
}

# fm_lock_acquire_wait_bounded <lockdir> <positive-seconds>
#
# Bounded acquire variant. It preserves the ordinary wait/reclaim behavior
# until fm-timeout-lib.sh's hard deadline, returns 124 when the final attempt
# observes contention, and leaves FM_LOCK_HELD_PID naming the observed holder
# (empty when ownership was still being published).
# Use it where a caller must refuse rather than block: wake presentation, and
# the guarded remote link clear, whose whole contract is to return a
# reconciliation refusal instead of wedging an unattended close.
# Mutation-critical callers that can safely block keep fm_lock_acquire_wait.
fm_lock_acquire_wait_bounded() {
  local lockdir=$1 seconds=$2 caller_pid rc owner_pid
  case "$seconds" in ''|*[!0-9]*|0) return 2 ;; esac
  _fm_wake_require_timeout || return 1
  if fm_lock_try_acquire "$lockdir"; then
    return 0
  fi

  fm_current_pid caller_pid || return 1
  [ "$FM_LOCK_HELD_PID" != "$caller_pid" ] || return 1
  # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
  if fm_run_timed "$seconds" env \
    "FM_STATE_OVERRIDE=$STATE" \
    "FM_ROOT_OVERRIDE=$FM_ROOT" \
    "FM_LOCK_STALE_AFTER=$FM_LOCK_STALE_AFTER" \
    bash -c '. "$1"; _fm_lock_acquire_wait_handoff "$2" "$3"' \
      _ "$FM_WAKE_LIB_DIR/fm-wake-lib.sh" "$lockdir" "$caller_pid" \
      </dev/null >/dev/null 2>&1; then
    rc=0
  else
    rc=$?
  fi

  owner_pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  if [ "$owner_pid" = "$caller_pid" ]; then
    return 0
  fi
  [ "$rc" -ne 0 ] || rc=1
  # A deadline can kill the helper just after it acquired and before handoff.
  # Give ordinary stale-owner recovery one final non-blocking chance so that
  # helper cleanup cannot manufacture a false contention advisory.
  if fm_lock_try_acquire "$lockdir"; then
    return 0
  fi
  if [ "$rc" -eq 124 ]; then
    # The final attempt captured the refusal's cause. A later PID read races
    # release and can turn genuine contention into an acquisition error.
    [ "$FM_LOCK_BUSY" != 1 ] || [ "$FM_LOCK_HELD_PID" = "$caller_pid" ] || return 124
    # shellcheck disable=SC2034 # Output read by callers after bounded acquisition.
    FM_LOCK_HELD_PID=
    return 1
  fi
  return "$rc"
}

fm_lock_release() {
  local lockdir=$1 pid current ownerdir
  fm_current_pid current || return 1
  if [ -L "$lockdir" ]; then
    ownerdir=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
    [ -n "$ownerdir" ] || return 0
    pid=$(cat "$ownerdir/pid" 2>/dev/null || true)
    [ "$pid" = "$current" ] || return 0
    fm_lock_points_to_owner "$lockdir" "$ownerdir" || return 0
    rm -f "$lockdir" 2>/dev/null || return 0
    fm_lock_discard_owner "$ownerdir"
    return 0
  fi
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$pid" = "$current" ] || return 0
  fm_lock_clean_known_files "$lockdir"
  fm_lock_clean_stray_owner_links "$lockdir"
  if ! rmdir "$lockdir" 2>/dev/null && [ -d "$lockdir" ] && [ ! -L "$lockdir" ]; then
    fm_lock_clean_stray_owner_links "$lockdir"
    rmdir "$lockdir" 2>/dev/null || true
  fi
}

# The alarm cannot depend on reclaiming or waiting on the lock it diagnoses.
# Ordinary queue publication is attempted only with fresh, uncontended locks;
# the diagnostic receipt remains the durable evidence when those are busy.
_fm_lock_monitor_queue() {  # <key> <reason>
  local _fm_lock_observation_only=1 rc=0
  fm_lock_try_create "$FM_WAKE_QUEUE_LOCK" || return 1
  fm_wake_append_locked check "$1" "$2" || rc=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$rc"
}

fm_lock_monitor_delivered() {  # <output-status>; wake() post-output callback
  local pending
  [ "$1" -eq 0 ] || return 1
  while IFS= read -r pending; do
    [ -n "$pending" ] || continue
    [ ! -f "$pending" ] || mv -f "$pending" "${pending%.pending}.alerted" || return 1
  done <<< "${FM_LOCK_MONITOR_PENDING:-}"
}

# Index an observed hold in this home without changing its owner's metadata.
# A different home may have acquired this lock and registered its own receipt;
# that pointer is not evidence that this home's observer already covers it.
_fm_lock_monitor_adopt() {  # <lock>
  local lock=$1 owner record referenced='' indexed_lock indexed_owner
  [ -f "$lock/pid" ] || return 0
  IFS= read -r referenced 2>/dev/null < "$lock/monitor-record" || true
  case "$referenced" in
    "$STATE"/.lock-monitor.hold.*) [ ! -f "$referenced" ] || return 0 ;;
  esac
  lock=$(fm_lock_abs_path "$lock") || return 0
  if [ -L "$lock" ]; then
    owner=$(fm_lock_link_owner "$lock") || return 0
  elif [ -d "$lock" ]; then
    owner=$lock
  else
    return 0
  fi
  for record in "$STATE"/.lock-monitor.hold.*; do
    [ -f "$record" ] || continue
    case "$record" in *.alerted|*.pending) continue ;; esac
    { IFS= read -r indexed_lock; IFS= read -r indexed_owner; } < "$record" || continue
    [ "$indexed_lock" != "$lock" ] || [ "$indexed_owner" != "$owner" ] || return 0
  done
  record=$(mktemp "$STATE/.lock-monitor.hold.XXXXXX") || return 1
  printf '%s\n%s\n' "$lock" "$owner" > "$record"
}

# fm_lock_monitor_check: one durable check wake per observed ownership episode.
# The watcher calls this on its ordinary poll. All shared-helper acquisitions
# register receipts, including locks outside state/. Each check also scans this
# home's state tree for pre-upgrade and foreign-owned lock directories and
# symlinks, without following directory symlinks into another home. The check
# only reports.
# Each lock class has its own basis:
# - fleet-ledger, watcher-down, wake-queue: hold age past a fixed 300s.
#   measured: 25 releases per lock on 2026-10-26 gave p99/max
#   222.593ms for fleet-ledger, 137.998ms for watcher-down, and 447.383ms for
#   wake-queue. The 300s threshold leaves over 600x the largest measured hold,
#   not a claim that all callers finish that fast.
# - every other lock: a dead or zombie owner that still blocks a live
#   registered waiter on two consecutive completed checks, at any age, never
#   hold age. A dead owner with no live waiter, or one a waiter reclaims
#   between checks, is not reported (decisions 011 and 012 in the task report). No measured or computable bound covers them: the primary
#   home's state/.treehouse-project-*.lock.holds records (2026-10-13..26) reach
#   2246s; control locks (state/.control-<id>.lock, taken by fm-pr-merge,
#   fm-teardown, fm-spawn, fm-promote, fm-tasks-axi, fm-captain-hold,
#   fm-control, fm-bootstrap, fm-secondmate-reconcile and session-end relaunch)
#   and lease command locks are held across unbounded network, teardown and
#   spawn work. Gap: a live but stuck owner of these locks is not reported by
#   age; only its waiters' 60s breadcrumbs name it.
# Age is evidence to inspect, not a verdict that the owner is stuck; healthy
# process-lifetime singletons and the observer's own holds are skipped.
fm_lock_monitor_check() {  # [settle-command]: run before the first alarm row
  local settle=${1:-} record lock owner pid mtime now age state parent parent_command reason key old identity
  local waiter waiter_pid waiter_lock waiters first='' limit=300
  local episodes=$'\n' episodes_loaded=0 marker state_abs='' dead_pid
  local candidates="$STATE/.lock-monitor/dead-owner-candidates" seen=$'\n' observed=$'\n'
  # shellcheck disable=SC2034 # Read by the watcher after this check returns.
  FM_LOCK_MONITOR_UNQUEUED=0
  FM_LOCK_MONITOR_PENDING=''
  [ -d "$STATE/.lock-monitor" ] || mkdir "$STATE/.lock-monitor" || return 1
  # Dead-owner candidates from the previous completed check only: an
  # interrupted or failed check leaves none, so it never counts as a poll.
  if [ -f "$candidates" ]; then
    while IFS= read -r key; do
      [ -z "$key" ] || seen="$seen$key"$'\n'
    done < "$candidates"
    rm -f "$candidates"
  fi
  # Adopt pre-upgrade/foreign-home holds into this diagnostic index only.
  while IFS= read -r -d '' lock; do
    _fm_lock_monitor_adopt "$lock" || return 1
  done < <(find "$STATE" -name '*.owner.*' -prune -o \
    \( -name '*.lock' -o -name '*.lock.steal' -o -name '*-lock' \) -print0 2>/dev/null)
  # A local waiter can be blocked on an external shared lock this home has
  # never owned. Its registered reference is sufficient to observe that lock;
  # do not enumerate another home's state or follow its diagnostic index.
  set --
  for waiter in "$STATE"/.lock-monitor.wait.*; do
    [ -f "$waiter" ] || continue
    { IFS= read -r waiter_pid; IFS= read -r lock; } < "$waiter" || continue
    case "$waiter_pid" in ''|*[!0-9]*|0) continue ;; esac
    # Existence-only cleanup, not an owner-liveness verdict. Deadline helpers
    # may die before removing their receipt; batch those removals without a ps
    # per live waiter. Aged counts below still classify zombies via fm_pid_alive.
    if ! kill -0 "$waiter_pid" 2>/dev/null; then
      set -- "$@" "$waiter"
      continue
    fi
    _fm_lock_monitor_adopt "$lock" || return 1
  done
  [ "$#" -eq 0 ] || rm -f -- "$@" 2>/dev/null || true
  fm_epoch_seconds_to now
  for record in "$STATE"/.lock-monitor.hold.*; do
    [ -f "$record" ] || continue
    case "$record" in *.alerted|*.pending) continue ;; esac
    { IFS= read -r lock; IFS= read -r owner; } < "$record" || continue
    if [ ! -f "$owner/pid" ]; then
      rm -f "$record" "$record.alerted" "$record.pending"
      continue
    fi
    # A measured lock costs one stat until its age threshold; any other lock
    # adds one pid read and liveness probe. Owners are resolved only after
    # that verdict, rather than adding several subprocesses to every poll.
    if [ "$_FM_UNAME" = Darwin ]; then
      identity=$(/usr/bin/stat -f '%m:%d:%i' "$owner/pid" 2>/dev/null) || continue
    else
      identity=$(stat -c '%Y:%d:%i' "$owner/pid" 2>/dev/null) || continue
    fi
    IFS=: read -r mtime identity <<< "$identity"
    case "$mtime" in ''|*[!0-9]*) continue ;; esac
    age=$((now - mtime))
    dead_pid=''
    case "${lock##*/}" in
      .fleet-ledger.lock|.watcher-down.lock|.wake-queue.lock)
        [ "$age" -ge "$limit" ] || continue
        ;;
      *)
        IFS= read -r dead_pid 2>/dev/null < "$owner/pid" || [ -n "$dead_pid" ] || continue
        case "$dead_pid" in ''|*[!0-9]*) continue ;; esac
        ! fm_pid_alive "$dead_pid" || continue
        ;;
    esac
    if [ "$owner" != "$lock" ] && ! fm_lock_points_to_owner "$lock" "$owner"; then
      rm -f "$record" "$record.alerted" "$record.pending"
      continue
    fi
    pid=''
    IFS= read -r pid 2>/dev/null < "$owner/pid" || [ -n "$pid" ] || continue
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    [ -z "$dead_pid" ] || [ "$pid" = "$dead_pid" ] || continue
    [ "$pid" != "$$" ] || continue
    [ -n "$state_abs" ] || state_abs=$(cd "$STATE" && pwd -P) || state_abs=$STATE
    case "$lock" in "$state_abs/.watch.lock"|"$state_abs/.supervise-daemon.lock") continue ;; esac
    key="$owner:$pid:$mtime:$identity"
    # Adoption can race the holder's own receipt publication. Deduplicate the
    # ownership episode across all references, including within this poll and
    # across later polls. Load delivered keys only when a hold is actually old.
    if [ "$episodes_loaded" -eq 0 ]; then
      for marker in "$STATE"/.lock-monitor.hold.*.alerted; do
        [ -f "$marker" ] || continue
        old=''
        IFS= read -r old < "$marker" || true
        [ -z "$old" ] || episodes="$episodes$old"$'\n'
      done
      episodes_loaded=1
    fi
    case "$episodes" in *$'\n'"$key"$'\n'*) continue ;; esac
    episodes="$episodes$key"$'\n'
    waiters=0
    for waiter in "$STATE"/.lock-monitor.wait.*; do
      [ -f "$waiter" ] || continue
      { IFS= read -r waiter_pid; IFS= read -r waiter_lock; } < "$waiter" || continue
      if ! fm_pid_alive "$waiter_pid"; then
        rm -f "$waiter"
      elif [ "$waiter_lock" = "$lock" ]; then
        waiters=$((waiters + 1))
      fi
    done
    # A dead owner alarms only when the same owner generation blocks a live
    # waiter on two consecutive completed checks; a reclaim in between clears it.
    if [ -n "$dead_pid" ]; then
      [ "$waiters" -gt 0 ] || continue
      observed="$observed$key"$'\n'
      case "$seen" in *$'\n'"$key"$'\n'*) ;; *) continue ;; esac
    fi
    state=$(ps -o stat= -p "$pid" 2>/dev/null) || state=unknown
    read -r state <<< "$state"
    case "$state" in ''|unknown) fm_pid_alive "$pid" || state=dead ;; esac
    parent=$(ps -o ppid= -p "$pid" 2>/dev/null) || parent=unknown
    read -r parent <<< "$parent"
    # comm names the parent executable without copying prompts or credentials
    # from an arbitrarily large argv into the durable wake queue.
    parent_command=$(ps -o comm= -p "${parent:-0}" 2>/dev/null) || parent_command=unknown
    reason="check: long-held lock: lock=$lock owner=$pid state=${state:-unknown} parent=${parent:-unknown} parent_command=${parent_command:-unknown} age=${age}s waiters=$waiters"
    if [ -n "$dead_pid" ]; then
      pid=''
      IFS= read -r pid 2>/dev/null < "$owner/pid" || [ -n "$pid" ] || continue
      [ "$pid" = "$dead_pid" ] || continue
      [ "$owner" = "$lock" ] || fm_lock_points_to_owner "$lock" "$owner" || continue
      reason="$reason trigger=dead-owner"
    fi
    if [ -n "$settle" ] && ! "$settle"; then
      FM_LOCK_MONITOR_REASON=
      return 0
    fi
    if ! _fm_lock_monitor_queue "long-held-lock-$key" "$reason"; then
      reason="$reason queue=unavailable receipt=$record.alerted"
      printf '%s\n%s\n' "$key" "$reason" > "$record.pending" || return 1
      # shellcheck disable=SC2034 # The watcher bypasses queue-dependent pre-output work.
      FM_LOCK_MONITOR_UNQUEUED=1
      FM_LOCK_MONITOR_PENDING="${FM_LOCK_MONITOR_PENDING}${record}.pending"$'\n'
      [ -z "$first" ] || first="$first; $reason"
    else
      printf '%s\n%s\n' "$key" "$reason" > "$record.alerted" || return 1
      rm -f "$record.pending"
    fi
    [ -n "$first" ] || first=$reason
  done
  if [ "$observed" != $'\n' ]; then
    printf '%s' "$observed" > "$candidates.tmp.$$" && mv -f "$candidates.tmp.$$" "$candidates" || return 1
  fi
  # shellcheck disable=SC2034 # The watcher delivers this already-queued reason.
  FM_LOCK_MONITOR_REASON=$first
}

fm_meta_lock_path() {
  local meta=$1 dir base id
  dir=${meta%/*}
  base=${meta##*/}
  [ "$dir" != "$meta" ] || dir=.
  case "$base" in
    *.meta) id=${base%.meta} ;;
    *) return 1 ;;
  esac
  case "$id" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  printf '%s/.meta-%s.lock\n' "$dir" "$id"
}

# fm_task_set_lock_path: the per-home lock guarding WHICH tasks exist in a home,
# as opposed to fm_meta_lock_path, which guards one task's record.
#
# A per-task lock cannot protect a task that does not exist yet. Forced
# secondmate teardown enumerates a home's task set, locks what it found, and
# then re-enumerates while removing; a fresh spawn publishing a record inside
# that window is invisible to the first enumeration and visible to the second,
# so it gets destructively processed while never lifecycle-locked (reproduced
# with real agents: a record published 0.249s after teardown began was removed
# and its worktree returned to the pool, with both commands reporting success).
# Holding this lock from enumeration through cleanup makes the two operations
# serialize: either the spawn publishes first and the teardown's preflight
# covers it, or the teardown owns the set and the spawn refuses. Both directions
# fail closed.
fm_task_set_lock_path() {  # <state-dir>
  local state=$1
  [ -n "$state" ] || return 1
  case "$state" in *[$'\n\r\t']*) return 1 ;; esac
  printf '%s/.task-set.lock\n' "$state"
}

# Record one thing fm_local_firstmate_state_dirs could not prove: a failure for
# a strict walk, a skipped entry for a tolerant one.
# shellcheck disable=SC2034 # FM_LOCAL_FIRSTMATE_ERROR and _SKIPPED are read by callers.
fm_local_firstmate_unproved() {  # <tolerant|''> <what>
  if [ "$1" = tolerant ]; then
    FM_LOCAL_FIRSTMATE_SKIPPED+=("$2")
    return 0
  fi
  FM_LOCAL_FIRSTMATE_ERROR=$2
  return 1
}

# Every Firstmate state directory on THIS machine whose task records can share a
# machine-local resource with <first-state>: <first-state> itself, then the local
# root home and each local secondmate home registered below it, walked through
# every data/secondmates.md breadth-first. Remote registry entries are skipped,
# because their workers run on another machine.
#
# Sets FM_LOCAL_FIRSTMATE_STATES to that list, <first-state> first and without
# duplicates however each directory is spelled. Returns 1 with
# FM_LOCAL_FIRSTMATE_ERROR naming what could not be proved - an unresolvable
# root, an unsafe or malformed registry, or an unavailable registered local
# home - so a caller refuses rather than treating an unreadable home as one
# with no tasks. With `tolerant` it never fails: it lists every home it can
# read and names each thing it could not prove in FM_LOCAL_FIRSTMATE_SKIPPED,
# for a caller that must not let one broken home stop a whole project.
# Requires bin/fm-secondmate-registry-lib.sh to be sourced first.
# shellcheck disable=SC2034 # FM_LOCAL_FIRSTMATE_ERROR and _SKIPPED are read by callers.
fm_local_firstmate_state_dirs() {  # <first-state> [tolerant]
  local first=$1 tolerant=${2:-} root home reg line child known existing i=0
  local -a homes
  FM_LOCAL_FIRSTMATE_STATES=("$first")
  FM_LOCAL_FIRSTMATE_ERROR=
  FM_LOCAL_FIRSTMATE_SKIPPED=()
  root=$(fm_firstmate_root_home "$FM_HOME") || {
    fm_local_firstmate_unproved "$tolerant" "cannot resolve the root Firstmate home"
    return
  }
  homes=("$root")
  while [ "$i" -lt "${#homes[@]}" ]; do
    home=${homes[$i]}
    i=$((i + 1))
    known=0
    for existing in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
      if [ "$existing" = "$home/state" ] || [ "$existing" -ef "$home/state" ]; then
        known=1
      fi
    done
    [ "$known" = 1 ] || FM_LOCAL_FIRSTMATE_STATES+=("$home/state")
    reg="$home/data/secondmates.md"
    [ ! -e "$reg" ] && [ ! -L "$reg" ] && continue
    [ -f "$reg" ] && [ ! -L "$reg" ] || {
      fm_local_firstmate_unproved "$tolerant" "local Firstmate registry is unsafe at $reg" || return 1
      continue
    }
    if ! cat "$reg" >/dev/null 2>&1; then
      fm_local_firstmate_unproved "$tolerant" "local Firstmate registry cannot be read at $reg" || return 1
      continue
    fi
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "- "*)
          secondmate_registry_parse_line "$line" || {
            fm_local_firstmate_unproved "$tolerant" "malformed local Firstmate registry entry in $reg" || return 1
            continue
          }
          [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
          child=$([ -d "$SECONDMATE_REGISTRY_HOME" ] &&
            CDPATH='' cd -- "$SECONDMATE_REGISTRY_HOME" 2>/dev/null && pwd -P) || {
            fm_local_firstmate_unproved "$tolerant" "registered local Firstmate home is unavailable: $SECONDMATE_REGISTRY_HOME" || return 1
            continue
          }
          known=0
          for existing in "${homes[@]}"; do
            [ "$existing" != "$child" ] || known=1
          done
          [ "$known" = 1 ] || homes+=("$child")
          ;;
      esac
    done < "$reg" || {
      fm_local_firstmate_unproved "$tolerant" "local Firstmate registry cannot be read at $reg" || return 1
    }
  done
}

# The one lock serializing Treehouse slot allocation and return for a project,
# and project capacity admission (bin/fm-project-capacity-lib.sh), which a
# fresh spawn evaluates under it on every backend.
#
# It is anchored in the local root home's state directory so that every home on
# this machine that can reach the same pool - the root, and each secondmate home
# below it, including a remote-seeded home and its own local descendants -
# derives the identical path. Its identity is the project's resolved origin, so
# separate clones of one origin share a single lock; an origin-less local-only
# project falls back to its own worktree top instead of failing to resolve.
fm_treehouse_project_lock_path() {  # <project-dir>
  local project=$1 root origin identity hash top
  [ -d "$project" ] || return 1
  root=$(fm_firstmate_root_home "$FM_HOME") || return 1
  origin=$(git -C "$project" remote get-url origin 2>/dev/null || true)
  if [ -n "$origin" ]; then
    case "$origin" in
      /*) [ ! -d "$origin" ] || origin=$(CDPATH='' cd -- "$origin" 2>/dev/null && pwd -P) || return 1 ;;
      *://*|*:* ) ;;
      *) [ ! -d "$project/$origin" ] || origin=$(CDPATH='' cd -- "$project/$origin" 2>/dev/null && pwd -P) || return 1 ;;
    esac
    identity=$origin
  else
    top=$(git -C "$project" rev-parse --show-toplevel 2>/dev/null) || return 1
    top=$(CDPATH='' cd -- "$top" 2>/dev/null && pwd -P) || return 1
    identity=$top
  fi
  # git hash-object reads only stdin but still resolves a repository from the
  # caller's CWD, so a caller inside a task copy whose git directory cannot be
  # resolved made this return 1 and teardown refused before its pending close
  # was published. The digest is deliberately taken outside a repository so
  # neither the caller's CWD nor the project's object format can rename the
  # shared lock: outside a repository git hashes in its default SHA-1 format,
  # and / is used because it is not a git work tree.
  hash=$(printf '%s' "$identity" | ( cd / && git hash-object --stdin ) 2>/dev/null) || return 1
  [ -d "$root/state" ] || return 1
  printf '%s/.treehouse-project-%s.lock\n' "$root/state" "$hash"
}

# A Treehouse slot has the managed pool's fixed <pool>/<slot>/<repo> layout.
# Require both its pool state and the same Git common directory as the recorded
# project; an ordinary linked worktree is not evidence that Treehouse owns it.
fm_treehouse_pool_slot() {  # <project-dir> <worktree>
  local project=$1 worktree=$2 slot pool state project_common slot_common
  [ -d "$project" ] && [ -d "$worktree" ] || return 1
  slot=$(CDPATH='' cd -- "$worktree" 2>/dev/null && pwd -P) || return 1
  pool=$(dirname "$(dirname "$slot")")
  state="$pool/treehouse-state.json"
  [ -f "$state" ] && [ ! -L "$state" ] || return 1
  project_common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  slot_common=$(git -C "$slot" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  project_common=$(CDPATH='' cd -- "$project_common" 2>/dev/null && pwd -P) || return 1
  slot_common=$(CDPATH='' cd -- "$slot_common" 2>/dev/null && pwd -P) || return 1
  [ "$project_common" = "$slot_common" ]
}

# Slot-owner claim: which task a Treehouse pool slot currently belongs to.
#
# Treehouse can record ownership durably: `treehouse get --lease --lease-holder`
# reserves a slot under a label until `treehouse return --if-lease-holder`
# releases it, and Firstmate uses exactly that for secondmate homes
# (bin/fm-home-seed.sh). Crewmate spawns do not take that path: they acquire
# their slot through the interactive pane-driven `treehouse get`, whose state
# entry is a live process lease (owner_pid plus owner_started_at, and `treehouse
# status` reports in-use from the processes actually running under the path).
# That answers "is anything running here", never "which task owns this", and it
# is released by the very event that makes a task record stale - the worker
# exiting - so a slot whose lease has lapsed reads identical whether it is still
# this task's or has since been handed to another one. Firstmate therefore keeps
# its own claim on top: one file naming the task that took the slot, written by
# bin/fm-spawn.sh under the same project lock that allocates the slot and
# released by bin/fm-teardown.sh when the slot goes back to the pool. Moving
# crewmate spawns onto the durable lease is separate follow-up work.
#
# The claim lives at <pool>/<slot>/.fm-slot-owner - a sibling of the repo
# checkout rather than a file inside it - so claiming a slot can never dirty the
# copy teardown's landed-work checks inspect, and a returned slot carries no
# untracked leftover from it. A checkout path that no longer exists still names
# the claim beside where it was, so a record of a vanished slot can release it.
fm_treehouse_slot_owner_marker() {  # <worktree>
  local worktree=$1 slot
  if [ ! -e "$worktree" ] && [ ! -L "$worktree" ]; then
    slot=$(CDPATH='' cd -- "$(dirname "$worktree")" 2>/dev/null && pwd -P) || return 1
    printf '%s/.fm-slot-owner\n' "$slot"
    return 0
  fi
  slot=$(CDPATH='' cd -- "$worktree" 2>/dev/null && pwd -P) || return 1
  printf '%s/.fm-slot-owner\n' "$(dirname "$slot")"
}

# Claim a pool slot for a task, replacing whatever the previous holder left.
# The rename is atomic, so a reader either sees the old claim or the new one.
# A caller that passes a private directory of its own (on the claim's
# filesystem) has the new claim written there first instead of at the shared,
# pid-named path beside the claim.
fm_treehouse_slot_owner_claim() {  # <worktree> <task-id> <home> [private-dir]
  local worktree=$1 id=$2 home=$3 private=${4:-} marker tmp
  [ -n "$id" ] || return 1
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 1
  # Only a plain claim file may be replaced: renaming onto a directory would
  # move the new claim inside it and leave the slot reading as unclaimable.
  if { [ -e "$marker" ] || [ -L "$marker" ]; } \
     && { [ ! -f "$marker" ] || [ -L "$marker" ]; }; then
    return 1
  fi
  if [ -n "$private" ]; then
    tmp="$private/slot-owner-claim"
  else
    tmp="$marker.tmp.${BASHPID:-$$}"
  fi
  rm -f "$tmp" || return 1
  {
    printf 'task=%s\n' "$id"
    printf 'home=%s\n' "$home"
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$marker" 2>/dev/null || { rm -f "$tmp"; return 1; }
}

# Read the claim on a pool slot and compare it with a task id.
# Sets FM_TREEHOUSE_SLOT_OWNER to one of:
#   mine   - the claim names this task
#   other  - the claim names a different task, so the slot was reassigned
#   absent - no claim: the slot was taken before claims existed, or returned since
#   unsafe - a claim file exists but cannot be read as a claim
# FM_TREEHOUSE_SLOT_OWNER_ID and FM_TREEHOUSE_SLOT_OWNER_HOME carry the recorded
# claimant as evidence. The home is reported, never matched: a home that moved
# must not turn a task's own slot into a refusal.
fm_treehouse_slot_owner_state() {  # <worktree> <task-id>
  local worktree=$1 id=$2 marker line owner_id='' owner_home=''
  FM_TREEHOUSE_SLOT_OWNER=unsafe
  FM_TREEHOUSE_SLOT_OWNER_ID=
  FM_TREEHOUSE_SLOT_OWNER_HOME=
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 0
  if [ ! -e "$marker" ] && [ ! -L "$marker" ]; then
    FM_TREEHOUSE_SLOT_OWNER=absent
    return 0
  fi
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      task=*) owner_id=${line#task=} ;;
      home=*) owner_home=${line#home=} ;;
    esac
  done < "$marker" || return 0
  [ -n "$owner_id" ] || return 0
  # shellcheck disable=SC2034 # Output globals, read by the sourcing caller.
  FM_TREEHOUSE_SLOT_OWNER_ID=$owner_id
  # shellcheck disable=SC2034 # Output globals, read by the sourcing caller.
  FM_TREEHOUSE_SLOT_OWNER_HOME=$owner_home
  if [ "$owner_id" = "$id" ]; then
    FM_TREEHOUSE_SLOT_OWNER=mine
  else
    FM_TREEHOUSE_SLOT_OWNER=other
  fi
}

# True when the claim just read by fm_treehouse_slot_owner_state names a home that is this home, by physical path
# (so a home reached through a symlink or alias still counts, and a claim naming no home or a different one does not).
# The one owner of "is this my own claim": a same-task-ID claim from another home is not mine.
fm_treehouse_slot_claim_home_is_this_home() {
  local owner_home this_home
  [ -n "$FM_TREEHOUSE_SLOT_OWNER_HOME" ] || return 1
  owner_home=$(cd "$FM_TREEHOUSE_SLOT_OWNER_HOME" 2>/dev/null && pwd -P) || return 1
  this_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P) || return 1
  [ "$owner_home" = "$this_home" ]
}

# Teardown return-pending record: bin/fm-teardown.sh writes
# <state>/<id>.teardown-return-pending, naming the task record's spawn_gen,
# as soon as it reserves a pool task's slot and before any cleanup that can
# fail, and removes it when teardown completes. While it names the current
# record, the task's teardown is interrupted and the slot is still held for
# it: the idle reaper selects it by this record unless its worker reads busy,
# teardown's retry waits for project custody, session-start backlog replay
# leaves its record to that retry, and the open-work ledger reports it.
# A teardown that cannot write or rebind this record refuses at once rather
# than continuing without it, so no task is closed while its held slot lacks
# this record.
fm_teardown_return_pending_gen() {  # <file>; prints the last spawn_gen= value
  local line value=
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in spawn_gen=*) value=${line#spawn_gen=} ;; esac
  done < "$1" || return 1
  printf '%s' "$value"
}

# A marker that is a symbolic link, to any target, is not proof that the slot is
# settled, so while the record exists it counts as pending.
fm_teardown_return_pending() {  # <state-dir> <id>
  local marker="$1/$2.teardown-return-pending" meta="$1/$2.meta" marked current
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  [ ! -L "$marker" ] || return 0
  [ -f "$marker" ] || return 1
  marked=$(fm_teardown_return_pending_gen "$marker") || return 1
  current=$(fm_teardown_return_pending_gen "$meta") || return 1
  [ "$marked" = "$current" ]
}

# Drop a task's own claim once its slot is back in the pool. Never removes
# another task's claim, so a misdirected release cannot strip the evidence that
# protects the slot's real owner.
fm_treehouse_slot_owner_release() {  # <worktree> <task-id>
  local worktree=$1 id=$2 marker
  fm_treehouse_slot_owner_state "$worktree" "$id"
  [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] || return 0
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 0
  rm -f "$marker" 2>/dev/null || true
}

fm_failure_episode_reset() {
  local state=$1 mode=${2:-acquire} lock current pid acquired=0 path
  lock="$state/.turnend-claude-blocks.lock"
  case "$mode" in
    acquire)
      fm_lock_try_acquire "$lock" || return 1
      acquired=1
      ;;
    held)
      fm_current_pid current || return 1
      pid=$(cat "$lock/pid" 2>/dev/null || true)
      [ "$pid" = "$current" ] || return 1
      ;;
    *) return 1 ;;
  esac
  for path in \
    "$state/.turnend-claude-blocks" \
    "$state/.claude-autoarm-failure-notified" \
    "$state/.claude-autoarm-failure-alarmed"
  do
    if [ -d "$path" ] && [ ! -L "$path" ]; then
      [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
      return 1
    fi
  done
  if ! rm -f \
    "$state/.turnend-claude-blocks" \
    "$state/.claude-autoarm-failure-notified" \
    "$state/.claude-autoarm-failure-alarmed" \
    2>/dev/null; then
    [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
    return 1
  fi
  [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
  return 0
}

# --- Claude Stop auto-arm generation claims -----------------------------------
# Both Stop-event participants (bin/fm-claude-stop-autoarm.sh and
# bin/fm-turnend-guard.sh --claude) coordinate through the epoch ledger
# state/.claude-autoarm-epoch, whose monotonic epoch sequence IS the claim
# generation. This is an optimistic, generation-based single-flight design:
#
#   - The CURRENT claim is the ledger's latest entry: line 1 begins with the
#     "epoch=N owner_pid=P outcome=O updated_at=T" record. A "rewake" outcome
#     also records "session_pid=S recovery_generation=G", binding that
#     handling turn to its live session-lock owner and watcher recovery episode.
#     A held-close "refused" outcome also records "recovery_generation=G": it
#     is the early-redelivery receipt that the next claim (fm_autoarm_claim_next)
#     consumes, so a refused write must keep that field.
#     A claim taken by a Stop firing whose payload named its Claude session also
#     records "claude_session=C", which every later owned write of that
#     generation keeps.
#     Line 2 is the claiming process's pid-identity, the same identity every other
#     supervision lock in this repo records (fm_pid_identity above). The
#     identity is MANDATORY: a claimant that cannot record it does not claim
#     (continuity falls to the synchronous guard), and the identity is read
#     from the ledger entry alone - never substituted from any lock - so a
#     reused pid can never authenticate someone else's stale entry.
#   - A claim is OPEN (fm_autoarm_claim_open) while its outcome is "arming",
#     its owner pid is alive, its recorded identity successfully recomputes
#     and matches that pid, and it is not STUCK - stuck meaning both the
#     ledger entry and the watcher beacon (state/.last-watcher-beat) are older
#     than the guard grace, which proves the owner hung mid-arm with nothing
#     supervising (every legitimate arming phase with no watcher is bounded in
#     seconds, while a healthy hours-long cycle keeps the beacon beating).
#     For a firing that names its Claude session, a claim recorded under a
#     different claude_session is not open either: Claude delivers a hook's
#     exit-2 rewake to the session that launched it, so a claim from a session
#     Claude has since continued under a new id (a backgrounded session's
#     --fork-session resume, still under the lock-holding front end) can only
#     wake a conversation nobody runs. A claim or a caller without a session
#     is judged as before.
#   - Every firing DEFERS (exits 0) to an open claim; anything else - a
#     terminal outcome, a dead or identity-mismatched owner, a stuck owner, an
#     identityless entry, an earlier session's claim, or no claim at all - lets
#     the next firing take generation N+1 (fm_autoarm_claim_next). Taking a
#     newer generation IS the reclaim: a steady-state predecessor is never
#     signalled or revoked.
#   - The owner lock state/.claude-autoarm.lock is a micro-mutex for ledger
#     updates and re-emit delivery decisions; it is never held across a lock
#     wait, arming, or output. docs/watcher-continuity.md owns the delivery
#     exclusion. A holder that dies inside the hold is reclaimed by
#     fm_lock_try_acquire's ordinary dead-owner steal.
#   - A superseded owner goes COMPLETELY silent - cleanup only. Ownership is
#     re-verified before every side effect: each arm invocation, each
#     episode-state mutation, each ledger write, and each continuation.
#   - The irrevocable commit point of a translation is the EXIT STATUS: the
#     harness delivers the collected stderr banner only on exit 2 and discards
#     it on exit 0. Markerless outcomes commit with the owned terminal ledger
#     write. The once-per-episode failure notice commits only when its marker is
#     created after the winning "failed" write in the same owned critical
#     section. A superseded generation or failed required-marker creation is
#     refused and exits 0 silently even after printing; a later generation
#     supersedes the terminal entry and retries the notice.
#
# This structurally removes the failure classes the lock-held-across-arm
# design produced: a hung owner deferring every later firing forever (observed
# 2026-08-26: a hook hung mid-arm with its ledger frozen at "arming" kept the
# watcher from ever being auto-re-armed again; and 2026-08-14: a finished
# claim whose leftover lock silenced both participants for 40 beacon-less
# minutes), a reclaim mutex held across a blocking banner write recreating the
# same unreclaimable-live-owner shape, and a reclaimed-but-alive owner racing
# its replacement to translate one close twice.
#
# Two bounded residuals are ACCEPTED INTENT, because closing them absolutely
# would require a mutex held across output or steady-state revocation, both
# deliberately rejected: (1) an owner that dies between its owned terminal
# write and its own process exit leaves a committed outcome whose banner was
# never delivered (process-death territory; the durable wake queue retains the
# underlying event), and (2) a hung old-build owner that resumes during the
# one legacy upgrade window may add one duplicate continuation. Each residual
# costs at most one extra exit-2 continuation turn absorbed by the durable
# idempotent wake queue. A claim misread as stuck in a pathological race
# (e.g. a beacon read right at system wake) likewise yields at most one extra
# arm that the watcher singleton dedupes, while the superseded owner still
# goes silent.
#
# fm_autoarm_claim_abandoned / fm_autoarm_release_abandoned below survive as
# the LEGACY shim for a lock-holding claim from a pre-generation build (the
# lock carries a role file only in that legacy shape, and in the guard's own
# short terminal-check hold): a live legacy owner still defers per the legacy
# proof, and a proven-abandoned one is reclaimed once through the steal mutex
# - with an identity-verified live owner retired via TERM first, because old
# code cannot re-check generations - so an upgrade mid-session can neither
# double-arm nor deadlock behind a hung legacy hook.
_fm_autoarm_epoch_field() {  # <epoch-file> <field>
  local file=$1 field=$2 tok
  local -a toks=()
  [ -r "$file" ] || return 1
  # 2> before <: a failed input redirection reports through whatever stderr is
  # current when it runs, so the suppression has to be established first.
  IFS=' ' read -r -a toks 2>/dev/null < "$file" || return 1
  for tok in ${toks[@]+"${toks[@]}"}; do
    case "$tok" in
      "$field="?*) printf '%s\n' "${tok#*=}"; return 0 ;;
    esac
  done
  return 1
}

# Parse the current ledger claim. Sets FM_AUTOARM_GEN, FM_AUTOARM_OWNER,
# FM_AUTOARM_OUTCOME, FM_AUTOARM_SESSION, FM_AUTOARM_RECOVERY,
# FM_AUTOARM_CLAUDE_SESSION (empty for an entry that recorded none), and
# FM_AUTOARM_IDENTITY (line 2 of the entry, and ONLY
# line 2 - identity is never substituted from a lock, so a transient
# micro-mutex hold or a reused pid can never authenticate a stale entry).
fm_autoarm_ledger_read() {  # <state-dir>
  local state=$1 epoch
  epoch="$state/.claude-autoarm-epoch"
  FM_AUTOARM_GEN=
  FM_AUTOARM_OWNER=
  FM_AUTOARM_OUTCOME=
  FM_AUTOARM_SESSION=
  FM_AUTOARM_RECOVERY=
  FM_AUTOARM_CLAUDE_SESSION=
  FM_AUTOARM_IDENTITY=
  FM_AUTOARM_GEN=$(_fm_autoarm_epoch_field "$epoch" epoch) || return 1
  FM_AUTOARM_OWNER=$(_fm_autoarm_epoch_field "$epoch" owner_pid) || return 1
  FM_AUTOARM_OUTCOME=$(_fm_autoarm_epoch_field "$epoch" outcome) || return 1
  FM_AUTOARM_SESSION=$(_fm_autoarm_epoch_field "$epoch" session_pid 2>/dev/null || true)
  FM_AUTOARM_RECOVERY=$(_fm_autoarm_epoch_field "$epoch" recovery_generation 2>/dev/null || true)
  FM_AUTOARM_CLAUDE_SESSION=$(_fm_autoarm_epoch_field "$epoch" claude_session 2>/dev/null || true)
  case "$FM_AUTOARM_GEN" in
    ''|*[!0-9]*) return 1 ;;
  esac
  FM_AUTOARM_IDENTITY=$(sed -n '2p' "$epoch" 2>/dev/null || true)
  return 0
}

# True while the CURRENT ledger claim is open and healthy - the defer predicate
# both Stop participants use. Open means: outcome "arming", a live owner whose
# mandatory recorded identity recomputes and matches its pid, and not stuck
# (the contract comment above owns the stuck proof). fm_path_age reports an
# absent beacon as ancient, which is exactly right: arming for a full grace
# window without producing a first beat is the same hang. An identityless
# entry is never open: real generation claims always record identity, a legacy
# build's entry gets its deference from its held role-carrying lock through
# the legacy shim, and anything else must not defer. A caller that names its
# Claude session (the Stop payload's session_id) also finds a claim recorded
# under another session not open.
fm_autoarm_claim_open() {  # <state-dir> [grace] [claude-session]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}} session=${3:-} epoch current
  epoch="$state/.claude-autoarm-epoch"
  case "$grace" in
    ''|*[!0-9]*|0) grace=$(fm_poll_derived_grace) ;;
  esac
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_OUTCOME" = arming ] || return 1
  if [ -n "$session" ] && [ -n "$FM_AUTOARM_CLAUDE_SESSION" ] \
    && [ "$session" != "$FM_AUTOARM_CLAUDE_SESSION" ]; then
    return 1
  fi
  fm_pid_alive "$FM_AUTOARM_OWNER" || return 1
  [ -n "$FM_AUTOARM_IDENTITY" ] || return 1
  current=$(fm_pid_identity "$FM_AUTOARM_OWNER" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  [ "$current" = "$FM_AUTOARM_IDENTITY" ] || return 1
  if [ "$(fm_path_age "$epoch")" -ge "$grace" ] \
    && ! fm_watcher_beacon_fresh "$state" "$grace"; then
    return 1
  fi
  return 0
}

# True when a stale mid-turn beacon is explained by a healthy Claude Stop
# auto-arm generation, so the model-aware consumers (inbox readiness and the
# watchdog) must not report supervision off. The pull warning and turn-end guard
# never use it; docs/turnend-guard.md owns that split.
#
# Healthy means outcome=rewake with no exhausted-failure marker, bound to the
# current session-lock pid and current watcher recovery generation. The rewake
# ledger must also be at least as new as the last watcher beacon: later watcher
# activity supersedes that rewake, so it cannot explain the current gap.
#
# A missing generation, a failed or exhausted episode, an open arming claim, a
# changed or dead session lock, a moved recovery generation, or an absent/later
# beacon all fail it, so a genuine lapse stays loud. Cursor autoarm homes have no
# Claude epoch ledger and fail this, keeping their fresh-beacon-only
# model-aware verdict. The rewake and beacon may both be older than grace: a
# legitimate handling turn can outrun grace, which is the false alarm this
# exists to stop.
fm_autoarm_midturn_healthy() {  # <state-dir> [grace]
  local state=$1 lock_pid recovery epoch_mtime beacon_mtime
  [ -e "$state/.claude-autoarm-failure-notified" ] && return 1
  [ -e "$state/.claude-autoarm-failure-alarmed" ] && return 1
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_OUTCOME" = rewake ] || return 1
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  [ -n "$FM_AUTOARM_SESSION" ] && [ "$FM_AUTOARM_SESSION" = "$lock_pid" ] || return 1
  fm_pid_alive "$lock_pid" || return 1
  fm_recovery_marker_read "$state/.watcher-down" || return 1
  recovery=${FM_RECOVERY_MARKER_TOKEN##*:}
  [ -n "$FM_AUTOARM_RECOVERY" ] && [ "$FM_AUTOARM_RECOVERY" = "$recovery" ] || return 1
  epoch_mtime=$(fm_path_mtime "$state/.claude-autoarm-epoch") || return 1
  beacon_mtime=$(fm_path_mtime "$state/.last-watcher-beat") || return 1
  [ "$epoch_mtime" -ge "$beacon_mtime" ]
}

# Atomically publish this process as the owner of generation N+1, recording
# the claimant's Claude session when it names one (an id outside
# [A-Za-z0-9._-] is recorded as none).
# Wait at most ten seconds for the queue lock before taking the ownership
# micro-mutex, so claim publication cannot race a re-emit drain's mutations.
# Returns 0 with FM_AUTOARM_MY_GEN and FM_AUTOARM_PREVIOUS_REFUSED_RECOVERY
# (the preceding held-close refusal's episode, if any) set on success, 2 when a
# competing claimant won the race (the ledger holds a claim open to this
# session), and 1 when the queue-lock wait expires, the micro-mutex is
# contended, the mandatory identity cannot be computed, or the write failed.
fm_autoarm_claim_next() {  # <state-dir> [grace] [claude-session]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}} claude_session=${3:-} lock epoch pid gen identity tmp queue_lock
  lock="$state/.claude-autoarm.lock"
  epoch="$state/.claude-autoarm-epoch"
  queue_lock="$state/.wake-queue.lock"
  FM_AUTOARM_MY_GEN=
  FM_AUTOARM_PREVIOUS_REFUSED_RECOVERY=
  case "$claude_session" in
    *[!A-Za-z0-9._-]*) claude_session= ;;
  esac
  # Resolve the pid into a variable FIRST: expanding ${BASHPID:-$$} inside a
  # command substitution would resolve it in that subshell, recording the
  # identity of a process that exits immediately.
  pid=${BASHPID:-$$}
  identity=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$identity" ] || return 1
  fm_lock_acquire_wait_max "$queue_lock" 10 || return 1
  if ! fm_lock_try_acquire "$lock"; then
    fm_lock_release "$queue_lock"
    return 1
  fi
  if fm_autoarm_claim_open "$state" "$grace" "$claude_session"; then
    fm_lock_release "$lock"
    fm_lock_release "$queue_lock"
    return 2
  fi
  # claim_open read the predecessor under both locks. Only a held-close
  # refusal carries its recovery generation; consuming that terminal entry
  # bounds early redelivery to this refusal rather than every unacked Stop.
  if [ "$FM_AUTOARM_OUTCOME" = refused ]; then
    # shellcheck disable=SC2034 # Read by the Stop hook after claim publication.
    FM_AUTOARM_PREVIOUS_REFUSED_RECOVERY=$FM_AUTOARM_RECOVERY
  fi
  gen=$(_fm_autoarm_epoch_field "$epoch" epoch 2>/dev/null || true)
  case "$gen" in
    ''|*[!0-9]*) gen=0 ;;
  esac
  gen=$((gen + 1))
  tmp="$epoch.tmp.$pid"
  if ! {
      printf 'epoch=%s owner_pid=%s outcome=arming updated_at=%s' \
        "$gen" "$pid" "$(date +%s)"
      [ -z "$claude_session" ] || printf ' claude_session=%s' "$claude_session"
      printf '\n%s\n' "$identity"
    } > "$tmp" 2>/dev/null || ! mv -f "$tmp" "$epoch" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    fm_lock_release "$lock"
    fm_lock_release "$queue_lock"
    return 1
  fi
  fm_lock_release "$lock"
  fm_lock_release "$queue_lock"
  # shellcheck disable=SC2034 # Read by callers after the claim succeeds.
  FM_AUTOARM_MY_GEN=$gen
  return 0
}

# Write a new outcome for a generation this process still owns, re-verified
# under the micro-mutex so a superseded owner can never clobber a newer claim.
# With a fourth argument, create that marker after the ledger rename in the same
# owned critical section (the once-per-episode failure notice). A marker failure
# refuses the commit even though its terminal ledger entry remains; marker-first
# ordering could permanently suppress a notice whose ledger write never won.
# Returns 0 committed, 2 refused (superseded or required-marker failure), and 1
# unable (bounded contention or ledger-write failure).
fm_autoarm_write_owned() {  # <state-dir> <gen> <outcome> [marker-file] [session-pid] [recovery-generation]
  local state=$1 gen=$2 outcome=$3 marker=${4:-} session=${5:-} recovery=${6:-} lock epoch pid identity tmp i
  lock="$state/.claude-autoarm.lock"
  epoch="$state/.claude-autoarm-epoch"
  pid=${BASHPID:-$$}
  i=0
  while ! fm_lock_try_acquire "$lock"; do
    [ "$i" -lt 20 ] || return 1
    sleep 0.02
    i=$((i + 1))
  done
  if ! fm_autoarm_ledger_read "$state" \
    || [ "$FM_AUTOARM_GEN" != "$gen" ] || [ "$FM_AUTOARM_OWNER" != "$pid" ]; then
    fm_lock_release "$lock"
    return 2
  fi
  identity=$FM_AUTOARM_IDENTITY
  tmp="$epoch.tmp.$pid"
  if ! {
      printf 'epoch=%s owner_pid=%s outcome=%s updated_at=%s' \
        "$gen" "$pid" "$outcome" "$(date +%s)"
      [ -z "$session" ] || printf ' session_pid=%s' "$session"
      [ -z "$recovery" ] || printf ' recovery_generation=%s' "$recovery"
      [ -z "$FM_AUTOARM_CLAUDE_SESSION" ] || printf ' claude_session=%s' "$FM_AUTOARM_CLAUDE_SESSION"
      printf '\n'
      [ -z "$identity" ] || printf '%s\n' "$identity"
    } > "$tmp" 2>/dev/null || ! mv -f "$tmp" "$epoch" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    fm_lock_release "$lock"
    return 1
  fi
  if [ -n "$marker" ] && ! : > "$marker" 2>/dev/null; then
    fm_lock_release "$lock"
    return 2
  fi
  fm_lock_release "$lock"
  return 0
}

# Lockless pre-side-effect ownership check: true while the ledger still names
# <gen> owned by this process. A superseded owner must go silent instead of
# arming, mutating shared state, or emitting.
fm_autoarm_still_owner() {  # <state-dir> <gen>
  local state=$1 gen=$2 pid
  pid=${BASHPID:-$$}
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_GEN" = "$gen" ] && [ "$FM_AUTOARM_OWNER" = "$pid" ]
}

fm_autoarm_reset_owned() {  # <state-dir> <gen>
  local state=$1 gen=$2 lock pid
  lock="$state/.claude-autoarm.lock"
  pid=${BASHPID:-$$}
  fm_lock_try_acquire "$lock" || return 2
  if ! fm_autoarm_ledger_read "$state" \
    || [ "$FM_AUTOARM_GEN" != "$gen" ] || [ "$FM_AUTOARM_OWNER" != "$pid" ]; then
    fm_lock_release "$lock"
    return 2
  fi
  if ! fm_failure_episode_reset "$state"; then
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
  return 0
}

# LEGACY shim (see the contract comment above): the abandonment proof for a
# lock-holding claim from a pre-generation build, recognizable by the role
# file only such claims and the guard's short terminal-check hold publish.
# A live legacy owner defers per this proof; a finished, identity-mismatched,
# or stuck one is abandoned:
#
#   1. the owner lock exists and carries the auto-arm role,
#   2. its recorded pid is numeric,
#   3. a recorded pid-identity that no longer matches the live pid is
#      abandonment on its own (pid reuse after a group kill), and otherwise
#   4. the ledger's owner_pid is exactly that pid and its outcome is present
#      and either is not "arming", or is "arming" while both the ledger entry
#      and the watcher beacon are older than the guard grace (the same stuck
#      proof as fm_autoarm_claim_open).
fm_autoarm_claim_abandoned() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}} epoch lock role pid owner outcome recorded current
  lock="$state/.claude-autoarm.lock"
  epoch="$state/.claude-autoarm-epoch"
  case "$grace" in
    ''|*[!0-9]*|0) grace=$(fm_poll_derived_grace) ;;
  esac
  [ -e "$lock" ] || [ -L "$lock" ] || return 1
  role=$(fm_lock_role "$lock")
  [ "$role" = autoarm ] || return 1
  pid=$(cat "$lock/pid" 2>/dev/null || true)
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  recorded=$(cat "$lock/pid-identity" 2>/dev/null || true)
  if [ -n "$recorded" ] && current=$(fm_pid_identity "$pid" 2>/dev/null) \
    && [ -n "$current" ] && [ "$current" != "$recorded" ]; then
    return 0
  fi
  owner=$(_fm_autoarm_epoch_field "$epoch" owner_pid) || return 1
  [ "$owner" = "$pid" ] || return 1
  outcome=$(_fm_autoarm_epoch_field "$epoch" outcome) || return 1
  case "$outcome" in
    '') return 1 ;;
    arming)
      [ "$(fm_path_age "$epoch")" -ge "$grace" ] || return 1
      ! fm_watcher_beacon_fresh "$state" "$grace" || return 1
      return 0
      ;;
  esac
  return 0
}

# Remove a proven-abandoned legacy claim so the next claimant can arm. The
# proof is re-verified while holding the lock's steal mutex, the same
# serialization fm_lock_try_acquire uses for stale-owner reclaim: while it is
# held no other process can publish the primary lock, so the window between
# proving abandonment and removing the lock cannot swallow a genuine new
# claim.
#
# Old-build code cannot re-check generations, so a LIVE proven-abandoned
# legacy owner whose recorded identity is verified to match its pid is retired
# with TERM before the lock is removed: once the TERM is successfully queued
# the process can never resume normal execution (delivery precedes any further
# user code when it continues), so a short bounded wait for observed exit is a
# courtesy, not a requirement. A pid is never signalled without a verified
# matching identity; when the kill itself fails or the identity stops matching
# mid-procedure (pid reuse), the reclaim refuses. Missing identity evidence
# never blocks the reclaim of a proven-abandoned claim - it only disables the
# TERM and the ledger graft below, keeping the documented bounded
# upgrade-window residual instead of the deadlock.
fm_autoarm_release_abandoned() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}} lock steal epoch lock_pid recorded current owner line1 tmp i
  lock="$state/.claude-autoarm.lock"
  steal="$lock.steal"
  epoch="$state/.claude-autoarm-epoch"
  fm_autoarm_claim_abandoned "$state" "$grace" || return 1
  fm_lock_try_acquire_steal_mutex "$steal" || return 1
  if ! fm_autoarm_claim_abandoned "$state" "$grace"; then
    fm_lock_release "$steal"
    return 1
  fi
  lock_pid=$(cat "$lock/pid" 2>/dev/null || true)
  recorded=$(cat "$lock/pid-identity" 2>/dev/null || true)
  if [ -n "$recorded" ] && fm_pid_alive "$lock_pid" \
    && current=$(fm_pid_identity "$lock_pid" 2>/dev/null) \
    && [ -n "$current" ] && [ "$current" = "$recorded" ]; then
    # A live pid still answering to the recorded identity IS the genuine
    # legacy owner (proven stuck or blocked after a terminal write): retire it
    # before removing its lock, because old-build code cannot re-check
    # generations. A pid the recorded identity does NOT verify - reused,
    # unverifiable, or never recorded - is NEVER signalled; those shapes are
    # reclaimed as-is, which is safe exactly because the recorded owner is
    # gone or was never provably this process.
    if ! kill -TERM "$lock_pid" 2>/dev/null; then
      fm_lock_release "$steal"
      return 1
    fi
    i=0
    while [ "$i" -lt 20 ] && fm_pid_alive "$lock_pid"; do
      sleep 0.05
      i=$((i + 1))
    done
  fi
  # Preserve the legacy lock's identity evidence in the ledger before the lock
  # disappears, keeping the ledger's original mtime so the stuck proof's age
  # window is not silently reopened. Best effort.
  if [ -n "$recorded" ] && [ -n "$lock_pid" ] \
    && owner=$(_fm_autoarm_epoch_field "$epoch" owner_pid 2>/dev/null) \
    && [ "$owner" = "$lock_pid" ] \
    && [ -z "$(sed -n '2p' "$epoch" 2>/dev/null)" ]; then
    line1=$(sed -n '1p' "$epoch" 2>/dev/null || true)
    tmp="$epoch.tmp.${BASHPID:-$$}"
    if [ -n "$line1" ] \
      && printf '%s\n%s\n' "$line1" "$recorded" > "$tmp" 2>/dev/null \
      && touch -r "$epoch" "$tmp" 2>/dev/null \
      && mv -f "$tmp" "$epoch" 2>/dev/null; then
      :
    fi
    rm -f "$tmp" 2>/dev/null || true
  fi
  fm_lock_remove_path "$lock" || true
  fm_lock_release "$steal"
  [ -e "$lock" ] || [ -L "$lock" ] || return 0
  return 1
}

fm_wake_clean_field() {
  LC_ALL=C tr '\t\r\n' '   '
}
# While fm_wake_append waits for the queue lock, its row is the pending record
# that fm_wake_pending_settle can make durable from an FM_LOCK_WAIT_TICK hook.
FM_WAKE_PENDING_KIND=
FM_WAKE_PENDING_KEY=
FM_WAKE_PENDING_PAYLOAD=
fm_wake_append() {
  local status=0
  FM_WAKE_PENDING_KIND=$1 FM_WAKE_PENDING_KEY=${2-} FM_WAKE_PENDING_PAYLOAD=${3-}
  if ! fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"; then
    FM_WAKE_PENDING_KIND=
    return 1
  fi
  _fm_wake_spill_replay_locked || status=$?
  if [ "$status" -eq 0 ] && [ -n "$FM_WAKE_PENDING_KIND" ]; then
    _fm_wake_append_row_locked "$@" pending || status=$?
  fi
  FM_WAKE_PENDING_KIND=
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

# fm_wake_pending_settle: make the in-flight fm_wake_append row durable without
# waiting. It is appended when the queue lock is free now; otherwise, or while
# this process already holds that lock, it is spilled to STATE/.wake-spill.<seq>
# (temp file, then a hard link that never replaces an existing spill: a
# failed link moves this row to the next sequence and tries again, whether or
# not the contested spill was replayed away before the failure returned).
# Returns 1 only when the row is neither appended nor spilled.
fm_wake_pending_settle() {
  local status=1 f n seq=0 tmp current held='' tries=0
  local _fm_lock_observation_only=1
  [ -n "$FM_WAKE_PENDING_KIND" ] || return 0
  set -- "$FM_WAKE_PENDING_KIND" "$FM_WAKE_PENDING_KEY" "$FM_WAKE_PENDING_PAYLOAD"
  fm_current_pid current || return 1
  IFS= read -r held 2>/dev/null < "$FM_WAKE_QUEUE_LOCK/pid" || true
  if [ "$held" != "$current" ] && fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK"; then
    status=0
    fm_wake_append_locked "$@" || status=$?
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    if [ "$status" -eq 0 ]; then
      FM_WAKE_PENDING_KIND=
      return 0
    fi
  fi
  case "$1" in signal|stale|check|heartbeat) ;; *) return 1 ;; esac
  for f in "$STATE"/.wake-spill.[0-9]*; do
    case "${f##*.}" in *[!0-9]*) continue ;; esac
    n=$((10#${f##*.}))
    [ "$n" -le "$seq" ] || seq=$n
  done
  tmp="$STATE/.wake-spill.tmp.$$"
  if { printf '%s\n' "$1" && printf '%s' "$2" | fm_wake_clean_field && printf '\n' \
      && printf '%s' "$3" | fm_wake_clean_field && printf '\n'; } > "$tmp"; then
    while [ "$tries" -lt 64 ]; do
      seq=$((seq + 1)) tries=$((tries + 1))
      printf -v n '%010d' "$seq"
      if ln "$tmp" "$STATE/.wake-spill.$n" 2>/dev/null; then
        rm -f "$tmp"
        FM_WAKE_PENDING_KIND=
        return 0
      fi
    done
  fi
  rm -f "$tmp"
  return 1
}

# fm_wake_spill_replay: queue every spilled row in sequence order, waiting for
# the queue lock. A spill file is removed only after its row is appended.
fm_wake_spill_replay() {
  local status=0
  set -- "$STATE"/.wake-spill.[0-9]*
  [ -f "$1" ] || return 0
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  _fm_wake_spill_replay_locked || status=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

_fm_wake_spill_replay_locked() {
  local f kind key payload
  for f in "$STATE"/.wake-spill.[0-9]*; do
    [ -f "$f" ] || continue
    { IFS= read -r kind && IFS= read -r key && IFS= read -r payload; } < "$f" || return 1
    _fm_wake_append_row_locked "$kind" "$key" "$payload" || return 1
    rm -f "$f" || return 1
  done
}

# fm_wake_append_locked <kind> <key> <payload>
# Locked core of fm_wake_append: appends the wake row under an already-held
# FM_WAKE_QUEUE_LOCK. Callers that must commit another durable record atomically
# with the append (holding this lock excludes the drain's acknowledgement, which
# deletes consumed rows under the same lock) acquire the lock once, run this and
# their own write, then release. Spilled rows are appended first, in order.
fm_wake_append_locked() {
  _fm_wake_spill_replay_locked || return 1
  _fm_wake_append_row_locked "$@"
}

_fm_wake_append_row_locked() {
  local kind=$1 key=$2 payload=$3 clean_key clean_payload epoch seq seq_file seq_tmp status
  local recovery_marker pending_event
  case "$kind" in
    signal|stale|check|heartbeat) ;;
    *) printf 'fm_wake_append: invalid wake kind: %s\n' "$kind" >&2; return 2 ;;
  esac

  clean_key=$(printf '%s' "$key" | fm_wake_clean_field)
  clean_payload=$(printf '%s' "$payload" | fm_wake_clean_field)
  case "$kind:$clean_key" in
    check:*.check.sh\#event:*)
      # Keep the original sequence while this event is pending, including after
      # presentation. A retry must not escape that presentation's ack cutoff.
      if [ -e "$FM_WAKE_QUEUE" ]; then
        pending_event=$(awk -F '\t' -v key="$clean_key" '
          NF == 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 == "check" && $4 == key { found=1 }
          END { print found + 0 }
        ' "$FM_WAKE_QUEUE") || return 1
        [ "$pending_event" != 1 ] || return 0
      fi
      ;;
  esac
  epoch=$(date +%s)
  seq_file="$STATE/.wake-queue.seq"
  recovery_marker="$STATE/.watcher-down"
  status=0

  _fm_recovery_marker_publish "$recovery_marker" downtime "" append || status=$?
  if [ "$status" -eq 0 ] && [ "${4:-}" = pending ] && [ -z "$FM_WAKE_PENDING_KIND" ]; then
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
    _fm_wake_spill_replay_locked
    return
  fi
  # The counter is replaced by rename and an unreadable one fails the append:
  # a counter that reads as 0 after earlier appends reuses a seq, and main's
  # --ack-through cutoff then consumes the new row without ever showing it.
  if [ "$status" -eq 0 ]; then
    seq=0
    if [ -e "$seq_file" ] || [ -L "$seq_file" ]; then
      seq=$(cat "$seq_file" 2>/dev/null) || seq=
      case "$seq" in
        ''|*[!0-9]*)
          printf 'fm_wake_append: wake counter %s is unreadable or not a number; write the highest wake seq ever issued to it\n' "$seq_file" >&2
          status=1
          ;;
      esac
    fi
  fi
  if [ "$status" -eq 0 ] && [ -s "$FM_WAKE_QUEUE" ]; then
    seq=$(LC_ALL=C awk -F '\t' -v seq="$seq" '
      $2 ~ /^[0-9]+$/ && $2 + 0 > seq + 0 { seq = $2 }
      END { print seq + 0 }
    ' "$FM_WAKE_QUEUE") || status=1
  fi
  if [ "$status" -eq 0 ]; then
    seq=$((seq + 1))
    seq_tmp=$(mktemp "${seq_file}.tmp.XXXXXX" 2>/dev/null) || status=1
  fi
  if [ "$status" -eq 0 ]; then
    if ! printf '%s\n' "$seq" > "$seq_tmp" || ! mv -f "$seq_tmp" "$seq_file"; then
      rm -f "$seq_tmp"
      status=1
    fi
  fi
  if [ "$status" -eq 0 ]; then
    printf '%s\t%s\t%s\t%s\t%s\n' "$epoch" "$seq" "$kind" "$clean_key" "$clean_payload" >> "$FM_WAKE_QUEUE" || status=$?
  fi
  if [ "$status" -ne 0 ]; then
    _fm_wake_append_recovery_restore_locked || true
  else
    FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
    FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
  fi
  return "$status"
}

# fm_wake_queued_keys <kind>
# Print the distinct keys currently queued for <kind>, oldest first. Read under
# the append lock so a concurrent append is never observed half-written. The
# durable queue stays the authority: a key appears here exactly while a record
# for it is queued and unacknowledged, and disappears only after post-handling
# acknowledgement consumes it.
fm_wake_queued_keys() {
  local kind=$1
  case "$kind" in
    signal|stale|check|heartbeat) ;;
    *) printf 'fm_wake_queued_keys: invalid wake kind: %s\n' "$kind" >&2; return 2 ;;
  esac
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  fm_wake_queued_keys_locked "$kind"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
}

fm_wake_queued_keys_locked() {
  local kind=$1
  awk -F '\t' -v kind="$kind" 'NF >= 5 && $3 == kind && !seen[$4]++ { print $4 }' \
    "$FM_WAKE_QUEUE" 2>/dev/null || true
}

fm_wake_secondmate_progress_marker_write() { # <task> <observed-at> <oldest-row-key>
  local task=$1 observed_at=$2 oldest_row_key=$3 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$observed_at" in ''|*[!0-9]*) return 1 ;; esac
  case "$oldest_row_key" in ''|*[!0-9-]*) return 1 ;; esac
  marker="$STATE/.secondmate-wake-progress-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-progress.XXXXXX") || return 1
  if ! printf '%s\t%s\n' "$observed_at" "$oldest_row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_ring_marker_write() { # <task> <row-key>
  local task=$1 row_key=$2 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  marker="$STATE/.secondmate-wake-ring-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-ring.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_stall_marker_write() { # <task> <row-key>
  local task=$1 row_key=$2 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  marker="$STATE/.secondmate-wake-stall-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-wake-stall.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_secondmate_stall_receipt_write() { # <task> <row-key>
  local task=$1 row_key=$2 root task_dir receipt tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$row_key" in ''|*[!0-9-]*) return 1 ;; esac
  root="$STATE/.secondmate-wake-stall-receipts"
  task_dir="$root/$task"
  if [ -e "$root" ] || [ -L "$root" ]; then
    [ -d "$root" ] && [ ! -L "$root" ] || return 1
  else
    mkdir "$root" || return 1
    chmod 0700 "$root" || return 1
  fi
  if [ -e "$task_dir" ] || [ -L "$task_dir" ]; then
    [ -d "$task_dir" ] && [ ! -L "$task_dir" ] || return 1
  else
    mkdir "$task_dir" || return 1
    chmod 0700 "$task_dir" || return 1
  fi
  receipt="$task_dir/$row_key"
  [ "$(cat "$receipt" 2>/dev/null || true)" != "$row_key" ] || return 0
  tmp=$(mktemp "$task_dir/.receipt.XXXXXX") || return 1
  if ! printf '%s\n' "$row_key" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! _fm_atomic_replace "$tmp" "$receipt"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_wake_commit_secondmate_stall_receipts_through() { # <cutoff> [<rows-file>]
  local cutoff=$1 rows=${2:-} key seq rest epoch task row_key
  while IFS= read -r key; do
    seq=${key##*-}
    rest=${key%-*}
    epoch=${rest##*-}
    task=${rest#secondmate-wake-loop-}
    task=${task%-"$epoch"}
    case "$seq" in ''|*[!0-9]*) return 1 ;; esac
    case "$epoch" in ''|*[!0-9]*) return 1 ;; esac
    case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
    row_key="$epoch-$seq"
    fm_wake_secondmate_stall_receipt_write "$task" "$row_key" || return 1
  done < <(awk -F '\t' -v cutoff="$cutoff" -v rows="$rows" '
    BEGIN { if (rows != "") while ((getline line < rows) > 0) owned[line]=1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && $2 <= cutoff \
      && (rows == "" || ($2 in owned)) && $3 == "check" \
      && $4 ~ /^secondmate-wake-loop-[A-Za-z0-9._-]+-[0-9]+-[0-9]+$/ { print $4 }
  ' "$FM_WAKE_QUEUE" 2>/dev/null)
}

fm_wake_restore_queue() {
  local drained=$1 restore
  restore="$STATE/.wake-queue.restore.$(fm_current_pid)"
  if [ -e "$FM_WAKE_QUEUE" ]; then
    cat "$drained" "$FM_WAKE_QUEUE" > "$restore" && mv "$restore" "$FM_WAKE_QUEUE"
  else
    mv "$drained" "$FM_WAKE_QUEUE"
  fi
}

# fm_wake_queue_prune_task <state> <task-id> [target]
# Prune pending durable wakes for <task-id> and its recorded <target> from
# the wake queue. Removes stale wakes for <target>, signal wakes for the task's
# status or turn-ended files, and task-specific check wakes.
fm_wake_queue_prune_task() {  # <state> <task-id> [target]
  local state=$1 task=$2 target=${3:-}
  local queue="$state/.wake-queue" lock="$state/.wake-queue.lock" tmp
  [ -f "$queue" ] || return 0
  [ -s "$queue" ] || return 0
  fm_lock_acquire_wait "$lock" || return 1
  tmp=$(mktemp "$state/.wake-queue.prune.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  chmod 0600 "$tmp" 2>/dev/null || true
  awk -F '\t' -v task="$task" -v target="$target" -v state="$state" '
    NF >= 5 {
      if ($3 == "stale" && target != "" && $4 == target) next
      if ($3 == "signal" && ($4 == task || $4 == task ".status" || $4 == task ".turn-ended" || $4 == state "/" task ".status" || $4 == state "/" task ".turn-ended")) next
      if ($3 == "check" && ($4 == state "/" task ".check.sh" || index($4, state "/" task ".check.sh#event:") == 1)) next
    }
    { print }
  ' "$queue" > "$tmp" || { rm -f "$tmp"; fm_lock_release "$lock"; return 1; }
  if ! _fm_atomic_replace "$tmp" "$queue"; then
    rm -f "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

fm_wake_print_deduped() {
  local file=$1
  awk -F '\t' '
    NF >= 5 {
      dedupe = $3 SUBSEP $4
      if ($3 == "heartbeat") {
        dedupe = "heartbeat"
      }
      if (!(dedupe in seen)) {
        order[++count] = dedupe
        seen[dedupe] = 1
      }
      line[dedupe] = $0
    }
    END {
      for (i = 1; i <= count; i++) {
        print line[order[i]]
      }
    }
  ' "$file"
}

# --- branch grant evidence and per-actor pending rows ------------------------
#
# docs/watcher-continuity.md "Per-actor acknowledgement" owns the contract these
# helpers read; this is its single implementation, shared by the drain (which
# repairs and consumes a grant under the queue lock), the grant publisher, and
# the guard (which only counts, and never takes the lock).

# 0 when <rows-file> is a non-empty list of distinct sequence numbers.
fm_wake_grant_rows_valid() {  # <rows-file>
  [ -s "$1" ] && awk 'BEGIN { ok=1 } !/^[0-9]+$/ || seen[$0]++ { ok=0 } END { exit !ok }' "$1"
}

# 0 when <owner-file> holds the supported record, names a live process whose
# identity still matches what was recorded, and matches any expected pid and
# generation the caller pins. An unreadable, malformed, or superseded record is
# not a match, so uncertainty reads as "no live owner".
fm_wake_branch_owner_matches() {  # <owner-file> [<pid>] [<generation>]
  local file=$1 expected_pid=${2:-} expected_generation=${3:-}
  local version pid identity generation current extra
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  exec 8< "$file" || return 1
  IFS= read -r version <&8 || { exec 8<&-; return 1; }
  IFS= read -r pid <&8 || { exec 8<&-; return 1; }
  IFS= read -r identity <&8 || { exec 8<&-; return 1; }
  IFS= read -r generation <&8 || { exec 8<&-; return 1; }
  if IFS= read -r extra <&8; then exec 8<&-; return 1; fi
  exec 8<&-
  [ "$version" = fm-branch-eligible-owner-v1 ] || return 1
  case "$pid" in ''|*[!0-9]*|1) return 1 ;; esac
  case "$generation" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ -z "$expected_pid" ] || [ "$pid" = "$expected_pid" ] || return 1
  [ -z "$expected_generation" ] || [ "$generation" = "$expected_generation" ] || return 1
  current=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$current" ] && [ "$current" = "$identity" ]
}

# 0 when a branch grant is currently reserving rows: a valid row snapshot whose
# recorded owner is still live. Anything else means no row is reserved.
fm_wake_branch_grant_live() {  # <rows-file> <owner-file>
  fm_wake_grant_rows_valid "$1" && fm_wake_branch_owner_matches "$2"
}

# How many queued rows <actor> can act on right now - exactly the rows a drain
# by that actor would present or retire, and therefore the only rows worth
# telling that actor to drain. Main owns every structurally valid row a live
# branch grant does not reserve, plus every structurally invalid row. The branch
# owns exactly the rows its live grant names. Read without the queue lock: a
# torn read can only mis-count one poll, and the drain re-derives the set under
# the lock before it presents or mutates anything.
fm_wake_actor_pending_count() {  # <actor> [<rows-file> <owner-file>]
  local actor=${1:-main} rows=${2:-$STATE/.branch-eligible-rows}
  local owner=${3:-$STATE/.branch-eligible-owner} grant='' count=''
  [ -f "$FM_WAKE_QUEUE" ] || { printf '0\n'; return 0; }
  if fm_wake_branch_grant_live "$rows" "$owner"; then
    grant=$rows
  fi
  if [ "$actor" = branch ]; then
    [ -n "$grant" ] || { printf '0\n'; return 0; }
    count=$(awk -F '\t' -v seqs="$grant" '
      BEGIN { while ((getline line < seqs) > 0) keep[line] = 1 }
      NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in keep) { n++ }
      END { print n + 0 }
    ' "$FM_WAKE_QUEUE") || count=''
  else
    count=$(awk -F '\t' -v seqs="$grant" '
      BEGIN { if (seqs != "") while ((getline line < seqs) > 0) reserved[line] = 1 }
      NF < 5 || $2 !~ /^[0-9]+$/ { n++; next }
      !($2 in reserved) { n++ }
      END { print n + 0 }
    ' "$FM_WAKE_QUEUE") || count=''
  fi
  # A queue that exists but cannot be counted (unreadable file, unreadable
  # state/) is not evidence of an empty queue: report a pending row so callers
  # still raise the alarm on a queue nobody can prove is drained. A failed count
  # is decided by awk's exit status, not by what it printed, because an awk that
  # reaches END after failing to open the queue would otherwise report 0 rows.
  case "$count" in ''|*[!0-9]*) count=1 ;; esac
  printf '%s\n' "$count"
}

# Main's presented-row claim (state/.main-eligible-rows) outlives the turn that
# presented it, because only an acknowledgement shrinks it and a branch grant
# must keep excluding those rows. Whether the presenting main turn still holds
# them is the separate held flag, which lasts only for that turn:
# bin/fm-wake-drain.sh sets it when main presents rows, writing a token unique to
# that presentation, and the first proof that the turn ended releases it - a
# Claude Stop firing that passes its AFK and need gates
# (bin/fm-claude-stop-autoarm.sh), a StopFailure or the next UserPromptSubmit
# (bin/fm-claude-hold-release.sh), or the next main drain, which replaces it
# with its own. A row counts as delivered only once main acknowledges it with
# --ack-through; a refused host close leaves it queued for the next drain.
fm_wake_main_presentation_hold() {
  printf '%s %s %s\n' "$$" "$(date +%s)" "$RANDOM" > "$STATE/.main-eligible-rows.held"
}

# Clear the hold only while it still carries the token <seen> the Stop firing
# read when it started, under the queue lock the drain sets it under, so an
# older asynchronous firing never clears a newer turn's hold. An empty <seen>
# means no hold existed when the Stop fired, so there is nothing to clear.
fm_wake_main_presentation_release() {  # <seen>
  local seen=${1:-} current status=0
  [ -n "$seen" ] || return 0
  fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 10 || return 1
  current=$(cat "$STATE/.main-eligible-rows.held" 2>/dev/null || true)
  if [ "$current" = "$seen" ]; then
    rm -f -- "$STATE/.main-eligible-rows.held" || status=1
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

# 0 when main owns a queued row no presentation hold covers: a structurally valid
# row no live branch grant reserves, unless main's presented-row claim names it
# while the held flag above is set. Read without the queue lock, like the count
# above; a queue that exists but cannot be read counts as unheld.
fm_wake_main_unpresented() {
  local rows="$STATE/.branch-eligible-rows" owner="$STATE/.branch-eligible-owner"
  local presented='' grant='' count=''
  [ -f "$FM_WAKE_QUEUE" ] || return 1
  if fm_wake_branch_grant_live "$rows" "$owner"; then
    grant=$rows
  fi
  [ ! -e "$STATE/.main-eligible-rows.held" ] || presented="$STATE/.main-eligible-rows"
  count=$(awk -F '\t' -v seqs="$grant" -v presented="$presented" '
    BEGIN {
      if (seqs != "") while ((getline line < seqs) > 0) reserved[line] = 1
      if (presented != "") while ((getline line < presented) > 0) shown[line] = 1
    }
    NF >= 5 && $2 ~ /^[0-9]+$/ && !($2 in reserved) && !($2 in shown) { n++ }
    END { print n + 0 }
  ' "$FM_WAKE_QUEUE") || return 0
  case "$count" in ''|*[!0-9]*) return 0 ;; esac
  [ "$count" -gt 0 ]
}

fm_wake_main_rows() {
  local rows="$STATE/.branch-eligible-rows" queued parent
  local owner="$STATE/.branch-eligible-owner" grant=''
  if [ ! -e "$FM_WAKE_QUEUE" ] && [ ! -L "$FM_WAKE_QUEUE" ]; then
    fm_dirname_to parent "$FM_WAKE_QUEUE"
    [ -d "$parent" ] && [ -x "$parent" ] || return 1
    return 0
  fi
  [ -f "$FM_WAKE_QUEUE" ] && [ -r "$FM_WAKE_QUEUE" ] || return 1
  if fm_wake_branch_grant_live "$rows" "$owner" 2>/dev/null; then
    grant=$rows
  fi
  queued=$(FM_WAKE_ROW_GRANT="$grant" awk -F '\t' '
    BEGIN {
      seqs = ENVIRON["FM_WAKE_ROW_GRANT"]
      if (seqs != "") {
        while ((status = getline line < seqs) > 0) reserved[line] = 1
        if (status < 0) exit 1
        close(seqs)
      }
    }
    NF != 5 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^(signal|stale|check|heartbeat)$/ { exit 1 }
    !($2 in reserved) { print }
  ' "$FM_WAKE_QUEUE" 2>/dev/null) || return 1
  [ -z "$queued" ] || printf '%s\n' "$queued"
}

# Print which of the given sequence numbers are still queued, one per line.
# Read without the queue lock, like the count above, so it answers for a
# caller that asks only after the actor that could consume those rows is done.
# Fails when the queue exists but cannot be read.
fm_wake_rows_queued() {  # <seq>...
  [ -f "$FM_WAKE_QUEUE" ] || return 0
  awk -F '\t' -v seqs="$*" '
    BEGIN { n = split(seqs, list, " "); for (i = 1; i <= n; i++) want[list[i]] = 1 }
    NF >= 5 && $2 ~ /^[0-9]+$/ && ($2 in want) { print $2 }
  ' "$FM_WAKE_QUEUE"
}

# --- signal announcement signatures -----------------------------------------
#
# The watcher's per-file signal scan (bin/fm-watch.sh scan_signals) detects a
# status or turn-ended change by comparing a file signature against a persisted
# state/.seen-* marker.
# fm-status-wake-lib.sh's header owns the status marker contract, including its
# independent reported signature and classified position.
# These helpers own wake-facing marker routing, the legacy turn-ended signature,
# drain-time staleness checks, and guarded bookkeeping writes.

fm_wake_signal_sig() {  # <file> -> reported-state signature
  case "$1" in
    *.status)
      _fm_wake_require_status || return 1
      status_observed_signature "$1"
      ;;
    *)
      if [ "$_FM_UNAME" = Darwin ]; then /usr/bin/stat -f '%z:%Fm' "$1" 2>/dev/null; else stat -c '%s:%Y' "$1" 2>/dev/null; fi
      ;;
  esac
}

# Assigning the signature avoids an outer command substitution in per-file
# scans; status_observed_signature_to owns the status-path reads and encoding.
fm_wake_signal_sig_to() {  # <out-var> <file>
  local _fm_ws_sig
  case "$2" in
    *.status)
      _fm_wake_require_status || return 1
      status_observed_signature_to "$1" "$2"
      ;;
    *)
      if [ "$_FM_UNAME" = Darwin ]; then
        _fm_ws_sig=$(/usr/bin/stat -f '%z:%Fm' "$2" 2>/dev/null) || return 1
      else
        _fm_ws_sig=$(stat -c '%s:%Y' "$2" 2>/dev/null) || return 1
      fi
      printf -v "$1" '%s' "$_fm_ws_sig"
      ;;
  esac
}

fm_wake_signal_seen_path_to() {  # <out-var> <state> <file>
  local _fm_ws_task
  fm_basename_to _fm_ws_task "$3"
  printf -v "$1" '%s/.seen-%s' "$2" "${_fm_ws_task//./_}"
}

fm_wake_signal_seen_path() {  # <state> <file>
  local _fm_ws_path
  fm_wake_signal_seen_path_to _fm_ws_path "$1" "$2"
  printf '%s' "$_fm_ws_path"
}

# The byte size recorded in <file>'s seen marker, or 0 when no marker exists, it
# cannot be read, or it does not hold the supported presentation-marker format.
# That size is the position the watcher has already classified, independently of
# the file signature it has already reported. A 0 means "classify the whole
# file", which surfaces events rather than losing them.
fm_wake_signal_seen_size() {  # <state> <file>
  local marker sig size
  marker=$(fm_wake_signal_seen_path "$1" "$2")
  case "$2" in
    *.status)
      _fm_wake_require_status || { printf '0'; return 0; }
      status_presentation_marker_offset "$marker" "$2"
      ;;
    *)
      sig=$(cat "$marker" 2>/dev/null) || { printf '0'; return 0; }
      case "$sig" in *:*) size=${sig%%:*} ;; *) size=0 ;; esac
      case "$size" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$size" ;; esac
      ;;
  esac
}

# 0 when <file>'s current signature matches its recorded reported state.
# For a status file this means the current state was already reported, not that
# every byte was successfully classified; the separate classified position owns
# that fact.
# A missing marker or unreadable signature is not a match, so uncertainty reads
# as an unreported state.
# This predicate never consults the owned-append ledger, which is what makes it
# the safe gate for a captain-facing surface: a line must never be withheld from
# presentation merely because this home is the writer that appended it.
fm_wake_signal_reported_current() {  # <state> <file> [current-signature]
  local sig=${3-} marker seen
  if [ -z "$sig" ]; then
    fm_wake_signal_sig_to sig "$2" || return 1
  fi
  [ -n "$sig" ] || return 1
  fm_wake_signal_seen_path_to marker "$1" "$2"
  case "$2" in
    *.status)
      _fm_wake_require_status || return 1
      status_presentation_marker_reported_matches "$marker" "$sig"
      ;;
    *)
      seen=$(cat "$marker" 2>/dev/null)
      [ "$seen" = "$sig" ]
      ;;
  esac
}

# 0 when the state was already reported, or when the file is a readable regular
# file that grew past the watcher's classified offset and every grown byte is in
# this home's owned-append ledger. Owned-only growth past the classified offset
# is this home's own bookkeeping and is not a new signal, so separate
# --resolve-key answers do not each force a wake. Any other signature change
# without owned growth is not a match, so uncertainty still reads as unreported.
# This is the wake-scan predicate and answers only "should this wake the home?".
# Presentation asks the different question and uses
# fm_wake_signal_reported_current.
fm_wake_signal_seen_current() {  # <state> <file> [current-signature]
  local classified size
  fm_wake_signal_reported_current "$1" "$2" "${3-}" && return 0
  case "$2" in *.status) ;; *) return 1 ;; esac
  _fm_wake_require_status || return 1
  classified=$(fm_wake_signal_seen_size "$1" "$2")
  size=$(_fm_status_file_size "$2") || return 1
  size=${size//[[:space:]]/}
  case "$classified:$size" in *[!0-9:]*) return 1 ;; esac
  [ "$classified" -lt "$size" ] && [ -f "$2" ] && [ -r "$2" ] && [ ! -L "$2" ] || return 1
  status_home_appends_covers "$2" "$classified" "$size"
}

fm_wake_status_reported_commit() {  # <state> <status-file> <reported-signature>
  _fm_wake_require_status || return 1
  status_presentation_marker_report "$(fm_wake_signal_seen_path "$1" "$2")" "$3"
}

fm_wake_status_seen_commit() {  # <state> <status-file> <captured-end> <captured-identity>
  _fm_wake_require_status || return 1
  status_presentation_marker_commit "$(fm_wake_signal_seen_path "$1" "$2")" "$2" "$3" "$4"
}

# Mark the current complete status snapshot as both reported and classified.
# This is the public setup primitive for consumers that adopt an existing log.
fm_wake_status_mark_current() {  # <state> <status-file>
  local size ident
  _fm_wake_require_status || return 1
  size=$(_fm_status_file_size "$2") || return 1
  ident=$(_fm_open_decisions_file_ident "$2") || return 1
  fm_wake_status_seen_commit "$1" "$2" "$size" "$ident"
}

# Guarded self-announced status append - the one dedup primitive for the status
# lines THIS home's own machinery writes as bookkeeping it has already presented
# in the very turn or tick that writes them (answerer-closes resolved lines, a
# pending-reply escalation close, captain-held transfers). Such a close must
# not wake the session that wrote it, so this appends one command's lines
# together, records the exact appended byte range in the home-owned append
# ledger (bin/fm-status-wake-lib.sh), and then advances the watcher's seen marker
# across the appended bytes and no byte this home has not already read. The
# advance is provenance-gated and fails toward waking:
#   - the marker advances only when this home already read every pre-append
#     byte, the post-append size equals that size plus exactly the appended
#     bytes (no foreign write interleaved), AND the watcher's own span
#     classifier finds no actionable event from its classified offset through
#     the post-append end (classifying after the append keeps the just-closed
#     decisions from counting as live);
#   - "already read" means the watcher's classified seen offset equals the
#     pre-append size, or the OPEN DECISIONS fold cursor does and every
#     non-blank line the watcher has not classified yet is a keyed
#     needs-decision or blocked line, which OPEN DECISIONS listed as open. The
#     fold reads bytes it never prints, so a worker's `failed:`, `paused:`,
#     `working:`, `resolved` or verb-less line there must still wake, and so
#     must a captain-held line, which raises the watcher's needs-decision
#     side-band;
#   - on ANY other condition - a missing file, pending foreign bytes, an
#     interleaved writer, an unreadable size or identity - the lines are still
#     appended and the owned range is still recorded when growth is proven, but
#     the marker is left alone, so the watcher surfaces the file normally.
# Later signal scans treat owned ranges as already owned even when the watcher
# has not caught up, so separate --resolve-key answers do not each force a
# captain-facing wake. A later, different line from any other writer grows the
# size past the owned ranges and wakes as before: task identity alone can never
# suppress new content.
# Each line is stamped with its emission time on the way in (status_stamp_line,
# bin/fm-status-record-lib.sh), so the appended bytes are the stamped ones, not the
# caller's: a caller that caps a line first must reserve status_stamp_width,
# and one that suppresses a repeat must ask status_event_recorded rather than
# compare exact bytes.
# Returns 0 appended and self-announced, 1 appended but left for the watcher
# (the safe direction), 2 the append itself failed.
fm_wake_status_append_self_announced() {  # <state> <status-file> <line>...
  local state=$1 file=$2 line appended=0 pre_size='' pre_ident='' post_size post_ident
  local classified folded lag span_rc=0
  local stamped=()
  shift 2
  _fm_wake_require_status || return 1
  for line in "$@"; do
    stamped+=("$(status_stamp_line "$line")")
  done
  if [ -e "$file" ]; then
    pre_size=$(_fm_status_file_size "$file") || pre_size=''
    pre_ident=$(_fm_open_decisions_file_ident "$file") || pre_ident=''
  fi
  fm_status_append_lines "$file" "${stamped[@]}" || return 2
  case "$pre_size" in ''|*[!0-9]*) return 1 ;; esac
  post_size=$(_fm_status_file_size "$file") || return 1
  post_ident=$(_fm_open_decisions_file_ident "$file") || return 1
  case "$post_size" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$pre_ident" ] && [ "$post_ident" = "$pre_ident" ] || return 1
  # Only byte accounting uses C; checkpoint validation and classification must
  # retain the caller's parsing locale.
  appended=$(
    local LC_ALL=C
    for line in "${stamped[@]}"; do appended=$((appended + ${#line} + 1)); done
    printf '%s' "$appended"
  )
  [ "$post_size" -eq $((pre_size + appended)) ] || return 1
  status_home_appends_record "$file" "$pre_size" "$post_size" || return 1
  classified=$(fm_wake_signal_seen_size "$state" "$file")
  if [ "$classified" != "$pre_size" ]; then
    folded=$(status_open_decisions_cursor_offset "$file") || folded=0
    [ "$folded" = "$pre_size" ] && [ "$classified" -lt "$pre_size" ] || return 1
    lag=$(_fm_status_read_span "$file" "$classified" "$((pre_size - classified))") || return 1
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in *[![:space:]]*) ;; *) continue ;; esac
      case "$(status_line_verb "$line")" in
        needs-decision|blocked) ;;
        *) return 1 ;;
      esac
      _fm_key_before_colon "$line" || _fm_key_at_note_head "$line" >/dev/null || return 1
      _fm_decision_key "$line" >/dev/null || return 1
    done <<EOF
$lag
EOF
  fi
  status_span_first_actionable_record "$file" "$classified" >/dev/null || span_rc=$?
  [ "$span_rc" -eq 1 ] || return 1
  fm_wake_status_seen_commit "$state" "$file" "$post_size" "$post_ident" || return 1
  return 0
}

# Map one structurally valid signal key to its home-local status filename.
# Queue payload text is intentionally ignored: it is display data, not a path
# authority. The caller still verifies the resulting regular file immediately
# before its bounded read.
FM_WAKE_STATUS_KEY=
FM_WAKE_STATUS_HISTORICAL=false
fm_wake_status_key_map() {  # <queue-key>
  local key=$1 id
  FM_WAKE_STATUS_KEY=
  FM_WAKE_STATUS_HISTORICAL=false
  case "$key" in
    *.status)
      id=${key%.status}
      ;;
    *.turn-ended)
      id=${key%.turn-ended}
      FM_WAKE_STATUS_HISTORICAL=true
      ;;
    *)
      return 1
      ;;
  esac
  case "$id" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#id}" -le 64 ] || return 1
  FM_WAKE_STATUS_KEY="$id.status"
}

fm_wake_annotation_manifest() {  # <deduped-raw-rows>
  local rows=$1 epoch seq kind key payload
  while IFS=$'\t' read -r epoch seq kind key payload; do
    [ "$kind" = signal ] || continue
    fm_wake_status_key_map "$key" || continue
    if [ "$FM_WAKE_STATUS_HISTORICAL" = true ]; then
      printf '%s\thistorical\n' "$FM_WAKE_STATUS_KEY"
    else
      printf '%s\tdirect\n' "$FM_WAKE_STATUS_KEY"
    fi
  done <<EOF
$rows
EOF
}

FM_WAKE_EVENT_LINE=
FM_WAKE_UNREAD_LINES=
fm_wake_status_cursor_offset() {  # <validated-status-path> -> already-presented byte offset
  local path=$1 offset
  command -v status_presentation_cursor_offset >/dev/null 2>&1 || return 1
  offset=$(status_presentation_cursor_offset "$path" 2>/dev/null) || return 1
  case "$offset" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$offset"
}

# O_NOFOLLOW read of every still-unread status byte. min-offset is the
# already-presented cursor from classify-lib. Lines whose bytes begin before
# that offset are not replayed. Prints nothing and returns 1 when no unread
# non-blank line exists. The span goes through the status read limits
# (bin/fm-status-cap-lib.sh): a span past them is refused, one line on stderr
# names the log, and nothing is read, so a runaway log never reaches the
# annotation loop below.
fm_wake_unread_events() {  # <validated-status-path> <unused-tail-byte-cap> <min-offset> [<end-offset>]
  local path=$1 min_offset=$3 end_offset=${4:-} size chunk chunk_start
  local LC_ALL=C
  FM_WAKE_EVENT_LINE=
  FM_WAKE_UNREAD_LINES=
  case "$min_offset" in ''|*[!0-9]*) min_offset=0 ;; esac
  min_offset=$((10#$min_offset))
  if [ -n "$end_offset" ]; then
    size=$end_offset
  else
    _fm_status_file_size "$path" size || return 1
    size=${size//[[:space:]]/}
  fi
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  size=$((10#$size))
  [ "$min_offset" -lt "$size" ] || return 1
  chunk=$(_fm_status_read_span "$path" "$min_offset" "$((size - min_offset))") || return 1
  [ -n "$chunk" ] || return 1
  chunk_start=$min_offset
  FM_WAKE_UNREAD_LINES=$(printf '%s' "$chunk" | LC_ALL=C awk -v start="$chunk_start" -v min="$min_offset" '
    BEGIN { pos = start + 0 }
    {
      line_start = pos
      pos += length($0) + 1
      if ($0 ~ /[^[:space:]]/ && line_start >= min) print $0
    }
  ') || return 1
  [ -n "$FM_WAKE_UNREAD_LINES" ] || return 1
  FM_WAKE_EVENT_LINE=$(printf '%s\n' "$FM_WAKE_UNREAD_LINES" | tail -1)
  FM_WAKE_EVENT_LINE=$(printf '%s' "$FM_WAKE_EVENT_LINE" | LC_ALL=C tr '\t\r' '  ')
}

fm_wake_latest_event() {  # <validated-status-path> <tail-byte-cap>
  fm_wake_unread_events "$1" "$2" 0
}

# Print supplemental drain-time context only after the caller has committed the
# raw queue consumption and released the append lock.
fm_wake_print_annotations() {  # <deduped-raw-rows> [<presentation-snapshot>]
  local rows=$1 snapshot=${2:-} manifest status_key mode path prefix line task endpoint
  local snapshot_task snapshot_endpoint _snapshot_ident offset last_event event_line

  manifest=$(fm_wake_annotation_manifest "$rows" | awk -F '\t' '
    {
      key = $1
      if (!(key in seen)) {
        order[++count] = key
        seen[key] = 1
        mode[key] = $2
      } else if ($2 == "direct") {
        mode[key] = "direct"
      }
    }
    END {
      for (i = 1; i <= count; i++) print order[i] "\t" mode[order[i]]
    }
  ') || return 0

  # Test-only latency seam for proving that queue appends remain independent of
  # a slow best-effort annotation phase.
  case "${FM_WAKE_ENRICH_TEST_DELAY:-0}" in
    0) ;;
    ''|*[!0-9]*) ;;
    *) sleep "$FM_WAKE_ENRICH_TEST_DELAY" ;;
  esac

  while IFS=$'\t' read -r status_key mode; do
    [ -n "$status_key" ] || continue
    path="$STATE/$status_key"
    # A turn-ended-only (historical) row's annotation would show unread status
    # lines even when those bytes are fully covered by the seen marker - already
    # surfaced to firstmate or deliberately absorbed by the signal triage.
    # Presenting such an already-announced line again makes a bare turn-end look
    # like fresh progress, so skip the annotation when the status file's
    # signature still matches its marker (a proven replay). Any uncertainty -
    # missing marker, unreadable signature - keeps the annotation with its
    # existing historical caveat. A direct status row is annotated for every
    # still-unread line since the last drain presentation; already-presented
    # bytes are not replayed.
    if [ "$mode" = historical ] && fm_wake_signal_reported_current "$STATE" "$path"; then
      continue
    fi
    offset=$(fm_wake_status_cursor_offset "$path") || return 1
    endpoint=
    if [ -n "$snapshot" ]; then
      task=${status_key%.status}
      while IFS=$'\t' read -r snapshot_task snapshot_endpoint _snapshot_ident; do
        if [ "$snapshot_task" = "$task" ]; then endpoint=$snapshot_endpoint; break; fi
      done <<EOF
$snapshot
EOF
      [ -n "$endpoint" ] || continue
    fi
    if [ -n "$endpoint" ] && [ "$offset" -ge "$endpoint" ]; then continue; fi
    if ! fm_wake_unread_events "$path" 0 "$offset" "$endpoint"; then
      # Annotation enrichment is supplemental to the already-printed durable
      # wake rows. A file that disappears, rotates, or becomes unreadable after
      # the snapshot must not suppress annotations for other status files; the
      # presentation commit will reject a changed snapshot identity.
      continue
    fi
    last_event=$FM_WAKE_EVENT_LINE
    while IFS= read -r event_line || [ -n "$event_line" ]; do
      [ -n "$event_line" ] || continue
      event_line=${event_line//$'\t'/ }
      event_line=${event_line//$'\r'/ }
      prefix="wake annotation: latest wake-EVENT observed at drain, not current state"
      if [ "$event_line" != "$last_event" ]; then
        prefix="wake annotation: unread wake-EVENT since last drain, not current state"
      fi
      if [ "$mode" = historical ]; then
        prefix="$prefix; historical / not necessarily the triggering event"
      fi
      line="$prefix: $status_key: $event_line"
      printf '%s\n' "$line" || return 1
    done <<EOF
$FM_WAKE_UNREAD_LINES
EOF
  done <<EOF
$manifest
EOF

  return 0
}
