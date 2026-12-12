#!/usr/bin/env bash
# Claude-only fast session-lock ownership and ancestry helpers.
#
# Sources untouched bin/fm-session-lock-lib.sh as the single owner of harness
# matching policy, sidecar parsing, and DSH/Cursor identity predicates, and
# delegates OS ancestry/liveness reads to read-only bin/fm-proc-chain.py when
# _fm_claude_fast_use_py admits it, falling back pre-mutation to untouched
# bin/fm-session-lock-lib.sh on any pre-handshake error.
# This file is sourced only by Claude hook entry points and has no side effects
# on source beyond capturing the source-time fm_session_lock_proc definition.

_FM_CLAUDE_FAST_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-session-lock-lib.sh
. "$_FM_CLAUDE_FAST_LIB_DIR/fm-session-lock-lib.sh"
_FM_CLAUDE_FAST_PROC_CHAIN="$_FM_CLAUDE_FAST_LIB_DIR/fm-proc-chain.py"
_FM_CLAUDE_FAST_ORIG_LOCK_PROC_DEF=$(declare -f fm_session_lock_proc 2>/dev/null || true)
_FM_PY_BIN=

_fm_claude_fast_use_py() {
  local ps_bin cand
  [ -z "${CURSOR_AGENT:-}" ] && [ -z "${CURSOR_INVOKED_AS:-}" ] || return 1
  [ -f "$_FM_CLAUDE_FAST_PROC_CHAIN" ] && [ -r "$_FM_CLAUDE_FAST_PROC_CHAIN" ] || return 1
  ps_bin=$(command -v ps 2>/dev/null || true)
  [ "$ps_bin" = /bin/ps ] || [ "$ps_bin" = /usr/bin/ps ] || return 1
  [ "$(type -t kill 2>/dev/null || true)" = builtin ] || return 1
  [ "$(declare -f fm_session_lock_proc 2>/dev/null || true)" = "$_FM_CLAUDE_FAST_ORIG_LOCK_PROC_DEF" ] || return 1
  _FM_PY_BIN=
  cand=$(command -v python3 2>/dev/null || true)
  if [ -n "$cand" ] && [ -f "$cand" ] && [ -x "$cand" ]; then
    case "$cand" in
      */.pyenv/shims/*) ;;
      *) _FM_PY_BIN=$cand ;;
    esac
  fi
  if [ -z "$_FM_PY_BIN" ]; then
    if [ -f /opt/homebrew/bin/python3 ] && [ -x /opt/homebrew/bin/python3 ]; then
      _FM_PY_BIN=/opt/homebrew/bin/python3
    elif [ -f /usr/bin/python3 ] && [ -x /usr/bin/python3 ]; then
      _FM_PY_BIN=/usr/bin/python3
    elif [ -n "$cand" ] && [ -f "$cand" ] && [ -x "$cand" ]; then
      _FM_PY_BIN=$cand
    else
      return 1
    fi
  fi
  return 0
}

_fm_claude_fast_decode() {  # <out-var> <encoded>
  local _val=$2
  _val=${_val//%0D/$'\r'}
  _val=${_val//%0A/$'\n'}
  _val=${_val//%09/$'\t'}
  _val=${_val//%25/%}
  printf -v "$1" '%s' "$_val"
}

_fm_claude_fast_parse_row() {  # <line> <pid-v> <ppid-v> <comm-ok-v> <comm-enc-v> <args-ok-v> <args-enc-v>
  local _line=$1 _rest _pid _ppid _comm_ok _comm_enc _args_ok _args_enc
  case "$_line" in
    *$'\t'*$'\t'*$'\t'*$'\t'*$'\t'*) ;;
    *) return 1 ;;
  esac
  _pid=${_line%%$'\t'*}
  _rest=${_line#*$'\t'}
  _ppid=${_rest%%$'\t'*}
  _rest=${_rest#*$'\t'}
  _comm_ok=${_rest%%$'\t'*}
  _rest=${_rest#*$'\t'}
  _comm_enc=${_rest%%$'\t'*}
  _rest=${_rest#*$'\t'}
  _args_ok=${_rest%%$'\t'*}
  _args_enc=${_rest#*$'\t'}
  case "$_args_enc" in *$'\t'*) return 1 ;; esac
  case "$_pid" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_pid" -ge 1 ] 2>/dev/null || return 1
  case "$_ppid" in ''|*[!0-9]*) return 1 ;; esac
  case "$_comm_ok" in 0|1) ;; *) return 1 ;; esac
  case "$_args_ok" in 0|1) ;; *) return 1 ;; esac
  [ -z "${2:-}" ] || printf -v "$2" '%s' "$_pid"
  [ -z "${3:-}" ] || printf -v "$3" '%s' "$_ppid"
  [ -z "${4:-}" ] || printf -v "$4" '%s' "$_comm_ok"
  [ -z "${5:-}" ] || printf -v "$5" '%s' "$_comm_enc"
  [ -z "${6:-}" ] || printf -v "$6" '%s' "$_args_ok"
  [ -z "${7:-}" ] || printf -v "$7" '%s' "$_args_enc"
}

fm_claude_fast_ancestry_pids() {
  local raw rc=0 match_rc=0
  if ! _fm_claude_fast_use_py; then
    fm_harness_ancestry_pids
    return
  fi
  raw=$("$_FM_PY_BIN" -E -s "$_FM_CLAUDE_FAST_PROC_CHAIN" chain "$$" 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || [ "${raw%%$'\n'*}" != FM_PROC_CHAIN_V1 ]; then
    fm_harness_ancestry_pids
    return
  fi
  # Direct if/|| would suppress Bash 5 inherit_errexit inside $(...).
  _fm_claude_fast_match_raw "$raw" anc
  match_rc=$?
  [ "$match_rc" -eq 0 ] || return 1
  printf '%s\n' "$_FM_FAST_PIDS"
}

fm_claude_fast_pid_alive() {  # <pid>
  local pid=$1 raw rc=0 body='' line r_pid comm_ok comm_enc args_ok args_enc comm args
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$pid" -ge 1 ] 2>/dev/null || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  if ! _fm_claude_fast_use_py; then
    fm_harness_pid_alive "$pid"
    return
  fi
  raw=$("$_FM_PY_BIN" -E -s "$_FM_CLAUDE_FAST_PROC_CHAIN" one "$pid" 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || [ "${raw%%$'\n'*}" != FM_PROC_CHAIN_V1 ]; then
    fm_harness_pid_alive "$pid"
    return
  fi
  [ "$raw" = FM_PROC_CHAIN_V1 ] && return 1
  body=${raw#*$'\n'}
  line=${body%%$'\n'*}
  [ -n "$line" ] || return 1
  _fm_claude_fast_parse_row "$line" r_pid '' comm_ok comm_enc args_ok args_enc || return 1
  [ "$r_pid" = "$pid" ] || return 1
  [ "$comm_ok" -eq 1 ] || return 1
  _fm_claude_fast_decode comm "$comm_enc"
  if [ "$args_ok" -eq 1 ]; then
    _fm_claude_fast_decode args "$args_enc"
  else
    args=$(false)
  fi
  fm_harness_process_matches "$comm" "$args"
}

_fm_claude_fast_match_raw() {  # <raw> [owned|anc]; sets _FM_FAST_PIDS, _FM_FAST_NEAREST*
  local raw=$1 _mode=${2:-owned} body='' line pid ppid comm_ok comm_enc args_ok args_enc comm args extending=0 printed=0 _chk
  _FM_FAST_PIDS=''
  _FM_FAST_NEAREST=''
  _FM_FAST_NEAREST_PPID=''
  _FM_FAST_NEAREST_ARGS=''
  _FM_FAST_NEAREST_ARGS_OK=0
  [ "${raw%%$'\n'*}" = FM_PROC_CHAIN_V1 ] || return 1
  [ "$raw" = FM_PROC_CHAIN_V1 ] || body=${raw#*$'\n'}
  while [ -n "$body" ]; do
    case "$body" in
      *$'\n'*) line=${body%%$'\n'*}; body=${body#*$'\n'} ;;
      *) line=$body; body='' ;;
    esac
    [ -n "$line" ] || continue
    _fm_claude_fast_parse_row "$line" pid ppid comm_ok comm_enc args_ok args_enc || return 1
    [ "$comm_ok" -eq 1 ] || break
    _fm_claude_fast_decode comm "$comm_enc"
    if [ "$args_ok" -eq 1 ]; then
      _fm_claude_fast_decode args "$args_enc"
    else
      # Match fm_harness_ancestry_pids inside $(...) vs pids=$(...) || return 1 across Bash 3.2 and 5.x.
      if [ "$_mode" = anc ]; then args=$(false); else _chk=$(args=$(false); printf ok) || return 1; args=''; fi
    fi
    if fm_harness_process_matches "$comm" "$args"; then
      if [ -z "$_FM_FAST_NEAREST" ]; then
        _FM_FAST_NEAREST=$pid
        _FM_FAST_NEAREST_PPID=$ppid
        _FM_FAST_NEAREST_ARGS=$args
        _FM_FAST_NEAREST_ARGS_OK=$args_ok
      fi
      _FM_FAST_PIDS="${_FM_FAST_PIDS:+$_FM_FAST_PIDS$'\n'}$pid"
      printed=1
      [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || break
      extending=1
    elif [ "$extending" -eq 1 ]; then
      break
    fi
  done
  [ "$printed" -eq 1 ]
}

_fm_claude_fast_row_for_pid() {  # <raw> <target-pid> <comm-v> <args-v> <args-ok-v>
  local _r_raw=$1 _r_target=$2 _r_body='' _r_line _r_pid _r_comm_ok _r_comm_enc _r_args_ok _r_args_enc _r_comm='' _r_args=''
  [ "$_r_raw" = FM_PROC_CHAIN_V1 ] || _r_body=${_r_raw#*$'\n'}
  while [ -n "$_r_body" ]; do
    case "$_r_body" in
      *$'\n'*) _r_line=${_r_body%%$'\n'*}; _r_body=${_r_body#*$'\n'} ;;
      *) _r_line=$_r_body; _r_body='' ;;
    esac
    [ -n "$_r_line" ] || continue
    _fm_claude_fast_parse_row "$_r_line" _r_pid '' _r_comm_ok _r_comm_enc _r_args_ok _r_args_enc || return 1
    [ "$_r_pid" = "$_r_target" ] || continue
    [ "$_r_comm_ok" -eq 1 ] || return 1
    _fm_claude_fast_decode _r_comm "$_r_comm_enc"
    if [ "$_r_args_ok" -eq 1 ]; then
      _fm_claude_fast_decode _r_args "$_r_args_enc"
    fi
    printf -v "$3" '%s' "$_r_comm"
    printf -v "$4" '%s' "$_r_args"
    printf -v "$5" '%s' "$_r_args_ok"
    return 0
  done
  return 1
}

_fm_claude_fast_same_session() {  # <state> <raw> <pids> <nearest> <nearest_args> <nearest_args_ok>
  local state=$1 raw=$2 pids=$3 nearest=$4 nearest_args=$5 nearest_args_ok=$6
  local id claude_pid pid comm='' args='' args_ok=0 trusted='' recorded='' _chk
  if [ "${DSH_PROFILE:-}" = web ] && [ -n "$nearest" ] && [ "$nearest_args_ok" -eq 1 ] \
    && fm_dsh_args_are_dsh "$nearest_args"; then
    id=${DSH_SESSION_ID:-}
    case "$id" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
    [ "${DSH_SHELL:-}" = 1 ] || [ "${FM_DSH_HARNESS:-}" = dsh ] || return 1
    trusted="dsh-web:$id"
  else
    id=${CLAUDE_CODE_SESSION_ID:-}
    claude_pid=${CLAUDE_PID:-}
    [ -n "$id" ] || return 1
    case "$id" in *$'\n'*|*$'\r'*) return 1 ;; esac
    case "$claude_pid" in ''|*[!0-9]*) return 1 ;; esac
    while [ -n "$pids" ]; do
      case "$pids" in
        *$'\n'*) pid=${pids%%$'\n'*}; pids=${pids#*$'\n'} ;;
        *) pid=$pids; pids='' ;;
      esac
      [ "$pid" = "$claude_pid" ] || continue
      _fm_claude_fast_row_for_pid "$raw" "$pid" comm args args_ok || return 1
      if [ "$args_ok" -ne 1 ]; then
        _chk=$(args=$(false); printf ok) || return 1
        args=''
      fi
      fm_harness_process_matches "$comm" "$args" || return 1
      [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || return 1
      trusted=$id
      break
    done
    [ -n "$trusted" ] || return 1
  fi
  recorded=$(fm_session_lock_recorded_session_id "$state") || return 1
  [ "$recorded" = "$trusted" ]
}

fm_claude_fast_owned_by_self() {  # <state>
  local state=$1 lock_pid raw1='' pids1='' nearest1='' nearest1_ppid='' nearest1_args='' nearest1_args_ok=0
  local raw2='' rc=0 rc2=0 native_needed=1 recorded='' rec_dsh=0 w1_dsh=0 w2_dsh=0 pid
  local raw_p='' rc_p=0 p_body='' p_line='' p_pid='' p_comm_ok=0 p_args_ok=0 p_args_enc='' p_args=''
  lock_pid=$(cat "$state/.lock" 2>/dev/null || true)
  case "$lock_pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if ! _fm_claude_fast_use_py; then
    fm_session_lock_owned_by_self "$state"
    return
  fi
  raw1=$("$_FM_PY_BIN" -E -s "$_FM_CLAUDE_FAST_PROC_CHAIN" chain "$$" 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || [ "${raw1%%$'\n'*}" != FM_PROC_CHAIN_V1 ]; then
    fm_session_lock_owned_by_self "$state"
    return
  fi
  _fm_claude_fast_match_raw "$raw1" || return 1
  pids1=$_FM_FAST_PIDS
  nearest1=$_FM_FAST_NEAREST
  nearest1_ppid=$_FM_FAST_NEAREST_PPID
  nearest1_args=$_FM_FAST_NEAREST_ARGS
  nearest1_args_ok=$_FM_FAST_NEAREST_ARGS_OK

  # Native Web requires an independent second OS ancestry walk, never Walk 1's rows.
  recorded=$(fm_session_lock_recorded_session_id "$state") || recorded=''
  case "$recorded" in dsh-web:*) rec_dsh=1 ;; esac
  if [ "${DSH_PROFILE:-}" = web ] || [ "$rec_dsh" -eq 1 ]; then
    [ "$nearest1_args_ok" -eq 1 ] && fm_dsh_args_are_dsh "$nearest1_args" && w1_dsh=1
    raw2=$("$_FM_PY_BIN" -E -s "$_FM_CLAUDE_FAST_PROC_CHAIN" chain "$$" 2>/dev/null) || rc2=$?
    if [ "$rc2" -ne 0 ] || [ "${raw2%%$'\n'*}" != FM_PROC_CHAIN_V1 ]; then
      fm_session_lock_is_native_web && w2_dsh=1
    else
      _fm_claude_fast_match_raw "$raw2" || return 1
      [ "$_FM_FAST_NEAREST" = "$nearest1" ] || return 1
      [ "$_FM_FAST_NEAREST_ARGS_OK" -eq 1 ] && fm_dsh_args_are_dsh "$_FM_FAST_NEAREST_ARGS" && w2_dsh=1
    fi
    [ "$w1_dsh" -eq "$w2_dsh" ] || return 1
    if [ "$w2_dsh" -eq 1 ] || [ "$rec_dsh" -eq 1 ]; then
      native_needed=0
    fi
  fi

  if [ "$native_needed" -eq 0 ]; then
    _fm_claude_fast_same_session "$state" "$raw1" "$pids1" "$nearest1" "$nearest1_args" "$nearest1_args_ok" || return 1
    [ "$lock_pid" = "$nearest1" ] || return 1
    fm_claude_fast_pid_alive "$lock_pid"
    return
  fi

  local _rem_pids=$pids1
  while [ -n "$_rem_pids" ]; do
    case "$_rem_pids" in
      *$'\n'*) pid=${_rem_pids%%$'\n'*}; _rem_pids=${_rem_pids#*$'\n'} ;;
      *) pid=$_rem_pids; _rem_pids='' ;;
    esac
    [ "$pid" = "$lock_pid" ] && return 0
  done

  if [ "$nearest1_args_ok" -eq 1 ] && fm_dsh_args_are_dsh "$nearest1_args" fm_dsh_cli_script_path; then
    case "$nearest1_ppid" in
      ''|*[!0-9]*) ;;
      *)
        if [ "$nearest1_ppid" -ge 1 ] 2>/dev/null; then
          raw_p=$("$_FM_PY_BIN" -E -s "$_FM_CLAUDE_FAST_PROC_CHAIN" one "$nearest1_ppid" 2>/dev/null) || rc_p=$?
          if [ "$rc_p" -ne 0 ] || [ "${raw_p%%$'\n'*}" != FM_PROC_CHAIN_V1 ]; then
            if p_args=$(fm_session_lock_proc args "$nearest1_ppid") \
              && fm_dsh_args_are_dsh "$p_args" fm_dsh_tui_script_path \
              && ! fm_dsh_args_are_dsh "$p_args" fm_dsh_cli_script_path \
              && [ "$nearest1_ppid" = "$lock_pid" ]; then
              return 0
            fi
          elif [ "$raw_p" != FM_PROC_CHAIN_V1 ]; then
            p_body=${raw_p#*$'\n'}
            p_line=${p_body%%$'\n'*}
            if [ -n "$p_line" ] \
              && _fm_claude_fast_parse_row "$p_line" p_pid '' p_comm_ok '' p_args_ok p_args_enc \
              && [ "$p_pid" = "$nearest1_ppid" ] \
              && [ "$p_comm_ok" -eq 1 ] && [ "$p_args_ok" -eq 1 ]; then
              _fm_claude_fast_decode p_args "$p_args_enc"
              if fm_dsh_args_are_dsh "$p_args" fm_dsh_tui_script_path \
                && ! fm_dsh_args_are_dsh "$p_args" fm_dsh_cli_script_path \
                && [ "$nearest1_ppid" = "$lock_pid" ]; then
                return 0
              fi
            fi
          fi
        fi
        ;;
    esac
  fi

  _fm_claude_fast_same_session "$state" "$raw1" "$pids1" "$nearest1" "$nearest1_args" "$nearest1_args_ok" || return 1
  fm_claude_fast_pid_alive "$lock_pid"
}
