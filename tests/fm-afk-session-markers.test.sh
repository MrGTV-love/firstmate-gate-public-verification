#!/usr/bin/env bash
# The per-task away-supervision markers (state/.subsuper-stale-<task>,
# .subsuper-paused-<task>, .subsuper-pause-until-due-<task>) are session-scoped
# episode state: bin/fm-afk-launch.sh stop and the fresh-entry cleanup in
# bin/fm-afk-start.sh drop them, while the durable wake queue and classification
# positions survive. The broader launch lifecycle lives in tests/fm-afk-launch.test.sh.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAUNCH="$ROOT/bin/fm-afk-launch.sh"
START="$ROOT/bin/fm-afk-start.sh"
# Same harness pinning as tests/fm-afk-launch.test.sh: the daemon paths refuse on
# a Pi primary, and a Claude home must opt out of the supervision host.
unset PI_CODING_AGENT FM_PI_HARNESS CURSOR_AGENT CURSOR_INVOKED_AS GEMINI_CLI ATLASSIAN_AGENT_TYPE ROVODEV_CLI
export CLAUDECODE=1 FM_TEST_HARNESS=claude FM_TEST_SEAM=1
OFF_CONFIG=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-off-config.XXXXXX")
: > "$OFF_CONFIG/supervision-host-off"
export FM_CONFIG_OVERRIDE="$OFF_CONFIG"
trap 'rm -rf "$OFF_CONFIG"' EXIT

FAILED=0
fail() { printf 'not ok - %s\n' "$1" >&2; FAILED=1; }
pass() { printf 'ok - %s\n' "$1"; }

unit_clear_stale_drops_per_task_markers() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-clear.XXXXXX")
  mkdir -p "$st/state"
  : > "$st/state/.subsuper-escalations"
  : > "$st/state/.subsuper-stale-task1"
  : > "$st/state/.subsuper-paused-task1"
  : > "$st/state/.subsuper-pause-until-due-task1"
  : > "$st/state/.subsuper-seen-status-task1"  # classification position must be kept
  : > "$st/state/.wake-queue"          # durable queue must be untouched
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" \
    bash -c '. "$1"; fm_afk_clear_stale_artifacts "$2"' _ "$START" "$st/state"
  if [ ! -e "$st/state/.subsuper-escalations" ] \
     && ! compgen -G "$st/state/.subsuper-stale-*" >/dev/null \
     && ! compgen -G "$st/state/.subsuper-paused-*" >/dev/null \
     && ! compgen -G "$st/state/.subsuper-pause-until-due-*" >/dev/null; then
    pass "clear-stale: removes the prior session's three per-task marker families"
  else
    fail "clear-stale: per-task session markers survived"
  fi
  if [ -e "$st/state/.subsuper-seen-status-task1" ] && [ -e "$st/state/.wake-queue" ]; then
    pass "clear-stale: keeps the durable classification position and wake queue"
  else
    fail "clear-stale: removed the classification position or the wake queue"
  fi
  rm -rf "$st"
}

unit_per_task_markers_session_scoped() {
  local st state now
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-marker-scope.XXXXXX")
  state="$st/state"
  mkdir -p "$state"
  now=$(date +%s)
  # One finished ship task, as the audit's scratch home: a terminal status and
  # a meta that still maps its window.
  printf 'done [at=%s]: PR https://example.test/o/r/pull/1 checks green\n' "$now" > "$state/demo.status"
  printf 'window=%s\nbackend=tmux\nharness=claude\n' 'fmaudit-none:fm-demo' > "$state/demo.meta"
  printf '0:fixture\n' > "$state/.subsuper-seen-status-demo"
  printf '%s\n' "$now" > "$state/.subsuper-last-scan"
  seed_markers() {
    # Same path and content as the daemon's stale_marker_record: the epoch the
    # pane was first seen idle, mid-episode when the session ended.
    printf '%s\n' $(( now - 172801 )) > "$state/.subsuper-stale-demo"
    : > "$state/.subsuper-paused-demo"
    : > "$state/.subsuper-pause-until-due-demo"
  }
  markers_gone() {
    ! compgen -G "$state/.subsuper-stale-*" >/dev/null \
      && ! compgen -G "$state/.subsuper-paused-*" >/dev/null \
      && ! compgen -G "$state/.subsuper-pause-until-due-*" >/dev/null
  }

  # The return path drops the session's markers with the away flag.
  seed_markers
  : > "$state/.afk"
  FM_HOME="$st" FM_STATE_OVERRIDE="$state" "$LAUNCH" stop >/dev/null 2>&1
  if markers_gone && [ ! -e "$state/.afk" ] && [ -e "$state/.subsuper-seen-status-demo" ]; then
    pass "return: stop drops all three per-task marker families, keeps the classification position"
  else
    fail "return: per-task markers survived stop ($(compgen -G "$state/.subsuper-*" | tr '\n' ' '))"
  fi

  # The fresh-entry cleanup drops them alongside the delivery artifacts.
  seed_markers
  FM_HOME="$st" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$1"; fm_afk_clear_stale_artifacts "$2"' _ "$START" "$state"
  if markers_gone; then
    pass "entry: fresh-session cleanup drops all three per-task marker families"
  else
    fail "entry: per-task markers survived fresh-session cleanup ($(compgen -G "$state/.subsuper-*" | tr '\n' ' '))"
  fi

  # The audit narrative end to end: session one's clock goes through stop and
  # the next entry's cleanup, then the new daemon's first housekeeping pass.
  # Reset to the audit's repro shape first: ONLY the stale clock, because
  # housekeeping's pause migration retires the episode before the wedge check
  # whenever a paused marker is also present.
  rm -f "$state"/.subsuper-stale-* "$state"/.subsuper-paused-* \
    "$state"/.subsuper-pause-until-due-*
  printf '%s\n' $(( now - 172801 )) > "$state/.subsuper-stale-demo"
  : > "$state/.afk"
  FM_HOME="$st" FM_STATE_OVERRIDE="$state" "$LAUNCH" stop >/dev/null 2>&1
  : > "$state/.afk"   # a fresh entry, two days later in the audit's telling
  printf '%s\n' "$(date +%s)" > "$state/.subsuper-last-scan"
  FM_HOME="$st" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$1"; fm_afk_clear_stale_artifacts "$2"' _ "$START" "$state"
  FM_HOME="$st" FM_STATE_OVERRIDE="$state" FM_DAEMON_PRIMARY_HARNESS=claude \
    bash -c '
      . "$1"
      stale_window_is_busy() { return 1; }
      escalate_flush() { return 0; }
      inject_msg() { return 0; }
      inject_wedge_alarm() { return 0; }
      housekeeping "$2"
    ' _ "$ROOT/bin/fm-supervise-daemon.sh" "$state"
  if ! grep -q 'possible wedge' "$state/.subsuper-escalations" 2>/dev/null; then
    pass "session scope: a dead session's idle clock cannot report 'possible wedge' in the next session"
  else
    fail "session scope: first housekeeping reported a wedge that never happened ($(cat "$state/.subsuper-escalations"))"
  fi
  rm -rf "$st"
}

unit_clear_stale_drops_per_task_markers
unit_per_task_markers_session_scoped

[ "$FAILED" -eq 0 ] || exit 1
