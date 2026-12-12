#!/usr/bin/env bash
# Claude Code hook adapter for Firstmate's zero-context per-turn skill picker.
# Usage:
#   bin/fm-claude-skill-hook.sh [--event submit|compact] [--help] < hook-event.json
#   bin/fm-claude-skill-hook.sh --exec-claude [--] [claude args...]
#   bin/fm-claude-skill-hook.sh --exec-omp [--] [omp args...]
#
# Handles:
#   - --exec-claude / --exec-omp: start an interactive session. With
#     <config>/zero-context-skills present or FM_ZERO_CONTEXT_SKILLS=1, claude gets
#     --disable-slash-commands, --add-dir for a fresh per-launch 0700 overflow
#     directory (holding only this launch's overflow manifests, removed on exit, and
#     placed before --settings so positional prompt arguments are never consumed as
#     directories), and a --settings value that adds this script's UserPromptSubmit
#     and SessionStart(compact) hooks to any --settings the caller passed. Paths
#     embedded in hook commands (FM_HOME, FM_CONFIG_OVERRIDE, FM_SKILL_STATE_DIR,
#     FM_SKILL_OVERFLOW_DIR) are canonicalized at launch so mid-session cd cannot
#     move manifests outside the grant. omp gets a private --config overlay
#     (skills.manualSkills ["*"], skills.enableSkillCommands) plus -e
#     extensions/omp-zero-ctx-skill-picker.ts.
#     Otherwise the tool is exec'd with the caller's arguments unchanged.
#     CLAUDE_LAUNCH_BIN and OMP_BIN name the executables (default claude, omp).
#     Arguments after the child's own "--" are passed on untouched.
#   - A UserPromptSubmit prompt carrying a Firstmate doorbell naming a record in
#     this home's state/operational-inbox (FM_STATE_OVERRIDE, else FM_HOME/state) is
#     opened: launch-brief records are reduced to their non-empty task sections via
#     fm_typesafe_brief_task (with the worker's current kind), while other operational
#     record kinds (such as away-supervisor or watcher wakes) pass their typed envelope
#     to the picker for privacy filtering and wake matching. Other prompt lines stay.
#   - Each Firstmate task-inbox doorbell line in a prompt is replaced in place by the
#     body of the "$FM_TASK_INBOX" record it names; every other line stays. The records
#     are only read here.
#     A file-backed --settings is merged into a private 0600 file that is removed when
#     claude exits; only an inline JSON --settings stays on the argument list.
#   - The turn id is the event's .prompt_id, else .turn_id or .message_id. Without one it is
#     cc-tx-<transcript line count>-<prompt hash> when .transcript_path is readable,
#     else cc-ev-<prompt hash>, so a retry of one event repeats its id.
#   - A turn id reused with a different request (picker exit 2) returns a
#     <skill-picker-notice status="conflict"> instead of no context.
#   - UserPromptSubmit (default / --event submit): runs bin/fm-skill-turn.mjs select
#     and returns hookSpecificOutput.additionalContext carrying delivered <active-skill>
#     blocks and any <mandatory-skill-candidate> near-miss notices. The context stays
#     within 9,500 characters; a skill that does not fit arrives as a
#     delivery="read_required" block that names the file to read.
#   - SessionStart with source=="compact" (or --event compact): runs
#     bin/fm-skill-turn.mjs compact to clear inline dedup state while keeping active_skills.
#
# Environment overrides (all optional):
#   FM_HOME                  Firstmate home for .env key lookup and default config dir.
#   FM_CONFIG_OVERRIDE       Explicit config dir (overrides FM_HOME/config).
#   FM_STATE_OVERRIDE        This home's state dir, for operational-inbox and <task>.meta.
#   FM_TASK_INBOX            This task's steering inbox, named by task-inbox doorbells.
#   FM_SKILL_STATE_DIR       Directory holding the skill-picker-sessions state.
#   FM_SKILL_OVERFLOW_DIR    Per-launch 0700 directory for Claude overflow manifests.
#   FM_SKILL_HANDOFF_DIR     Per-session 0700 directory for TeamClaude proxy handoff payloads.
#   FM_SKILL_PICKER_SESSION_ID   Task id; the session id only when hook JSON has no .session_id.
#   FM_SKILL_PICKER_WORKER_KIND  Worker kind (ship|scout) when <task>.meta does not record one.
#   FM_SKILL_WORKSPACE       Override workspace path (defaults to hook JSON .cwd or PWD).
#   FM_SKILL_CACHE_PATH      Override compiled index cache path.
#   FM_SKILL_EXTRA_ROOTS     Colon-separated label=path entries passed to --root.
#   FM_SKILL_ONLY_ROOTS=1    Restrict discovery strictly to FM_SKILL_EXTRA_ROOTS.
#   FM_SKILL_PROFILE         Optional profile override (recall|precision).
#   FM_SKILL_RECEIPT_LOG     Optional JSONL file to append full picker receipts for grading.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
FM_ROOT=$(cd "$SCRIPT_DIR/.." && pwd -P)

fm_home=${FM_HOME:-$FM_ROOT}
config_dir=${FM_CONFIG_OVERRIDE:-$fm_home/config}
state_dir=${FM_SKILL_STATE_DIR:-${HOME}/.cache/fm-skills/sessions}

exec_interactive() {  # <claude|omp> [--] [args...]
  local tool=$1 hook_cmd hooks base='{}' settings overlay
  local -a args=()
  shift
  [ "${1:-}" != -- ] || shift
  if [ ! -f "$config_dir/zero-context-skills" ] && [ "${FM_ZERO_CONTEXT_SKILLS:-0}" != 1 ]; then
    case "$tool" in
      claude) exec "${CLAUDE_LAUNCH_BIN:-claude}" "$@" ;;
      omp) exec "${OMP_BIN:-omp}" "$@" ;;
    esac
  fi
  if [ "$tool" = omp ]; then
    (umask 077 && mkdir -p "$state_dir") || exit 1
    state_dir=$(cd "$state_dir" && pwd -P) || exit 1
    [ ! -d "$fm_home" ] || fm_home=$(cd "$fm_home" && pwd -P) || exit 1
    [ ! -d "$config_dir" ] || config_dir=$(cd "$config_dir" && pwd -P) || exit 1
    overlay="$state_dir/omp-zero-context-skills.yml"
    (umask 077 && printf '%s\n' '{"skills":{"manualSkills":["*"],"enableSkillCommands":true}}' >"$overlay") || exit 1
    exec env FM_HOME="$fm_home" FM_CONFIG_OVERRIDE="$config_dir" FM_SKILL_STATE_DIR="$state_dir" \
      "${OMP_BIN:-omp}" --config "$overlay" -e "$FM_ROOT/extensions/omp-zero-ctx-skill-picker.ts" "$@"
  fi
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --)
        args+=("$@")
        break
        ;;
      --settings)
        [ "$#" -ge 2 ] || { echo "error: --settings requires a value" >&2; exit 1; }
        base=$2
        shift 2
        ;;
      --settings=*)
        base=${1#--settings=}
        shift
        ;;
      *)
        args+=("$1")
        shift
        ;;
    esac
  done
  local settings_file=''
  case "$base" in
    '{'*) ;;
    *)
      settings_file=$base
      base=$(cat -- "$settings_file") || { echo "error: could not read the --settings file" >&2; exit 1; }
      ;;
  esac
  # Resolve state, home, config, and a fresh per-launch overflow directory to canonical absolute
  # paths so mid-session cd cannot redirect manifests outside the grant and sessions stay isolated.
  (umask 077 && mkdir -p "$state_dir/skill-picker-overflow") || exit 1
  state_dir=$(cd "$state_dir" && pwd -P) || exit 1
  [ ! -d "$fm_home" ] || fm_home=$(cd "$fm_home" && pwd -P) || exit 1
  [ ! -d "$config_dir" ] || config_dir=$(cd "$config_dir" && pwd -P) || exit 1
  SESSION_OVERFLOW_DIR=$(umask 077 && mktemp -d "$state_dir/skill-picker-overflow/run.XXXXXX") || exit 1
  SESSION_OVERFLOW_DIR=$(cd "$SESSION_OVERFLOW_DIR" && pwd -P) || exit 1
  MERGED_SETTINGS=''
  CHILD_PID=''
  # shellcheck disable=SC2329 # Invoked via EXIT trap and forward_signal.
  cleanup_interactive() {
    rm -rf -- "$SESSION_OVERFLOW_DIR" ${MERGED_SETTINGS:+"$MERGED_SETTINGS"}
  }
  # shellcheck disable=SC2329 # Invoked via INT/TERM/HUP traps.
  forward_signal() {
    local sig=$1
    if [ -n "${CHILD_PID:-}" ]; then
      kill -s "$sig" "$CHILD_PID" 2>/dev/null || true
      wait "$CHILD_PID" 2>/dev/null || true
    fi
    cleanup_interactive
    trap - "$sig" EXIT
    kill -s "$sig" "$$" 2>/dev/null || exit 143
  }
  trap cleanup_interactive EXIT
  trap 'forward_signal INT' INT
  trap 'forward_signal TERM' TERM
  trap 'forward_signal HUP' HUP
  hook_cmd=$(printf 'FM_HOME=%q FM_CONFIG_OVERRIDE=%q FM_SKILL_STATE_DIR=%q FM_SKILL_OVERFLOW_DIR=%q %q' \
    "$fm_home" "$config_dir" "$state_dir" "$SESSION_OVERFLOW_DIR" "$SCRIPT_DIR/fm-claude-skill-hook.sh")
  hooks=$(jq -cn --arg cmd "$hook_cmd" '{
    UserPromptSubmit: [{hooks: [{type: "command", command: ($cmd + " --event submit")}]}],
    SessionStart: [{matcher: "compact", hooks: [{type: "command", command: ($cmd + " --event compact")}]}]
  }') || exit 1
  settings=$(jq -c --argjson add "$hooks" '
    .hooks.UserPromptSubmit = ((.hooks.UserPromptSubmit // []) + $add.UserPromptSubmit) |
    .hooks.SessionStart = ((.hooks.SessionStart // []) + $add.SessionStart)
  ' <<<"$base") || { echo "error: --settings is not a JSON object" >&2; exit 1; }
  local effective_settings=$settings
  if [ -n "$settings_file" ]; then
    # A settings file can hold credentials, so its merged copy stays a private file and only
    # the path goes on claude's argument list.
    MERGED_SETTINGS=$(umask 077 && mktemp "$state_dir/claude-settings.XXXXXX") || exit 1
    printf '%s\n' "$settings" >"$MERGED_SETTINGS" || exit 1
    effective_settings=$MERGED_SETTINGS
  fi
  local rc=0
  # Preserve original stdin across backgrounding so wait stays interruptible and INT/TERM/HUP
  # forward immediately to the child Claude process before cleanup.
  exec 3<&0
  "${CLAUDE_LAUNCH_BIN:-claude}" --disable-slash-commands --add-dir "$SESSION_OVERFLOW_DIR" --settings "$effective_settings" ${args[@]+"${args[@]}"} <&3 &
  CHILD_PID=$!
  exec 3<&-
  wait "$CHILD_PID" || rc=$?
  CHILD_PID=''
  exit "$rc"
}

EVENT_MODE="auto"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --exec-claude)
      shift
      exec_interactive claude "$@"
      ;;
    --exec-omp)
      shift
      exec_interactive omp "$@"
      ;;
    --event)
      [ "$#" -ge 2 ] || { echo "error: --event requires a value" >&2; exit 1; }
      EVENT_MODE=$2
      shift 2
      ;;
    --help | -h)
      sed -n '2,52p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

payload=$(cat || true)
if [ -z "$payload" ]; then
  printf '{}\n'
  exit 0
fi

hook_event=$(jq -r '.hook_event_name // ""' <<<"$payload" 2>/dev/null || true)
session_source=$(jq -r '.source // ""' <<<"$payload" 2>/dev/null || true)
session_id=$(jq -r '.session_id // ""' <<<"$payload" 2>/dev/null || true)
[ -n "$session_id" ] || session_id=${FM_SKILL_PICKER_SESSION_ID:-default}
workspace=${FM_SKILL_WORKSPACE:-$(jq -r '.cwd // ""' <<<"$payload" 2>/dev/null || true)}
[ -n "$workspace" ] || workspace=$PWD

if [ "$EVENT_MODE" = "compact" ] || { [ "$EVENT_MODE" = "auto" ] && [ "$hook_event" = "SessionStart" ] && [ "$session_source" = "compact" ]; }; then
  compact_out=$(node "$SCRIPT_DIR/fm-skill-turn.mjs" compact \
    --session-id "$session_id" \
    --state-dir "$state_dir" 2>/dev/null) || compact_out='{"reset":false}'
  if [ -n "${FM_SKILL_RECEIPT_LOG:-}" ]; then
    jq -cn --arg event "compact" --arg session "$session_id" --argjson result "$compact_out" \
      '{event: $event, session_id: $session, result: $result}' >>"$FM_SKILL_RECEIPT_LOG" 2>/dev/null || true
  fi
  printf '{}\n'
  exit 0
fi

if [ "$EVENT_MODE" = "auto" ] && [ "$hook_event" = "SessionStart" ]; then
  printf '{}\n'
  exit 0
fi

prompt=$(jq -r '.prompt // ""' <<<"$payload" 2>/dev/null || true)
if [ -z "$prompt" ]; then
  printf '{}\n'
  exit 0
fi

# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"
sha256_of() {  # <text>
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  else
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  fi
}

turn_id=$(jq -r '.prompt_id // .turn_id // .message_id // ""' <<<"$payload" 2>/dev/null || true)
if [ -z "$turn_id" ]; then
  prompt_sha=$(sha256_of "$prompt")
  transcript_path=$(jq -r '.transcript_path // ""' <<<"$payload" 2>/dev/null || true)
  if [ -f "$transcript_path" ] && [ -r "$transcript_path" ]; then
    turn_id="cc-tx-$(($(wc -l <"$transcript_path")))-${prompt_sha:0:12}"
  else
    turn_id="cc-ev-${prompt_sha:0:16}"
  fi
fi

# The brief's own task sections, as the launch-time picker sends them. When no non-empty
# recognized task section can be extracted (never falling back to the whole brief, and never
# accepting an empty promoted extraction), or the record cannot be opened, the launch record is
# not passed on: its doorbell line becomes empty and the picker gets --force-privacy-degraded,
# so it sends nothing and gives its local degraded notice. Readable records pass both the record body digest
# (--request-identity-sha256) and the doorbell prompt digest (--doorbell-identity-sha256); an
# unopenable record also passes --request-identity-unopened so a transient open failure replays
# on retry while replacing a readable record's content at the same path still conflicts.
# Call it only in a command substitution: it sources the TypeSafe library, which clears
# provider key variables in the shell that sources it.
brief_task_text() {  # <brief-body>
  local scratch rc=0 kind=''
  kind=$(sed -n 's/^kind=//p' "$(fm_operational_home_state)/${FM_SKILL_PICKER_SESSION_ID:-}.meta" 2>/dev/null | head -n 1) || kind=''
  [ -n "$kind" ] || kind=${FM_SKILL_PICKER_WORKER_KIND:-}
  umask 077
  mkdir -p "$state_dir" && scratch=$(mktemp -d "$state_dir/brief-task.XXXXXX") || return 1
  printf '%s' "$1" >"$scratch/brief"
  # shellcheck source=bin/fm-typesafe-lib.sh
  . "$SCRIPT_DIR/fm-typesafe-lib.sh"
  if fm_typesafe_brief_task "$scratch/brief" "$config_dir/dispatch-never-send" "$scratch/task" "$kind" 2>/dev/null &&
    [ "${FM_TYPESAFE_BRIEF_EXTRACTED:-0}" -eq 1 ] &&
    grep -q '[^[:space:]]' "$scratch/task"; then
    cat "$scratch/task"
  else
    rc=1
  fi
  rm -rf -- "$scratch"
  return "$rc"
}

record_path=''
record_kind=''
steered_prompt=''
force_degraded=''
request_identity=''
doorbell_identity=''
request_unopened=0
inbox_doorbell="^: Firstmate instruction waiting: '[^']*/([0-9A-Za-z._-]+\\.msg)' in \"\\\$FM_TASK_INBOX\""
while IFS= read -r prompt_line; do
  if [ -z "$doorbell_identity" ] && fm_operational_doorbell_path "$prompt_line" record_path; then
    doorbell_identity=$(sha256_of "$prompt")
    if fm_operational_doorbell_kind "$prompt_line" "$(fm_operational_home_state)" record_kind &&
      record_body=$(fm_operational_main open "$record_path" && printf x); then
      local_body=${record_body%x}
      request_identity=$(sha256_of "$(printf '%s:%s|%s:%s|%s:%s' "${#prompt}" "$prompt" "${#record_kind}" "$record_kind" "${#local_body}" "$local_body")")
      if [ "$record_kind" = launch-brief ]; then
        prompt_line=$(brief_task_text "$local_body") || {
          prompt_line=''
          force_degraded=brief_extract_failed
        }
      else
        fm_operational_input_encode "$record_kind" "$local_body" prompt_line
      fi
    else
      request_identity=$doorbell_identity
      request_unopened=1
      prompt_line=''
      force_degraded=brief_open_failed
    fi
  elif [[ "$prompt_line" =~ $inbox_doorbell ]] && [ -r "${FM_TASK_INBOX:-}/${BASH_REMATCH[1]}" ] &&
    [ "$(head -n 1 "$FM_TASK_INBOX/${BASH_REMATCH[1]}")" = 'schema=fm-task-inbox.v1' ] &&
    grep -qx -e '--' "$FM_TASK_INBOX/${BASH_REMATCH[1]}"; then
    prompt_line=$(awk 'body { print } !body && $0 == "--" { body = 1 }' "$FM_TASK_INBOX/${BASH_REMATCH[1]}")
  fi
  steered_prompt+=$prompt_line$'\n'
done <<<"$prompt"
prompt=${steered_prompt%$'\n'}

assistant_summary=$(jq -r '.assistant_summary // ""' <<<"$payload" 2>/dev/null || true)

picker_harness=claude
if [ -n "${FM_SKILL_HANDOFF_DIR:-}" ] && [ -d "$FM_SKILL_HANDOFF_DIR" ]; then
  picker_harness=claude-proxy
fi

turn_args=(
  select
  --session-id "$session_id"
  --turn-id "$turn_id"
  --workspace "$workspace"
  --harness "$picker_harness"
  --fm-home "$fm_home"
  --fm-root "$FM_ROOT"
  --config-dir "$config_dir"
  --state-dir "$state_dir"
)

if [ -n "$force_degraded" ]; then
  turn_args+=(--force-privacy-degraded "$force_degraded")
fi
if [ -n "$request_identity" ]; then
  turn_args+=(--request-identity-sha256 "$request_identity")
fi
if [ -n "$doorbell_identity" ]; then
  turn_args+=(--doorbell-identity-sha256 "$doorbell_identity")
fi
if [ "$request_unopened" -eq 1 ]; then
  turn_args+=(--request-identity-unopened)
fi
if [ -n "${FM_SKILL_OVERFLOW_DIR:-}" ]; then
  turn_args+=(--overflow-dir "$FM_SKILL_OVERFLOW_DIR")
fi
if [ "$picker_harness" = claude-proxy ]; then
  turn_args+=(--handoff-dir "$FM_SKILL_HANDOFF_DIR")
fi
if [ -n "${FM_SKILL_CACHE_PATH:-}" ]; then
  turn_args+=(--cache "$FM_SKILL_CACHE_PATH")
fi
if [ -n "${FM_SKILL_PROFILE:-}" ]; then
  turn_args+=(--profile "$FM_SKILL_PROFILE")
fi
if [ "${FM_SKILL_ONLY_ROOTS:-0}" = "1" ]; then
  turn_args+=(--only-roots)
fi
if [ -n "${FM_SKILL_EXTRA_ROOTS:-}" ]; then
  IFS=':' read -r -a extra_roots <<<"$FM_SKILL_EXTRA_ROOTS"
  for spec in "${extra_roots[@]}"; do
    [ -n "$spec" ] || continue
    turn_args+=(--root "$spec")
  done
fi

turn_input=$(jq -cn --rawfile prompt <(printf '%s' "$prompt") --rawfile summary <(printf '%s' "$assistant_summary") \
  '{prompt: $prompt, assistant_summary: $summary}')

turn_rc=0
result_json=$(node "$SCRIPT_DIR/fm-skill-turn.mjs" "${turn_args[@]}" <<<"$turn_input" 2>/dev/null) || turn_rc=$?
if [ "$turn_rc" -eq 2 ]; then
  jq -cn '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: "<skill-picker-notice status=\"conflict\">\nSkill selection did not run for this turn: its turn id was already used for a different request. Check which skills apply before you act.\n</skill-picker-notice>"}}'
  exit 0
elif [ "$turn_rc" -ne 0 ]; then
  printf '{}\n'
  exit 0
fi

if [ -n "${FM_SKILL_RECEIPT_LOG:-}" ]; then
  jq -c --arg session "$session_id" \
    '{event: "submit", session_id: $session, turn_id: .turn_id, result: .}' <<<"$result_json" >>"$FM_SKILL_RECEIPT_LOG" 2>/dev/null || true
fi

if [ "$picker_harness" = claude-proxy ]; then
  jq -c 'if (.handoff_marker // "") == "" then {}
    else {hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: .handoff_marker}} end' <<<"$result_json"
  exit 0
fi

jq -c 'if (.rendered_context // "") == "" then {}
  else {hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: .rendered_context}} end' <<<"$result_json"
