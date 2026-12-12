#!/usr/bin/env bash
# fm-watchdog-check.sh - one out-of-session liveness check of this home's
# supervision, run on a short interval by the launchd user agent that
# bin/fm-watchdog-install.sh installs. docs/watchdog.md owns the operator
# contract; this header owns the order of one check.
#
# It exists for the failure where the session's own supervision dies with the
# session: the watcher and the Claude Stop-hook arm both gone, no rewake ever
# reaches the idle session, and nothing inside the session can notice. Only a
# process outside the session survives that.
#
# Usage: fm-watchdog-check.sh [--help]
#
# One check reads this home's existing evidence through bin/fm-wake-lib.sh,
# bin/fm-supervision-lib.sh and bin/fm-supervision-liveness-lib.sh and reaches
# exactly one verdict:
#
#   idle              no supervision is needed (fm_supervision_status), or the
#                     evidence directory is absent. Nothing to do.
#   healthy           fm_supervision_liveness (consumer scope) accepts
#                     supervision, and the watchdog freshness policy in
#                     docs/watchdog.md holds.
#   session-missing   supervision is needed and the session lock names no live
#                     harness process (fm_harness_pid_alive).
#   dead-arm-owner    the session is live, the Claude auto-arm ledger still
#                     says outcome=arming, its owner pid is dead, and the
#                     beacon is stale: the arm died without a terminal record.
#   stale-watcher     the session is live and the beacon or watcher is stale
#                     for any other reason.
#
# The supervision model comes from FM_SUPERVISION_MODEL when set, else
# `autoarm` when state/.claude-autoarm-epoch exists (a Claude primary), else
# `persistent`. A launchd job runs outside every harness, so
# bin/fm-harness.sh cannot detect the primary here. docs/watchdog.md owns
# the ordinary beacon threshold and the separate finite cap for a bound
# rewake during a legitimate handling turn.
#
# Recovery, only for a verdict other than healthy or idle, under this home's watchdog lock:
#   1. Stop a live watcher only after identity-bound repeated observations
#      prove no process-tree CPU or beacon progress for STALE_SECS. First or
#      uncertain samples and advancing work are preserved regardless of beacon
#      age. `bin/fm-watch-arm.sh --stop` rechecks that exact identity and progress
#      proof before signalling; never pkill. The reason is logged.
#   2. Run config/watchdog-resume, the one command that resumes the main
#      session (relaunch it when gone, wake it when idle). The repository has
#      no supported relaunch route for a main session, so the captain's own
#      launch command is the route; docs/watchdog.md owns its contract. The
#      command gets FM_HOME, FM_ROOT, and FM_WATCHDOG_REASON (the verdict).
#      An absent file makes this step a recorded no-op.
#   3. Re-read the verdict for up to FM_WATCHDOG_VERIFY_SECS (default 90).
# An attempt that ran an action without restoring healthy or idle is a failed
# recovery; one with no watcher to stop and no usable resume command is a
# no-op. Only the current attempt is classified. At most one attempt runs per
# FM_WATCHDOG_RETRY_SECS (default 240). After FM_WATCHDOG_ALARM_AFTER (default
# 2) consecutive attempts of either kind, the check raises the existing wedge
# alarm channels (docs/wedge-alarm.md) titled with the verdict, counting the
# recovery checks and naming the latest attempt's kind, at most once per
# FM_WATCHDOG_ALARM_INTERVAL_SECS (default 3600). A healthy or idle verdict
# clears the episode.
#
# Before the verdict, every check also runs the root home's host memory probe
# (bin/fm-mem-guard.sh probe) when fm_memory_health_claim finds it due at the
# watcher's check cadence (FM_CHECK_INTERVAL, default 300). The watcher and
# this check share that one deadline, so the probe keeps recording readings and
# queueing its memory-health wakes while no session or watcher runs. The probe
# is bounded by FM_WATCHDOG_STEP_SECS and logged; its result never changes the
# verdict or the exit status, and a non-root home's probe does nothing.
#
# Exit 0: healthy, idle, recovered, or waiting out the retry interval.
# Exit 1: still unhealthy after an attempt, including a no-op. Exit 2: usage.
# State: state/.watchdog-episode (attempt count and times), state/.watchdog.log
# (bounded), state/.watchdog.lock, and state/.watchdog-progress (identity-bound
# CPU/beacon samples), plus the memory probe's own records named in the
# bin/fm-mem-guard.sh header. Nothing outside this home is touched.
#
# Test seams, honored only when FM_TEST_SEAM=1: FM_WATCHDOG_ARM replaces
# bin/fm-watch-arm.sh and FM_WATCHDOG_NOW replaces the clock.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

usage() { sed -n '2,77p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
  '') ;;
  --help|-h) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

# Sourcing the wake library creates its state directory, so a home that is
# gone (an unmounted volume, a removed lab) must be refused before that.
if [ ! -d "${FM_STATE_OVERRIDE:-$FM_HOME/state}" ]; then
  echo "watchdog: idle - no state directory at ${FM_STATE_OVERRIDE:-$FM_HOME/state}"
  exit 0
fi

export FM_HOME FM_ROOT
export FM_STATE_OVERRIDE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
STATE=$FM_STATE_OVERRIDE
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-supervision-liveness-lib.sh
. "$SCRIPT_DIR/fm-supervision-liveness-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

positive_int() {  # <value> <default>
  case "$1" in
    ''|*[!0-9]*|0) printf '%s\n' "$2" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

STALE_SECS=$(positive_int "${FM_WATCHDOG_STALE_SECS:-}" 900)
MIDTURN_STALE_SECS=3600
VERIFY_SECS=$(positive_int "${FM_WATCHDOG_VERIFY_SECS:-}" 90)
RETRY_SECS=$(positive_int "${FM_WATCHDOG_RETRY_SECS:-}" 240)
ALARM_AFTER=$(positive_int "${FM_WATCHDOG_ALARM_AFTER:-}" 2)
ALARM_INTERVAL=$(positive_int "${FM_WATCHDOG_ALARM_INTERVAL_SECS:-}" 3600)
STEP_BOUND=$(positive_int "${FM_WATCHDOG_STEP_SECS:-}" 60)
CHECK_INTERVAL=$(positive_int "${FM_CHECK_INTERVAL:-}" 300)
MEMORY_HEALTH_BIN=${FM_MEMORY_GUARD_BIN:-$SCRIPT_DIR/fm-mem-guard.sh}
LOG="$STATE/.watchdog.log"
EPISODE="$STATE/.watchdog-episode"
LOCKDIR="$STATE/.watchdog.lock"
WATCH="$SCRIPT_DIR/fm-watch.sh"
ARM="$SCRIPT_DIR/fm-watch-arm.sh"
if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_WATCHDOG_ARM:-}" ]; then
  ARM=$FM_WATCHDOG_ARM
fi

now() {
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_WATCHDOG_NOW:-}" ]; then
    printf '%s\n' "$FM_WATCHDOG_NOW"
  else
    date +%s
  fi
}

log() {
  local size
  printf '[%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" >> "$LOG" 2>/dev/null || return 0
  size=$(wc -c < "$LOG" 2>/dev/null || echo 0)
  if [ "${size:-0}" -ge 262144 ]; then
    tail -n 500 "$LOG" > "$LOG.tmp.$$" 2>/dev/null && mv -f "$LOG.tmp.$$" "$LOG" 2>/dev/null
    rm -f "$LOG.tmp.$$" 2>/dev/null
  fi
  return 0
}

if [ -z "${FM_SUPERVISION_MODEL:-}" ]; then
  if [ -e "$STATE/.claude-autoarm-epoch" ]; then
    FM_SUPERVISION_MODEL=autoarm
  else
    FM_SUPERVISION_MODEL=persistent
  fi
  export FM_SUPERVISION_MODEL
fi

WATCHDOG_VERDICT=
WATCHDOG_STUCK_PID=
WATCHDOG_STUCK_IDENTITY=
watchdog_verdict() {
  local lock_pid watcher_pid progress_rc=0
  WATCHDOG_VERDICT=healthy
  WATCHDOG_STUCK_PID=
  WATCHDOG_STUCK_IDENTITY=
  fm_supervision_status "$STATE"
  if [ "$FM_SUP_NEEDED" != true ]; then
    WATCHDOG_VERDICT=idle
    return 0
  fi
  lock_pid=$(sed -n '1p' "$STATE/.lock" 2>/dev/null || true)
  if [ -z "$lock_pid" ] || ! fm_harness_pid_alive "$lock_pid"; then
    WATCHDOG_VERDICT="session-missing"
    return 0
  fi
  watcher_pid=$(cat "$STATE/.watch.lock/pid" 2>/dev/null || true)
  if fm_pid_alive "$watcher_pid" \
    && fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$watcher_pid" "$FM_HOME"; then
    # An old beacon is not proof of a hang. Consecutive identity-bound samples
    # must show neither tree CPU nor beacon progress for the inactivity bound.
    # A first, failed or uncertain sample preserves the running watcher.
    fm_progress_check "$STATE/.watchdog-progress" \
      "$watcher_pid" "$STALE_SECS" "$STATE/.last-watcher-beat" >> "$LOG" 2>&1 || progress_rc=$?
    if [ "$progress_rc" -ne 124 ]; then
      return 0
    fi
    WATCHDOG_STUCK_PID=$watcher_pid
    WATCHDOG_STUCK_IDENTITY=$FM_WATCHER_MATCHED_IDENTITY
  fi
  fm_supervision_liveness "$STATE" "" "$WATCH" "$FM_HOME" consumer "$FM_ROOT"
  if [ "$FM_SUP_LIVE" = live ]; then
    if [ "$FM_SUPERVISION_MODEL" = autoarm ] \
      && fm_autoarm_midturn_healthy "$STATE"; then
      fm_watcher_beacon_fresh "$STATE" "$MIDTURN_STALE_SECS" && return 0
    elif fm_watcher_beacon_fresh "$STATE" "$STALE_SECS"; then
      return 0
    fi
  fi
  WATCHDOG_VERDICT="stale-watcher"
  if fm_autoarm_ledger_read "$STATE" \
    && [ "$FM_AUTOARM_OUTCOME" = arming ] \
    && ! fm_pid_alive "$FM_AUTOARM_OWNER"; then
    WATCHDOG_VERDICT="dead-arm-owner"
  fi
  return 0
}

# Episode record: line 1 "attempts=<n> last_attempt=<epoch> last_alarm=<epoch>".
EP_ATTEMPTS=0
EP_LAST_ATTEMPT=0
EP_LAST_ALARM=0
episode_read() {
  local line tok
  EP_ATTEMPTS=0
  EP_LAST_ATTEMPT=0
  EP_LAST_ALARM=0
  [ -f "$EPISODE" ] || return 0
  IFS= read -r line < "$EPISODE" 2>/dev/null || return 0
  for tok in $line; do
    case "$tok" in
      attempts=*) EP_ATTEMPTS=$(positive_int "${tok#*=}" 0) ;;
      last_attempt=*) EP_LAST_ATTEMPT=$(positive_int "${tok#*=}" 0) ;;
      last_alarm=*) EP_LAST_ALARM=$(positive_int "${tok#*=}" 0) ;;
    esac
  done
}
episode_write() {
  printf 'attempts=%s last_attempt=%s last_alarm=%s\n' "$EP_ATTEMPTS" "$EP_LAST_ATTEMPT" "$EP_LAST_ALARM" \
    > "$EPISODE.tmp.$$" 2>/dev/null && mv -f "$EPISODE.tmp.$$" "$EPISODE" 2>/dev/null
  rm -f "$EPISODE.tmp.$$" 2>/dev/null
  return 0
}

# Raise the wedge-alarm channels (docs/wedge-alarm.md). The daemon owns the
# channel dispatch; sourcing it is its supported library mode, which defaults
# the notifier seam to "discard" so tests cannot post. Production must fire the
# real channels, so the default the source just set is withdrawn unless the
# caller wired a seam itself.
raise_alarm() {  # <summary> <verdict>
  local summary=$1 verdict=$2 seam_set=0 seam_value=
  if [ -n "${FM_WEDGE_ALARM_EXEC:-}" ]; then
    seam_set=1
    seam_value=$FM_WEDGE_ALARM_EXEC
  fi
  # shellcheck source=bin/fm-supervise-daemon.sh
  . "$SCRIPT_DIR/fm-supervise-daemon.sh"
  if [ "$seam_set" -eq 1 ]; then
    FM_WEDGE_ALARM_EXEC=$seam_value
  else
    unset FM_WEDGE_ALARM_EXEC
  fi
  wedge_alarm_notify "$summary" "$LOG" "firstmate supervision is down ($verdict)"
}

RECOVERY_ACTION_RAN=0
WATCHER_PRESERVED=
RESUME_UNAVAILABLE=
stop_stale_watcher() {
  local pid
  pid=$(cat "$STATE/.watch.lock/pid" 2>/dev/null || true)
  fm_pid_alive "$pid" || return 0
  # A live pid that is not this home's watcher (a reused pid) holds only a stale
  # lock: the arm's --stop clears that lock and its downtime without signalling.
  if ! fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$pid" "$FM_HOME"; then
    log "clearing stale watcher lock: live pid=$pid is not this home's watcher; through $(basename "$ARM") --stop, never signalled"
    RECOVERY_ACTION_RAN=1
    fm_run_timed "$STEP_BOUND" env FM_WATCH_STOP_PID="$pid" FM_WATCH_STOP_IDENTITY= \
      FM_WATCH_STOP_IDLE_SECS="$STALE_SECS" "$ARM" --stop >> "$LOG" 2>&1 \
      || log "stale watcher lock clear reported a failure"
    return 0
  fi
  if [ "$pid" != "$WATCHDOG_STUCK_PID" ] \
    || [ "$FM_WATCHER_MATCHED_IDENTITY" != "$WATCHDOG_STUCK_IDENTITY" ]; then
    log "preserving watcher pid=$pid: no identity-matched no-progress proof"
    WATCHER_PRESERVED=$pid
    return 0
  fi
  log "stopping watcher pid=$pid: no CPU or beacon progress for ${STALE_SECS}s, identity reverified; through $(basename "$ARM") --stop"
  RECOVERY_ACTION_RAN=1
  fm_run_timed "$STEP_BOUND" env FM_WATCH_STOP_PID="$pid" \
    FM_WATCH_STOP_IDENTITY="$WATCHDOG_STUCK_IDENTITY" FM_WATCH_STOP_IDLE_SECS="$STALE_SECS" \
    "$ARM" --stop >> "$LOG" 2>&1 \
    || log "watcher stop reported a failure"
}

run_resume() {  # <reason>
  local file="$CONFIG/watchdog-resume" cmd
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    RESUME_UNAVAILABLE="no config/watchdog-resume"
    log "$RESUME_UNAVAILABLE; the session cannot be resumed from here"
    return 0
  fi
  cmd=$(grep -v '^[[:space:]]*#' "$file" | sed '/^[[:space:]]*$/d' | head -n 1)
  if [ -z "$cmd" ]; then
    RESUME_UNAVAILABLE="config/watchdog-resume holds no command"
    log "$RESUME_UNAVAILABLE"
    return 0
  fi
  RECOVERY_ACTION_RAN=1
  log "running config/watchdog-resume for $1"
  FM_WATCHDOG_REASON=$1 fm_run_timed "$STEP_BOUND" sh -c "$cmd" >> "$LOG" 2>&1 \
    || log "config/watchdog-resume exited non-zero"
}

wait_healthy() {
  local deadline=$((SECONDS + VERIFY_SECS))
  while :; do
    watchdog_verdict
    case "$WATCHDOG_VERDICT" in healthy|idle) return 0 ;; esac
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 2
  done
}

watchdog_main() {
  local first now_epoch detail='' latest checks=checks
  watchdog_verdict
  first=$WATCHDOG_VERDICT
  case "$first" in
    healthy|idle)
      if [ -e "$EPISODE" ]; then
        log "verdict $first; episode cleared"
        rm -f "$EPISODE" 2>/dev/null
      fi
      echo "watchdog: $first"
      return 0 ;;
  esac
  episode_read
  now_epoch=$(now)
  if [ "$EP_LAST_ATTEMPT" -gt 0 ] && [ $((now_epoch - EP_LAST_ATTEMPT)) -lt "$RETRY_SECS" ]; then
    echo "watchdog: $first - waiting out the retry interval"
    return 0
  fi
  log "verdict $first; recovery check attempt $((EP_ATTEMPTS + 1))"
  stop_stale_watcher
  run_resume "$first"
  EP_LAST_ATTEMPT=$now_epoch
  if wait_healthy; then
    log "recovered from $first"
    rm -f "$EPISODE" 2>/dev/null
    echo "watchdog: recovered from $first"
    return 0
  fi
  EP_ATTEMPTS=$((EP_ATTEMPTS + 1))
  if [ "$RECOVERY_ACTION_RAN" -eq 1 ]; then
    latest="recovery failed"
    log "recovery attempt $EP_ATTEMPTS failed; verdict now $WATCHDOG_VERDICT"
  else
    latest="no-op"
    if [ -n "$WATCHER_PRESERVED" ]; then
      detail=" - live watcher pid=$WATCHER_PRESERVED preserved without a no-progress proof and $RESUME_UNAVAILABLE"
    else
      detail=" - no live watcher to stop and $RESUME_UNAVAILABLE"
    fi
    log "attempt $EP_ATTEMPTS was a no-op; verdict now $WATCHDOG_VERDICT"
  fi
  [ "$EP_ATTEMPTS" -eq 1 ] && checks=check
  if [ "$EP_ATTEMPTS" -ge "$ALARM_AFTER" ] \
    && { [ "$EP_LAST_ALARM" -eq 0 ] || [ $((now_epoch - EP_LAST_ALARM)) -ge "$ALARM_INTERVAL" ]; }; then
    EP_LAST_ALARM=$now_epoch
    raise_alarm "firstmate supervision is down ($first): $EP_ATTEMPTS recovery $checks did not restore supervision; latest attempt: $latest$detail - see $LOG" "$first"
  fi
  episode_write
  echo "watchdog: $first - $latest (attempt $EP_ATTEMPTS)$detail"
  return 1
}

memory_health_probe() {
  fm_memory_health_claim "$STATE" "$CHECK_INTERVAL" || return 0
  fm_run_timed "$STEP_BOUND" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$MEMORY_HEALTH_BIN" probe </dev/null >/dev/null 2>> "$LOG" \
    || log "memory probe exited non-zero"
  return 0
}

if ! fm_lock_try_acquire "$LOCKDIR" identity; then
  echo "watchdog: another check is running"
  exit 0
fi
trap 'fm_lock_release "$LOCKDIR"' EXIT
memory_health_probe
watchdog_main
