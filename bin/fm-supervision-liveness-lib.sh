#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034 # FM_SUP_* verdict fields are read by the caller.
# Single owner of the supervision verdict: is anything supervising this home?
#
# Source bin/fm-wake-lib.sh (pid identity, lock ownership, the beacon and grace
# primitives, the away-daemon and extension proofs) and, for the boundary scope,
# bin/fm-supervision-lib.sh (the need counts) first, exactly as the guards
# already do, then source this file.
# It sources nothing itself: bin/fm-wake-lib.sh creates the state directory on
# load, and the turn-end guard must not do that inside an exempt child worktree
# before its scope check runs.
#
# The verdict is a table of owners (FM_SUP_OWNERS below). Each row names an
# owner, the scope that accepts it, and the proof that this owner is live now.
# Every reader branches on the verdict instead of composing its own, so a new
# supervisor is one row and one proof, never an edit to each reader. The
# harness-specific paths stay in their own scripts: Claude's Stop auto-arm
# cooperation, the Cursor park, and every budget or lock decision are about what
# to do with the verdict, not what the verdict is.
#
# Scopes:
#   boundary  the turn-end guard and the pull warning (bin/fm-guard.sh). Only a
#             live watcher or the away/quiet daemon proves supervision there
#             (docs/turnend-guard.md), and a home that needs nothing is idle.
#   consumer  inbox readiness and the watchdog. They also accept the primary
#             harness's own continuity (the extension hand-off, the Claude
#             auto-arm), and ask whether a wake would be drained at all, so
#             need does not gate them.
#
# Reason vocabulary (FM_SUP_REASON is always one of these stable tokens):
#   idle          boundary only: nothing needs supervision, so nothing can be down
#   <owner>       the first owner row whose proof held (watcher, away-daemon,
#                 extension, autoarm)
#   no-watcher    a fresh beacon exists but no owner proved itself
#   stale-beacon  the beacon is stale or absent
#   unreadable    the state directory cannot be read, so the source is unknown
#
# Fail direction: every caller decides what an `unknown` source means. The
# turn-end guard blocks (on the Claude Stop-hook path, only inside its budget),
# and the pull warning fails loud (it warns).

FM_SUP_LIVENESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_SUP_LIVE=unknown
FM_SUP_REASON=unreadable
FM_SUP_SOURCE_OK=false
FM_SUP_BEACON_DESC=never
FM_SUP_MODEL=

# Owner table, checked in order; the first proof that holds wins.
#   <owner>:<scope>:<proof>   a boundary row is accepted by every scope.
# Each proof gets <state> <grace> <watch-path> <home> <root>.
FM_SUP_OWNERS=(
  watcher:boundary:fm_sup_proof_watcher
  away-daemon:boundary:fm_sup_proof_away_daemon
  extension:consumer:fm_sup_proof_extension
  autoarm:consumer:fm_sup_proof_autoarm
)

# A live identity-matched watcher holds this home's lock with a fresh beacon.
fm_sup_proof_watcher() {
  fm_watcher_healthy "$1" "$3" "$2" "$4"
}

# Away and quiet mode: the daemon owns supervision and runs the watcher
# one-shot, so between cycles no watcher holds the lock with nothing wrong. The
# live identity-matched daemon proves the owner and the fresh beacon proves it
# is still cycling (docs/turnend-guard.md "Away and quiet mode daemon ownership").
fm_sup_proof_away_daemon() {
  fm_watcher_beacon_fresh "$1" "$2" && fm_afk_daemon_owns_supervision "$1"
}

# Pi and omp: the extension tears the watcher down on every wake and spawns its
# replacement, so a genuinely unheld lock with a fresh beacon is its hand-off,
# but only while the lock-owning session provably loaded both extensions.
fm_sup_proof_extension() {
  fm_sup_model_is extension && fm_watcher_beacon_fresh "$1" "$2" \
    && fm_watcher_lock_unheld "$1" && fm_extension_owns_supervision "$1" "$5"
}

# Claude and Cursor auto-arm: the watcher is armed at each turn end, so a fresh
# beacon, or a stale one a healthy mid-turn rewake explains, is supervision.
fm_sup_proof_autoarm() {
  fm_sup_model_is autoarm \
    && { fm_watcher_beacon_fresh "$1" "$2" || fm_autoarm_midturn_healthy "$1"; }
}

# The primary harness's supervision model, detected at most once per verdict.
fm_sup_model_is() {  # <model>
  [ -n "$FM_SUP_MODEL" ] || FM_SUP_MODEL=$(fm_supervision_model)
  [ "$FM_SUP_MODEL" = "$1" ]
}

# fm_supervision_state_readable <state-dir>
# True only when the state directory can actually be listed. An absent,
# permission-denied, or non-directory path is unknown, never an empty home:
# reading "no work here" out of an unreadable directory would turn a broken
# source into a quiet allow.
fm_supervision_state_readable() {
  local state=${1:-}
  [ -n "$state" ] && [ -d "$state" ] && [ -r "$state" ] && [ -x "$state" ]
}

fm_supervision_verdict_unknown() {
  FM_SUP_LIVE=unknown
  FM_SUP_REASON=unreadable
  FM_SUP_SOURCE_OK=false
}

# fm_supervision_liveness <state-dir> [grace] [watch-path] [home] [scope] [root]
# Sets FM_SUP_LIVE to live, off, or unknown, FM_SUP_REASON to one token above,
# and, when off, FM_SUP_BEACON_DESC to the beacon's age for messages ("never"
# when absent). Exit 0 always; branch on the fields. Empty arguments take their
# defaults: grace FM_GUARD_GRACE, else fm_poll_derived_grace; this checkout's
# fm-watch.sh; FM_HOME; scope boundary (any value but consumer); FM_ROOT.
# The boundary scope also fills bin/fm-supervision-lib.sh's need fields
# (FM_SUP_NEEDED, FM_SUP_IN_FLIGHT, ...).
fm_supervision_liveness() {
  local state=${1:-} grace=${2:-} watch=${3:-} home=${4:-} scope=${5:-} root=${6:-}
  local row proof age
  [ "$scope" = consumer ] || scope=boundary
  [ -n "$state" ] || state=${STATE:-}
  [ -n "$grace" ] || grace=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
  [ -n "$watch" ] || watch="$FM_SUP_LIVENESS_DIR/fm-watch.sh"
  [ -n "$home" ] || home=${FM_HOME:-}
  [ -n "$root" ] || root=${FM_ROOT:-}
  FM_SUP_MODEL=
  FM_SUP_BEACON_DESC=never
  if ! fm_supervision_state_readable "$state"; then
    fm_supervision_verdict_unknown
    return 0
  fi
  FM_SUP_SOURCE_OK=true
  if [ "$scope" = boundary ]; then
    fm_supervision_status "$state"
    if [ "$FM_SUP_NEEDED" != true ]; then
      FM_SUP_LIVE=live
      FM_SUP_REASON=idle
      return 0
    fi
  fi
  for row in "${FM_SUP_OWNERS[@]}"; do
    case "$row" in
      *:boundary:*) ;;
      *) [ "$scope" = consumer ] || continue ;;
    esac
    proof=${row##*:}
    "$proof" "$state" "$grace" "$watch" "$home" "$root" || continue
    FM_SUP_LIVE=live
    FM_SUP_REASON=${row%%:*}
    return 0
  done
  FM_SUP_LIVE=off
  if age=$(fm_watcher_beacon_age "$state"); then
    FM_SUP_BEACON_DESC="${age}s ago"
  elif [ -e "$state/.last-watcher-beat" ]; then
    FM_SUP_BEACON_DESC=unknown
  fi
  if fm_watcher_beacon_fresh "$state" "$grace"; then
    FM_SUP_REASON=no-watcher
  else
    FM_SUP_REASON=stale-beacon
  fi
  return 0
}
