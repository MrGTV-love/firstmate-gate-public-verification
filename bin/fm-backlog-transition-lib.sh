# shellcheck shell=bash
# Fused backlog transitions for the scripts that own a task's physical record.
# Usage: . bin/fm-tasks-axi-lib.sh; . bin/fm-backlog-transition-lib.sh
# (this library reads that one's backend gate and never sources it itself, so a
# caller that already sourced it keeps its memoised compatibility verdict).
#
# INVARIANT. In ordinary successful lifecycle state, `state/<id>.meta` exists
# <=> this home's backlog row for <id> is In flight; the one teardown crash
# window is represented by `state/<id>.backlog-close`. The script performing the
# mechanical record change owns the paired backlog transition and runs it in the
# same process, under the per-task meta lock it already holds, before it reports
# success. Nothing else - not a later agent turn, not a printed reminder - is
# load-bearing for the pairing.
#   bin/fm-spawn.sh      ordinary dispatch publishes meta => `tasks-axi start`;
#                        reconciliation-only replacement rechecks admission
#                        through fm_backlog_relaunch_admission without mutation
#   bin/fm-teardown.sh   meta removed => `tasks-axi done`, or `tasks-axi reopen`
#                        with the deliverable recorded when the row is still an
#                        open captain call (bin/fm-captain-hold.sh `open`), so
#                        cleanup never retires the captain's own question
#   bin/fm-bootstrap.sh  replays whatever a crash left behind, THIS HOME ONLY.
# bin/fm-fleet-snapshot.sh's classifier and bin/fm-secondmate-reconcile.sh's
# cross-home nudge stay defense in depth, not the primary mechanism.
#
# SCOPE. fm_backlog_transition_applies is the single gate. It excludes
# secondmates (persistent agents are never backlog items, the captain-hold-lifecycle skill),
# homes whose configured backlog backend is manual and markdown homes that keep
# no backlog file. Those return-1 exemptions are never errors; an
# unresolvable configured data directory, a backend resolution error, or
# incompatible tasks-axi instead returns 2 so callers refuse before mutation.
#
# ADDRESSING. Every call runs from the configured data directory's parent so
# that home's `.tasks.toml` supplies the adapter selection, done_keep, and the
# archive path. A markdown backlog also passes `--file <data>/backlog.md` so the
# change lands in the home that owns the task regardless of the caller's working
# directory. A configured non-markdown adapter is addressed by that root alone,
# because `--file` would override the adapter's own workspace path. The parent of
# the data directory is the addressing root rather than FM_HOME, so a home whose
# data directory is relocated keeps its backlog and its archive together. A root
# with no `.tasks.toml` gets tasks-axi's built-in defaults.
# bin/fm-tasks-axi-lib.sh owns backend precedence and configuration failures.
#
# CRASH RECOVERY. Only teardown needs a durable record: it removes the meta and
# with it the completion links, so a process killed between the two halves would
# leave nothing to reconstruct the close from. Teardown stages and validates the
# transition before process cleanup, but that temporary file has no replay
# authority. Before its process gates, every attempt clears any previously
# published `state/<id>.backlog-close`, even when this attempt is exempt from an
# automatic transition; failure to clear it refuses process cleanup.
# Only after exact-task process cleanup succeeds does teardown publish the new
# marker, before worktree or endpoint removal, and a landed transition removes it.
# Thus a process-custody or audit refusal cannot authorize bootstrap to retire
# the preserved task. The writer and replay share one complete-record validator,
# so teardown never publishes or acts on a close replay would reject.
# The validator pins the data path to this home's configured root before any
# recovery mutation; replay then selects the transition from the current row.
# `tasks-axi done` on an already-closed task backfills links
# without moving the close date, so replay is idempotent. Ordinary dispatch needs
# no marker: it publishes the meta first, so a crash leaves the meta itself as
# the evidence that the row is owed a start.
# A captain-held row uses the same record with a `mode=retain` line. Replay
# records the deliverable and reopens the row only while it remains an open
# captain call, never closing it. If the hold was released before replay, the
# finished row closes instead of reopening unheld work. If an answer already
# closed a retained row, replay simply retires the satisfied record.

# Set by fm_backlog_transition_applies for a return-1 exemption; the manual
# backend exemption also sets FM_BACKLOG_TRANSITION_BYPASS, which the transition
# owner records once per operation through fm_backlog_transition_skip_event.
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_BACKLOG_TRANSITION_SKIP=
# Set by the mutating helpers when they return non-zero.
FM_BACKLOG_TRANSITION_ERROR=
FM_BACKLOG_ROW_RESULT=
FM_BACKLOG_ROW_STATE=
FM_BACKLOG_ROW_ERROR=
# Set by fm_backlog_row_probe on a found row: the tasks-axi hold kind, empty when
# the row is not held.
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_BACKLOG_ROW_HOLD_KIND=
# Set by fm_backlog_close_marker_replay: closed | closed_incomplete | retained |
# retained_incomplete | answered | stale | noop.
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_BACKLOG_CLOSE_REPLAY_RESULT=

_FM_BACKLOG_TRANSITION_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"

# Bounded execution is fm-timeout-lib.sh's alone; source it rather than
# re-deriving a deadline here. It is stateless, so the memoisation reason this
# library does not source fm-tasks-axi-lib.sh does not apply.
# shellcheck source=bin/fm-timeout-lib.sh disable=SC1091
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-timeout-lib.sh"
# fm-pr-lib.sh owns which URL is a Gerrit change. It is functions and empty
# globals only, so it is sourced once rather than re-initialising a caller's
# parsed identity.
if ! declare -F fm_pr_url_parse >/dev/null 2>&1; then
  # shellcheck source=bin/fm-pr-lib.sh disable=SC1091
  . "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-pr-lib.sh"
fi

# Latched only after a row read stops for no progress, never elapsed duration.
# fm_backlog_row_show runs inside a
# command substitution, so the subshell can READ this latch but cannot set it;
# the callers that capture its status own the write.
FM_BACKLOG_ROW_SHOW_WEDGED=0

# Emit each byte of a value as a decimal number, locale-independently.
# Deliberately perl rather than od: the spawn and teardown lifecycle runs under a
# curated PATH (tests/fm-teardown-helpers.sh make_path_without_lsof pins that set)
# that excludes od, and a validator that cannot run must never wedge dispatch or
# cleanup. perl is already in that curated set and is already used elsewhere in
# this repo for the same portability reason.
fm_backlog_bytes_of_string() {  # <string>
  perl -e 'print join(" ", unpack("C*", $ARGV[0])), "\n"' -- "$1"
}

fm_backlog_bytes_of_file() {  # <path>
  perl -e 'open(my $f, "<", $ARGV[0]) or exit 1; binmode $f; local $/; my $c = <$f>; $c = "" unless defined $c; print join(" ", unpack("C*", $c)), "\n"' -- "$1"
}

# 0 when <string> holds no control byte (below 0x20, or 0x7f), newline included.
# The byte-by-byte checks above need a child process each; this answers the same
# question for a string already in the shell, in the C locale so that multibyte
# characters are judged by their bytes exactly as unpack("C*") judges them.
fm_backlog_string_control_free() {  # <string>
  local LC_ALL=C
  case "$1" in
    *[[:cntrl:]]*) return 1 ;;
    *) return 0 ;;
  esac
}

fm_backlog_control_bytes_valid() {  # <allow-newline: 0|1> <od-bytes>
  printf '%s\n' "$2" | awk -v allow_newline="$1" '
    { for (i = 1; i <= NF; i++) if (($i < 32 && !(allow_newline && $i == 10)) || $i == 127) exit 1 }
  '
}

# A captain's drop is a completion deliverable, like a scout report: the exact
# words are retained at data/<id>/captain-drop.md and the row records only the
# fixed note "dropped". The words must exist before any state is discarded.
fm_backlog_drop_words_file_valid() {  # <path>
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  perl -0777 -e 'my $s = <>; exit(defined($s) && length($s) <= 8192 && $s =~ /\S/ && index($s, "\0") == -1 ? 0 : 1)' < "$1"
}

# Whether fm_backlog_drop_record below would succeed now, decided without
# writing anything: the words are valid, the record's directory is absent with a
# writable parent or is a writable directory that is not a link, and the record
# is absent or a regular file that is not a link and can be replaced.
fm_backlog_drop_record_writable() {  # <data> <id> <words-file>
  local dir="$1/$2" target="$1/$2/captain-drop.md"
  case "$2" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  fm_backlog_drop_words_file_valid "$3" || return 1
  [ ! -L "$dir" ] && [ ! -L "$target" ] && { [ ! -e "$target" ] || [ -f "$target" ]; } || return 1
  if [ -e "$dir" ]; then
    [ -d "$dir" ] && [ -w "$dir" ] && [ -x "$dir" ] || return 1
  else
    [ -d "$1" ] && [ -w "$1" ] && [ -x "$1" ] || return 1
  fi
  fm_backlog_path_deletable "$target"
}

# Is <file> a regular file of exactly mode 0600? Read with find, so no stat
# format differs between hosts.
fm_backlog_file_mode_is_0600() {  # <file>
  [ -f "$1" ] && [ ! -L "$1" ] && [ -n "$(find "$1" -prune -type f -perm 600 2>/dev/null)" ]
}

# A caller that passes a private directory of its own (on the data
# directory's filesystem) has the words staged there first instead of in a new
# temporary file beside the record.
fm_backlog_drop_record() {  # <data> <id> <words-file> [private-dir]
  local dir="$1/$2" target="$1/$2/captain-drop.md" private=${4:-} tmp
  case "$2" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  fm_backlog_drop_words_file_valid "$3" || return 1
  [ ! -L "$dir" ] && [ ! -L "$target" ] && { [ ! -e "$target" ] || [ -f "$target" ]; } || return 1
  (umask 077; mkdir -p "$dir") || return 1
  if [ -n "$private" ]; then
    # Made 0600 before the copy, as mktemp makes it, so cp keeps that mode
    # whatever the words file's own mode is.
    tmp="$private/captain-drop"
    (umask 077; set -C; : > "$tmp") 2>/dev/null || return 1
  else
    tmp=$(umask 077; mktemp "$dir/.captain-drop.XXXXXXXX") || return 1
  fi
  cp -- "$3" "$tmp" && fm_backlog_file_mode_is_0600 "$tmp" \
    && mv -f -- "$tmp" "$target" && [ -f "$target" ] && [ ! -L "$target" ] \
    || { rm -f -- "$tmp"; return 1; }
}

fm_backlog_directory_present() {
  local path=$1 label=$2 check=$1
  while [ "$check" != / ] && [ "${check%/}" != "$check" ]; do
    check=${check%/}
  done
  if [ ! -d "$check" ] || [ -L "$check" ]; then
    FM_BACKLOG_TRANSITION_ERROR="$label is not a real directory at $path"
    return 1
  fi
}

fm_backlog_data_absolute() {
  local data=$1 check
  if ! fm_backlog_string_control_free "$data"; then
    printf 'error: data directory contains an invalid control byte\n' >&2
    return 2
  fi
  check=$data
  while [ "$check" != / ] && [ "${check%/}" != "$check" ]; do
    check=${check%/}
  done
  if [ ! -d "$check" ]; then
    FM_BACKLOG_TRANSITION_ERROR="data directory is not a directory at $data"
    return 1
  fi
  if ! data=$(CDPATH='' cd -- "$data" 2>/dev/null && pwd -P); then
    return 1
  fi
  printf '%s\n' "$data"
}

fm_backlog_file() {  # <data-dir>
  local data
  data=$(fm_backlog_data_absolute "$1") || {
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $1"
    return 1
  }
  if [ "$data" = / ]; then
    printf '/backlog.md\n'
  else
    printf '%s/backlog.md\n' "$data"
  fi
}

# The directory a backlog's own `.tasks.toml` is resolved from.
fm_backlog_root() {  # <data-dir>
  local data parent
  data=$(fm_backlog_data_absolute "$1") || {
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $1"
    return 1
  }
  case "$data" in
    */*)
      parent=${data%/*}
      [ -n "$parent" ] || parent=/
      ;;
    *) parent=. ;;
  esac
  printf '%s\n' "$parent"
}

fm_backlog_data_relative() {  # <data-dir>
  local data root
  data=$(fm_backlog_data_absolute "$1") || {
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $1"
    return 1
  }
  root=$(fm_backlog_root "$data") || return 1
  if [ "$data" = "$root" ]; then
    printf '.\n'
    return 0
  fi
  if [ "$root" = / ]; then
    printf '%s\n' "${data#/}"
    return 0
  fi
  case "$data" in
    "$root"/*) printf '%s\n' "${data#"$root"/}" ;;
    *) printf '%s\n' "$data" ;;
  esac
}


# The parent an authorized data directory was named from, kept in the caller's
# own path shape. fm_backlog_record_parent_authorized only applies its FM_HOME
# containment guard to a root that still spells out `$FM_HOME`, so a root
# already resolved through `pwd -P` would skip that guard whenever the data
# directory is a symlink.
fm_backlog_authorized_root() {  # <authorized-data-dir>
  local data=$1 parent
  while [ "$data" != / ] && [ "${data%/}" != "$data" ]; do
    data=${data%/}
  done
  case "$data" in
    /) parent=/ ;;
    */*)
      parent=${data%/*}
      [ -n "$parent" ] || parent=/
      ;;
    *) parent=. ;;
  esac
  printf '%s\n' "$parent"
}

# Any adapter selection or exemption derived from a home's `.tasks.toml` is only
# as safe as that file, so validate it before reading it.
fm_backlog_config_present() {  # <root> <authorized-root>
  local root=$1 authorized_root=$2 tasks_config="$1/.tasks.toml"
  if [ -e "$tasks_config" ] || [ -L "$tasks_config" ]; then
    # Leave a dangling config symlink for the backend resolver to diagnose as
    # unreadable; reject an existing special file through the home-bound
    # validator before any backend parser can touch it.
    if [ -L "$tasks_config" ] && [ ! -e "$tasks_config" ]; then
      return 0
    fi
    fm_backlog_record_present "$tasks_config" "tasks-axi config" "$authorized_root" || return 1
  fi
  return 0
}

# Every home is bound to its own data directory, whichever adapter it configures,
# so the boundary is authorized first and unconditionally. Only the markdown
# backlog's regular-file requirement is adapter-specific: another adapter keeps
# its rows in its own workspace and need not carry <data>/backlog.md at all.
fm_backlog_source_present() {  # <data-dir> <authorized-data-dir> [root authorized-root]
  local data=$1 authorized_data=$2 root=${3:-} authorized_root=${4:-} file backend
  if [ -z "$root" ]; then
    root=$(fm_backlog_root "$data") || return 1
    authorized_root=$(fm_backlog_authorized_root "$authorized_data")
  fi
  if [ -z "$authorized_root" ]; then
    authorized_root=$(fm_backlog_authorized_root "$authorized_data")
  fi
  fm_backlog_config_present "$root" "$authorized_root" || return 1
  backend=$(fm_tasks_axi_backend "$root" 2>&1) || {
    FM_BACKLOG_TRANSITION_ERROR=$backend
    return 2
  }
  file=$(fm_backlog_file "$data") || return 1
  if [ "$backend" = markdown ]; then
    fm_backlog_record_present "$file" "backlog file" "$authorized_data"
    return $?
  fi
  fm_backlog_record_parent_authorized "$file" "backlog data directory" "$authorized_data" parent-only
}

# Resolve how the owning home's backlog is addressed, for reads and mutations
# alike: sets FM_BACKLOG_AXI_ROOT to the cd target and FM_BACKLOG_AXI_FILE to
# the markdown --file path, empty for every other backend. This is the single
# place that decision is made. A markdown backlog is addressed as
# <data>/backlog.md so the change lands in the home that owns the task
# regardless of the caller's working directory; any other configured adapter
# is addressed by that root alone, because --file would override the adapter's
# own workspace path. The caller invokes fm_tasks_axi inside its own subshell
# - the bound wrapper execs, so a nested subshell here would add a process
# layer between tasks-axi and the caller, which the lock-holding callers'
# interruption contract counts on not existing.
fm_backlog_tasks_axi_addressing() {  # <data-dir>
  FM_BACKLOG_AXI_FILE=
  local data root backend
  data=$(fm_backlog_data_absolute "$1") || return $?
  root=$(fm_backlog_root "$data") || return $?
  backend=$(fm_tasks_axi_backend "$root" 2>&1) || {
    FM_BACKLOG_TRANSITION_ERROR=$backend
    return 2
  }
  FM_BACKLOG_AXI_ROOT=$root
  if [ "$backend" = markdown ]; then
    FM_BACKLOG_AXI_FILE=$(fm_backlog_file "$data") || return 1
  fi
}

fm_backlog_transition_skip_event() {  # <task>
  [ -n "${FM_BACKLOG_TRANSITION_BYPASS:-}" ] || return 0
  "$(dirname "${BASH_SOURCE[0]}")/fm-guard-event.sh" backlog-transition bypass --rule "$FM_BACKLOG_TRANSITION_BYPASS" --task "${1:-}" --override 2>/dev/null || true
}

fm_backlog_transition_applies() {  # <config-dir> <data-dir> <kind>
  local config=$1 data authorized_data=$2 kind=$3 file root backend authorized_root
  FM_BACKLOG_TRANSITION_SKIP=
  FM_BACKLOG_TRANSITION_BYPASS=
  if [ "$kind" = secondmate ]; then
    FM_BACKLOG_TRANSITION_SKIP="secondmates are not backlog items"
    return 1
  fi
  if fm_backlog_backend_manual "$config"; then
    FM_BACKLOG_TRANSITION_SKIP="config/backlog-backend selects manual editing"
    FM_BACKLOG_TRANSITION_BYPASS=manual-backend
    return 1
  fi
  if ! data=$(fm_backlog_data_absolute "$2"); then
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $2"
    return 2
  fi
  root=$(fm_backlog_root "$data") || return 2
  authorized_root=$(fm_backlog_authorized_root "$authorized_data")
  fm_backlog_config_present "$root" "$authorized_root" || return 2
  backend=$(fm_tasks_axi_backend "$root" 2>&1) || {
    FM_BACKLOG_TRANSITION_ERROR=$backend
    return 2
  }
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") || return 2
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then
      FM_BACKLOG_TRANSITION_SKIP="this home keeps no markdown backlog at $file"
      return 1
    fi
  fi
  if ! fm_backlog_source_present "$data" "$authorized_data" "$root" "$authorized_root"; then
    return 2
  fi
  if ! fm_tasks_axi_compatible; then
    FM_BACKLOG_TRANSITION_ERROR="automatic backlog transitions require tasks-axi ${FM_TASKS_AXI_MIN:-(unknown minimum)} or newer with the required update and mv features"
    return 2
  fi
  return 0
}

# Run `tasks-axi` with an optional FM_TASKS_AXI_TIMEOUT bound. A caller that
# holds a lock across the call - the spawn commit and its preservation
# read-back run under the per-task meta lock - sets the bound, so an
# unresponsive tasks-axi cannot hold that lock open indefinitely. The bound is
# fm_exec_timed's (bin/fm-timeout-lib.sh), with one further bound of grace
# before KILL so a tasks-axi that ignores SIGTERM cannot outlive it either; the
# callers treat fm_timed_out statuses as the bound expiring and report the
# timeout as the reason through their existing error plumbing. A bound that
# cannot be enforced on this host fails closed instead of running unbounded.
# Must be the last command of a subshell: the exec keeps the tasks-axi process
# exactly where the plain call sat, and the bound kills the child, not the
# caller.
fm_tasks_axi_timeout_expired() {  # <status>
  fm_timed_out "$1"
}

fm_tasks_axi() {
  local bound=${FM_TASKS_AXI_TIMEOUT:-} bin
  if declare -F fm_tasks_axi_bin >/dev/null 2>&1; then
    bin=$(fm_tasks_axi_bin)
  else
    bin=${FM_TASKS_AXI_BIN:-tasks-axi}
  fi
  if [ -z "$bound" ]; then
    exec "$bin" "$@"
  fi
  fm_exec_timed "$bound" "$bound" "$bin" "$@"
}

# Print one row's `tasks-axi show` output (plus stderr) from the addressing
# fm_backlog_tasks_axi_addressing resolved, with `--file` only for the markdown
# backend. Addressing or backend-resolution errors return before tasks-axi runs;
# otherwise its exit status is preserved. Extra flags (--full) pass through.
#
# Reads keep going while output or cumulative process-tree CPU advances.
# FM_BACKLOG_ROW_TIMEOUT_SECS selects a no-progress interval (default 900s),
# never a wall-clock cutoff. This bound exists only to recover a genuinely hung
# backend that would otherwise blind bootstrap's reconcile/close-replay sweeps.
# Slow productive reads finish and never poison FM_BACKLOG_ROW_SHOW_WEDGED.
#
# After a proven no-progress stop, callers latch that backend failure so a fleet
# sweep does not repeat the same hung source once per item; every skipped item
# still gets a named error, never an absent-row verdict. This function only
# READS the latch because writes inside its command substitution would be lost.
# bin/fm-duration.py owns the shared progress sampler and signal cleanup.
fm_backlog_row_show() {  # <resolved-data-dir> <id> [flag...]
  local data=$1 id=$2 out status addressing_status secs=${FM_BACKLOG_ROW_TIMEOUT_SECS:-$((15 * 60))}
  shift 2
  # A non-positive bound is not a bound (fm-timeout-lib.sh), and a padded zero
  # such as 00 is still zero, so the digits test alone would let the very read
  # this bound exists to prevent back in. Compare arithmetically, tolerating a
  # value too large for the shell to compare at all.
  case "$secs" in ''|*[!0-9]*) secs=$((15 * 60)) ;; esac
  [ "$secs" -gt 0 ] 2>/dev/null || secs=$((15 * 60))
  fm_backlog_tasks_axi_addressing "$data"
  addressing_status=$?
  if [ "$addressing_status" -ne 0 ]; then
    [ -z "${FM_BACKLOG_TRANSITION_ERROR:-}" ] || printf '%s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return "$addressing_status"
  fi
  if [ "$FM_BACKLOG_ROW_SHOW_WEDGED" = 1 ]; then
    printf 'tasks-axi show %s skipped: the backlog backend already reached its %ss no-progress bound\n' "$id" "$secs"
    return 124
  fi
  if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
    set -- "$@" --file "$FM_BACKLOG_AXI_FILE"
  fi
  fm_posix_python || true
  local bin
  if declare -F fm_tasks_axi_bin >/dev/null 2>&1; then
    bin=$(fm_tasks_axi_bin)
  else
    bin=${FM_TASKS_AXI_BIN:-tasks-axi}
  fi
  # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
  out=$(fm_run_progress "$secs" bash -c 'bin=$1; cd "$2" 2>/dev/null || exit 1; shift 2; exec "$bin" show "$@"' \
    _ "$bin" "$FM_BACKLOG_AXI_ROOT" "$id" "$@" 2>&1)
  status=$?
  # A backend that wrote a header or a progress line before wedging leaves that
  # fragment as the first output line, and every caller reads the first line as
  # the failure reason. Whatever a timed-out read managed to emit is incomplete
  # by definition, so the bound speaks for it instead.
  if [ "$status" -eq 124 ]; then
    printf 'tasks-axi show %s made no output or CPU progress for its %ss backlog read no-progress bound\n' "$id" "$secs"
  else
    printf '%s\n' "$out"
  fi
  return "$status"
}

fm_backlog_row_list() {  # <resolved-data-dir> [flag...]
  local data=$1 addressing_status
  shift
  fm_backlog_tasks_axi_addressing "$data"
  addressing_status=$?
  if [ "$addressing_status" -ne 0 ]; then
    [ -z "${FM_BACKLOG_TRANSITION_ERROR:-}" ] || printf '%s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return "$addressing_status"
  fi
  if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
    (cd "$FM_BACKLOG_AXI_ROOT" 2>/dev/null && fm_tasks_axi list "$@" --file "$FM_BACKLOG_AXI_FILE" 2>&1)
  else
    (cd "$FM_BACKLOG_AXI_ROOT" 2>/dev/null && fm_tasks_axi list "$@" 2>&1)
  fi
}

# One progress-owned read of every backlog row's id and state, printed as one
# "<id>:<state>" line per row, for a caller that must decide which of many task
# records can need a closer look. A per-record `tasks-axi show` is a node process
# each, so asking once replaces a start-time cost that grew with the number of
# workers. Fails (nothing printed) whenever it cannot vouch for a complete
# answer - addressing, the bound (status 124, so the caller can latch a wedged
# backend), the backend, or a row count that does not match what was parsed - and
# the caller then probes each record exactly as it did before.
fm_backlog_row_states() {  # <data-dir>
  local data=$1 out secs=${FM_BACKLOG_ROW_TIMEOUT_SECS:-$((15 * 60))} line expected='' declared='' in_tasks=0 parsed=0 id rest rows='' status
  local -a args=()
  case "$secs" in ''|*[!0-9]*) secs=$((15 * 60)) ;; esac
  [ "$secs" -gt 0 ] 2>/dev/null || secs=$((15 * 60))
  data=$(fm_backlog_data_absolute "$data") || return 1
  fm_backlog_tasks_axi_addressing "$data" || return 1
  [ "$FM_BACKLOG_ROW_SHOW_WEDGED" != 1 ] || return 1
  [ -z "$FM_BACKLOG_AXI_FILE" ] || args+=(--file "$FM_BACKLOG_AXI_FILE")
  fm_posix_python || true
  local bin
  if declare -F fm_tasks_axi_bin >/dev/null 2>&1; then
    bin=$(fm_tasks_axi_bin)
  else
    bin=${FM_TASKS_AXI_BIN:-tasks-axi}
  fi
  # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
  out=$(fm_run_progress "$secs" bash -c 'bin=$1; cd "$2" 2>/dev/null || exit 1; shift 2; exec "$bin" list "$@"' \
    _ "$bin" "$FM_BACKLOG_AXI_ROOT" ${args[@]+"${args[@]}"} 2>/dev/null)
  status=$?
  [ "$status" -eq 0 ] || return "$status"
  while IFS= read -r line; do
    case "$line" in
      'count: '*) expected=${line#count: } ;;
      'tasks['*']{id,state,'*'}:')
        declared=${line#'tasks['}
        declared=${declared%%']'*}
        case "$declared" in ''|*[!0-9]*) return 1 ;; esac
        in_tasks=1
        ;;
      '  '*,*,*)
        [ "$in_tasks" = 1 ] || continue
        id=${line#  }
        rest=${id#*,}
        id=${id%%,*}
        case "$id" in \"*\") id=${id#\"}; id=${id%\"} ;; esac
        case "$id" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
        rest=${rest%%,*}
        [ -n "$rest" ] || return 1
        rows="${rows}${id}:${rest}"$'\n'
        parsed=$((parsed + 1))
        ;;
      *) in_tasks=0 ;;
    esac
  done <<EOF
$out
EOF
  case "$expected" in ''|*[!0-9]*) return 1 ;; esac
  [ "$expected" = "$declared" ] || return 1
  [ "$expected" -eq "$parsed" ] || return 1
  printf '%s' "$rows"
}

fm_backlog_row_probe() {  # <data-dir> <id>
  local data authorized_data=$1 id=$2 out state held blocked hold_kind command_status source_status
  if ! data=$(fm_backlog_data_absolute "$1"); then
    FM_BACKLOG_ROW_RESULT=error
    FM_BACKLOG_ROW_STATE=
    FM_BACKLOG_ROW_ERROR="data directory cannot be resolved: $1"
    return 1
  fi
  FM_BACKLOG_ROW_RESULT=error
  FM_BACKLOG_ROW_STATE=
  FM_BACKLOG_ROW_HOLD_KIND=
  FM_BACKLOG_ROW_KIND=
  FM_BACKLOG_ROW_ERROR=
  fm_backlog_source_present "$data" "$authorized_data"
  source_status=$?
  if [ "$source_status" -ne 0 ]; then
    FM_BACKLOG_ROW_ERROR=$FM_BACKLOG_TRANSITION_ERROR
    return "$source_status"
  fi
  out=$(fm_backlog_row_show "$data" "$id")
  command_status=$?
  [ "$command_status" -ne 124 ] || FM_BACKLOG_ROW_SHOW_WEDGED=1
  if [ "$command_status" -ne 0 ]; then
    if printf '%s\n' "$out" | grep -q '^code: NOT_FOUND$'; then
      FM_BACKLOG_ROW_RESULT=not_found
    else
      FM_BACKLOG_ROW_ERROR=$(printf '%s\n' "$out" | sed -n '1p')
      if [ -z "$FM_BACKLOG_ROW_ERROR" ]; then
        if fm_tasks_axi_timeout_expired "$command_status" && [ -n "${FM_TASKS_AXI_TIMEOUT:-}" ]; then
          FM_BACKLOG_ROW_ERROR="tasks-axi show $id did not finish within ${FM_TASKS_AXI_TIMEOUT}s"
        else
          FM_BACKLOG_ROW_ERROR="tasks-axi show $id failed with no output"
        fi
      fi
    fi
    return "$command_status"
  fi
  state=$(printf '%s\n' "$out" | sed -n 's/^  state: *//p' | head -1)
  held=$(printf '%s\n' "$out" | sed -n 's/^  held: *//p' | head -1)
  blocked=$(printf '%s\n' "$out" | sed -n 's/^  blocked: *//p' | head -1)
  hold_kind=$(printf '%s\n' "$out" | sed -n 's/^  hold_kind: *//p' | head -1)
  FM_BACKLOG_ROW_KIND=$(printf '%s\n' "$out" | sed -n 's/^  kind: *//p' | head -1 | tr -d '"')
  if [ -z "$state" ]; then
    FM_BACKLOG_ROW_ERROR="tasks-axi show $id returned no state"
    return 1
  fi
  FM_BACKLOG_ROW_RESULT=found
  FM_BACKLOG_ROW_STATE="$state ${held:-no} ${blocked:-no}"
  case "$hold_kind" in
    ''|'"-"'|-) FM_BACKLOG_ROW_HOLD_KIND= ;;
    *) FM_BACKLOG_ROW_HOLD_KIND=$hold_kind ;;
  esac
  return 0
}

# Run one tasks-axi mutation against <home>'s backlog, capturing its first
# output line in FM_BACKLOG_TRANSITION_ERROR on failure. The home boundary is
# authorized through fm_backlog_source_present first; fm_backlog_tasks_axi owns
# how the selected adapter is addressed (ADDRESSING above).
fm_backlog_mutate() {  # <data-dir> <verb> <id> [flag...]
  local data authorized_data=$1 verb=$2 id=$3 out command_status source_status
  if ! data=$(fm_backlog_data_absolute "$1"); then
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $1"
    return 1
  fi
  shift 3
  FM_BACKLOG_TRANSITION_ERROR=
  fm_backlog_source_present "$data" "$authorized_data"
  source_status=$?
  [ "$source_status" -eq 0 ] || return "$source_status"
  fm_backlog_tasks_axi_addressing "$data"
  source_status=$?
  [ "$source_status" -eq 0 ] || return "$source_status"
  if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
    out=$(cd "$FM_BACKLOG_AXI_ROOT" 2>/dev/null && fm_tasks_axi "$verb" "$id" "$@" --file "$FM_BACKLOG_AXI_FILE" 2>&1)
  else
    out=$(cd "$FM_BACKLOG_AXI_ROOT" 2>/dev/null && fm_tasks_axi "$verb" "$id" "$@" 2>&1)
  fi
  command_status=$?
  [ "$command_status" -ne 0 ] || return 0
  FM_BACKLOG_TRANSITION_ERROR=$(printf '%s\n' "$out" | sed -n '1p')
  if [ -z "$FM_BACKLOG_TRANSITION_ERROR" ]; then
    if fm_tasks_axi_timeout_expired "$command_status" && [ -n "${FM_TASKS_AXI_TIMEOUT:-}" ]; then
      FM_BACKLOG_TRANSITION_ERROR="tasks-axi $verb $id did not finish within ${FM_TASKS_AXI_TIMEOUT}s"
    else
      FM_BACKLOG_TRANSITION_ERROR="tasks-axi $verb $id failed with no output"
    fi
  fi
  return "$command_status"
}

fm_backlog_new_work_transition() {
  local data=$1 id=$2 target_state=$3 out status tmp saved_error prior_row prior_state
  shift 3
  FM_BACKLOG_TRANSITION_ERROR=
  out=$(fm_backlog_row_show "$data" "$id" --full)
  status=$?
  [ "$status" -ne 124 ] || FM_BACKLOG_ROW_SHOW_WEDGED=1
  if [ "$status" -ne 0 ]; then
    FM_BACKLOG_TRANSITION_ERROR=${out%%$'\n'*}
    return "$status"
  fi
  prior_row=$(printf '%s\n' "$out" | awk '
    /^  state: / { state=$2 }
    /^  held: / { held=$2 }
    /^  blocked: / { blocked=$2 }
    /^  hold_kind: / { kind=$2 }
    END {
      if (kind == "-" || kind == "\"-\"") kind=""
      printf "%s %s %s %s", state, held ? held : "no", blocked ? blocked : "no", kind
    }
  ')
  prior_state=${prior_row%% *}
  tmp=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-backlog-new-work.XXXXXX") || {
    FM_BACKLOG_TRANSITION_ERROR="cannot stage the task body of $id"
    return 1
  }
  if ! printf '%s\n' "$out" | LC_ALL=C perl -MJSON::PP -e '
    local $/;
    my $shown = <STDIN>;
    my $value = $shown =~ /^  body: (.*)$/m ? $1 : "";
    $value = $value =~ /\A"/
      ? JSON::PP->new->utf8->allow_nonref->decode($value) : $value;
    $value = "" if $value eq "-";
    my $prior_value = $value;
    utf8::encode($prior_value) if utf8::is_utf8($prior_value);
    open my $prior, ">:raw", "$ARGV[0]/prior" or die $!;
    print {$prior} $prior_value;
    close $prior or die $!;
    $value =~ s/^([^\S\n]*)dropped([^\S\n]*)$/${1}Historical captain disposition: dropped${2}/mg;
    $value =~ s/^([^\S\n]*)Deliverable of the finished work:/${1}Historical deliverable of the finished work:/mg;
    $value =~ s/^([^\S\n]*)(preserved in bundle \/[^\n]*, not landed)([^\S\n]*)$/${1}Historical $2$3/mg;
    utf8::encode($value) if utf8::is_utf8($value);
    open my $next, ">:raw", "$ARGV[0]/next" or die $!;
    print {$next} $value;
    close $next or die $!;
  ' "$tmp"; then
    rm -rf -- "$tmp"
    FM_BACKLOG_TRANSITION_ERROR="could not decode the task body of $id"
    return 1
  fi
  if cmp -s "$tmp/prior" "$tmp/next"; then
    rm -rf -- "$tmp"
    "$@"
    return $?
  fi
  if ! fm_backlog_mutate "$data" update "$id" --body-file "$tmp/next"; then
    rm -rf -- "$tmp"
    return 1
  fi
  "$@"
  status=$?
  if [ "$status" -ne 0 ]; then
    saved_error=$FM_BACKLOG_TRANSITION_ERROR
    if fm_backlog_row_probe "$data" "$id"; then
      if [ -n "$prior_state" ] && [ "$prior_state" != "$target_state" ] \
        && [ "$FM_BACKLOG_ROW_STATE $FM_BACKLOG_ROW_HOLD_KIND" = "$prior_row" ]; then
        if fm_backlog_mutate "$data" update "$id" --body-file "$tmp/prior"; then
          FM_BACKLOG_TRANSITION_ERROR=$saved_error
        else
          FM_BACKLOG_TRANSITION_ERROR="${saved_error:+$saved_error; }could not restore prior drop provenance: $FM_BACKLOG_TRANSITION_ERROR"
        fi
      else
        FM_BACKLOG_TRANSITION_ERROR="${saved_error:+$saved_error; }prior drop provenance was not restored: new work applied or the row changed"
      fi
    else
      FM_BACKLOG_TRANSITION_ERROR="${saved_error:+$saved_error; }prior drop provenance was not restored: restart outcome could not be verified (${FM_BACKLOG_ROW_ERROR:-$FM_BACKLOG_ROW_RESULT})"
    fi
  fi
  rm -rf -- "$tmp"
  return "$status"
}

fm_backlog_start() {  # <data-dir> <id>
  fm_backlog_new_work_transition "$1" "$2" in_flight fm_backlog_mutate "$1" start "$2"
}

# tasks-axi takes a --pr link only as a canonical GitHub or Forgejo pull request
# and refuses anything else, so a Gerrit change URL is recorded on the row as a
# note instead. The subshell keeps the parse from overwriting a caller's
# FM_PR_* identity.
fm_backlog_pr_is_gerrit_change() {  # <url>
  ( fm_pr_url_parse "$1" && [ "$FM_PR_PROVIDER" = gerrit ] )
}

fm_backlog_done() {  # <data-dir> <id> [flag...]
  local data=$1 id=$2 arg previous_arg=''
  local -a done_args=()
  shift 2
  for arg in "$@"; do
    if [ "$previous_arg" = --pr ] && fm_backlog_pr_is_gerrit_change "$arg"; then
      done_args[${#done_args[@]}-1]=--note
      done_args+=("Gerrit change $arg")
    else
      done_args+=("$arg")
    fi
    previous_arg=$arg
  done
  fm_backlog_mutate "$data" "done" "$id" "${done_args[@]+"${done_args[@]}"}" || return $?
  fm_backlog_unblock_dependents "$data" "$id" >&2
  return 0
}

# A finished item stops blocking the items that waited on it. Every Firstmate route that
# moves an item to Done calls this once the move succeeded: fm_backlog_done above
# (teardown and every other transition), bin/fm-tasks-axi.sh done/close and its typed
# public-followup completions, and bin/fm-captain-hold.sh answer, withdraw and reconcile
# close. A raw tasks-axi done does not. tasks-axi keeps a
# blocked-by edge after its blocker is done, so the edge is read from each item's
# stored `deps` field (the `blocked_by` view already hides a done blocker) and cleared
# with tasks-axi's own `unblock <dependent> --by <id>`. An edge naming another,
# unfinished blocker is untouched: only the finished id is removed. Prints one
# `unblocked: <dependent> no longer waits on <id>; ...` line per cleared edge (it ends
# with the dependent's remaining blocked-by ids, or says no stored blocked-by edge
# remains; that is the stored edge list only, never a readiness claim, because a state or
# hold can still keep the dependent from dispatch) and one
# `actionable:` line per failure, on stdout; callers send it to stderr. Always returns
# 0, because the item is already done and a clear that failed is repaired by the next
# completion or by running `tasks-axi unblock` by hand; it leaves
# FM_BACKLOG_TRANSITION_ERROR empty.
fm_backlog_unblock_dependents() {  # <data-dir> <id>
  local data=$1 id=$2 out line dep deps rest cleared=0 listed=0 left edge
  out=$(fm_backlog_row_list "$data" --fields deps --limit 100000) && listed=1
  if [ "$listed" = 0 ]; then
    printf 'actionable: %s is done, but the items it blocked could not be listed (%s); clear them with tasks-axi unblock <item> --by %s\n' \
      "$id" "$(printf '%s\n' "$out" | sed -n '1p')" "$id"
    FM_BACKLOG_TRANSITION_ERROR=
    return 0
  fi
  while IFS= read -r line; do
    case "$line" in '  '[!\ ]*) ;; *) continue ;; esac
    line=${line#  }
    dep=${line%%,*}
    case "$dep" in '"'*'"') dep=${dep#\"}; dep=${dep%\"} ;; esac
    case "$line" in
      *'"') rest=${line%\"}; deps=${rest##*,\"} ;;
      *) deps=${line##*,} ;;
    esac
    case ",$deps," in *",blocked-by:$id,"*) ;; *) continue ;; esac
    [ "$dep" != "$id" ] || continue
    if fm_backlog_mutate "$data" unblock "$dep" --by "$id"; then
      left=
      for edge in ${deps//,/ }; do
        case "$edge" in "blocked-by:$id") ;; blocked-by:*) left="$left${left:+,}${edge#blocked-by:}" ;; esac
      done
      if [ -n "$left" ]; then
        printf 'unblocked: %s no longer waits on %s; it still waits on %s\n' "$dep" "$id" "$left"
      else
        printf 'unblocked: %s no longer waits on %s; no stored blocked-by edge remains\n' "$dep" "$id"
      fi
      cleared=$((cleared + 1))
    else
      printf 'actionable: %s is done, but %s could not be unblocked (%s); run tasks-axi unblock %s --by %s\n' \
        "$id" "$dep" "$FM_BACKLOG_TRANSITION_ERROR" "$dep" "$id"
    fi
  done <<< "$out"
  FM_BACKLOG_TRANSITION_ERROR=
  return 0
}

fm_backlog_row_artifact_supported() {
  local id=$1 flag=${2:-} value=${3:-}
  case "$flag" in
    --pr) ! fm_backlog_pr_is_gerrit_change "$value" ;;
    --report) [ "$value" = "data/$id/report.md" ] ;;
    *) return 1 ;;
  esac
}

# Keep a captain-held row open across the removal of the work record that
# discovered it: record the finished work's deliverable as one line at the end
# of the task body (a line already present is left alone), preserve supported
# artifacts on the row, and return it to Queued, the conventional post-cleanup
# shape for an open captain call.
# bin/fm-fleet-snapshot.sh classifies that retained hold from its structured
# fields; only bin/fm-captain-hold.sh answer resolves the call.
fm_backlog_retain() {  # <data-dir> <id> [flag...]
  local data authorized_data=$1 id=$2 out command_status previous_arg=''
  local arg deliverable='' line body new_body tmp
  local -a row_args=()
  if ! data=$(fm_backlog_data_absolute "$1"); then
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $1"
    return 1
  fi
  shift 2
  FM_BACKLOG_TRANSITION_ERROR=
  for arg in "$@"; do
    case "$previous_arg" in
      --report)
        deliverable="${deliverable:+$deliverable; }report $arg"
        if fm_backlog_row_artifact_supported "$id" --report "$arg"; then
          row_args=(--report "$arg")
        fi
        ;;
      --pr)
        if fm_backlog_row_artifact_supported "$id" --pr "$arg"; then
          deliverable="${deliverable:+$deliverable; }PR $arg"
          row_args=(--pr "$arg")
        else
          deliverable="${deliverable:+$deliverable; }Gerrit change $arg"
        fi
        ;;
      --note) deliverable="${deliverable:+$deliverable; }$arg" ;;
    esac
    previous_arg=$arg
  done
  if [ -n "$deliverable" ]; then
    out=$(fm_backlog_row_show "$data" "$id" --full)
    command_status=$?
    [ "$command_status" -ne 124 ] || FM_BACKLOG_ROW_SHOW_WEDGED=1
    if [ "$command_status" -ne 0 ]; then
      FM_BACKLOG_TRANSITION_ERROR=$(printf '%s\n' "$out" | sed -n '1p')
      [ -n "$FM_BACKLOG_TRANSITION_ERROR" ] \
        || FM_BACKLOG_TRANSITION_ERROR="tasks-axi show $id failed with no output"
      return "$command_status"
    fi
    # The leading quote selects a JSON-encoded bare string, which is exactly the
    # value an older JSON::PP rejects unless allow_nonref is asked for, so the
    # decoder below requests it rather than inheriting the local default. It then
    # writes bytes, because printing the decoded characters to a stream with no
    # :raw layer emits a codepoint at or below U+00FF as one latin-1 byte and
    # silently corrupts the body this rewrites.
    body=$(printf '%s\n' "$out" | sed -n 's/^  body: //p' | head -1 \
      | LC_ALL=C perl -MJSON::PP -e '
        local $/;
        my $shown = <STDIN>;
        $shown =~ s/\s+\z//;
        exit 0 if $shown eq "" || $shown eq "-";
        my $value = $shown =~ /\A"/
          ? JSON::PP->new->utf8->allow_nonref->decode($shown) : $shown;
        binmode STDOUT, ":raw";
        utf8::encode($value) if utf8::is_utf8($value);
        print $value unless $value eq "-";
      ') || {
      FM_BACKLOG_TRANSITION_ERROR="could not decode the task body of $id"
      return 1
    }
    line="Deliverable of the finished work: $deliverable"
    case $'\n'"$body"$'\n' in
      *$'\n'"$line"$'\n'*) ;;
      *)
        new_body=$line
        [ -z "$body" ] || new_body=$(printf '%s\n\n%s' "$body" "$line")
        tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-backlog-retain-body.XXXXXX") || {
          FM_BACKLOG_TRANSITION_ERROR="cannot stage the deliverable for $id"
          return 1
        }
        if ! printf '%s\n' "$new_body" > "$tmp"; then
          rm -f -- "$tmp"
          FM_BACKLOG_TRANSITION_ERROR="cannot stage the deliverable for $id"
          return 1
        fi
        if ! fm_backlog_mutate "$authorized_data" update "$id" --body-file "$tmp"; then
          rm -f -- "$tmp"
          return 1
        fi
        rm -f -- "$tmp"
        ;;
    esac
  fi
  if [ "${#row_args[@]}" -gt 0 ]; then
    fm_backlog_mutate "$authorized_data" update "$id" "${row_args[@]}" || return 1
  fi
  fm_backlog_mutate "$authorized_data" reopen "$id"
}

# The inverse of the deliverable line fm_backlog_retain records: the arguments the
# retained close handed to `tasks-axi done`, read from the first deliverable on
# the latest active "Deliverable of the finished work:" line of <decoded-body>. Sets
# FM_BACKLOG_RETAINED_CLOSE_ARGS, empty when the body names none.
fm_backlog_retained_close_args() {  # <decoded-body>
  local line item
  # shellcheck disable=SC2034 # Output global, read by the sourcing caller.
  FM_BACKLOG_RETAINED_CLOSE_ARGS=()
  line=$(printf '%s\n' "$1" | sed -n 's/^Deliverable of the finished work: //p' | tail -1)
  item=${line%%; *}
  case "$item" in
    '') ;;
    'report '*) FM_BACKLOG_RETAINED_CLOSE_ARGS=(--report "${item#report }") ;;
    'PR '*) FM_BACKLOG_RETAINED_CLOSE_ARGS=(--pr "${item#PR }") ;;
    'Gerrit change '*) FM_BACKLOG_RETAINED_CLOSE_ARGS=(--pr "${item#Gerrit change }") ;;
    *) FM_BACKLOG_RETAINED_CLOSE_ARGS=(--note "$item") ;;
  esac
}

# The canonical path of an existing path. Bootstrap and every lifecycle script
# call this several times per task record, and a perl process per call dominated
# a locked session start. A directory, and a regular file that is not itself a
# symlink, resolve in the shell with the same answer; anything else (a symlink
# or a path the shell cannot classify) still goes to realpath.
fm_backlog_canonical_existing() {  # <path>
  local path=$1 dir base resolved
  if [ -d "$path" ]; then
    resolved=$(CDPATH='' cd -P -- "$path" 2>/dev/null && pwd -P) && [ -n "$resolved" ] && {
      printf '%s' "$resolved"
      return 0
    }
  elif [ -e "$path" ] && [ ! -L "$path" ]; then
    dir=${path%/*}
    base=${path##*/}
    if [ "$dir" != "$path" ] && [ -n "$base" ]; then
      [ -n "$dir" ] || dir=/
      resolved=$(CDPATH='' cd -P -- "$dir" 2>/dev/null && pwd -P) && [ -n "$resolved" ] && {
        printf '%s/%s' "${resolved%/}" "$base"
        return 0
      }
    fi
  fi
  LC_ALL=C perl -MCwd=realpath -e '
    my $resolved = realpath($ARGV[0]);
    exit 1 unless defined $resolved;
    print $resolved;
  ' "$path" 2>/dev/null
}

fm_backlog_record_parent_authorized() {  # <path> <label> <root> [parent-only]
  local path=$1 label=$2 root=$3 parent_only=${4:-} parent base parent_resolved expected_path
  local path_resolved root_resolved root_prefix home_resolved final_matches=1
  parent=${path%/*}
  [ "$parent" != "$path" ] || parent=.
  base=${path##*/}
  root_resolved=$(fm_backlog_canonical_existing "$root") || {
    FM_BACKLOG_TRANSITION_ERROR="$label authorized directory cannot be resolved at $root"
    return 1
  }
  [ -d "$root_resolved" ] || {
    FM_BACKLOG_TRANSITION_ERROR="$label authorized directory is not a directory at $root"
    return 1
  }
  if [ -n "${FM_HOME:-}" ]; then
    case "$root" in
      "$FM_HOME"|"$FM_HOME"/*)
        home_resolved=$(fm_backlog_canonical_existing "$FM_HOME") || {
          FM_BACKLOG_TRANSITION_ERROR="$label home directory cannot be resolved at $FM_HOME"
          return 1
        }
        case "$root_resolved" in
          "$home_resolved"|"$home_resolved"/*) ;;
          *)
            FM_BACKLOG_TRANSITION_ERROR="$label authorized directory resolves outside this home at $root"
            return 1
            ;;
        esac
        ;;
    esac
  fi
  parent_resolved=$(fm_backlog_canonical_existing "$parent") || {
    FM_BACKLOG_TRANSITION_ERROR="$label parent directory cannot be resolved at $path"
    return 1
  }
  expected_path=${parent_resolved%/}/$base
  if [ -z "$parent_only" ] && { [ -e "$path" ] || [ -L "$path" ]; }; then
    path_resolved=$(fm_backlog_canonical_existing "$path") || {
      FM_BACKLOG_TRANSITION_ERROR="$label cannot be resolved at $path"
      return 1
    }
    [ "$path_resolved" = "$expected_path" ] || final_matches=0
  else
    path_resolved=$expected_path
  fi
  root_prefix=${root_resolved%/}/
  case "$path_resolved" in
    "$root_prefix"*) ;;
    *)
      FM_BACKLOG_TRANSITION_ERROR="$label resolves outside its authorized directory at $path"
      return 1
      ;;
  esac
  if [ "$final_matches" != 1 ]; then
    FM_BACKLOG_TRANSITION_ERROR="$label resolves through a different final path at $path"
    return 1
  fi
}

fm_backlog_record_present() {
  local path=$1 label=${2:-record} root=$3
  fm_backlog_record_parent_authorized "$path" "$label" "$root" || return 1
  if [ ! -f "$path" ]; then
    FM_BACKLOG_TRANSITION_ERROR="$label is not a regular file at $path"
    return 1
  fi
  return 0
}

fm_backlog_record_remove() {
  local path=$1 label=$2 root=$3
  fm_backlog_record_parent_authorized "$path" "$label" "$root" || return 1
  if [ -e "$path" ] || [ -L "$path" ]; then
    fm_backlog_record_present "$path" "$label" "$root" || return 1
  fi
  if ! rm -f "$path" 2>/dev/null || [ -e "$path" ] || [ -L "$path" ]; then
    FM_BACKLOG_TRANSITION_ERROR="$label could not be removed at $path"
    return 1
  fi
  return 0
}

# Whether the operating system would let this process delete the directory
# entry at <path> itself (a link is judged as the link, not its target),
# decided without writing or removing anything: on macOS, faccessat(2) with
# _DELETE_OK and AT_SYMLINK_NOFOLLOW, which applies the directory permissions,
# sticky-bit ownership, file and directory flags and access-control entries
# that rm -f meets; elsewhere, the directory's write and search permission, the
# sticky-bit ownership rule, and the Linux immutable and append-only attributes
# of the entry and its directory. An absent path passes.
# It refuses on doubt: a host without python3, a check that cannot complete, or
# on Linux an entry or directory that cannot be opened or whose attributes
# cannot be read fails, so the caller refuses before its first mutation. Two
# answers are not doubt: a symbolic link carries no such attributes of its own
# (only its directory's are read), and a filesystem that keeps no attributes
# (ENOTTY, EOPNOTSUPP, ENOSYS) cannot hold either one. A cause the checks do not
# cover passes, and the removal itself still refuses it.
fm_backlog_path_deletable() {  # <path>
  local rc=0
  { [ -e "$1" ] || [ -L "$1" ]; } || return 0
  command -v python3 >/dev/null 2>&1 || return 1
  python3 -I -c '
import ctypes, ctypes.util, os, stat, sys
path = sys.argv[1]
parent = os.path.dirname(path) or "."
if sys.platform == "darwin":
    libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
    sys.exit(0 if libc.faccessat(-2, os.fsencode(path), 1 << 12, 0x20) == 0 else 3)
if not os.access(parent, os.W_OK | os.X_OK):
    sys.exit(3)
info, pinfo, euid = os.lstat(path), os.stat(parent), os.geteuid()
if pinfo.st_mode & stat.S_ISVTX and euid not in (0, info.st_uid, pinfo.st_uid):
    sys.exit(3)
if sys.platform.startswith("linux"):
    import errno, fcntl
    unsupported = {errno.ENOTTY, errno.EOPNOTSUPP, errno.ENOTSUP, errno.ENOSYS}
    targets = [(parent, 0)]
    if not stat.S_ISLNK(info.st_mode):
        targets.insert(0, (path, getattr(os, "O_NOFOLLOW", 0)))
    for target, nofollow in targets:
        try:
            fd = os.open(target, os.O_RDONLY | os.O_NONBLOCK | nofollow)
        except OSError:
            sys.exit(3)
        flags = ctypes.c_long(0)
        try:
            fcntl.ioctl(fd, 0x80086601, flags)
        except OSError as err:
            if err.errno not in unsupported:
                sys.exit(3)
            flags.value = 0
        finally:
            os.close(fd)
        if flags.value & (0x10 | 0x20):
            sys.exit(3)
sys.exit(0)
' "$1" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ]
}

# Whether fm_backlog_record_remove would remove <path> now, decided without
# writing or removing anything, so a caller can refuse before its first
# mutation: absent, or an authorized regular file that fm_backlog_path_deletable
# says the operating system lets this process delete.
fm_backlog_record_removable() {  # <path> <label> <root>
  local path=$1 label=$2 root=$3
  fm_backlog_record_parent_authorized "$path" "$label" "$root" || return 1
  { [ -e "$path" ] || [ -L "$path" ]; } || return 0
  fm_backlog_record_present "$path" "$label" "$root" || return 1
  fm_backlog_path_deletable "$path" && return 0
  FM_BACKLOG_TRANSITION_ERROR="$label could not be removed at $path"
  return 1
}

fm_backlog_record_publish() {
  local source=$1 target=$2 label=$3 root=$4
  fm_backlog_record_present "$source" "$label staged record" "$root" || return 1
  fm_backlog_record_parent_authorized "$target" "$label target" "$root" || return 1
  if [ -e "$target" ] || [ -L "$target" ]; then
    fm_backlog_record_present "$target" "$label target" "$root" || return 1
  fi
  if ! mv -f "$source" "$target" 2>/dev/null || ! fm_backlog_record_present "$target" "$label" "$root"; then
    [ -n "$FM_BACKLOG_TRANSITION_ERROR" ] \
      || FM_BACKLOG_TRANSITION_ERROR="$label publication failed at $target"
    return 1
  fi
  return 0
}

fm_backlog_meta_spawn_gen() {
  local meta=$1 state=$2 count value
  FM_BACKLOG_META_SPAWN_GEN=
  fm_backlog_record_present "$meta" "task record" "$state" || return 1
  count=$(LC_ALL=C awk -F= '$1 == "spawn_gen" { count++ } END { print count + 0 }' "$meta" 2>/dev/null) || {
    FM_BACKLOG_TRANSITION_ERROR="unreadable spawn generation in task record $meta"
    return 1
  }
  if [ "$count" -ne 1 ]; then
    FM_BACKLOG_TRANSITION_ERROR="task record $meta has $count spawn generation fields; exactly one is required"
    return 1
  fi
  value=$(LC_ALL=C awk -F= '$1 == "spawn_gen" { sub(/^[^=]*=/, ""); print }' "$meta" 2>/dev/null) || {
    FM_BACKLOG_TRANSITION_ERROR="unreadable spawn generation in task record $meta"
    return 1
  }
  case "$value" in
    ''|.*|*[!A-Za-z0-9._-]*)
      FM_BACKLOG_TRANSITION_ERROR="invalid spawn generation in task record $meta"
      return 1
      ;;
  esac
  FM_BACKLOG_META_SPAWN_GEN=$value
}

# The same incarnation, read for a caller that only needs to notice a CHANGE.
# A record predating the field carries no incarnation to compare, so it yields
# an empty value and proceeds instead of refusing; comparing that empty value
# across a wait still catches a record that gained, lost, or altered one. An
# ambiguous or unreadable field is still an error, because a record that cannot
# name one exact incarnation cannot be compared at all.
fm_backlog_meta_spawn_gen_optional() {  # <meta> <state>
  local meta=$1 state=$2 count
  FM_BACKLOG_META_SPAWN_GEN=
  fm_backlog_record_present "$meta" "task record" "$state" || return 1
  count=$(LC_ALL=C awk -F= '$1 == "spawn_gen" { count++ } END { print count + 0 }' "$meta" 2>/dev/null) || {
    FM_BACKLOG_TRANSITION_ERROR="unreadable spawn generation in task record $meta"
    return 1
  }
  [ "$count" -ne 0 ] || return 0
  fm_backlog_meta_spawn_gen "$meta" "$state"
}

fm_backlog_row_dispatchable() {
  case "$1" in
    in_flight\ no\ no|queued\ no\ no) return 0 ;;
    *) return 1 ;;
  esac
}

# Replacement admission is read-only and shared by control's pre-stop check and
# spawn's launch/commit checks. Reconciliation restores an existing instruction
# owner, not permission to advance the task: only an In-flight row qualifies,
# and no hold, dependency, or row transition is ever changed.
fm_backlog_relaunch_admission() {  # <config> <data> <kind> <id> <reconcile-only: 0|1>
  local config=$1 data=$2 kind=$3 id=$4 reconcile=$5 gate_status
  FM_BACKLOG_TRANSITION_ERROR=
  if fm_backlog_transition_applies "$config" "$data" "$kind"; then
    if ! fm_backlog_row_probe "$data" "$id"; then
      FM_BACKLOG_TRANSITION_ERROR="backlog item $id could not be read ($FM_BACKLOG_ROW_RESULT: $FM_BACKLOG_ROW_ERROR)"
      return 1
    fi
    if [ "$reconcile" = 1 ]; then
      case "$FM_BACKLOG_ROW_STATE" in
        in_flight\ no\ no|in_flight\ yes\ no|in_flight\ no\ yes|in_flight\ yes\ yes) return 0 ;;
      esac
      FM_BACKLOG_TRANSITION_ERROR="reconciliation-only recovery requires an existing In-flight backlog item; $id reads $FM_BACKLOG_ROW_STATE"
    elif fm_backlog_row_dispatchable "$FM_BACKLOG_ROW_STATE"; then
      return 0
    else
      FM_BACKLOG_TRANSITION_ERROR="backlog item $id is not dispatchable in state $FM_BACKLOG_ROW_STATE"
    fi
    return 1
  else
    gate_status=$?
    [ "$gate_status" != 2 ] || return 1
    [ "$reconcile" = 1 ] || return 0
    FM_BACKLOG_TRANSITION_ERROR="reconciliation-only recovery requires a readable automatic backlog ($FM_BACKLOG_TRANSITION_SKIP)"
    return 1
  fi
}

fm_backlog_dispatch_transition() {
  local meta=$1 data=$2 id=$3 state=$4 row row_status
  fm_backlog_record_present "$meta" "task record" "$state" || return 1
  fm_backlog_row_probe "$data" "$id"
  row_status=$?
  if [ "$row_status" -ne 0 ]; then
    if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
      FM_BACKLOG_TRANSITION_ERROR="backlog item $id vanished before dispatch commit"
    else
      FM_BACKLOG_TRANSITION_ERROR=$FM_BACKLOG_ROW_ERROR
    fi
    return "$row_status"
  fi
  row=$FM_BACKLOG_ROW_STATE
  if ! fm_backlog_row_dispatchable "$row"; then
    FM_BACKLOG_TRANSITION_ERROR="backlog item $id is not dispatchable in state $row"
    return 1
  fi
  case "$row" in
    in_flight\ no\ no) fm_backlog_new_work_transition "$data" "$id" in_flight : ;;
    queued\ no\ no) fm_backlog_start "$data" "$id" ;;
  esac
}

fm_backlog_dispatch_rollback() {
  local meta=$1 busy_script=$2 state=$3 id=$4 gen=$5 failed=0
  fm_backlog_record_remove "$meta" "provisional task record" "$state" || failed=1
  if [ -n "$gen" ]; then
    "$busy_script" retire "$state" "$id" --gen "$gen" >/dev/null 2>&1 || failed=1
    if [ -e "$state/$id.busy-state" ] || [ -L "$state/$id.busy-state" ] \
       || [ -e "$state/$id.busy-gen" ] || [ -L "$state/$id.busy-gen" ]; then
      failed=1
    fi
  fi
  if [ "$failed" -ne 0 ]; then
    FM_BACKLOG_TRANSITION_ERROR="failed-dispatch cleanup did not remove both task and busy records for $id"
    return 1
  fi
  return 0
}

fm_backlog_close_transition() {
  local meta=$1 marker=$2 data=$3 id=$4 state=$5
  shift 5
  [ -z "$meta" ] || fm_backlog_record_remove "$meta" "task record" "$state" || return 1
  fm_backlog_done "$data" "$id" "$@" || return 1
  fm_backlog_record_remove "$marker" "pending-close record" "$state"
}

# The captain-held twin of the close transition: same record, same ordering,
# `reopen` with the deliverable recorded instead of `done`.
fm_backlog_retain_transition() {
  local meta=$1 marker=$2 data=$3 id=$4 state=$5
  shift 5
  [ -z "$meta" ] || fm_backlog_record_remove "$meta" "task record" "$state" || return 1
  fm_backlog_retain "$data" "$id" "$@" || return 1
  fm_backlog_record_remove "$marker" "pending-close record" "$state"
}

fm_backlog_atomic_transition() {
  local operation=$1
  shift
  case "$operation" in
    publish) fm_backlog_record_publish "$@" ;;
    remove) fm_backlog_record_remove "$@" ;;
    dispatch) fm_backlog_dispatch_transition "$@" ;;
    rollback) fm_backlog_dispatch_rollback "$@" ;;
    close) fm_backlog_close_transition "$@" ;;
    retain) fm_backlog_retain_transition "$@" ;;
    *) FM_BACKLOG_TRANSITION_ERROR="unknown backlog atomic transition $operation"; return 2 ;;
  esac
}

fm_backlog_close_marker_path() {  # <state-dir> <id>
  printf '%s/%s.backlog-close\n' "$1" "$2"
}

fm_backlog_close_marker_validate() {  # <marker-path> <authorized-data-dir> <expected-id> <state-dir>
  local marker=$1 authorized_data data_resolved expected_id=$3 state=$4
  local id='' data='' marker_spawn_gen='' cleanup_incomplete=0 mode=close line raw_bytes arg_value
  local url_tail url_authority url_path url_host url_port host_rest host_label host_valid
  local percent_tail percent_valid
  local id_count=0 data_count=0 spawn_gen_count=0 cleanup_incomplete_count=0 mode_count=0
  local args=()
  FM_BACKLOG_CLOSE_VALIDATED_ID=
  FM_BACKLOG_CLOSE_VALIDATED_DATA=
  FM_BACKLOG_CLOSE_VALIDATED_SPAWN_GEN=
  FM_BACKLOG_CLOSE_VALIDATED_CLEANUP_INCOMPLETE=0
  FM_BACKLOG_CLOSE_VALIDATED_MODE=close
  FM_BACKLOG_CLOSE_VALIDATED_ARGS=()
  fm_backlog_record_present "$marker" "pending-close record" "$state" || return 1
  raw_bytes=$(fm_backlog_bytes_of_file "$marker" 2>/dev/null) || {
    FM_BACKLOG_TRANSITION_ERROR="unreadable pending-close record $marker"
    return 1
  }
  if ! fm_backlog_control_bytes_valid 1 "$raw_bytes"; then
    FM_BACKLOG_TRANSITION_ERROR="invalid control byte in pending-close record $marker"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      id=*) id=${line#id=}; id_count=$((id_count + 1)) ;;
      data=*) data=${line#data=}; data_count=$((data_count + 1)) ;;
      spawn_gen=*) marker_spawn_gen=${line#spawn_gen=}; spawn_gen_count=$((spawn_gen_count + 1)) ;;
      cleanup_incomplete=*) cleanup_incomplete=${line#cleanup_incomplete=}; cleanup_incomplete_count=$((cleanup_incomplete_count + 1)) ;;
      mode=*) mode=${line#mode=}; mode_count=$((mode_count + 1)) ;;
      arg=*) args+=("${line#arg=}") ;;
      *) FM_BACKLOG_TRANSITION_ERROR="unreadable pending-close record $marker"; return 1 ;;
    esac
  done < "$marker"
  if [ "$mode_count" -gt 1 ]; then
    FM_BACKLOG_TRANSITION_ERROR="unreadable pending-close record $marker"
    return 1
  fi
  case "$mode" in
    close|retain) ;;
    *)
      FM_BACKLOG_TRANSITION_ERROR="invalid transition mode in pending-close record $marker"
      return 1
      ;;
  esac
  case "$id" in
    ''|.*|*[!A-Za-z0-9._-]*)
      FM_BACKLOG_TRANSITION_ERROR="invalid task identity in pending-close record $marker"
      return 1
      ;;
  esac
  if [ "$id_count" -ne 1 ] || [ "$id" != "$expected_id" ] \
     || [ "$data_count" -ne 1 ] || [ -z "$data" ] \
     || [ "$spawn_gen_count" -ne 1 ]; then
    FM_BACKLOG_TRANSITION_ERROR="unreadable pending-close record $marker"
    return 1
  fi
  case "$marker_spawn_gen" in
    ''|.*|*[!A-Za-z0-9._-]*)
      FM_BACKLOG_TRANSITION_ERROR="invalid spawn generation in pending-close record $marker"
      return 1
      ;;
  esac
  if [ "$cleanup_incomplete_count" -gt 1 ]; then
    FM_BACKLOG_TRANSITION_ERROR="unreadable pending-close record $marker"
    return 1
  fi
  case "$cleanup_incomplete" in
    0|1) ;;
    *)
      FM_BACKLOG_TRANSITION_ERROR="invalid cleanup state in pending-close record $marker"
      return 1
      ;;
  esac
  case "$data" in
    /*) ;;
    *) FM_BACKLOG_TRANSITION_ERROR="invalid data directory in pending-close record $marker"; return 1 ;;
  esac
  case "$data" in
    */../*|*/..)
      FM_BACKLOG_TRANSITION_ERROR="invalid data directory in pending-close record $marker"
      return 1
      ;;
  esac
  authorized_data=$(fm_backlog_data_absolute "$2") || {
    FM_BACKLOG_TRANSITION_ERROR="authorized data directory cannot be resolved: $2"
    return 1
  }
  data_resolved=$(fm_backlog_data_absolute "$data") || {
    FM_BACKLOG_TRANSITION_ERROR="data directory in pending-close record cannot be resolved: $data"
    return 1
  }
  if [ "$data_resolved" != "$authorized_data" ]; then
    FM_BACKLOG_TRANSITION_ERROR="foreign data directory in pending-close record $marker"
    return 1
  fi
  case "${#args[@]}" in
    0) ;;
    2)
      case "${args[0]}" in
        --note)
          [ "${args[1]}" = "local%20main" ] || [ "${args[1]}" = dropped ] \
            || case "${args[1]}" in
              "preserved in bundle /"*", not landed") [ "${#args[1]}" -le 4096 ] ;;
              *) false ;;
            esac
          ;;
        --pr)
          arg_value=${args[1]}
          [ "${#arg_value}" -le 2048 ] \
            && case "$arg_value" in https://*) true ;; *) false ;; esac \
            && case "$arg_value" in
              *[[:space:]]*|*[!A-Za-z0-9:/?\&=._#%+~@-]*) false ;;
              *) true ;;
            esac \
            && {
              url_tail=${arg_value#https://}
              url_authority=${url_tail%%/*}
              url_path=${url_tail#*/}
              url_host=$url_authority
              url_port=
              case "$url_authority" in
                *:*) url_host=${url_authority%%:*}; url_port=${url_authority#*:} ;;
              esac
              [ "$url_path" != "$url_tail" ] \
                && case "$url_host" in
                  ''|[-.]*|*[-.]|*..*|*[!A-Za-z0-9.-]*) false ;;
                  *[A-Za-z0-9]*) true ;;
                  *) false ;;
                esac \
                && {
                  host_rest=$url_host
                  host_valid=1
                  while :; do
                    host_label=${host_rest%%.*}
                    case "$host_label" in ''|-*|*-) host_valid=0; break ;; esac
                    [ "$host_rest" = "$host_label" ] && break
                    host_rest=${host_rest#*.}
                  done
                  [ "$host_valid" = 1 ]
                } \
                && case "$url_authority" in
                  *:*) case "$url_port" in ''|*[!0-9]*|??????*) false ;; *) true ;; esac ;;
                  *) true ;;
                esac \
                && case "$url_path" in *[A-Za-z0-9]*) true ;; *) false ;; esac \
                && {
                  percent_tail=$url_path
                  percent_valid=1
                  while case "$percent_tail" in *%*) true ;; *) false ;; esac; do
                    percent_tail=${percent_tail#*%}
                    case "$percent_tail" in
                      [0-9A-Fa-f][0-9A-Fa-f]*) percent_tail=${percent_tail#??} ;;
                      *) percent_valid=0; break ;;
                    esac
                  done
                  [ "$percent_valid" = 1 ]
                }
            }
          ;;
        --report)
          arg_value=${args[1]}
          [ "${#arg_value}" -le 4096 ] \
            && [ -n "${arg_value// /}" ] \
            && case "$arg_value" in .|..|-*|/*|../*|*/../*|*/..) false ;; *) true ;; esac
          ;;
        *) false ;;
      esac || { FM_BACKLOG_TRANSITION_ERROR="invalid pending-close arguments in $marker"; return 1; }
      ;;
    *) FM_BACKLOG_TRANSITION_ERROR="invalid pending-close arguments in $marker"; return 1 ;;
  esac
  FM_BACKLOG_CLOSE_VALIDATED_ID=$id
  FM_BACKLOG_CLOSE_VALIDATED_DATA=$data_resolved
  FM_BACKLOG_CLOSE_VALIDATED_SPAWN_GEN=$marker_spawn_gen
  FM_BACKLOG_CLOSE_VALIDATED_CLEANUP_INCOMPLETE=$cleanup_incomplete
  FM_BACKLOG_CLOSE_VALIDATED_MODE=$mode
  FM_BACKLOG_CLOSE_VALIDATED_ARGS=("${args[@]+"${args[@]}"}")
}

# A leading `--retain` flag records the captain-held transition (`mode=retain`)
# instead of a close; the remaining flags are the same completion links either
# transition records.
fm_backlog_close_marker_stage() {  # <temporary-path> <id> <data-dir> <spawn-gen> <state-dir> <cleanup-incomplete: 0|1> [--retain] [flag...]
  local tmp=$1 id=$2 data spawn_gen=$4 state=$5 cleanup_incomplete=$6 arg previous_arg=''
  local mode=close serialized_args=()
  data=$(fm_backlog_data_absolute "$3") || {
    FM_BACKLOG_TRANSITION_ERROR="data directory cannot be resolved: $3"
    return 1
  }
  fm_backlog_record_parent_authorized "$tmp" "pending-close staging path" "$state" || return 1
  if [ -e "$tmp" ] || [ -L "$tmp" ]; then
    FM_BACKLOG_TRANSITION_ERROR="unsafe pending-close staging path $tmp"
    return 1
  fi
  case "$cleanup_incomplete" in
    0|1) ;;
    *) FM_BACKLOG_TRANSITION_ERROR="invalid pending-close cleanup state"; return 1 ;;
  esac
  shift 6
  if [ "${1:-}" = --retain ]; then
    mode=retain
    shift
  fi
  for arg in "$@"; do
    if [ "$previous_arg" = --note ] && [ "$arg" = "local main" ]; then
      serialized_args+=("local%20main")
    else
      serialized_args+=("$arg")
    fi
    previous_arg=$arg
  done
  {
    printf 'id=%s\n' "$id"
    printf 'data=%s\n' "$data"
    printf 'spawn_gen=%s\n' "$spawn_gen"
    printf 'cleanup_incomplete=%s\n' "$cleanup_incomplete"
    [ "$mode" = close ] || printf 'mode=%s\n' "$mode"
    for arg in "${serialized_args[@]+"${serialized_args[@]}"}"; do
      printf 'arg=%s\n' "$arg"
    done
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  fm_backlog_close_marker_validate "$tmp" "$data" "$id" "$state" \
    || { rm -f "$tmp"; return 1; }
}


fm_backlog_close_marker_mark_cleanup_incomplete() {  # <state-dir> <marker-path> <id> <data-dir> <spawn-gen> [flag...]
  local state=$1 marker=$2 id=$3 data=$4 spawn_gen=$5 tmp
  shift 5
  tmp="$state/.$id.backlog-close.${BASHPID:-$$}"
  fm_backlog_close_marker_stage "$tmp" "$id" "$data" "$spawn_gen" "$state" 1 "$@" || return 1
  fm_backlog_atomic_transition publish "$tmp" "$marker" "pending-close record" "$state" \
    || { rm -f "$tmp"; return 1; }
}

fm_backlog_close_marker_remove() {  # <marker-path> <state-dir>
  fm_backlog_atomic_transition remove "$1" "pending-close record" "$2"
}

fm_backlog_close_marker_clear() {  # <state-dir> <id>
  local marker
  marker=$(fm_backlog_close_marker_path "$1" "$2") || return 1
  fm_backlog_close_marker_remove "$marker" "$1"
}

# Opt-in fleet activity ledger (docs/fleet-ledger.md): record a close that just
# landed. <done-arg>... are the arguments the close handed to `tasks-axi done`,
# which name the evidence: a report, a merged PR, the captain's drop, a local
# main landing, or none. A close on a preserved bundle is none: it is not a
# landing, so it must not fall into the local main arm. The ledger writes a
# repeat of the same close once, so the direct teardown, its replay, and a
# proven `done` can each call this. A failed write never changes the caller's
# result.
fm_backlog_ledger_closed() {  # <state-dir> <config-dir> <id> [<done-arg>...]
  local state=$1 config=$2 id=$3 evidence pr=''
  shift 3
  [ -n "$config" ] && [ -e "$config/fleet-ledger" ] || return 0
  case "${1:-}:${2:-}" in
    --report:*) evidence=report ;;
    --pr:*) evidence=merged_pr; pr=$2 ;;
    --note:dropped) evidence=drop_file ;;
    --note:"preserved in bundle /"*", not landed") evidence=none ;;
    --note:*) evidence=local_main ;;
    *) evidence=none ;;
  esac
  FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config \
    "$_FM_BACKLOG_TRANSITION_LIB_DIR/fm-fleet-ledger.sh" closed "$id" "$evidence" "$pr" || true
}

# Replay one recorded close or retention. Returns 0 when the row is closed (or
# retained), the marker is stale, or an answer already closed a retained row,
# and 1 when marker validation or recovery fails. Validation completes before
# any meta or backlog mutation. A close that lands is recorded in the fleet
# ledger when the optional <config-dir> is given.
fm_backlog_close_marker_replay() {  # <state-dir> <marker-path> <authorized-data-dir> [<config-dir>]
  local state=$1 marker=$2 marker_name expected_id
  local id data marker_spawn_gen meta meta_spawn_gen row_state cleanup_incomplete mode
  local args=() mode_flags=()
  FM_BACKLOG_CLOSE_REPLAY_RESULT=noop
  fm_backlog_directory_present "$state" "state directory" || return 1
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  marker_name=${marker##*/}
  case "$marker_name" in
    *.backlog-close) expected_id=${marker_name%.backlog-close} ;;
    *) FM_BACKLOG_TRANSITION_ERROR="invalid pending-close record name $marker"; return 1 ;;
  esac
  fm_backlog_close_marker_validate "$marker" "$3" "$expected_id" "$state" || return 1
  id=$FM_BACKLOG_CLOSE_VALIDATED_ID
  data=$FM_BACKLOG_CLOSE_VALIDATED_DATA
  marker_spawn_gen=$FM_BACKLOG_CLOSE_VALIDATED_SPAWN_GEN
  cleanup_incomplete=$FM_BACKLOG_CLOSE_VALIDATED_CLEANUP_INCOMPLETE
  mode=$FM_BACKLOG_CLOSE_VALIDATED_MODE
  [ "$mode" = close ] || mode_flags=(--retain)
  args=("${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]+"${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]}"}")
  if [ "${args[0]-}" = --note ] && [ "${args[1]}" = "local%20main" ]; then
    args[1]="local main"
  fi
  meta="$state/$id.meta"
  if [ -e "$meta" ] || [ -L "$meta" ]; then
    if ! fm_backlog_record_present "$meta" "task record" "$state"; then
      FM_BACKLOG_TRANSITION_ERROR="unsafe interrupted task record at $meta"
      return 1
    fi
    fm_backlog_meta_spawn_gen "$meta" "$state" || return 1
    meta_spawn_gen=$FM_BACKLOG_META_SPAWN_GEN
    if [ "$meta_spawn_gen" != "$marker_spawn_gen" ]; then
      fm_backlog_close_marker_remove "$marker" "$state" || return 1
      FM_BACKLOG_CLOSE_REPLAY_RESULT=stale
      return 0
    fi
    fm_backlog_close_marker_mark_cleanup_incomplete "$state" "$marker" "$id" "$data" \
      "$marker_spawn_gen" "${mode_flags[@]+"${mode_flags[@]}"}" "${args[@]+"${args[@]}"}" \
      || return 1
    cleanup_incomplete=1
    fm_backlog_atomic_transition remove "$meta" "the interrupted task record" "$state" \
      || return 1
  fi
  if fm_backlog_row_probe "$data" "$id"; then
    row_state=$FM_BACKLOG_ROW_STATE
    if [ "${row_state%% *}" != "done" ] && [ "$FM_BACKLOG_ROW_HOLD_KIND" = captain ]; then
      mode=retain
    elif [ "${row_state%% *}" != "done" ]; then
      if [ "$mode" = retain ] && [ "${args[0]-}" = --report ] \
        && ! fm_backlog_row_artifact_supported "$id" "${args[@]}"; then
        args=()
      fi
      mode=close
    fi
  else
    if [ "$FM_BACKLOG_ROW_RESULT" != not_found ]; then
      FM_BACKLOG_TRANSITION_ERROR=$FM_BACKLOG_ROW_ERROR
      return 1
    fi
    row_state=
  fi
  case "$row_state" in
    done\ *)
      if [ "$mode" = retain ]; then
        # The captain's answer closed the row before this replay; the retained
        # transition owes it nothing more than retiring the record.
        fm_backlog_close_marker_remove "$marker" "$state" || return 1
        FM_BACKLOG_CLOSE_REPLAY_RESULT=answered
        return 0
      fi
      if fm_backlog_atomic_transition close '' "$marker" "$data" "$id" "$state" \
          "${args[@]+"${args[@]}"}"; then
        fm_backlog_ledger_closed "$state" "${4:-}" "$id" "${args[@]+"${args[@]}"}"
        if [ "$cleanup_incomplete" = 1 ]; then
          FM_BACKLOG_CLOSE_REPLAY_RESULT=closed_incomplete
        else
          FM_BACKLOG_CLOSE_REPLAY_RESULT=closed
        fi
        return 0
      fi
      return 1
      ;;
    '')
      fm_backlog_close_marker_remove "$marker" "$state" || return 1
      FM_BACKLOG_CLOSE_REPLAY_RESULT=stale
      return 0
      ;;
  esac
  if fm_backlog_atomic_transition "$mode" '' "$marker" "$data" "$id" "$state" \
      "${args[@]+"${args[@]}"}"; then
    if [ "$mode" = retain ]; then
      if [ "$cleanup_incomplete" = 1 ]; then
        FM_BACKLOG_CLOSE_REPLAY_RESULT=retained_incomplete
      else
        FM_BACKLOG_CLOSE_REPLAY_RESULT=retained
      fi
    else
      fm_backlog_ledger_closed "$state" "${4:-}" "$id" "${args[@]+"${args[@]}"}"
      if [ "$cleanup_incomplete" = 1 ]; then
        FM_BACKLOG_CLOSE_REPLAY_RESULT=closed_incomplete
      else
        FM_BACKLOG_CLOSE_REPLAY_RESULT=closed
      fi
    fi
    return 0
  fi
  return 1
}
