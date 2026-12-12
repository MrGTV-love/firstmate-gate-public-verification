#!/usr/bin/env bash
# fm-session-janitor-lib.sh - Step 5a pre-landing finished-session janitor.
#
# Non-destructively releases aged, finished-idle worker processes (Stage 1) and
# optionally closes proven shell-only Herdr panes (Stage 2; tmux windows are kept),
# preserving worktree, branch, commits, metadata, and status log so
# `fm-control.sh <id> relaunch` can restore the worker cleanly at any time.

_FM_SESSION_JANITOR_LIB_LOADED=1
FM_SESSION_JANITOR_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"

# shellcheck source=bin/fm-wake-lib.sh
. "$FM_SESSION_JANITOR_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$FM_SESSION_JANITOR_LIB_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$FM_SESSION_JANITOR_LIB_DIR/fm-backend.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$FM_SESSION_JANITOR_LIB_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$FM_SESSION_JANITOR_LIB_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-merge-prune-lib.sh
. "$FM_SESSION_JANITOR_LIB_DIR/fm-merge-prune-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$FM_SESSION_JANITOR_LIB_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
declare -F fm_lease_guard >/dev/null 2>&1 || . "$FM_SESSION_JANITOR_LIB_DIR/fm-lease-lib.sh"

JANITOR_CLASS=
JANITOR_REASON=
JANITOR_AGE=
FM_JANITOR_REC_TASK=
FM_JANITOR_REC_GEN=
FM_JANITOR_REC_SPAWN_GEN=
FM_JANITOR_REC_WINDOW=
FM_JANITOR_REC_STAGE=
FM_JANITOR_REC_TS=
JANITOR_RESULTS=()

fm_janitor_exit_path() {  # <state> <id>
  printf '%s/%s.janitor-exit' "$1" "$2"
}

fm_janitor_grace_secs() {
  local g=${FM_IDLE_JANITOR_GRACE_SECS:-1800}
  case "$g" in
    ''|*[!0-9]*) printf '1800' ;;
    *) if [ "$g" -gt 1800 ]; then printf '%s' "$g"; else printf '1800'; fi ;;
  esac
}

fm_janitor_budget() {
  local b=${FM_IDLE_JANITOR_BUDGET:-3}
  case "$b" in
    ''|*[!0-9]*) printf '3' ;;
    *) printf '%s' "$b" ;;
  esac
}

fm_janitor_kv_get() {  # <file> <key>
  local file=$1 want=$2 line
  [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in
      "$want"=*)
        printf '%s' "${line#*=}"
        return 0
        ;;
    esac
  done < "$file"
  return 1
}

fm_janitor_read_exit_record() {  # <file>
  local file=$1 line key val
  FM_JANITOR_REC_TASK=
  FM_JANITOR_REC_GEN=
  FM_JANITOR_REC_SPAWN_GEN=
  FM_JANITOR_REC_WINDOW=
  FM_JANITOR_REC_STAGE=
  FM_JANITOR_REC_TS=
  [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in
      *=*)
        key=${line%%=*}
        val=${line#*=}
        case "$val" in
          *$'\n'*|*$'\r'*) return 1 ;;
        esac
        case "$key" in
          task) [ -z "$FM_JANITOR_REC_TASK" ] && FM_JANITOR_REC_TASK=$val ;;
          gen) [ -z "$FM_JANITOR_REC_GEN" ] && FM_JANITOR_REC_GEN=$val ;;
          spawn_gen) [ -z "$FM_JANITOR_REC_SPAWN_GEN" ] && FM_JANITOR_REC_SPAWN_GEN=$val ;;
          window) [ -z "$FM_JANITOR_REC_WINDOW" ] && FM_JANITOR_REC_WINDOW=$val ;;
          stage) [ -z "$FM_JANITOR_REC_STAGE" ] && FM_JANITOR_REC_STAGE=$val ;;
          ts) [ -z "$FM_JANITOR_REC_TS" ] && FM_JANITOR_REC_TS=$val ;;
        esac
        ;;
    esac
  done < "$file"
  [ -n "$FM_JANITOR_REC_TASK" ] \
    && [ -n "$FM_JANITOR_REC_GEN" ] \
    && [ -n "$FM_JANITOR_REC_SPAWN_GEN" ] \
    && [ -n "$FM_JANITOR_REC_WINDOW" ] \
    && { [ "$FM_JANITOR_REC_STAGE" = exited ] || [ "$FM_JANITOR_REC_STAGE" = pane-closed ]; }
}

fm_janitor_write_exit_record() {  # <state> <id> <gen> <spawn_gen> <window> <stage>
  local state=$1 id=$2 gen=$3 sg=$4 win=$5 stage=$6 dest tmp now=0 old_umask
  [ -n "$id" ] && [ -n "$gen" ] && [ -n "$sg" ] && [ -n "$win" ] || return 1
  case "$stage" in
    exited|pane-closed) ;;
    *) return 1 ;;
  esac
  dest=$(fm_janitor_exit_path "$state" "$id")
  [ ! -L "$dest" ] && [ ! -d "$dest" ] || return 1
  fm_epoch_seconds_to now
  old_umask=$(umask)
  umask 077
  tmp=$(mktemp "$state/.$id.janitor-exit.XXXXXX" 2>/dev/null) || {
    umask "$old_umask"
    return 1
  }
  umask "$old_umask"
  if printf 'task=%s\ngen=%s\nspawn_gen=%s\nwindow=%s\nstage=%s\nts=%s\n' \
    "$id" "$gen" "$sg" "$win" "$stage" "$now" > "$tmp" 2>/dev/null \
    && chmod 0600 "$tmp" 2>/dev/null \
    && mv -f -- "$tmp" "$dest" 2>/dev/null; then
    return 0
  fi
  rm -f -- "$tmp" 2>/dev/null || true
  return 1
}

fm_janitor_frozen_blocked() {  # <home> <state> <data> <id>
  local out rc=0 project last
  out=$(FM_HOME="$1" FM_STATE_OVERRIDE="$2" FM_DATA_OVERRIDE="$3" \
    "$FM_SESSION_JANITOR_LIB_DIR/fm-captain-hold.sh" frozen "$4" 2>&1) || rc=$?
  last=${out##*$'\n'}
  case "$rc" in
    0)
      project=$(fm_meta_get "$2/$4.meta" project)
      project=${project%/}
      JANITOR_REASON="project ${project##*/} frozen by hold $last"
      return 0
      ;;
    1) return 1 ;;
    *)
      JANITOR_REASON="project freeze check unreadable ($last)"
      return 0
      ;;
  esac
}

fm_janitor_verify_control_receipt() {  # <state> <id> <expected_gen>
  local state=$1 id=$2 expected_gen=$3 ce="$1/$2.control-exit" ce_gen
  if [ -z "$expected_gen" ]; then
    JANITOR_REASON="Stage 1 expected busy generation was missing"
    return 1
  fi
  if [ ! -f "$ce" ] || [ -L "$ce" ]; then
    JANITOR_REASON="Stage 1 completed without creating state/$id.control-exit"
    return 1
  fi
  ce_gen=$(fm_janitor_kv_get "$ce" gen) || ce_gen=
  if [ "$ce_gen" != "$expected_gen" ]; then
    JANITOR_REASON="state/$id.control-exit gen '$ce_gen' does not match expected '$expected_gen'"
    return 1
  fi
  return 0
}

fm_janitor_verify_janitor_receipt() {  # <state> <id> <expected_gen> <expected_spawn_gen> <expected_window>
  local state=$1 id=$2 expected_gen=$3 expected_sg=$4 expected_win=$5
  local je
  je=$(fm_janitor_exit_path "$state" "$id")
  if [ ! -f "$je" ] || [ -L "$je" ]; then
    JANITOR_REASON="Stage 1 completed without creating state/$id.janitor-exit"
    return 1
  fi
  if ! fm_janitor_read_exit_record "$je"; then
    JANITOR_REASON="state/$id.janitor-exit is unreadable or malformed"
    return 1
  fi
  if [ "$FM_JANITOR_REC_TASK" != "$id" ] \
    || [ "$FM_JANITOR_REC_GEN" != "$expected_gen" ] \
    || [ "$FM_JANITOR_REC_SPAWN_GEN" != "$expected_sg" ] \
    || [ "$FM_JANITOR_REC_WINDOW" != "$expected_win" ]; then
    JANITOR_REASON="state/$id.janitor-exit binding does not match task=$id gen=$expected_gen spawn_gen=$expected_sg window=$expected_win"
    return 1
  fi
  return 0
}

fm_janitor_tmux_window_rows() {  # <target> -> "<pane-id>\t<pane-pid>" rows of the exact window
  local target=$1 session window out
  session=${target%%:*}
  session=${session#=}
  window=${target#*:}
  window=${window#=}
  [ -n "$session" ] && [ -n "$window" ] && [ "$window" != "$target" ] || return 1
  case "$window" in *:*) return 1 ;; esac
  # Use printable '|' instead of tab so tmux under LC_ALL=C never rewrites delimiters to '_'.
  out=$(tmux list-panes -s -t "=$session" -F '#{window_id}|#{window_index}|#{pane_id}|#{pane_pid}|#{window_name}' 2>/dev/null </dev/null) || return 1
  printf '%s\n' "$out" | awk -v w="$window" '
    {
      raw = $0
      n = split(raw, f, "|")
      if (n < 5) next
      wid = f[1]; widx = f[2]; pid_id = f[3]; ppid = f[4]
      wname = substr(raw, length(wid "|" widx "|" pid_id "|" ppid "|") + 1)
      row[NR] = pid_id "\t" ppid
      row_wid[NR] = wid
      if (wname == w || wid == w || widx == w || pid_id == w) {
        if (target_wid == "") target_wid = wid
        else if (target_wid != wid) multi = 1
      }
    }
    END {
      if (multi || target_wid == "") exit 1
      for (i = 1; i <= NR; i++) {
        if (row_wid[i] == target_wid) print row[i]
      }
    }' 2>/dev/null
}

fm_janitor_tmux_lone_pane() {  # <target> -> "<pane-id> <pane-pid>"
  local rows count pane_pid
  rows=$(fm_janitor_tmux_window_rows "$1") || return 1
  count=0
  [ -z "$rows" ] || count=$(printf '%s\n' "$rows" | wc -l | tr -d ' ')
  [ "$count" -eq 1 ] || return 1
  pane_pid=${rows##*$'\t'}
  case "$pane_pid" in ''|*[!0-9]*) return 1 ;; esac
  [ "$pane_pid" -gt 1 ] || return 1
  printf '%s %s' "${rows%%$'\t'*}" "$pane_pid"
}

fm_janitor_tmux_pane_runs_launch() {  # <pane-pid> <spawn-gen> [meta]
  local p comm args agents=0 omp=0 active=0
  [ -z "${3:-}" ] || [ "$(fm_meta_get "$3" harness)" != omp ] || omp=1
  [ -n "$2" ] || return 1
  if ! declare -F fm_launch_proof_pid >/dev/null 2>&1; then
    # shellcheck source=bin/fm-launch-proof-lib.sh
    . "$FM_SESSION_JANITOR_LIB_DIR/fm-launch-proof-lib.sh"
  fi
  fm_mp_read_pane_tree "$1" || return 1
  for p in ${FM_MP_TREE_PIDS[@]+"${FM_MP_TREE_PIDS[@]}"}; do
    comm=$(ps -o comm= -p "$p" 2>/dev/null) || return 1
    args=$(ps -o args= -p "$p" 2>/dev/null) || return 1
    [ "$(fm_agent_process_classify "$comm" "${args%% *}" "$args" "$p")" = agent ] || continue
    [ "$(fm_launch_proof_pid "$p" "$2")" = managed ] || return 1
    agents=$((agents + 1))
    [ "$omp" = 0 ] || [ "$(fm_launch_proof_herdr_verdict "$3" "$p")" != managed ] || active=1
  done
  [ "$agents" -gt 0 ] && [ "$active" = "$omp" ]
}

fm_janitor_tmux_task_pane() {  # <target> <spawn-gen> [meta] -> "<pane-id> <pane-pid>"
  local lone
  lone=$(fm_janitor_tmux_lone_pane "$1") || return 1
  fm_janitor_tmux_pane_runs_launch "${lone#* }" "$2" "${3:-}" || return 1
  printf '%s' "$lone"
}

fm_janitor_tmux_pane_attributed() {  # <target> <pane-id> <pane-pid> <spawn-gen> [meta]
  local rows row
  rows=$(fm_janitor_tmux_window_rows "$1") || return 1
  while IFS= read -r row; do
    [ "${row%%$'\t'*}" = "$2" ] || continue
    [ "${row##*$'\t'}" = "$3" ] || return 1
    fm_janitor_tmux_pane_runs_launch "$3" "$4" "${5:-}"
    return
  done <<EOF
$rows
EOF
  return 1
}

fm_janitor_tmux_window_all_panes_shell_only() {  # <target> <meta>
  local target=$1 meta=$2 pane_pid recorded_pid
  pane_pid=$(fm_janitor_tmux_lone_pane "$target") || return 1
  pane_pid=${pane_pid#* }
  recorded_pid=$(fm_mp_pane_pid "$meta")
  [ -n "$recorded_pid" ] && [ "$recorded_pid" = "$pane_pid" ] || return 1
  fm_mp_pane_agent_gone "$meta"
}

fm_janitor_endpoint_agent_gone() {  # <backend> <target> <meta>
  local backend=$1 target=$2 meta=$3
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_janitor_tmux_window_all_panes_shell_only "$target" "$meta" ;;
    herdr)
      fm_backend_herdr_target_observable "$target" || return 1
      [ "$(fm_backend_herdr_pane_presence_state "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE")" = present ] || return 1
      fm_mp_pane_agent_gone "$meta"
      ;;
    *) return 1 ;;
  esac
}

fm_janitor_shell_awaits_tty() {  # <shell-pid>
  local pid=$1 info tty stat files args arg
  local -a argv
  info=$(LC_ALL=C ps -p "$pid" -o tty=,stat= 2>/dev/null) || return 1
  read -r tty stat <<< "$info"
  case "$tty" in ''|'?'*) return 1 ;; esac
  case "$stat" in *+*) ;; *) return 1 ;; esac
  args=$(LC_ALL=C ps -ww -p "$pid" -o args= 2>/dev/null) || return 1
  read -r -a argv <<< "$args"
  [ "${#argv[@]}" -gt 0 ] || return 1
  for arg in "${argv[@]:1}"; do
    case "$arg" in
      -i|-l|-il|-li|--interactive|--login|--norc|--noprofile) ;;
      *) return 1 ;;
    esac
  done
  files=$(lsof -a -p "$pid" -Ffn 2>/dev/null </dev/null) || return 1
  printf '%s\n' "$files" | awk -v t="/dev/$tty" '
    /^f/ { if (pending) bad = 1; num = ($0 ~ /^f[0-9]+$/); pending = num; fd = substr($0, 2); next }
    /^n/ && num { pending = 0; name = substr($0, 2); if (name != t && !(fd == 255 && name == "/dev/tty")) bad = 1; else if (fd == 0) in0 = 1; seen++ }
    END { exit (pending || bad || !in0 || !seen) }'
}

fm_janitor_endpoint_shell_only() {  # <backend> <target> <meta>
  local shell_pid
  fm_janitor_endpoint_agent_gone "$@" || return 1
  [ "$1" = herdr ] || return 0
  shell_pid=$(fm_backend_herdr_pane_idle_shell_pid "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE") || return 1
  fm_janitor_shell_awaits_tty "$shell_pid"
}

fm_janitor_endpoint_gone_readonly() {  # <backend> <target> <worktree>
  local backend=$1 target=$2 wt=$3 absence holder pass=0
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux)
      absence=$(fm_control_endpoint_absence_verdict tmux "$target" "$wt")
      [ "${absence%%$'\t'*}" = gone ]
      ;;
    herdr)
      fm_backend_herdr_parse_target "$target" || return 1
      while [ "$pass" -lt 2 ]; do
        pass=$((pass + 1))
        fm_backend_herdr_target_observable "$target" || return 1
        [ "$(fm_backend_herdr_pane_presence_state "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE")" = dead ] || return 1
        if [ "$pass" -eq 1 ]; then
          holder=$(fm_control_worktree_agent_holder "$wt")
          [ "$holder" = none ] || return 1
        fi
      done
      return 0
      ;;
    *) return 1 ;;
  esac
}

fm_janitor_refusal_stands() {  # <memo> <status-line> <now>
  local memo=$1 line=$2 now=$3 version at fingerprint reason
  [ -f "$memo" ] && [ ! -L "$memo" ] || return 1
  { IFS= read -r version && IFS= read -r at && IFS= read -r fingerprint && IFS= read -r reason; } < "$memo" 2>/dev/null || return 1
  [ "$version" = fm-janitor-refused-v1 ] || return 1
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ "$fingerprint" = "$line" ] || return 1
  [ $((now - at)) -lt 21600 ] || return 1
  JANITOR_REASON=$reason
}

fm_janitor_record_refusal() {  # <state> <id> <status-line> <reason> <now>
  local state=$1 id=$2 line=$3 reason=$4 now=$5 dir="$1/.idle-reap" tmp
  reason=${reason//$'\t'/ }
  reason=${reason//$'\n'/ }
  mkdir -p "$dir" 2>/dev/null || return 0
  tmp=$(umask 077; mktemp "$dir/.janitor-refused.XXXXXX" 2>/dev/null) || return 0
  if printf 'fm-janitor-refused-v1\n%s\n%s\n%s\n' "$now" "$line" "$reason" > "$tmp" 2>/dev/null \
    && chmod 0600 "$tmp" 2>/dev/null \
    && mv -f -- "$tmp" "$dir/$id.janitor-refused" 2>/dev/null; then
    return 0
  fi
  rm -f -- "$tmp" 2>/dev/null || true
}

fm_janitor_busy_record_age_ok() {  # <state> <id> <grace> <now>
  local rec=$1/$2.busy-state grace=$3 now=$4 line ts
  [ -f "$rec" ] && [ ! -L "$rec" ] && [ -r "$rec" ] || {
    JANITOR_REASON="busy-state missing, unreadable, or symlinked"
    return 1
  }
  IFS= read -r line < "$rec" 2>/dev/null || line=
  ts=$(printf '%s\n' "$line" | sed -n 's/.*[[:space:]]ts=\([0-9][0-9]*\)\([[:space:]].*\)\{0,1\}$/\1/p')
  if [ -z "$ts" ]; then
    ts=$(fm_path_mtime "$rec" 2>/dev/null || true)
  fi
  case "$ts" in
    ''|*[!0-9]*)
      JANITOR_REASON="busy-state timestamp unreadable"
      return 1
      ;;
  esac
  if [ "$ts" -gt "$now" ] || [ $((now - ts)) -lt "$grace" ]; then
    JANITOR_REASON="busy-state younger than grace (${grace}s)"
    return 1
  fi
  return 0
}

fm_janitor_classify() {  # <home> <state> <data> <id> [any|exit|close-pane]
  local home=$1 state=$2 data=$3 id=$4 stage=${5:-any}
  local meta="$state/$id.meta" kind backend target wt sg grace now=0 done_at je ce_gen busy_live bound journal
  JANITOR_CLASS=janitor-keep
  JANITOR_REASON="unclassified"
  JANITOR_AGE=-

  declare -F fm_idle_reap_classify >/dev/null 2>&1 || return 2
  case "$stage" in
    any|exit|close-pane) ;;
    *) JANITOR_REASON="invalid janitor stage: $stage"; return 2 ;;
  esac

  [ -f "$meta" ] && [ ! -L "$meta" ] && [ -r "$meta" ] || {
    JANITOR_REASON="missing or unreadable metadata"
    return 0
  }
  kind=$(fm_meta_get "$meta" kind)
  [ -n "$kind" ] || kind=ship
  if [ "$kind" != ship ] && [ "$kind" != scout ]; then
    JANITOR_REASON="kind '$kind' excluded from janitor"
    return 0
  fi
  if [ -n "$(fm_meta_get "$meta" remote_host)" ]; then
    JANITOR_REASON="remote task excluded from janitor"
    return 0
  fi
  if ! fm_backend_validate_task_endpoint "$meta" "$id" >/dev/null 2>&1; then
    JANITOR_REASON="invalid or unbound endpoint metadata"
    return 0
  fi
  backend=$FM_BACKEND_VALIDATED_BACKEND
  target=$FM_BACKEND_VALIDATED_TARGET
  case "$backend" in
    tmux|herdr) ;;
    *) JANITOR_REASON="unsupported-backend: $backend"; return 0 ;;
  esac
  wt=$(fm_meta_get "$meta" worktree)
  sg=$(fm_meta_get "$meta" spawn_gen)
  [ -n "$wt" ] && [ -d "$wt" ] && [ ! -L "$wt" ] || {
    JANITOR_REASON="missing or symlinked worktree"
    return 0
  }
  [ -n "$sg" ] || {
    JANITOR_REASON="missing spawn_gen"
    return 0
  }
  journal=$(fm_control_relaunch_journal_verdict "$state/$id.control-relaunch" "$id")
  case "$journal" in
    absent|complete) ;;
    *) JANITOR_REASON="control-relaunch journal $journal"; return 0 ;;
  esac

  FM_IDLE_REAP_MERGE_PRUNE=0 fm_idle_reap_classify "$home" "$state" "$data" "$id"

  je=$(fm_janitor_exit_path "$state" "$id")
  if [ "$stage" = close-pane ] || { [ "$stage" = any ] && { [ -e "$je" ] || [ -L "$je" ]; }; }; then
    case "$IDLE_REAP_CLASS" in
      awaiting-merge|awaiting-pipeline|scout-noreport) ;;
      *)
        JANITOR_REASON="$IDLE_REAP_CLASS: $IDLE_REAP_DETAIL"
        return 0
        ;;
    esac
    busy_live=$(fm_busy_classify_meta "$meta" "$id" "$state")
    if [ "${busy_live%% *}" = busy ]; then
      JANITOR_REASON="semantic busy ($busy_live)"
      return 0
    fi
    bound=1
    if [ "$(fm_busy_record_read "$state" "$id")" != missing ] \
      || [ -e "$state/$id.busy-gen" ] || [ -L "$state/$id.busy-gen" ] \
      || [ -n "$(fm_meta_get "$meta" busy_gen)" ]; then
      JANITOR_REASON="busy incarnation not fully retired"
      bound=0
    else
      ce_gen=$(fm_janitor_kv_get "$state/$id.control-exit" gen) || ce_gen=
      if [ -z "$ce_gen" ] \
        || ! fm_janitor_verify_control_receipt "$state" "$id" "$ce_gen" \
        || ! fm_janitor_verify_janitor_receipt "$state" "$id" "$ce_gen" "$sg" "$target"; then
        [ -n "$ce_gen" ] || JANITOR_REASON="missing or unreadable control-exit gen"
        bound=0
      fi
    fi
    # A .janitor-exit not bound to the current incarnation is stale and falls through to the Stage 1 checks.
    [ "$bound" = 1 ] || [ "$stage" != close-pane ] || return 0
    if [ "$bound" = 1 ]; then
      if fm_janitor_frozen_blocked "$home" "$state" "$data" "$id"; then
        return 0
      fi
      if [ "$FM_JANITOR_REC_STAGE" = pane-closed ]; then
        if fm_janitor_endpoint_gone_readonly "$backend" "$target" "$wt"; then
          JANITOR_CLASS=janitor-already-exited
          JANITOR_REASON="pane already closed and absent"
        else
          JANITOR_REASON="endpoint still present after pane-closed"
        fi
        return 0
      fi
      if fm_janitor_endpoint_gone_readonly "$backend" "$target" "$wt"; then
        JANITOR_CLASS=janitor-already-exited
        JANITOR_REASON="endpoint already absent after agent exit"
        return 0
      fi
      if [ "$backend" != herdr ]; then
        JANITOR_REASON="agent exited; $backend window retained for relaunch"
        return 0
      fi
      if fm_janitor_endpoint_shell_only "$backend" "$target" "$meta"; then
        JANITOR_CLASS=janitor-close-pane
        JANITOR_REASON="single-pane shell-only endpoint ready for closure"
        return 0
      fi
      JANITOR_REASON="endpoint not confirmed single-pane shell-only"
      return 0
    fi
  fi

  [ "$stage" != close-pane ] || { JANITOR_REASON="missing bound janitor-exit receipt"; return 0; }

  case "$IDLE_REAP_CLASS" in
    awaiting-merge|awaiting-pipeline|scout-noreport) ;;
    *)
      JANITOR_REASON="$IDLE_REAP_CLASS: $IDLE_REAP_DETAIL"
      return 0
      ;;
  esac

  grace=$(fm_janitor_grace_secs)
  fm_epoch_seconds_to now
  done_at=$(status_line_at_epoch "$IDLE_REAP_LAST" 2>/dev/null || true)
  case "$done_at" in
    ''|*[!0-9]*) JANITOR_REASON="done timestamp unreadable"; return 0 ;;
  esac
  if [ "$done_at" -gt "$now" ]; then
    JANITOR_REASON="done timestamp is in the future"
    return 0
  fi
  JANITOR_AGE=$((now - done_at))
  if [ "$JANITOR_AGE" -lt "$grace" ]; then
    JANITOR_REASON="finished ${JANITOR_AGE}s ago; janitor grace is ${grace}s"
    return 0
  fi
  fm_janitor_busy_record_age_ok "$state" "$id" "$grace" "$now" || return 0
  if [ "${FM_JANITOR_IGNORE_MEMO:-0}" != 1 ] \
    && fm_janitor_refusal_stands "$state/.idle-reap/$id.janitor-refused" "$IDLE_REAP_LAST" "$now"; then
    JANITOR_CLASS=janitor-refused
    return 0
  fi
  if fm_janitor_frozen_blocked "$home" "$state" "$data" "$id"; then
    return 0
  fi
  JANITOR_CLASS=janitor-exit
  JANITOR_REASON="finished idle >= ${grace}s; eligible for agent exit"
  return 0
}

fm_janitor_status_lock_acquire() {  # <status-file>; holds descriptor 9 until released
  local rc=0
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  exec 9<"$1" || return 1
  perl -e 'use Fcntl qw(:flock); use Time::HiRes qw(sleep time);
open(my $f, "<&=", 9) or exit 1;
my @held = stat($f);
my @path = lstat($ARGV[0]);
exit 1 unless @path && !-l _ && $held[0] == $path[0] && $held[1] == $path[1];
my $end = time + 2;
until (flock($f, LOCK_EX | LOCK_NB)) { exit 76 if time >= $end; sleep 0.01 }' "$1" || rc=$?
  [ "$rc" -eq 0 ] || exec 9<&-
  return "$rc"
}

fm_janitor_status_lock_release() {
  exec 9<&-
}

fm_janitor_close_proof() {  # <status-file> <status-line> <backend> <target> <meta>
  [ "$(last_status_line "$1")" = "$2" ] || return 1
  shift 2
  fm_janitor_endpoint_shell_only "$@"
}

fm_janitor_close_pane_safe() {  # <home> <state> <data> <id>
  local out rc=0
  out=$(_fm_janitor_close_pane_guarded "$@" && printf '\n%s\t%s' "$FM_JANITOR_ACTION_CLASS" "$FM_JANITOR_ACTION_DETAIL") || rc=$?
  out=${out##*$'\n'}
  if [ "$rc" -eq "$FM_LEASE_REFUSE_EXIT" ]; then
    FM_JANITOR_ACTION_CLASS=janitor-lease-skipped
    FM_JANITOR_ACTION_DETAIL="another supervision actor holds task lease"
  elif [ "$rc" -ne 0 ]; then
    FM_JANITOR_ACTION_CLASS=janitor-keep
    FM_JANITOR_ACTION_DETAIL="pane closure failed with exit $rc"
  else
    FM_JANITOR_ACTION_CLASS=${out%%$'\t'*}
    FM_JANITOR_ACTION_DETAIL=${out#*$'\t'}
  fi
}

_fm_janitor_close_pane_guarded() {  # <home> <state> <data> <id>
  local home=$1 state=$2 data=$3 id=$4
  local meta="$state/$id.meta" lock_ctrl="$state/.control-$id.lock" lock_meta='' lease_held=0
  local backend target wt ce_gen sg rc=0 lock_pane='' status="$state/$id.status" status_line=''
  FM_JANITOR_ACTION_CLASS=janitor-keep
  FM_JANITOR_ACTION_DETAIL=

  fm_lease_forbid_branch "idle-session-janitor pane closure"
  if ! STATE=$state fm_lease_guard_try_lock "$id"; then
    FM_JANITOR_ACTION_CLASS=janitor-lock-skipped
    FM_JANITOR_ACTION_DETAIL="lease command lock busy"
    return 0
  fi
  STATE=$state fm_lease_guard "$id" "idle-session-janitor pane closure" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    FM_JANITOR_ACTION_CLASS=janitor-lease-skipped
    FM_JANITOR_ACTION_DETAIL="another supervision actor holds task lease"
    return 0
  fi
  lease_held=1

  _janitor_close_unlock() {
    fm_janitor_status_lock_release
    [ -z "$lock_pane" ] || fm_lock_release "$lock_pane" || true
    [ -z "$lock_meta" ] || fm_lock_release "$lock_meta" || true
    fm_lock_release "$lock_ctrl" || true
    [ "$lease_held" = 0 ] || FM_LEASE_GUARD_LOCK=$FM_LEASE_GUARD_LOCK STATE=$state fm_lease_guard_release || true
  }

  if ! fm_lock_try_acquire "$lock_ctrl"; then
    [ "$lease_held" = 0 ] || STATE=$state fm_lease_guard_release || true
    FM_JANITOR_ACTION_CLASS=janitor-lock-skipped
    FM_JANITOR_ACTION_DETAIL="control lock busy"
    return 0
  fi
  if ! lock_meta=$(fm_meta_lock_path "$meta") || ! fm_lock_try_acquire "$lock_meta"; then
    lock_meta=
    _janitor_close_unlock
    FM_JANITOR_ACTION_CLASS=janitor-lock-skipped
    FM_JANITOR_ACTION_DETAIL="metadata lock busy"
    return 0
  fi

  rc=0
  fm_janitor_status_lock_acquire "$status" || rc=$?
  if [ "$rc" -ne 0 ]; then
    _janitor_close_unlock
    FM_JANITOR_ACTION_CLASS=janitor-keep
    FM_JANITOR_ACTION_DETAIL="status log could not be locked"
    [ "$rc" -ne 76 ] || {
      FM_JANITOR_ACTION_CLASS=janitor-lock-skipped
      FM_JANITOR_ACTION_DETAIL="status log lock busy"
    }
    return 0
  fi
  status_line=$(last_status_line "$status")

  fm_janitor_classify "$home" "$state" "$data" "$id" close-pane 9<&-
  if [ "$JANITOR_CLASS" = janitor-already-exited ]; then
    ce_gen=$(fm_janitor_kv_get "$state/$id.control-exit" gen) || ce_gen=
    sg=$(fm_meta_get "$meta" spawn_gen)
    target=$(fm_backend_target_of_meta "$meta")
    [ -z "$ce_gen" ] || fm_janitor_write_exit_record "$state" "$id" "$ce_gen" "$sg" "$target" pane-closed || true
    _janitor_close_unlock
    FM_JANITOR_ACTION_CLASS=janitor-already-exited
    FM_JANITOR_ACTION_DETAIL=$JANITOR_REASON
    return 0
  fi
  if [ "$JANITOR_CLASS" != janitor-close-pane ]; then
    _janitor_close_unlock
    FM_JANITOR_ACTION_CLASS=janitor-keep
    FM_JANITOR_ACTION_DETAIL=$JANITOR_REASON
    return 0
  fi

  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  wt=$(fm_meta_get "$meta" worktree)
  ce_gen=$(fm_janitor_kv_get "$state/$id.control-exit" gen) || ce_gen=
  sg=$(fm_meta_get "$meta" spawn_gen)

  fm_backend_source "$backend" || {
    _janitor_close_unlock
    FM_JANITOR_ACTION_CLASS=janitor-keep
    FM_JANITOR_ACTION_DETAIL="could not load backend $backend"
    return 0
  }
  if ! fm_backend_herdr_parse_target "$target" \
    || ! lock_pane=$(fm_backend_herdr_presentation_session_lock_path "$FM_BACKEND_HERDR_SESSION") \
    || ! fm_lock_try_acquire "$lock_pane"; then
    lock_pane=
    _janitor_close_unlock
    FM_JANITOR_ACTION_CLASS=janitor-lock-skipped
    FM_JANITOR_ACTION_DETAIL="herdr presentation lock busy or unavailable"
    return 0
  fi
  if ! fm_janitor_close_proof "$status" "$status_line" "$backend" "$target" "$meta" 9<&-; then
    _janitor_close_unlock
    FM_JANITOR_ACTION_CLASS=janitor-keep
    FM_JANITOR_ACTION_DETAIL="task status or endpoint failed the final shell-only check"
    return 0
  fi
  fm_backend_herdr_kill_serialized "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE" \
    fm_janitor_close_proof "$status" "$status_line" "$backend" "$target" "$meta" >/dev/null 2>&1 9<&- || true
  if fm_janitor_endpoint_gone_readonly "$backend" "$target" "$wt"; then
    fm_janitor_write_exit_record "$state" "$id" "$ce_gen" "$sg" "$target" pane-closed || true
    _janitor_close_unlock
    FM_JANITOR_ACTION_CLASS=janitor-pane-closed
    FM_JANITOR_ACTION_DETAIL="agent exited and single-pane shell endpoint $target closed"
    return 0
  fi
  _janitor_close_unlock
  FM_JANITOR_ACTION_CLASS=janitor-keep
  FM_JANITOR_ACTION_DETAIL="endpoint $target could not be verified absent after close"
  return 0
}

fm_janitor_release_one() {  # <home> <state> <data> <id> <status-line>
  local home=$1 state=$2 data=$3 id=$4 status_line=$5
  local meta="$state/$id.meta" ctl_bin ctl_stall pre_gen sg target out rc=0 reason now=0
  local close_pane=${FM_IDLE_JANITOR_CLOSE_PANE:-1}
  FM_JANITOR_ACTION_CLASS=
  FM_JANITOR_ACTION_DETAIL=
  FM_JANITOR_ACTION_USED_BUDGET=0

  ctl_bin=${FM_IDLE_JANITOR_CONTROL_BIN:-$FM_SESSION_JANITOR_LIB_DIR/fm-control.sh}
  ctl_stall=${FM_IDLE_JANITOR_CONTROL_TIMEOUT:-60}
  case "$ctl_stall" in ''|*[!0-9]*|0*) ctl_stall=60 ;; esac
  fm_epoch_seconds_to now

  fm_janitor_classify "$home" "$state" "$data" "$id"
  case "$JANITOR_CLASS" in
    janitor-close-pane)
      if [ "$close_pane" = 1 ]; then
        FM_JANITOR_ACTION_USED_BUDGET=1
        fm_janitor_close_pane_safe "$home" "$state" "$data" "$id"
        case "$FM_JANITOR_ACTION_CLASS" in
          janitor-lease-skipped|janitor-lock-skipped|janitor-already-exited)
            FM_JANITOR_ACTION_USED_BUDGET=0
            ;;
        esac
        return 0
      fi
      FM_JANITOR_ACTION_CLASS=janitor-already-exited
      FM_JANITOR_ACTION_DETAIL="agent exited; shell pane retained (FM_IDLE_JANITOR_CLOSE_PANE=0)"
      return 0
      ;;
    janitor-already-exited)
      FM_JANITOR_ACTION_CLASS=janitor-already-exited
      FM_JANITOR_ACTION_DETAIL=$JANITOR_REASON
      return 0
      ;;
    janitor-refused|janitor-keep)
      FM_JANITOR_ACTION_CLASS=$JANITOR_CLASS
      FM_JANITOR_ACTION_DETAIL=$JANITOR_REASON
      return 0
      ;;
    janitor-exit) ;;
  esac

  pre_gen=$(fm_busy_current_gen "$state" "$id" 2>/dev/null || true)
  [ -n "$pre_gen" ] || pre_gen=$(fm_meta_get "$meta" busy_gen)
  sg=$(fm_meta_get "$meta" spawn_gen)
  target=$(fm_backend_target_of_meta "$meta")
  FM_JANITOR_ACTION_USED_BUDGET=1

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_IDLE_JANITOR_ADMISSION=1 \
    fm_run_progress "$ctl_stall" "$ctl_bin" "$id" exit </dev/null 2>&1) || rc=$?

  if [ "$rc" -eq "$FM_LEASE_REFUSE_EXIT" ]; then
    FM_JANITOR_ACTION_USED_BUDGET=0
    FM_JANITOR_ACTION_CLASS=janitor-lease-skipped
    FM_JANITOR_ACTION_DETAIL="another supervision actor holds the task lease"
    return 0
  fi
  if [ "$rc" -eq 75 ] || [ "$rc" -eq 76 ]; then
    FM_JANITOR_ACTION_USED_BUDGET=0
    FM_JANITOR_ACTION_CLASS=janitor-lock-skipped
    FM_JANITOR_ACTION_DETAIL="control, metadata, or busy-state lock busy"
    return 0
  fi
  case "$out" in
    *"another lifecycle action is already running"*|*"metadata could not be locked"*)
      FM_JANITOR_ACTION_USED_BUDGET=0
      FM_JANITOR_ACTION_CLASS=janitor-lock-skipped
      FM_JANITOR_ACTION_DETAIL="control, metadata, or busy-state lock busy"
      return 0
      ;;
  esac

  if [ "$rc" -ne 0 ]; then
    reason=${out##*$'\n'}
    [ -n "$reason" ] || reason="fm-control exit returned $rc"
    fm_janitor_record_refusal "$state" "$id" "$status_line" "$reason" "$now"
    FM_JANITOR_ACTION_CLASS=janitor-refused
    FM_JANITOR_ACTION_DETAIL=$reason
    return 0
  fi

  case "${out##*$'\n'}" in
    stopped|stopped\ *) ;;
    *)
      reason="Stage 1 control exit returned unexpected outcome: ${out##*$'\n'}"
      fm_janitor_record_refusal "$state" "$id" "$status_line" "$reason" "$now"
      FM_JANITOR_ACTION_CLASS=janitor-refused
      FM_JANITOR_ACTION_DETAIL=$reason
      return 0
      ;;
  esac

  if ! fm_janitor_verify_control_receipt "$state" "$id" "$pre_gen"; then
    fm_janitor_record_refusal "$state" "$id" "$status_line" "$JANITOR_REASON" "$now"
    FM_JANITOR_ACTION_CLASS=janitor-refused
    FM_JANITOR_ACTION_DETAIL=$JANITOR_REASON
    return 0
  fi
  if [ "$(fm_busy_record_read "$state" "$id")" != missing ] \
    || [ -e "$state/$id.busy-gen" ] || [ -L "$state/$id.busy-gen" ] \
    || [ -n "$(fm_meta_get "$meta" busy_gen)" ]; then
    reason="Stage 1 exit left unretired busy generation or busy-state"
    fm_janitor_record_refusal "$state" "$id" "$status_line" "$reason" "$now"
    FM_JANITOR_ACTION_CLASS=janitor-refused
    FM_JANITOR_ACTION_DETAIL=$reason
    return 0
  fi
  if ! fm_janitor_verify_janitor_receipt "$state" "$id" "$pre_gen" "$sg" "$target"; then
    fm_janitor_record_refusal "$state" "$id" "$status_line" "$JANITOR_REASON" "$now"
    FM_JANITOR_ACTION_CLASS=janitor-refused
    FM_JANITOR_ACTION_DETAIL=$JANITOR_REASON
    return 0
  fi

  rm -f -- "$state/.idle-reap/$id.janitor-refused" 2>/dev/null || true
  if [ "$close_pane" = 1 ]; then
    fm_janitor_close_pane_safe "$home" "$state" "$data" "$id"
    if [ "$FM_JANITOR_ACTION_CLASS" != janitor-pane-closed ]; then
      FM_JANITOR_ACTION_CLASS=janitor-exited
      FM_JANITOR_ACTION_DETAIL="agent stopped; ${FM_JANITOR_ACTION_DETAIL:-shell pane kept}"
    fi
    return 0
  fi
  FM_JANITOR_ACTION_CLASS=janitor-exited
  FM_JANITOR_ACTION_DETAIL="agent stopped; shell pane retained (FM_IDLE_JANITOR_CLOSE_PANE=0)"
  return 0
}

fm_janitor_prune_refusals() {  # <state>
  local state=$1 dir="$1/.idle-reap" memo id
  [ -d "$dir" ] || return 0
  for memo in "$dir"/*.janitor-refused; do
    [ -e "$memo" ] || continue
    id=${memo##*/}
    id=${id%.janitor-refused}
    [ -e "$state/$id.meta" ] || rm -f -- "$memo"
  done
}

fm_janitor_sweep() {  # <home> <state> <data> <task-id...>
  local home=$1 state=$2 data=$3 budget used=0 id line
  shift 3
  JANITOR_RESULTS=()
  [ "${FM_IDLE_JANITOR:-1}" = 1 ] || return 0
  fm_janitor_prune_refusals "$state"
  budget=$(fm_janitor_budget)
  for id in "$@"; do
    [ -n "$id" ] || continue
    [ "$used" -lt "$budget" ] || break
    line=$(last_status_line "$state/$id.status")
    fm_janitor_release_one "$home" "$state" "$data" "$id" "$line"
    if [ "$FM_JANITOR_ACTION_USED_BUDGET" = 1 ]; then
      used=$((used + 1))
    fi
    case "$FM_JANITOR_ACTION_CLASS" in
      janitor-exited|janitor-pane-closed|janitor-refused|janitor-lock-skipped|janitor-lease-skipped)
        JANITOR_RESULTS+=("$FM_JANITOR_ACTION_CLASS"$'\t'"$id"$'\t'"$FM_JANITOR_ACTION_DETAIL")
        ;;
    esac
  done
}
