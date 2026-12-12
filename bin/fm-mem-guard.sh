#!/usr/bin/env bash
# fm-mem-guard.sh - local memory diagnostic and measured macOS work admission.
# Usage: fm-mem-guard.sh [legacy diagnostic flags]
#        fm-mem-guard.sh sample|baseline|admit|probe
#        fm-mem-guard.sh run -- <new-run command...>
# Legacy flags retain the fail-open diagnostic contract in the engine header.
# sample records facts only; admit returns 75 if native pressure is 2 or higher
# or required facts are unreadable. No new work runs after that return, and no
# existing work is stopped. Neither the recorded one-run peak and headroom
# margin shown in each reading nor the non-fleet RSS alarm baseline affects
# that result. baseline derives the alarm envelope from recorded healthy root
# probe readings; the engine header owns every record's contents and derivation.
# run checks once and execs a NEW run only; reattach/respond directly so pressure
# cannot prevent supervising existing work. run first asks fm-disk-floor-lib.sh
# whether the volume holding the current directory still has the free-disk floor
# and exits 75 below it, so a nearly full disk starts no new run on either OS.
# admit, run and sample only record a reading in the invoking home's state.
# After the disk and memory checks, run execs COMMAND directly.
# A --pipeline-priority CLASS before -- (briefs written before start classes
# were removed) is accepted and ignored.
# probe is the root local home's periodic host observation; elsewhere it does
# nothing. It records the host's run and pressure calibration and queues
# identifying check wakes through fm-wake-lib.sh in the root home's own queue.
# An alarm episode is keyed by process name; an outlier is not a leak diagnosis
# or restart authority. Unavailable facts and unavailable alarm calibration
# each wake once per episode; a reading with errors cannot end one.
# probe also reports evidence that an outside collector, such as a root
# LaunchDaemon, writes about memory: each line of the root home's
# config/memory-evidence-dirs names one absolute directory, optionally followed
# by a tab and a shell glob of its subfolder names (default *). A matching
# subfolder that holds a file named COMPLETE queues one memory-health-evidence
# check wake naming it, the first time a probe sees it, and remembers it permanently (the record
# grows by one line per capture); a configured directory
# that is missing or unreadable wakes once until it is readable again. The probe
# only reads these directories and never judges what a capture shows.
# The invoking home's state owns memory-readings.jsonl; the root local home's
# state owns .memory-alarmed, .memory-evidence-seen, .memory-calibration.json,
# and the one host .memory-baseline.json, which only the baseline command writes.
# FM_MEMORY_FIXTURE_DIR supplies sysctl, vm_stat, processes.json and probe's top
# native facts for isolated tests; every fixture reading is explicitly marked in the log.
# Off macOS, run takes no memory reading and execs COMMAND after the disk
# check; its legacy diagnostic remains available.
# When available from the task record, run exports NM_AUTHOR_MODELS as a JSON
# array merged with any inherited NM_AUTHOR_MODELS so no-mistakes selects an
# independent reviewer family.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ "${1:-}" = --help ] || [ "${2:-}" = --help ]; then
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
  exec python3 "$SCRIPT_DIR/fm-mem-guard.py" --help
fi
case "${1:-}" in
  sample|baseline|admit|probe|run) mode=$1; shift ;;
  *) exec python3 "$SCRIPT_DIR/fm-mem-guard.py" "$@" ;;
esac
if [ "$mode" = run ]; then
  run_usage() {
    echo 'usage: fm-mem-guard.sh run -- <new-run command...>' >&2
    exit 2
  }
  if [ "${1:-}" = --pipeline-priority ]; then
    [ "$#" -ge 4 ] && [ "$3" = -- ] || run_usage
    shift 2
  fi
  [ "${1:-}" = -- ] && [ "$#" -gt 1 ] || run_usage
  shift
  disk_rc=0
  "$SCRIPT_DIR/fm-disk-floor-lib.sh" admit 'no-mistakes run start' "$PWD" || disk_rc=$?
  [ "$disk_rc" -eq 0 ] || exit "$disk_rc"
  if [ -f "$SCRIPT_DIR/fm-duration.py" ] && command -v python3 >/dev/null 2>&1; then
    nm_author_models=$(python3 -c 'import importlib.util, sys
spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
val = mod.merged_author_models_value()
if val is not None:
    print(val)
' "$SCRIPT_DIR/fm-duration.py" 2>/dev/null) || nm_author_models=
    if [ -n "${nm_author_models:-}" ]; then
      export NM_AUTHOR_MODELS="$nm_author_models"
    fi
  fi
else
  [ "$#" -eq 0 ] || { echo 'unexpected memory guard arguments' >&2; exit 2; }
fi
if [ "$(uname -s)" != Darwin ] && [ -z "${FM_MEMORY_FIXTURE_DIR:-}" ]; then
  [ "$mode" != run ] || exec "$@"
  exit 0
fi
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
root=$(fm_firstmate_root_home "$FM_HOME") || exit 75
host_state="$root/state"
if [ "$root" = "$(cd "$FM_HOME" && pwd -P)" ]; then
  host_state="$STATE"
elif [ "$mode" = probe ]; then
  exit 0
fi
engine_mode=$mode
[ "$mode" != run ] || engine_mode=admit
rc=0
if [ "$mode" = probe ]; then
  marker="$STATE/.memory-alarmed"
  fm_lock_acquire_wait "$marker.lock" || exit 75
  trap 'fm_lock_release "$marker.lock"' EXIT
fi
reading=$(FM_MEMORY_FLEET_ROOT="$root" python3 "$SCRIPT_DIR/fm-mem-guard.py" "$engine_mode" \
  --state "$STATE" --baseline "$host_state/.memory-baseline.json" \
  --calibration "$host_state/.memory-calibration.json") || rc=$?
[ -n "$reading" ] || exit 75
# Use the existing queue owner, not a second notification transport. Queue before
# recording suppression; a crash may duplicate a notification but never loses it.
if [ "$mode" = probe ]; then
  previous=$(cat "$marker" 2>/dev/null || true)
  active=
  errors=$(jq -r '.errors | join("; ")' <<<"$reading")
  if [ -n "$errors" ]; then
    active+='unavailable'$'\n'"$previous"$'\n'
    if ! printf '%s\n' "$previous" | grep -Fx unavailable >/dev/null; then
      fm_wake_append check memory-health-unavailable "check: memory-health: admission measurements are unavailable ($errors); new work is deferred, existing work is unchanged. Read $STATE/memory-readings.jsonl." || exit 75
    fi
  else
    calibration=$(jq -r '.calibration // empty' <<<"$reading")
    if [ -n "$calibration" ]; then
      active+='uncalibrated'$'\n'
      if ! printf '%s\n' "$previous" | grep -Fx uncalibrated >/dev/null; then
        fm_wake_append check memory-health-uncalibrated "check: memory-health: the non-fleet RSS alarm is uncalibrated ($calibration); admission is unaffected. Record healthy readings, then read fm-mem-guard.sh --help before running its baseline command in $root." || exit 75
      fi
    fi
    while IFS= read -r alarm; do
      [ -n "$alarm" ] || continue
      key="alarm:$(jq -r '.comm' <<<"$alarm")"
      active+="$key"$'\n'
      if ! printf '%s\n' "$previous" | grep -Fx -- "$key" >/dev/null; then
        detail=$(jq -r '"non-fleet process \(.comm) PID \(.pid) RSS \(.rss_bytes) bytes exceeds the largest non-fleet RSS observed across \(.samples) healthy readings (\(.boundary_bytes) bytes)"' <<<"$alarm")
        fm_wake_append check memory-health "check: memory-health: $detail; see $STATE/memory-readings.jsonl. This is an observation, not a leak diagnosis; restarting any system daemon requires the captain's decision." || exit 75
      fi
    done < <(jq -c '.alarms[]' <<<"$reading")
    # An episode holds while the process stays above the low end of the measured
    # healthy variation; unreadable RSS cannot prove that it has ended.
    while IFS= read -r comm; do
      if printf '%s\n' "$previous" | grep -Fx -- "alarm:$comm" >/dev/null; then
        active+="alarm:$comm"$'\n'
      fi
    done < <(jq -r '.alarm_hold[]' <<<"$reading")
    if [ "$(jq '.rss_unreadable_pids // [] | length' <<<"$reading")" -ne 0 ]; then
      active+=$(printf '%s\n' "$previous" | grep '^alarm:' || true)
    fi
  fi
  printf '%s\n' "$active" | sed '/^$/d' | sort -u > "$marker.next.$$"
  mv -f "$marker.next.$$" "$marker"
  evidence_config="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/memory-evidence-dirs"
  if [ -f "$evidence_config" ]; then
    evidence_seen="$STATE/.memory-evidence-seen"
    previous=$(cat "$evidence_seen" 2>/dev/null || true)
    [ -e "$evidence_seen" ] || : > "$evidence_seen"
    active=
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in ''|'#'*) continue ;; esac
      dir=${line%%$'\t'*}
      glob='*'
      [ "$dir" = "$line" ] || glob=${line#*$'\t'}
      if [ "${dir#/}" = "$dir" ] || [ ! -d "$dir" ] || [ ! -r "$dir" ] || [ ! -x "$dir" ]; then
        key="unreadable:$dir"
        printf '%s' "$active" | grep -Fx -- "$key" >/dev/null && continue
        active+="$key"$'\n'
        if ! printf '%s\n' "$previous" | grep -Fx -- "$key" >/dev/null; then
          fm_wake_append check memory-health-evidence "check: memory-health: evidence directory $dir from $evidence_config is not an absolute readable directory; captures written there cannot be noticed until it is." || exit 75
        fi
        continue
      fi
      for entry in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
        name=${entry##*/}
        case $name in .*) case $glob in .*) ;; *) continue ;; esac ;; esac
        # shellcheck disable=SC2254 # the configured glob is a pattern by contract
        case $name in $glob) ;; *) continue ;; esac
        [ -d "$entry" ] && [ -f "$entry/COMPLETE" ] || continue
        key="capture:$entry"
        grep -Fx -- "$key" "$evidence_seen" >/dev/null && continue
        fm_wake_append check memory-health-evidence "check: memory-health: an outside collector completed the evidence capture $entry; read it before diagnosing memory or disk pressure. It is evidence, not a diagnosis; restarting any system daemon requires the captain's decision." || exit 75
        printf '%s\n' "$key" >> "$evidence_seen"
      done
    done < "$evidence_config"
    active+=$(grep '^capture:' "$evidence_seen" || true)$'\n'
    printf '%s\n' "$active" | sed '/^$/d' | sort -u > "$evidence_seen.next.$$"
    mv -f "$evidence_seen.next.$$" "$evidence_seen"
  fi
  fm_lock_release "$marker.lock"
  trap - EXIT
fi
if [ "$mode" = run ]; then
  if [ "$rc" -ne 0 ]; then printf '%s\n' "$reading" >&2; exit "$rc"; fi
  exec "$@"
fi
printf '%s\n' "$reading"
exit "$rc"
