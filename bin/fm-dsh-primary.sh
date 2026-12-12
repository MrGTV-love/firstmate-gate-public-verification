#!/usr/bin/env bash
# Start a pane-hosted dsh-tui primary with the tracked native Cordis plugin.
# Usage: fm-dsh-primary.sh [--model deepseek/<id>] [--effort <level>] [--resume] [-- <opening-prompt>]
#        fm-dsh-primary.sh inspect <home>   internal read-only ownership/need query
# FM_HOME selects the operational home; no global DSH profile is modified.
# A launch with no --model and no resumed binding reads the operator's dsh-tui
# /model preference at run time, and refuses when it names no deepseek-official model.
# --resume continues the bound primary conversation with its recorded model and
# effort unless they are given; it starts fresh only when no binding exists and
# refuses rather than replace a conversation it cannot resume. Neither form
# starts while a live DSH session holds this home's session lock.
# The plugin owns session-open delivery, one tracked watcher and passive
# turn-end follow-up; docs/supervision-protocols/dsh.md owns agent instructions.
set -eu
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
if [ "${1:-}" = inspect ]; then
  [ "$#" = 2 ] || { echo 'error: inspect requires exactly one home' >&2; exit 2; }
  home=$2
  fm_primary_scope_matches "$home" "$home/state" || exit 3
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  fm_session_lock_owned_by_self "$home/state" || exit 4
  # shellcheck source=bin/fm-supervision-lib.sh
  . "$SCRIPT_DIR/fm-supervision-lib.sh"
  if fm_supervision_needed "$home/state"; then
    # shellcheck source=bin/fm-supervision-engine-lib.sh
    . "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
    if fm_supervision_host_enabled "$home/config" dsh; then echo host; else echo watch; fi
  else
    echo idle
  fi
  exit 0
fi
MODEL=
EFFORT=
RESUME=0
PROMPT='Follow the Firstmate session-start digest supplied by the native primary plugin. Reconcile existing work; do not invent work.'
while [ "$#" -gt 0 ]; do
  case "$1" in
    --model|--effort)
      [ "$#" -gt 1 ] && [ -n "$2" ] || { echo "error: $1 requires a value" >&2; exit 2; }
      case "$1" in --model) MODEL=$2 ;; --effort) EFFORT=$2 ;; esac
      shift 2 ;;
    --resume) RESUME=1; shift ;;
    --)
      shift
      [ "$#" = 1 ] && [ -n "$1" ] || { echo 'error: -- requires exactly one non-empty opening prompt' >&2; exit 2; }
      PROMPT=$1
      shift ;;
    --help|-h)
      echo 'Usage: fm-dsh-primary.sh [--model deepseek/<id>] [--effort low|medium|high|xhigh|max] [--resume] [-- <opening-prompt>]'
      echo 'Launch from the Firstmate home. FM_HOME selects an alternate primary home.'
      echo "Without --model, the operator's dsh-tui /model preference selects the model."
      exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done
FM_HOME=${FM_HOME:-$ROOT}
FM_HOME=$(cd "$FM_HOME" && pwd -P)
fm_primary_root_matches "$FM_HOME" || { echo "error: $FM_HOME is not a primary Firstmate home" >&2; exit 1; }
# shellcheck source=bin/fm-dsh-lib.sh
. "$SCRIPT_DIR/fm-dsh-lib.sh"
DSH_BIN=$(fm_dsh_executable)
fm_dsh_launch_check "$DSH_BIN" primary
mkdir -p "$FM_HOME/state"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
fm_session_lock_inspect "$FM_HOME/state"
if [ "$FM_LOCK_INSPECT_STATE" = held ]; then
  holder=$(ps -o comm= -p "$FM_LOCK_INSPECT_PID" 2>/dev/null) || holder=
  case "${holder##*/}" in dsh|dsh-tui) holder=dsh ;; esac
  if [ "$holder" = dsh ] || fm_dsh_pid_is_dsh "$FM_LOCK_INSPECT_PID"; then
    echo "error: live DSH session pid $FM_LOCK_INSPECT_PID holds $FM_HOME; exit it before starting or resuming another DSH primary here" >&2
    exit 1
  fi
fi
BINDING=$FM_HOME/state/dsh-primary.dsh-session
if [ "$RESUME" = 1 ] && [ -e "$BINDING" ]; then
  BOUND=$(python3 "$SCRIPT_DIR/fm-dsh.py" bound "$FM_HOME/state" dsh-primary)
  [ -n "$MODEL" ] || MODEL=${BOUND%%$'\n'*}
  [ -n "$EFFORT" ] || EFFORT=${BOUND#*$'\n'}
fi
if [ -z "$MODEL" ]; then
  MODEL=$(python3 "$SCRIPT_DIR/fm-dsh.py" preferred-model "${FM_DSH_OPERATOR_HOME:-$HOME}") || {
    echo "error: no --model was given and the operator's dsh-tui /model preference names no deepseek-official model; pass --model deepseek/<id>" >&2
    exit 1
  }
fi
EFFORT=${EFFORT:-high}
python3 "$SCRIPT_DIR/fm-dsh.py" check dsh "$MODEL"
SOURCE_HOME=${FM_DSH_SOURCE_HOME:-${DSH_HOME:-$HOME/.dsh}}
if [ "$RESUME" = 1 ] && [ -e "$BINDING" ]; then
  RUNTIME=$(python3 "$SCRIPT_DIR/fm-dsh.py" resume "$FM_HOME/state" dsh-primary "$MODEL" "$EFFORT" "$FM_HOME" --primary-root "$ROOT")
  [ -n "$RUNTIME" ] || {
    echo "error: cannot resume the conversation bound in $BINDING with model $MODEL and effort $EFFORT, or it recorded none; omit --resume to replace it with a fresh primary" >&2
    exit 1
  }
else
  RUNTIME=$(python3 "$SCRIPT_DIR/fm-dsh.py" prepare-primary "$FM_HOME/state" dsh-primary "$(date +%s).$$" "$SOURCE_HOME" "$MODEL" "$EFFORT" "$FM_HOME" "$ROOT")
fi
cd "$FM_HOME"
exec env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS -u FM_OMP_HARNESS -u GEMINI_CLI -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u HERDR_ENV \
  -u FM_NON_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL -u FM_SUPERVISOR \
  FM_DSH_HARNESS=dsh FM_DSH_OPERATOR_HOME="${FM_DSH_OPERATOR_HOME:-$HOME}" FM_DSH_SOURCE_HOME="$SOURCE_HOME" \
  FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="$FM_HOME" \
  NM_HOME="${NM_HOME:-$HOME/.no-mistakes}" \
  HOME="$RUNTIME/home" DSH_HOME="$RUNTIME/dsh" DSH_TUI_LANG=en DSH_TUI_NO_LAUNCHPAD=1 \
  DSH_PERMISSION_MODE=danger-full-access PATH="$PATH" "$DSH_BIN" --patch "$RUNTIME/launch.yml" -- \
  "$PROMPT"
