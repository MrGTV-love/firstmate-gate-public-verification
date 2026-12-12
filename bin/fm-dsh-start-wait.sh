#!/usr/bin/env bash
# fm-dsh-start-wait.sh - verify a launched dsh-tui worker's opening turn and
# screen composer shape after bin/fm-spawn.sh starts it.
#
# Extracted from bin/fm-spawn.sh's dsh_wait_for_start so bin/fm-spawn.sh keeps
# bin/fm-composer-lib.sh outside its source-aware ShellCheck heap.
set -euo pipefail

[ "$#" -eq 9 ] || {
  printf 'usage: fm-dsh-start-wait.sh <backend> <target> <window> <dsh-runtime> <state-real> <task-id> <start-pos> <max-polls> <poll-interval>\n' >&2
  exit 2
}

BACKEND=$1
T=$2
W=$3
DSH_RUNTIME=$4
STATE_REAL=$5
ID=$6
DSH_START_POSITION=$7
MAX_POLLS=$8
POLL_INTERVAL=$9

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=bin/fm-backend.sh
. "$SELF_DIR/fm-backend.sh"
# shellcheck source=bin/fm-dsh-lib.sh
. "$SELF_DIR/fm-dsh-lib.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$SELF_DIR/fm-composer-lib.sh"

dsh_start_wait_loop() {
  local state pane parse_error identity unaccepted=0 i=0
  local max=$MAX_POLLS
  local interval=$POLL_INTERVAL
  local patch="$DSH_RUNTIME/launch.yml"
  local window start_err=""

  window=$(awk -v n="$max" -v s="$interval" 'BEGIN { printf "%g", n * s }')
  # The launch's recorded model, effort and cwd let the composer check prove
  # dsh's pre-usage status row; with no readable binding that row stays unproven.
  identity=$(python3 "$SELF_DIR/fm-dsh.py" status-identity "$STATE_REAL" "$ID" 2>/dev/null) || identity=
  while [ "$i" -lt "$max" ]; do
    state=$(python3 "$SELF_DIR/fm-dsh.py" start-state "$STATE_REAL" "$ID" --since "$DSH_START_POSITION" 2>/dev/null) || state='unknown: bin/fm-dsh.py start-state failed'
    unaccepted=0
    case "$state" in
      failed:*)
        printf '%s' "dsh: first turn failed: ${state#failed: }"
        return 1
        ;;
      failed)
        printf '%s' "dsh: first turn ended in error with no provider text"
        return 1
        ;;
      ended-unaccepted:*)
        printf '%s' "dsh: first turn not accepted by the provider: it ended (${state#ended-unaccepted: }) without a response"
        return 1
        ;;
      unaccepted) unaccepted=1 ;;
      busy | idle)
        if fm_backend_visible_capture_supported "$BACKEND"; then
          pane=$(fm_backend_visible_capture "$BACKEND" "$T" "$W" 2>/dev/null) || pane=
        else
          pane=$(fm_backend_capture "$BACKEND" "$T" 120 "$W" 2>/dev/null) || pane=
        fi
        # Checked after the capture: a launch that has exited never comes
        # back under the same patch within this loop, so alive now means the
        # screen just read was not left by a dead launch.
        if ! fm_dsh_launch_alive "$patch"; then
          start_err="dsh: the launched dsh-tui process for $patch is not running"
        elif parse_error=$(fm_composer_dsh_screen_check "$pane" "$identity" 2>&1); then
          return 0
        else
          start_err=${parse_error#error: }
        fi
        ;;
      unknown:*) start_err="dsh-tui session log: ${state#unknown: }" ;;
    esac
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  if [ "$unaccepted" = 1 ]; then
    start_err="dsh: first turn not accepted by the provider within ${window}s"
  fi
  printf '%s' "$start_err"
  return 1
}

dsh_start_wait_loop
