#!/usr/bin/env bash
# fm-disk-floor-lib.sh - the single owner of the free-disk floor: how many whole
# GiB are free on the volume that holds a path, and whether a heavy step may
# start.
#
# A nearly full volume makes every new worker, pipeline run and stack worse, so
# a NEW heavy step starts only while the volume holds at least the floor.
# docs/configuration.md "Disk free floor" is the operator reference.
#
# Sourced or executed:
#   fm-disk-floor-lib.sh free <path>
#       Prints the whole GiB free on the volume holding <path>. Exits 1 with no
#       output when the meter cannot be read.
#   fm-disk-floor-lib.sh floor [<config-dir>]
#       Prints the floor in GiB. Exits 2 when config/disk-free-floor is malformed.
#   fm-disk-floor-lib.sh warn-floor [<config-dir>]
#       Prints the early-warning floor in GiB (default 50). Exits 2 when
#       config/disk-warn-floor is malformed.
#   fm-disk-floor-lib.sh admit <step> <path> [<config-dir>] [<task-id>]
#       Decides one start. <step> names what starts (spawn, pipeline or stack; bin/fm-stack-start.sh
#       is the stack caller),
#       <path> is where its bytes will land, and <config-dir> defaults to
#       FM_CONFIG_OVERRIDE, else $FM_HOME/config (FM_HOME defaults to the checkout
#       holding this script). The exit status is 0 when the
#       step is admitted, 75 when it is deferred, and 2 when config/disk-free-floor
#       or config/disk-warn-floor is malformed.
#
# Measurement: `df -Pk <path>` on the nearest existing ancestor of <path>, so a
# copy that does not exist yet is measured on the volume it will be created on.
# The available kilobytes are divided by 1048576 in integer arithmetic, which is
# the 1,024-based whole-GiB figure `df -g` prints on macOS, rounded down; the
# POSIX flags also work on Linux, where GNU df has no -g and rounds up. df reads
# the volume of <path> itself, so on macOS that is the Data volume and on Linux
# the filesystem holding <path>.
#
# Floor: 20 GiB. config/disk-free-floor overrides it with one line holding a
# positive whole number of GiB of at most six digits, surrounding blanks allowed.
# An absent file means 20. Any other content refuses the start (exit 2) and names
# the file; a malformed floor is never guessed and never defers, because retrying
# a deferral cannot repair it.
#
# Early-warning floor: 50 GiB. config/disk-warn-floor overrides it with the same
# positive-integer syntax. When free space is at or above the hard floor but
# below the early-warning floor, `admit` still admits (exit 0), prints one
# `warning:` line to stderr, and records one `disk-free-floor` warn event in
# place of the allow event.
#
# Deferral: below the floor `admit` prints one `deferred:` line naming the free
# GiB, the floor, the path measured and the config file, and returns 75. The
# caller's queued task, if any, stays queued and is dispatched again; 75 is never
# a failure.
#
# Unreadable meter: when df fails or prints nothing usable, `admit` admits the
# step, prints one `warning:` line, and records a warn event. An unreadable
# meter must not stop recovery.
#
# Every decision is recorded through bin/fm-guard-event.sh as guard
# `disk-free-floor` (deny below the floor, warn on an unreadable meter or below
# the early-warning floor, allow otherwise); that writer is best effort and never changes the verdict.
#
# Exempt by construction, because this library is called only where NEW work
# starts: a relaunch of an existing worker (same copy, nothing allocated) and
# every teardown or cleanup path never call it, because recovering a dead worker
# and freeing space are what a full disk needs.
#
# No side effects on source.

FM_DISK_FLOOR_DEFAULT_GIB=20
FM_DISK_WARN_DEFAULT_GIB=50
# shellcheck disable=SC2034 # read by callers after sourcing.
FM_DISK_FLOOR_DEFER_EXIT=75

# Whole GiB free on the volume holding <path>; empty and nonzero when unreadable.
fm_disk_floor_free_gib() { # <path>
  local path=$1 probe line avail
  [ -n "$path" ] || return 1
  probe=$path
  while [ ! -e "$probe" ] && [ "$probe" != "/" ] && [ "$probe" != "." ]; do
    case "$probe" in
      */*) probe=${probe%/*}; [ -n "$probe" ] || probe=/ ;;
      *) probe=. ;;
    esac
  done
  # df's own status decides: a pipe would report the last stage's status, so a df
  # that printed a table and then failed would be read as a measurement.
  line=$(df -Pk "$probe" 2>/dev/null) || return 1
  line=${line##*$'\n'}
  # shellcheck disable=SC2086 # split the df columns on purpose.
  set -- $line
  [ "$#" -ge 4 ] || return 1
  avail=$4
  case "$avail" in
    '' | *[!0-9]*) return 1 ;;
  esac
  # Strip leading zeros so bash does not read the count as octal.
  while [ "${#avail}" -gt 1 ] && [ "${avail#0}" != "$avail" ]; do avail=${avail#0}; done
  printf '%s\n' $((avail / 1048576))
}

# Shared positive-integer GiB file reader. Sets FM_DISK_PARSED_GIB or
# FM_DISK_PARSED_ERROR (returns 2).
fm_disk_floor_parse_file() { # <file> <default-gib>
  local file=$1 default_gib=$2 line value
  FM_DISK_PARSED_GIB=$default_gib
  FM_DISK_PARSED_ERROR=
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    return 0
  fi
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    FM_DISK_PARSED_ERROR="$file is not a readable regular file"
    return 2
  fi
  value=
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    if [ -n "$value" ]; then
      FM_DISK_PARSED_ERROR="$file holds more than one line; it must hold one positive whole number of GiB"
      return 2
    fi
    value=$line
  done <"$file"
  case "$value" in
    '' | *[!0-9]* | 0* | ???????*)
      FM_DISK_PARSED_ERROR="$file must hold one positive whole number of GiB of at most six digits, with no leading zero (got '${value:-nothing}')"
      return 2
      ;;
  esac
  FM_DISK_PARSED_GIB=$value
}

# Sets FM_DISK_FLOOR_GIB and FM_DISK_FLOOR_FILE; on a malformed file returns 2
# with FM_DISK_FLOOR_ERROR set.
fm_disk_floor_read() { # [<config-dir>]
  local config=${1:-} home
  if [ -z "$config" ]; then
    home=${FM_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)}
    config=${FM_CONFIG_OVERRIDE:-$home/config}
  fi
  FM_DISK_FLOOR_FILE="$config/disk-free-floor"
  FM_DISK_FLOOR_ERROR=
  if ! fm_disk_floor_parse_file "$FM_DISK_FLOOR_FILE" "$FM_DISK_FLOOR_DEFAULT_GIB"; then
    FM_DISK_FLOOR_ERROR=$FM_DISK_PARSED_ERROR
    return 2
  fi
  FM_DISK_FLOOR_GIB=$FM_DISK_PARSED_GIB
}

# Sets FM_DISK_WARN_GIB and FM_DISK_WARN_FILE; on a malformed file returns 2
# with FM_DISK_WARN_ERROR set.
fm_disk_floor_read_warn() { # [<config-dir>]
  local config=${1:-} home
  if [ -z "$config" ]; then
    home=${FM_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)}
    config=${FM_CONFIG_OVERRIDE:-$home/config}
  fi
  FM_DISK_WARN_FILE="$config/disk-warn-floor"
  FM_DISK_WARN_ERROR=
  if ! fm_disk_floor_parse_file "$FM_DISK_WARN_FILE" "$FM_DISK_WARN_DEFAULT_GIB"; then
    FM_DISK_WARN_ERROR=$FM_DISK_PARSED_ERROR
    return 2
  fi
  FM_DISK_WARN_GIB=$FM_DISK_PARSED_GIB
}

fm_disk_floor_event() { # <deny|warn|allow> <task-id> [<source-ok>]
  local script_dir
  script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || return 0
  [ -x "$script_dir/fm-guard-event.sh" ] || return 0
  "$script_dir/fm-guard-event.sh" disk-free-floor "$1" ${2:+--task "$2"} \
    ${3:+--source-ok "$3"} >/dev/null 2>&1 || true
}

# Decide one start; see the header.
fm_disk_floor_admit() { # <step> <path> [<config-dir>] [<task-id>]
  local step=$1 path=$2 config=${3:-} task=${4:-} free cfg_err=
  if ! fm_disk_floor_read "$config"; then
    cfg_err=$FM_DISK_FLOOR_ERROR
  elif ! fm_disk_floor_read_warn "$config"; then
    cfg_err=$FM_DISK_WARN_ERROR
  fi
  if [ -n "$cfg_err" ]; then
    printf 'error: disk free floor refused %s: %s; fix or remove that file and start again\n' \
      "$step" "$cfg_err" >&2
    return 2
  fi
  if ! free=$(fm_disk_floor_free_gib "$path") || [ -z "$free" ]; then
    printf 'warning: disk free floor not enforced for %s: cannot read the free space of %s; admitted\n' \
      "$step" "$path" >&2
    fm_disk_floor_event warn "$task" false
    return 0
  fi
  if [ "$free" -lt "$FM_DISK_FLOOR_GIB" ]; then
    printf 'deferred: disk free floor refused %s: %s GiB free on the volume holding %s, below the floor of %s GiB (%s); nothing was started - free space on that volume, or lower the floor in that file, and start it again\n' \
      "$step" "$free" "$path" "$FM_DISK_FLOOR_GIB" "$FM_DISK_FLOOR_FILE" >&2
    fm_disk_floor_event deny "$task"
    return "$FM_DISK_FLOOR_DEFER_EXIT"
  fi
  if [ "$free" -lt "$FM_DISK_WARN_GIB" ]; then
    printf 'warning: free space low for %s: %s GiB free on the volume holding %s, below the early-warning floor of %s GiB (hard floor %s GiB, %s); run bin/fm-tier1-reap.sh to reclaim space\n' \
      "$step" "$free" "$path" "$FM_DISK_WARN_GIB" "$FM_DISK_FLOOR_GIB" "$FM_DISK_WARN_FILE" >&2
    fm_disk_floor_event warn "$task" true
    return 0
  fi
  fm_disk_floor_event allow "$task"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  case "${1:-}" in
    free)
      [ "$#" -eq 2 ] || { echo 'usage: fm-disk-floor-lib.sh free <path>' >&2; exit 64; }
      fm_disk_floor_free_gib "$2"
      ;;
    floor)
      [ "$#" -le 2 ] || { echo 'usage: fm-disk-floor-lib.sh floor [<config-dir>]' >&2; exit 64; }
      fm_disk_floor_read "${2:-}" || { printf 'error: %s\n' "$FM_DISK_FLOOR_ERROR" >&2; exit 2; }
      printf '%s\n' "$FM_DISK_FLOOR_GIB"
      ;;
    warn-floor)
      [ "$#" -le 2 ] || { echo 'usage: fm-disk-floor-lib.sh warn-floor [<config-dir>]' >&2; exit 64; }
      fm_disk_floor_read_warn "${2:-}" || { printf 'error: %s\n' "$FM_DISK_WARN_ERROR" >&2; exit 2; }
      printf '%s\n' "$FM_DISK_WARN_GIB"
      ;;
    admit)
      [ "$#" -ge 3 ] && [ "$#" -le 5 ] || {
        echo 'usage: fm-disk-floor-lib.sh admit <step> <path> [<config-dir>] [<task-id>]' >&2
        exit 64
      }
      fm_disk_floor_admit "$2" "$3" "${4:-}" "${5:-}"
      ;;
    -h | --help)
      awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
      ;;
    *)
      echo 'usage: fm-disk-floor-lib.sh free|floor|warn-floor|admit ... (--help for the contract)' >&2
      exit 64
      ;;
  esac
fi
