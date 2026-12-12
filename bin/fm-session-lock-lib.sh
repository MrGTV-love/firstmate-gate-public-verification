#!/usr/bin/env bash
# Shared session-lock harness identity.
#
# ONE owner of the "which verified-harness process holds this home's session
# lock, and does the current process run inside that same session?" decision.
# bin/fm-lock.sh uses it to acquire and inspect state/.lock and its
# state/.lock-session sidecar; bin/fm-claude-stop-autoarm.sh uses it to prove a
# Stop hook fires inside the lock-owning primary session before it may arm or
# rewake. Legacy sessions own by verified harness ancestry or a trusted Claude
# session id beside a live lock. Native Web sessions share a server process,
# so they require BOTH that server ancestry and the exact tagged native session
# sidecar. A missing or different native identity never falls back to PID trust.
# This file is sourced by scripts and has no side effects on source.

# Cursor process identity is NOT expressible as a command-name pattern and is
# deliberately not added to the tables below: Cursor's installed names are
# cursor-agent and the far-too-generic legacy alias `agent`, and it runs as a
# bundled node script. bin/fm-cursor-lib.sh is the fleet's single owner of that
# decision, so this file delegates to it rather than widening the name match.
_FM_SESSION_LOCK_LIB_DIR=${BASH_SOURCE[0]%/*}
[ "$_FM_SESSION_LOCK_LIB_DIR" != "${BASH_SOURCE[0]}" ] || _FM_SESSION_LOCK_LIB_DIR=.
_FM_SESSION_LOCK_PROC_INFO=$(cd "$_FM_SESSION_LOCK_LIB_DIR" && pwd)/fm-proc-info.py

# One process fact for <pid>: comm, args or ppid. A confined worker's sandbox
# refuses to run setuid ps (exit 126), so the fact then comes from
# bin/fm-proc-info.py instead.
fm_session_lock_proc() {  # <comm|args|ppid> <pid>
  local status
  ps -o "$1=" -p "$2" 2>/dev/null
  status=$?
  [ "$status" -eq 126 ] || return "$status"
  python3 "$_FM_SESSION_LOCK_PROC_INFO" "$1" "$2" 2>/dev/null
}
# shellcheck source=bin/fm-cursor-lib.sh
. "${_FM_SESSION_LOCK_LIB_DIR:-/}/fm-cursor-lib.sh"
# shellcheck source=bin/fm-dsh-lib.sh
. "${_FM_SESSION_LOCK_LIB_DIR:-/}/fm-dsh-lib.sh"
# shellcheck source=bin/fm-omp-process-lib.sh
. "${_FM_SESSION_LOCK_LIB_DIR:-/}/fm-omp-process-lib.sh"
unset _FM_SESSION_LOCK_LIB_DIR

# Known harness command names; extend when a new adapter is verified. omp and
# agy are anchored exactly like pi: their process names are the bare words `omp`
# (verified, omp 18.1.11) and `agy` or `antigravity`, and a substring match would
# claim ompd, comp, or unrelated antigravity commands. omp's own daemon workers
# share that name and are excluded by fm_omp_daemon_worker below.
FM_HARNESS_RE='claude|codex|opencode|grok|kimi|^pi$|^pi-signed$|^omp$|^dsh$|^dsh-tui$|^agy$|^antigravity$'

# True when full argument string $1 is one of omp's daemon worker processes
# (`omp __omp_worker_daemon_broker`, `omp __omp_worker_mnemopi_embed`, ...):
# its first argument after the executable is an `__omp_worker_*` subcommand.
# Only that position counts, so a session whose prompt merely mentions the
# token is still a session.
#
# They run the same `omp` executable as a session, so the name match above would
# claim them, but none of them is a session. The daemon broker in particular
# hosts the bash tool's `name`d services and is shared by every omp process in
# the same project directory - every firstmate primary, since they all start in
# this checkout. Its parent is whichever omp launched it (or pid 1 once that
# process exits), so neither the broker nor anything above it identifies the
# session that asked for the command. Verified on omp 18.8.0 through 18.8.4: a
# `name`d bash call running bin/fm-session-start.sh recorded the broker in
# state/.lock, where it outlived every session and pinned the lock.
fm_omp_daemon_worker() {  # <args>
  local rest
  case "$1" in *" "*) ;; *) return 1 ;; esac
  rest=${1#* }
  case "${rest%% *}" in
    __omp_worker_*) return 0 ;;
  esac
  return 1
}

# The same harnesses as exact executable names. Keep in sync with
# FM_HARNESS_RE. Used only for the stricter path evidence below, where the
# loose regex would also match ordinary firstmate paths such as
# bin/fm-claude-stop-autoarm.sh.
FM_HARNESS_NAMES=(claude codex opencode grok kimi pi-signed pi omp dsh dsh-tui agy)

# Print the exact harness name carried by executable path $1 - its own basename
# or any directory component - or return 1.
#
# This exists because Claude Code's native installer names the per-session
# executable by its version (~/.local/share/claude/versions/2.1.220), so the
# basename identifies nothing while the install path still says claude. Matching
# whole path components only is what keeps that widening safe: an ordinary path
# such as bin/fm-claude-stop-autoarm.sh or ~/.claude/hooks/notify.sh has no
# "claude" component and is correctly not a harness process.
fm_harness_path_name() {  # <path>
  local path=$1 name
  [ -n "$path" ] || return 1
  for name in "${FM_HARNESS_NAMES[@]}"; do
    case "/$path/" in
      */"$name"/*) printf '%s' "$name"; return 0 ;;
    esac
  done
  return 1
}

# True when the process described by command name $1 and full argument string $2
# is a verified harness. Sets FM_HARNESS_IS_CLAUDE for the ancestry walk.
#
# An omp daemon worker never matches (fm_omp_daemon_worker), whatever its name.
#
# Evidence, in order:
#   1. the lowercased basename of the reported command name, against FM_HARNESS_RE.
#   2. an exact harness component in that command path or in argv[0]. Both are
#      needed because the two platforms report different things: macOS reports
#      argv[0] in `ps -o comm=`, while procps on Linux reports the kernel exec
#      name and ignores argv[0] entirely, so a version-named Claude Code binary
#      is identified by its install path on macOS and by argv[0] on Linux.
#   3. a bare interpreter (node, python) running a harness script path.
#   4. Cursor's own structural identity, owned by bin/fm-cursor-lib.sh.
#   5. omp's structural identity, owned by bin/fm-omp-process-lib.sh, which
#      also covers the bun-package install whose process name is `bun`.
FM_HARNESS_IS_CLAUDE=0
fm_harness_process_matches() {  # <comm> <args>
  local comm=$1 args=$2 base argv0 name
  FM_HARNESS_IS_CLAUDE=0
  fm_omp_daemon_worker "$args" && return 1
  base=$(basename -- "$comm" | tr '[:upper:]' '[:lower:]')
  fm_dsh_args_are_dsh "$args" && return 0
  if printf '%s' "$base" | grep -qE "$FM_HARNESS_RE"; then
    case "$base" in *claude*) FM_HARNESS_IS_CLAUDE=1 ;; esac
    return 0
  fi
  argv0=${args%% *}
  if name=$(fm_harness_path_name "$comm") || name=$(fm_harness_path_name "$argv0"); then
    case "$name" in claude) FM_HARNESS_IS_CLAUDE=1 ;; esac
    return 0
  fi
  # Bare interpreter (e.g. node): match the harness name in its script path.
  case "$comm" in
    *node*|*python*)
      if printf '%s' "$args" | grep -qE "$FM_HARNESS_RE"; then
        case "$args" in *claude*) FM_HARNESS_IS_CLAUDE=1 ;; esac
        return 0
      fi
      ;;
  esac
  # Cursor: its own owner decides, from Cursor's name or versioned install tree
  # in the command path or argv[0]. Without this a Cursor primary can never
  # locate its own harness in the ancestry, so every session start refuses the
  # fleet lock as read-only and the park can never arm.
  fm_cursor_process_matches "$comm" "$args" "$argv0" && return 0
  fm_omp_process_matches "$comm" "$args" && return 0
  return 1
}

# Walk the current process ancestry (up to 16 hops) and print this session's
# contiguous verified-harness ancestry, innermost pid first.
#
# The walk climbs freely until the first harness match, because the caller is
# normally an ordinary shell several levels below its session. After that first
# match it stops at the first non-harness ancestor, so it can never cross a gap
# into an unrelated harness further up the real process tree - for example the
# live session that launched a test as its own subprocess.
#
# For every harness except Claude the innermost match is the session, which is
# where e.g. Pi's shared signed-wrapper ancestry actually holds the lock: a
# "pi-signed" launcher can be the direct parent of the inner "pi" engine pid that
# owns the lock, and the wrapper pid above it is not that owner. Claude Code
# instead runs hooks several levels below the session inside its own nested
# worker chain (hook shell -> claude bg-spare -> claude bg-pty-host -> claude ->
# claude), with no non-harness process between them. Which pid in that run is the
# session cannot be read off the ancestry at all, so the whole contiguous run is
# reported and the callers below decide what they need from it.
fm_harness_ancestry_pids() {
  local pid=$$ comm args extending=0 printed=0
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    comm=$(fm_session_lock_proc comm "$pid") || break
    args=$(fm_session_lock_proc args "$pid")
    # An omp daemon worker ends the walk with no verdict: everything above it
    # belongs to whichever omp launched that shared worker, not to the session
    # that asked for this command (see fm_omp_daemon_worker).
    fm_omp_daemon_worker "$args" && break
    if fm_harness_process_matches "$comm" "$args"; then
      printf '%s\n' "$pid"
      printed=1
      [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || break
      extending=1
    elif [ "$extending" -eq 1 ]; then
      break
    fi
    pid=$(fm_session_lock_proc ppid "$pid" | tr -d ' ')
    # Examine the top of the chain before stopping. Inside a PID namespace the
    # harness itself is pid 1, so stopping as soon as the next pid is 1 hides the
    # very process this walk exists to find. A host's real pid 1 (init, systemd,
    # launchd) is not harness-shaped, so fm_harness_process_matches rejects it.
    case "$pid" in '' | *[!0-9]*) break ;; esac
    [ "$pid" -ge 1 ] || break
  done
  [ "$printed" -eq 1 ]
}

# True when this process's ancestry reaches an omp daemon worker before any
# harness, i.e. the command runs as an omp bash `name`d service rather than an
# ordinary tool call. Lets callers that cannot find a harness say why.
fm_harness_ancestry_under_omp_worker() {
  local pid=$$ comm args
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    comm=$(fm_session_lock_proc comm "$pid") || return 1
    args=$(fm_session_lock_proc args "$pid")
    fm_omp_daemon_worker "$args" && return 0
    fm_harness_process_matches "$comm" "$args" && return 1
    pid=$(fm_session_lock_proc ppid "$pid" | tr -d ' ')
    case "$pid" in '' | *[!0-9]*) return 1 ;; esac
    [ "$pid" -ge 1 ] || return 1
  done
  return 1
}

# Print the outermost pid of this session's contiguous harness run for callers
# that need that ancestry identity. This is not necessarily the pid written to
# the session lock: fm_session_lock_anchor_pid owns that choice and uses a
# trusted Claude session's model-loop pid instead. Every non-Claude harness
# reports a single pid, so this remains its innermost match unchanged.
fm_harness_ancestry_pid() {
  local pids
  pids=$(fm_harness_ancestry_pids) || return 1
  _fm_harness_outermost_pid "$pids"
}

# Print the last (outermost) pid of ancestry list $1, or return 1 when empty.
_fm_harness_outermost_pid() {  # <ancestry-pids>
  local pid outermost=''
  while IFS= read -r pid; do
    [ -n "$pid" ] && outermost=$pid
  done <<EOF
$1
EOF
  [ -n "$outermost" ] || return 1
  printf '%s\n' "$outermost"
}

# True if $1 is a live process that looks like a verified harness.
# shellcheck disable=SC2034 # Populated by fm_harness_pid_alive for callers checking the live process name.
FM_PROC_COMM=
# shellcheck disable=SC2034 # Populated by fm_harness_pid_alive for callers checking the live process args.
FM_PROC_ARGS=
fm_harness_pid_alive() {
  local pid=$1 comm args
  FM_PROC_COMM=
  FM_PROC_ARGS=
  kill -0 "$pid" 2>/dev/null || return 1
  comm=$(fm_session_lock_proc comm "$pid") || return 1
  args=$(fm_session_lock_proc args "$pid")
  # shellcheck disable=SC2034 # Read by delegate/process-name callers.
  FM_PROC_COMM=$comm
  # shellcheck disable=SC2034 # Read by callers inspecting live process args.
  FM_PROC_ARGS=$args
  fm_harness_process_matches "$comm" "$args"
}

fm_session_pid_valid() {  # <value>
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  return 0
}

fm_session_pid_alive() {  # <value>
  fm_session_pid_valid "$1" || return 1
  kill -0 "$1" 2>/dev/null
}

fm_session_pid_identity() {  # <value>
  fm_session_pid_valid "$1" || return 1
  if ! declare -F fm_pid_identity >/dev/null 2>&1; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-wake-lib.sh"
  fi
  fm_pid_identity "$1"
}

# --- trusted same-session identity -------------------------------------------
# Claude Code hands every hook and tool shell CLAUDE_CODE_SESSION_ID (the
# session's conversation id) and CLAUDE_PID (the pid of the process running the
# model loop). A background session runs that model loop in a transient helper
# bridged to its front-end by a shared daemon, and when that bridge is recycled
# the contiguous claude-named ancestry from a hook to the recorded lock owner
# breaks while the owner pid stays alive, so ancestry alone reads the session's
# own lock as another live session's. The id is the one identity that survives
# the recycling, so it is accepted as a second ownership signal - but only from
# an environment proven to belong to the current Claude run.
#
# Trust gate: CLAUDE_PID must be a Claude-shaped member of this process's
# contiguous harness ancestry. An id merely retained in a helper environment
# fails that membership and is ignored: a hand-started Pi or codex primary under
# a Claude pane still carries the pane's CLAUDE_CODE_SESSION_ID and CLAUDE_PID,
# and must never own a lock with them. Ids are read from the environment only,
# never from ps argv, where prompts and briefs are visible.
#
# A --fork-session successor mints a new id, so it stays a foreign live owner
# until the pre-fork process exits; that is the safe direction and a documented
# non-goal. Two genuinely different live sessions sharing one id is not a
# supported state (Claude refuses to resume a running session under its id).

# A native Web identity belongs only to the nearest verified DSH host, never
# to another harness that inherited its shell environment.
fm_session_lock_is_native_web() {  # [<ancestry-pids>]
  local pids=${1:-} args
  [ "${DSH_PROFILE:-}" = web ] || return 1
  [ -n "$pids" ] || pids=$(fm_harness_ancestry_pids) || return 1
  args=$(fm_session_lock_proc args "${pids%%$'\n'*}") || return 1
  fm_dsh_args_are_dsh "$args"
}

# Print the trusted Claude or tagged native DSH session id, or return 1. $1 is the
# ancestry list an earlier walk already produced, so a caller that walked once
# need not walk again.
fm_session_lock_trusted_session_id() {  # [<ancestry-pids>]
  local id=${CLAUDE_CODE_SESSION_ID:-} claude_pid=${CLAUDE_PID:-} pids=${1:-} pid comm args
  if fm_session_lock_is_native_web "$pids"; then
    id=${DSH_SESSION_ID:-}
    case "$id" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
    [ "${DSH_SHELL:-}" = 1 ] || [ "${FM_DSH_HARNESS:-}" = dsh ] || return 1
    printf 'dsh-web:%s\n' "$id"
    return 0
  fi
  [ -n "$id" ] || return 1
  case "$id" in *$'\n'*|*$'\r'*) return 1 ;; esac
  case "$claude_pid" in ''|*[!0-9]*) return 1 ;; esac
  if [ -z "$pids" ]; then
    pids=$(fm_harness_ancestry_pids) || return 1
  fi
  while IFS= read -r pid; do
    [ "$pid" = "$claude_pid" ] || continue
    comm=$(fm_session_lock_proc comm "$pid") || return 1
    args=$(fm_session_lock_proc args "$pid")
    fm_harness_process_matches "$comm" "$args" || return 1
    [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || return 1
    printf '%s\n' "$id"
    return 0
  done <<EOF
$pids
EOF
  return 1
}

# Print the session id recorded beside the lock in state dir $1, or return 1.
# bin/fm-lock.sh is the only writer of state/.lock-session; a missing,
# symlinked, unreadable, or empty sidecar, or one whose first line contains a
# newline or carriage return, is simply no recorded id.
fm_session_lock_recorded_session_id() {  # <state>
  local state=$1 recorded
  [ -f "$state/.lock-session" ] && [ ! -L "$state/.lock-session" ] || return 1
  recorded=$(head -n 1 "$state/.lock-session" 2>/dev/null) || return 1
  [ -n "$recorded" ] || return 1
  case "$recorded" in *$'\n'*|*$'\r'*) return 1 ;; esac
  printf '%s\n' "$recorded"
}

# True when the lock in state dir $1 was recorded by this same Claude session:
# the trusted id equals the id recorded beside the lock. No trusted id, no
# sidecar, or a different recorded id is false.
fm_session_lock_same_session() {  # <state> [<ancestry-pids>]
  local state=$1 trusted recorded
  trusted=$(fm_session_lock_trusted_session_id "${2:-}") || return 1
  recorded=$(fm_session_lock_recorded_session_id "$state") || return 1
  [ "$recorded" = "$trusted" ]
}

# A Web server hosts many sessions. Neither its PID nor an inherited identity
# may bypass the canonical sidecar; tagged locks stay strict for every caller.
fm_session_lock_requires_native_id() {  # <state>
  local recorded
  fm_session_lock_is_native_web && return 0
  recorded=$(fm_session_lock_recorded_session_id "$1") || return 1
  case "$recorded" in dsh-web:*) return 0 ;; esac
  return 1
}

# Print the pid bin/fm-lock.sh records on lock line 1 for this session. For a
# Claude session with a trusted id that is CLAUDE_PID, the model-loop process:
# never the shared transient daemon and never a front-end that outlives the
# session, so "recorded pid dead" keeps meaning "session gone" instead of
# wedging a home behind a live daemon whose session died. A replaced background
# helper leaves a dead pid that its own session's next hook reclaims, because
# the sidecar still names that session. Every other session records the
# outermost pid of its contiguous run, exactly as before.
fm_session_lock_anchor_pid() {
  local pids
  pids=$(fm_harness_ancestry_pids) || return 1
  if fm_session_lock_is_native_web "$pids"; then
    fm_session_lock_trusted_session_id "$pids" >/dev/null || return 1
    printf '%s\n' "${pids%%$'\n'*}"
    return 0
  fi
  if fm_session_lock_trusted_session_id "$pids" >/dev/null; then
    printf '%s\n' "$CLAUDE_PID"
    return 0
  fi
  _fm_harness_outermost_pid "$pids"
}

# Print the pids a legacy (untagged) lock may record for this session: the
# ancestry list $1, plus the immediate dsh-tui launcher parent of a nearest
# modern DSH CLI. Earlier recognition stopped at that launcher, so a TUI
# primary already running when recognition updated still records it. Only the
# exact structural parent qualifies: never a sibling, a further ancestor, or a
# parent the modern CLI predicate itself matches.
_fm_session_lock_owner_pids() {  # <ancestry-pids>
  local nearest=${1%%$'\n'*} args parent
  printf '%s\n' "$1"
  args=$(fm_session_lock_proc args "$nearest") || return 0
  fm_dsh_args_are_dsh "$args" fm_dsh_cli_script_path || return 0
  parent=$(fm_session_lock_proc ppid "$nearest" | tr -d ' ')
  case "$parent" in ''|*[!0-9]*) return 0 ;; esac
  args=$(fm_session_lock_proc args "$parent") || return 0
  fm_dsh_args_are_dsh "$args" fm_dsh_tui_script_path || return 0
  fm_dsh_args_are_dsh "$args" fm_dsh_cli_script_path && return 0
  printf '%s\n' "$parent"
}

# An agy primary's detached rewaker (bin/fm-agy-rewake.sh) runs the supervision
# host outside agy's process ancestry, so in a config/agy-async home it hands the
# host the lock owner its Stop hook verified (FM_AGY_SESSION_OWNER_PID and
# FM_AGY_SESSION_OWNER_IDENTITY) plus the per-registration delegate secret the
# owner minted into the 0600 channel file state/.agy-rewake-channel. The pid and
# identity are discoverable by any local process, so they never suffice alone:
# the secret travels on file descriptor 8, never in the environment, and only
# fm_session_lock_agy_delegate_adopt reads it, into an unexported variable that
# a caller's environment cannot preset.
FM_AGY_DELEGATE_SECRET=
export -n FM_AGY_DELEGATE_SECRET 2>/dev/null || true
fm_session_lock_agy_delegate_adopt() {
  FM_AGY_DELEGATE_SECRET=
  [ -n "${FM_AGY_SESSION_OWNER_PID:-}" ] || return 0
  { IFS= read -r FM_AGY_DELEGATE_SECRET <&8; } 2>/dev/null || FM_AGY_DELEGATE_SECRET=
  exec 8<&-
  return 0
}

# True only when the home of state dir $1 has config/agy-async, the adopted
# secret is non-empty and equals the channel file's delegate_secret, the channel
# names lock pid $2, the owner env names exactly that pid, it is still a live
# process named agy or antigravity, and its identity (fm_session_pid_identity)
# is unchanged.
# A dead, reused, or replaced owner, a missing or foreign channel, a rotated
# secret, or a home without config/agy-async fails closed, leaving ownership to
# the ancestry test below.
fm_session_lock_agy_delegate() {  # <state> <lock-pid>
  local state=$1 lock_pid=$2 pid=${FM_AGY_SESSION_OWNER_PID:-} identity=${FM_AGY_SESSION_OWNER_IDENTITY:-}
  local config channel recorded
  config=${FM_CONFIG_OVERRIDE:-${FM_HOME:-${state%/*}}/config}
  [ -e "$config/agy-async" ] || return 1
  [ -n "$FM_AGY_DELEGATE_SECRET" ] && [ -n "$pid" ] && [ -n "$identity" ] && [ "$pid" = "$lock_pid" ] || return 1
  channel=$state/.agy-rewake-channel
  [ -f "$channel" ] && [ ! -L "$channel" ] && [ -O "$channel" ] || return 1
  recorded=$(awk -F= '$1 == "lock_pid" { sub(/^[^=]*=/, ""); print; exit }' "$channel" 2>/dev/null)
  [ "$recorded" = "$lock_pid" ] || return 1
  recorded=$(awk -F= '$1 == "delegate_secret" { sub(/^[^=]*=/, ""); print; exit }' "$channel" 2>/dev/null)
  [ -n "$recorded" ] && [ "$recorded" = "$FM_AGY_DELEGATE_SECRET" ] || return 1
  fm_harness_pid_alive "$pid" || return 1
  case "$(basename -- "$FM_PROC_COMM")" in agy|antigravity) ;; *) return 1 ;; esac
  [ "$(fm_session_pid_identity "$pid" 2>/dev/null)" = "$identity" ]
}

# True when state dir $1 holds a session lock that this process's session owns:
# the recorded pid is ANY harness ancestor of the current process, or the lock
# was recorded by this same trusted Claude session and its recorded pid is still
# a live harness. Membership is the honest ancestry test, because the lock owner
# sits at an unknown depth in a contiguous Claude run - it is the outermost pid
# when the hook fires inside the session's own nested worker chain, and an inner
# pid when a harness-named daemon parents the session. The same-session path
# requires the recorded pid alive so that a dead one is reclaimed through
# bin/fm-lock.sh's ordinary stale-owner path, which refreshes line 1, rather than
# silently owned with a dead anchor. A missing lock, a malformed lock, a lock
# held by a harness outside this ancestry under another (or no) session id, or
# an ancestry that cannot be resolved all fail closed.
fm_session_lock_owned_by_self() {
  local state=$1 lock_pid pids pid
  lock_pid=$(cat "$state/.lock" 2>/dev/null || true)
  fm_session_pid_valid "$lock_pid" || return 1
  fm_session_lock_agy_delegate "$state" "$lock_pid" && return 0
  pids=$(fm_harness_ancestry_pids) || return 1
  if fm_session_lock_requires_native_id "$state"; then
    fm_session_lock_same_session "$state" "$pids" || return 1
    # Same durable ID on a different still-live server is not a handoff.
    [ "$lock_pid" = "${pids%%$'\n'*}" ] || return 1
    fm_harness_pid_alive "$lock_pid"
    return
  fi
  while IFS= read -r pid; do
    [ "$pid" = "$lock_pid" ] && return 0
  done <<EOF
$(_fm_session_lock_owner_pids "$pids")
EOF
  fm_session_lock_same_session "$state" "$pids" || return 1
  fm_harness_pid_alive "$lock_pid"
}

# True when state dir $1 records a live verified harness outside this process's
# contiguous harness ancestry that was not recorded by this same trusted Claude
# session. Sets FM_SESSION_LOCK_FOREIGN_OWNER_PID for a diagnostic caller.
# Malformed, missing, dead, and ancestry-uncertain locks are not foreign-owner
# evidence.
# shellcheck disable=SC2034 # Output global, read by the sourcing guard caller.
FM_SESSION_LOCK_FOREIGN_OWNER_PID=
fm_session_lock_foreign_owner_live() {
  local state=$1 lock_pid pids pid
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=
  [ -f "$state/.lock" ] && [ ! -L "$state/.lock" ] || return 1
  lock_pid=$(cat "$state/.lock" 2>/dev/null || true)
  case "$lock_pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  fm_harness_pid_alive "$lock_pid" || return 1
  if fm_session_lock_requires_native_id "$state"; then
    fm_session_lock_owned_by_self "$state" && return 1
    FM_SESSION_LOCK_FOREIGN_OWNER_PID=$lock_pid
    return 0
  fi
  pids=$(fm_harness_ancestry_pids) || return 1
  while IFS= read -r pid; do
    [ "$pid" = "$lock_pid" ] && return 1
  done <<EOF
$(_fm_session_lock_owner_pids "$pids")
EOF
  fm_session_lock_same_session "$state" "$pids" && return 1
  # shellcheck disable=SC2034 # Output global, read by the sourcing guard caller.
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=$lock_pid
  return 0
}

# Read-only classification of state/.lock for machine-readable callers.
# Never acquires the lock. A held lock is not proof the holder is consuming
# wakes; that question belongs to the inbox readiness projection.
#
# Sets:
#   FM_LOCK_INSPECT_STATE         free|held|stale|unreadable|unknown
#   FM_LOCK_INSPECT_PID           recorded pid, or empty
#   FM_LOCK_INSPECT_LIVE_HARNESS  true|false|unknown
#
# held: the recorded pid is a live verified harness.
# stale: the recorded pid is gone.
# unknown: the file or pid cannot be classified without guessing, including a
# live process that is not a verified harness. Existence of a lock file, a
# session record, or a pane is never treated as liveness.
# shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
FM_LOCK_INSPECT_STATE=unknown
FM_LOCK_INSPECT_PID=
FM_LOCK_INSPECT_LIVE_HARNESS=unknown
fm_session_lock_inspect() {  # <state>
  local state=$1 lock pid
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_STATE=unknown
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_PID=
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_LIVE_HARNESS=unknown
  lock="$state/.lock"
  if [ ! -e "$lock" ]; then
    FM_LOCK_INSPECT_STATE=free
    FM_LOCK_INSPECT_LIVE_HARNESS=false
    return 0
  fi
  if [ ! -f "$lock" ] || [ -L "$lock" ]; then
    FM_LOCK_INSPECT_STATE=unreadable
    return 0
  fi
  pid=$(cat "$lock" 2>/dev/null) || {
    FM_LOCK_INSPECT_STATE=unreadable
    return 0
  }
  pid=${pid%%$'\n'*}
  # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
  FM_LOCK_INSPECT_PID=$pid
  case "$pid" in
    ''|*[!0-9]*)
      FM_LOCK_INSPECT_STATE=unknown
      return 0
      ;;
  esac
  if kill -0 "$pid" 2>/dev/null; then
    if fm_harness_pid_alive "$pid"; then
      FM_LOCK_INSPECT_STATE=held
      FM_LOCK_INSPECT_LIVE_HARNESS=true
    else
      FM_LOCK_INSPECT_STATE=unknown
      FM_LOCK_INSPECT_LIVE_HARNESS=false
    fi
    return 0
  fi
  if fm_session_lock_proc comm "$pid" >/dev/null; then
    FM_LOCK_INSPECT_STATE=unknown
    return 0
  fi
  # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
  FM_LOCK_INSPECT_STATE=stale
  # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
  FM_LOCK_INSPECT_LIVE_HARNESS=false
}
