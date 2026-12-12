#!/usr/bin/env bash
# fm-lab-home.sh - mint a disposable firstmate "lab" home.
#
# A lab home is a throwaway FM_HOME that a no-mistakes GATE agent may drive
# through the fleet lifecycle entrypoints: bin/fm-gate-refuse-lib.sh refuses
# those calls inside a gate agent unless FM_HOME carries the marker file this
# helper writes (the lib owns the gate token and authorization decision;
# bin/fm-test-reap-orphans.sh owns the reaping provenance requirements, and
# this script is the supported writer).
#
# Usage:
#   fm-lab-home.sh env               mint a marked lab home and print the
#                                    FM_HOME and TMUX_TMPDIR exports to eval
#   fm-lab-home.sh create <dir>       make a marked lab home and print its
#                                    canonical path
#   fm-lab-home.sh tmux-dir <dir>     create or print its private tmux socket dir
#   fm-lab-home.sh teardown <dir>     stop the lab's tmux servers and owned
#                                    processes and remove its private tmux
#                                    socket dir
#   fm-lab-home.sh keep <dir> <pid>   internal: the keeper env starts
#
# A lab home must live outside every git work tree: an agent running inside a
# lab inside the repository writes scratch files there, and a catch-all stage
# step then commits them. create refuses such a directory; use
# mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX".
# A lab home is the stock layout only - state/, data/, config/, projects/ - and
# callers remove it with ordinary rm -rf after a successful teardown. Drive it
# with plain FM_HOME=<dir>; any FM_*_OVERRIDE relocation defeats the allowance.
# tmux-dir is the single owner of the short private socket directory: callers
# use TMUX_TMPDIR=<printed-dir>, and every tmux server listening there is the
# lab's.
# env is the one-command form of the supported setup: it mints a fresh lab home
# plus its private socket directory and prints `export FM_HOME=...` and
# `export TMUX_TMPDIR=...`, so a caller evals it once per scenario shell instead
# of composing mktemp, create, and a mkdir for tmux. It repeats both exports and
# prints the teardown line, with literal paths, on stderr so they stay visible
# past the eval for a caller whose next command runs in a fresh shell, and it is
# the recipe the gate-context refusal names; never re-express it
# in prose somewhere else.
#
# Process lifetime. tmux servers detach from the shell that starts them, and a
# pane process that ignores SIGHUP in its own process group outlives its server,
# so neither the end of the agent's process nor removing the lab directory stops
# them. teardown therefore stops them before the marker that proves ownership
# can be removed:
#   1. Every tmux server listening in the recorded private socket directory is
#      stopped with kill-server and confirmed gone.
#   2. bin/fm-test-reap-orphans.sh, whose header owns the ownership proof, reaps
#      what the stopped servers left: as the marker's owner (--owner-pid) when
#      the owner is the caller or an ancestor, otherwise only when the owner
#      has ended (--owners with this lab as the only candidate). A lab that proof
#      does not admit, such as one whose owner still lives elsewhere or whose
#      marker names none, is not swept, so the sweep fails.
#   3. The socket directory and its record are removed.
# The limit: lab teardown, the keeper's included, never stops a Herdr session
# through Herdr's session records, even one provisioned with this lab as FM_HOME;
# it reaps only what the reaper's proof attributes to the lab. A Herdr server
# that proof attributes to the lab by a cwd or command line inside the lab root,
# such as one provisioned from inside the lab, is a lab process and is reaped,
# since its directory is removed with the lab. Any other Herdr session is left to
# its owner, who stops it through bin/fm-herdr-lab.sh.
# A server that cannot be confirmed stopped keeps the socket directory and its
# record, and teardown reports the tmux probe's exit status and stderr. A sweep
# that fails keeps them too, and teardown fails, reporting the reaper's exit
# status.
# Only a lab minted by env ends on its own. create and tmux-dir start no keeper:
# their caller owns the lab and must run teardown, which stops its servers.
# env makes the lab's owner a keeper process, detached into its own session,
# that watches the process that ran env's shell: the nearest ancestor that is
# not a shell, such as the agent whose tool shell evaluated the recipe. When
# teardown runs, it asks the keeper to stop the lab and waits for it. When the
# watched process ends first, the lab is abandoned: the keeper runs the same
# teardown and then removes the lab home; if that teardown fails, the keeper
# exits and leaves the home, with the reason in state/.fm-lab-keeper.log.
# The limit is that choice of ancestor:
# a lab minted from a shell whose non-shell ancestor outlives the agent ends
# when that ancestor ends, or at explicit teardown. A lab home removed without
# teardown leaves the keeper only its private socket directory, so it stops the
# tmux servers there and removes the directory once each is confirmed gone,
# retrying on every poll until then. The watched pid and identity are in
# state/.fm-lab-keeper; FM_LAB_HOME_POLL_SECONDS (default 5) sets how often the
# keeper looks.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

FM_GATE_LAB_MARKER='.fm-lab-home'
FM_GATE_LAB_TOKEN='fm-lab-home v1'

fm_gate_lab_mark() {
  local home=${1:-} listing
  [ -n "$home" ] && [ -d "$home" ] || return 1
  listing=$(find "$home" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) || return 1
  [ -z "$listing" ] || return 1
  printf '%s\n' "$FM_GATE_LAB_TOKEN" > "$home/$FM_GATE_LAB_MARKER"
}

fm_lab_home_error() {
  echo "fm-lab-home: $*" >&2
}

fm_lab_home_tmux_record() { printf '%s/state/.fm-lab-tmux-dir' "$1"; }
fm_lab_home_keeper_record() { printf '%s/state/.fm-lab-keeper' "$1"; }
fm_lab_home_marker_value() { sed -n "s/^$2=//p" "$1/.fm-lab-home" 2>/dev/null | head -n 1; }
fm_lab_home_mode() {
  case "$(uname -s)" in Darwin) stat -f '%Lp' "$1" ;; *) stat -c '%a' "$1" ;; esac
}
fm_lab_home_owner() {
  case "$(uname -s)" in Darwin) stat -f '%u' "$1" ;; *) stat -c '%u' "$1" ;; esac
}

# fm_lab_home_ps <ppid|comm> <pid>: one process fact. A confined sandbox that
# refuses setuid ps (exit 126) reads it through bin/fm-proc-info.py.
fm_lab_home_ps() {
  local out
  out=$(LC_ALL=C ps -o "$1=" -p "$2" 2>/dev/null)
  case $? in
    0) ;;
    126) out=$(python3 "$SCRIPT_DIR/fm-proc-info.py" "$1" "$2" 2>/dev/null) || return 1 ;;
    *) return 1 ;;
  esac
  out=$(printf '%s\n' "$out" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# fm_lab_home_identity <pid>: the birth identity bin/fm-wake-lib.sh defines.
fm_lab_home_identity() {
  (
    # shellcheck source=bin/fm-wake-lib.sh
    FM_STATE_OVERRIDE=/tmp . "$SCRIPT_DIR/fm-wake-lib.sh" && fm_pid_identity "$1"
  )
}

# fm_lab_home_watch_target <pid>: the process whose end abandons a lab minted by
# <pid>: its nearest ancestor that is not a shell. Shells are skipped because an
# agent evaluates the recipe in a tool shell that ends with each command while
# the lab is meant to outlive it. The choice only decides when the lab ends; it
# never makes any process reapable.
fm_lab_home_watch_target() {
  local pid=$1 parent name hops=0
  while [ "$hops" -lt 64 ]; do
    parent=$(fm_lab_home_ps ppid "$pid") || return 1
    case "$parent" in ''|*[!0-9]*|0|1) break ;; esac
    name=$(fm_lab_home_ps comm "$parent") || return 1
    name=${name##*/}
    name=${name#-}
    case "$name" in
      sh|bash|zsh|dash|ksh|mksh|fish|csh|tcsh) ;;
      *) printf '%s\n' "$parent"; return 0 ;;
    esac
    pid=$parent
    hops=$((hops + 1))
  done
  [ "$pid" != "$1" ] || return 1
  printf '%s\n' "$pid"
}

# fm_lab_home_detach <command...>: run the command in its own session, detached
# from this shell's process group and terminal, with stdin from /dev/null.
fm_lab_home_detach() {
  python3 -I -c '
import os, sys
if os.fork():
    sys.exit(0)
os.setsid()
null = os.open(os.devnull, os.O_RDONLY)
os.dup2(null, 0)
os.execvp(sys.argv[1], sys.argv[1:])
' "$@"
}

# fm_lab_home_finish_keeper <dir>: when a live keeper owns the lab, ask it to
# stop the lab and wait until it has. The keeper's own teardown skips this.
fm_lab_home_finish_keeper() {
  local dir=$1 keeper owner_pid owner_identity current waited=0
  [ -f "$(fm_lab_home_keeper_record "$dir")" ] || return 0
  keeper=$(sed -n 's/^keeper_pid=//p' "$(fm_lab_home_keeper_record "$dir")" | head -n 1)
  owner_pid=$(fm_lab_home_marker_value "$dir" owner_pid)
  owner_identity=$(fm_lab_home_marker_value "$dir" owner_identity)
  case "$keeper" in ''|*[!0-9]*|0|1) return 0 ;; esac
  [ "$keeper" = "$owner_pid" ] && [ "$keeper" != "$PPID" ] || return 0
  kill -0 "$keeper" 2>/dev/null || return 0
  current=$(fm_lab_home_identity "$keeper" 2>/dev/null) || return 0
  [ "$current" = "$owner_identity" ] || return 0
  kill -TERM "$keeper" 2>/dev/null || return 0
  while kill -0 "$keeper" 2>/dev/null; do
    if [ "$waited" -ge 600 ]; then
      fm_lab_home_error "the lab keeper (pid $keeper) did not finish stopping the lab within 60 seconds"
      return 1
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
}

# fm_lab_home_sweep <dir>: reap what the lab's stopped servers left behind.
# bin/fm-test-reap-orphans.sh owns the ownership proof; this only picks its form.
fm_lab_home_sweep() {
  local dir owner_pid why status=0 reaper="$SCRIPT_DIR/fm-test-reap-orphans.sh"
  dir=$(cd -P -- "$1" && pwd -P) || return 1
  owner_pid=$(fm_lab_home_marker_value "$dir" owner_pid)
  { why=$("$reaper" --require-proof --owner-pid "$owner_pid" --root "$dir" 2>&1 >&3) || status=$?; } 3>&2
  [ "$status" -eq 0 ] || [ "$status" -eq 2 ] || printf '%s\n' "$why" >&2
  if [ "$status" -eq 2 ]; then
    status=0
    "$reaper" --require-proof --owners "$dir/state/.fm-lab-reap-owners" --candidate "$dir" >&2 || status=$?
  fi
  [ "$status" -eq 0 ] && return 0
  fm_lab_home_error "refusing teardown: the lab's ownership sweep failed (reaper exit=$status)"
  return 1
}

# fm_lab_home_stop_tmux <socket-dir>: -L names its own socket (not "default");
# every socket this private TMUX_TMPDIR could have hosted belongs to the lab, so
# stop each server, then confirm each has gone.
fm_lab_home_stop_tmux() {
  local socket_dir=$1 socket attempts probe probe_status
  for socket in "$socket_dir/tmux-$(id -u)"/*; do
    [ -S "$socket" ] && [ ! -L "$socket" ] || continue
    tmux -S "$socket" kill-server >/dev/null 2>&1 || true
  done
  for socket in "$socket_dir/tmux-$(id -u)"/*; do
    [ -e "$socket" ] || [ -L "$socket" ] || continue
    attempts=0
    while :; do
      if probe=$(tmux -S "$socket" list-sessions 2>&1 >/dev/null); then
        probe_status=0
      else
        probe_status=$?
      fi
      [ "$probe_status" -eq 0 ] || [ "${probe#*no server running}" = "$probe" ] || break
      attempts=$((attempts + 1))
      [ "$attempts" -lt 30 ] && { sleep 0.1; continue; }
      fm_lab_home_error "refusing teardown: cannot confirm the lab tmux server has stopped (tmux probe exit=$probe_status)"
      [ -z "$probe" ] || printf '%s\n' "$probe" >&2
      return 1
    done
  done
}

# fm_lab_home_stop_orphaned_tmux <socket-dir>: the lab home was removed without
# teardown, so only its private socket directory, outside the home, is left to
# prove which tmux servers were the lab's; stop those and remove the directory,
# failing while any of them cannot be confirmed gone.
fm_lab_home_stop_orphaned_tmux() {
  local socket_dir=$1
  case "$socket_dir" in /tmp/fml.[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]) ;; *) return 0 ;; esac
  [ -d "$socket_dir" ] && [ ! -L "$socket_dir" ] || return 0
  [ "$(fm_lab_home_mode "$socket_dir")" = 700 ] && [ "$(fm_lab_home_owner "$socket_dir")" = "$(id -u)" ] || return 0
  fm_lab_home_stop_tmux "$socket_dir" || return 1
  printf 'keeper: the lab home was removed without teardown; stopped the tmux servers in %s\n' "$socket_dir" >&2
  rm -rf "$socket_dir"
}

# fm_lab_home_keep <lab> <watched-pid> <watched-identity>: own the lab until
# teardown asks (TERM) or the watched process ends; then stop the lab, and on
# abandonment also remove the lab home.
fm_lab_home_keep() {
  local lab=$1 watch_pid=$2 watch_identity=$3 stop=0 abandoned=0 current sleeper socket_dir
  local interval=${FM_LAB_HOME_POLL_SECONDS:-5}
  socket_dir=$(cat "$(fm_lab_home_tmux_record "$lab")" 2>/dev/null) || socket_dir=
  case "$interval" in ''|*[!0-9.]*) interval=5 ;; esac
  # shellcheck source=bin/fm-wake-lib.sh
  FM_STATE_OVERRIDE="$lab/state" . "$SCRIPT_DIR/fm-wake-lib.sh" || return 1
  trap 'stop=1' TERM INT
  trap '' HUP
  while [ "$stop" -eq 0 ]; do
    if [ ! -e "$lab/.fm-lab-home" ]; then
      [ -n "$socket_dir" ] && ! fm_lab_home_stop_orphaned_tmux "$socket_dir" || return 0
    else
      [ "$(fm_lab_home_marker_value "$lab" owner_pid)" = "$$" ] || return 0
      if ! kill -0 "$watch_pid" 2>/dev/null; then
        abandoned=1
        break
      fi
      current=$(fm_pid_identity "$watch_pid" 2>/dev/null) || current=
      if [ -n "$current" ] && [ "$current" != "$watch_identity" ]; then
        abandoned=1
        break
      fi
    fi
    sleep "$interval" &
    sleeper=$!
    wait "$sleeper" 2>/dev/null || true
    kill "$sleeper" 2>/dev/null || true
  done
  trap '' TERM INT
  printf 'keeper: stopping the lab (%s)\n' "$([ "$abandoned" -eq 1 ] && echo "watched pid $watch_pid ended" || echo "teardown requested")" >&2
  "$SCRIPT_DIR/fm-lab-home.sh" teardown "$lab" || return 1
  [ "$abandoned" -eq 1 ] || return 0
  [ "$(fm_lab_home_marker_value "$lab" owner_pid)" = "$$" ] || return 0
  chmod -R u+w "$lab" 2>/dev/null || true
  rm -rf "$lab"
}

case "${1:-}" in
  env)
    base=${TMPDIR:-/tmp}
    base=${base%/}
    dir=$(mktemp -d "$base/fm-lab.XXXXXX") || exit 1
    if ! watch=$(fm_lab_home_watch_target "$$") || ! watch_identity=$(fm_lab_home_identity "$watch"); then
      rmdir "$dir" 2>/dev/null || true
      fm_lab_home_error "cannot identify the process this lab belongs to"
      exit 1
    fi
    # The keeper reports on this pipe until it is ready, then closes it.
    out=$(FM_LAB_WATCH_IDENTITY=$watch_identity fm_lab_home_detach "$SCRIPT_DIR/fm-lab-home.sh" keep "$dir" "$watch" 2>&1)
    lab=$(printf '%s\n' "$out" | sed -n 's/^ready //p' | tail -n 1)
    if [ -z "$lab" ]; then
      [ -z "$out" ] || printf '%s\n' "$out" >&2
      rmdir "$dir" 2>/dev/null || true
      fm_lab_home_error "the lab keeper did not start"
      exit 1
    fi
    socket=$(cat "$(fm_lab_home_tmux_record "$lab")") || exit 1
    exports=$(printf 'export FM_HOME=%q\nexport TMUX_TMPDIR=%q' "$lab" "$socket")
    printf '%s\n' "$exports"
    printf '%s\n' "$exports" >&2
    printf 'fm-lab-home: teardown: %q teardown %q && rm -rf %q\n' "$SCRIPT_DIR/fm-lab-home.sh" "$lab" "$lab" >&2
    ;;
  create)
    dir=${2:-}
    [ -n "$dir" ] || { fm_lab_home_error "create requires a directory path"; exit 2; }
    if [ -e "$dir" ] && [ ! -d "$dir" ]; then
      fm_lab_home_error "refusing '$dir': exists and is not a directory"
      exit 1
    fi
    probe=$dir
    case "$probe" in /*) ;; *) probe="$PWD/$probe" ;; esac
    while [ ! -d "$probe" ]; do
      probe=$(dirname "$probe")
    done
    if env -u GIT_DIR -u GIT_WORK_TREE git -C "$probe" rev-parse --show-toplevel >/dev/null 2>&1; then
      fm_lab_home_error "refusing '$dir': a lab home must live outside the repository; use mktemp -d \"\${TMPDIR:-/tmp}/fm-lab.XXXXXX\""
      exit 1
    fi
    mkdir -p "$dir" || exit 1
    dir=$(cd -P -- "$dir" && pwd -P) || exit 1
    fm_gate_lab_mark "$dir" || {
      fm_lab_home_error "refusing '$dir': a lab marker is only ever stamped on a fresh empty dir"
      exit 1
    }
    # shellcheck source=bin/fm-wake-lib.sh
    FM_STATE_OVERRIDE="$dir" . "$SCRIPT_DIR/fm-wake-lib.sh"
    owner_identity=$(fm_pid_identity "$PPID") || { fm_lab_home_error "cannot identify the lab owner"; exit 1; }
    printf 'owner_pid=%s\nowner_identity=%s\n' "$PPID" "$owner_identity" >> "$dir/.fm-lab-home" || exit 1
    mkdir -p "$dir/state" "$dir/data" "$dir/config" "$dir/projects" || exit 1
    printf '%s\n' "$dir"
    ;;
  tmux-dir)
    dir=${2:-}
    [ -n "$dir" ] || { fm_lab_home_error "tmux-dir requires a marked lab home"; exit 2; }
    [ -f "$dir/.fm-lab-home" ] && [ -d "$dir/state" ] \
      || { fm_lab_home_error "refusing '$dir': not a marked lab home"; exit 1; }
    record=$(fm_lab_home_tmux_record "$dir")
    if [ -f "$record" ]; then
      socket_dir=$(cat "$record")
      case "$socket_dir" in /tmp/fml.[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]) ;; *) fm_lab_home_error "invalid recorded tmux directory"; exit 1 ;; esac
      [ -d "$socket_dir" ] && [ ! -L "$socket_dir" ] \
        || { fm_lab_home_error "recorded tmux directory is missing or unsafe"; exit 1; }
      [ "$(fm_lab_home_mode "$socket_dir")" = 700 ] && [ "$(fm_lab_home_owner "$socket_dir")" = "$(id -u)" ] \
        || { fm_lab_home_error "recorded tmux directory is not private and user-owned"; exit 1; }
    else
      socket_dir=$(mktemp -d /tmp/fml.XXXXXX) || exit 1
      chmod 700 "$socket_dir" || { rmdir "$socket_dir" 2>/dev/null || true; exit 1; }
      [ "$(fm_lab_home_mode "$socket_dir")" = 700 ] && [ "$(fm_lab_home_owner "$socket_dir")" = "$(id -u)" ] \
        || { rmdir "$socket_dir" 2>/dev/null || true; fm_lab_home_error "cannot secure tmux directory"; exit 1; }
      (umask 077; printf '%s\n' "$socket_dir" > "$record") || { rmdir "$socket_dir" 2>/dev/null || true; exit 1; }
      chmod 600 "$record" || { rm -f "$record"; rmdir "$socket_dir" 2>/dev/null || true; exit 1; }
    fi
    printf '%s\n' "$socket_dir"
    ;;
  keep)
    dir=${2:-}
    watch=${3:-}
    watch_identity=${FM_LAB_WATCH_IDENTITY:-}
    unset FM_LAB_WATCH_IDENTITY
    case "$watch" in ''|*[!0-9]*|0|1) fm_lab_home_error "keep requires the watched process id"; exit 1 ;; esac
    [ -n "$dir" ] && [ -n "$watch_identity" ] || { fm_lab_home_error "keep requires a directory and the watched identity"; exit 1; }
    lab=$("$SCRIPT_DIR/fm-lab-home.sh" create "$dir") || exit 1
    "$SCRIPT_DIR/fm-lab-home.sh" tmux-dir "$lab" >/dev/null || { rm -rf "$lab"; exit 1; }
    (umask 077; printf 'keeper_pid=%s\nwatch_pid=%s\nwatch_identity=%s\n' "$$" "$watch" "$watch_identity" \
      > "$(fm_lab_home_keeper_record "$lab")") || { "$SCRIPT_DIR/fm-lab-home.sh" teardown "$lab" >/dev/null 2>&1 && rm -rf "$lab"; exit 1; }
    printf 'ready %s\n' "$lab"
    exec </dev/null >/dev/null 2>>"$lab/state/.fm-lab-keeper.log"
    fm_lab_home_keep "$lab" "$watch" "$watch_identity"
    ;;
  teardown)
    dir=${2:-}
    [ -n "$dir" ] || { fm_lab_home_error "teardown requires a marked lab home"; exit 2; }
    [ -f "$dir/.fm-lab-home" ] && [ -d "$dir/state" ] \
      || { fm_lab_home_error "refusing '$dir': not a marked lab home"; exit 1; }
    fm_lab_home_finish_keeper "$dir" || exit 1
    record=$(fm_lab_home_tmux_record "$dir")
    [ -f "$record" ] || { fm_lab_home_sweep "$dir" || exit 1; exit 0; }
    socket_dir=$(cat "$record")
    case "$socket_dir" in /tmp/fml.[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]) ;; *) fm_lab_home_error "invalid recorded tmux directory"; exit 1 ;; esac
    [ -d "$socket_dir" ] && [ ! -L "$socket_dir" ] \
      || { fm_lab_home_error "recorded tmux directory is missing or unsafe"; exit 1; }
    [ "$(fm_lab_home_mode "$socket_dir")" = 700 ] && [ "$(fm_lab_home_owner "$socket_dir")" = "$(id -u)" ] \
      || { fm_lab_home_error "refusing to remove a non-private or non-user-owned tmux directory"; exit 1; }
    fm_lab_home_stop_tmux "$socket_dir" || exit 1
    fm_lab_home_sweep "$dir" || exit 1
    rm -rf "$socket_dir" && rm -f "$record"
    ;;
  *)
    fm_lab_home_error "usage: fm-lab-home.sh env | create <dir> | tmux-dir <dir> | teardown <dir>"
    exit 2
    ;;
esac
