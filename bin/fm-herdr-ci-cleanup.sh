#!/usr/bin/env bash
# fm-herdr-ci-cleanup.sh - bounded cleanup of CI-owned Herdr lab sessions.
#
# Snapshot the session list before the real-Herdr suite, recording the exact
# resolved Herdr binary and session-directory namespace alongside pre-existing
# session names. At job end, teardown refuses any mutation unless the snapshot
# is valid and matches both the current resolved Herdr binary and namespace,
# then stops and deletes only sessions that:
#   1. match the guarded fm-lab-* name pattern,
#   2. were not present in the pre-suite snapshot (job-proven ownership),
#   3. report default:false on a fresh session list,
#   4. belong to the snapshot's session namespace (when session_dir is reported).
#
# Never touches the default session. Never adopts or force-deletes non-lab
# names. In CI (CI=true or GITHUB_ACTIONS set), FM_HERDR_BIN is required and
# ambient PATH fallback is refused. Outside CI, an unset FM_HERDR_BIN with no
# herdr on PATH is a no-op (exit 0) so portable runs can call this harmlessly.
#
# Usage:
#   fm-herdr-ci-cleanup.sh snapshot <path>
#   fm-herdr-ci-cleanup.sh teardown <snapshot-path>
set -eu

die() {
  printf 'fm-herdr-ci-cleanup.sh: %s\n' "$*" >&2
  exit 1
}

log() {
  printf 'fm-herdr-ci-cleanup.sh: %s\n' "$*" >&2
}

canonical_path() {
  local target=$1 dir base
  dir=$(cd -P -- "$(dirname "$target")" 2>/dev/null && pwd -P) || return 1
  base=$(basename "$target")
  printf '%s/%s\n' "$dir" "$base"
}

resolve_herdr_bin() {
  if [ -n "${FM_HERDR_BIN:-}" ]; then
    [ -x "$FM_HERDR_BIN" ] || die "FM_HERDR_BIN is not executable: $FM_HERDR_BIN"
    canonical_path "$FM_HERDR_BIN" || die "cannot canonicalize FM_HERDR_BIN: $FM_HERDR_BIN"
    return 0
  fi
  if [ "${CI:-}" = true ] || [ -n "${GITHUB_ACTIONS:-}" ]; then
    die "FM_HERDR_BIN is required in CI; refusing ambient PATH fallback"
  fi
  local found
  if ! found=$(command -v herdr 2>/dev/null); then
    return 2
  fi
  canonical_path "$found" || printf '%s\n' "$found"
}

cmd=${1:-}
path=${2:-}
[ -n "$cmd" ] && [ -n "$path" ] || die "usage: fm-herdr-ci-cleanup.sh snapshot|teardown <path>"

herdr_rc=0
HERDR_BIN=$(resolve_herdr_bin) || herdr_rc=$?
if [ "$herdr_rc" -eq 2 ]; then
  log "herdr not on PATH; nothing to $cmd"
  exit 0
elif [ "$herdr_rc" -ne 0 ]; then
  exit "$herdr_rc"
fi
command -v jq >/dev/null 2>&1 || die "jq is required"

list_sessions_json() {
  "$HERDR_BIN" session list --json 2>/dev/null \
    || die "could not list Herdr sessions"
}

session_namespace() {  # <sessions-json>
  local json=$1 ns
  ns=$(printf '%s' "$json" | jq -r '
    [.sessions[]? | select(.default == true) | .session_dir // empty]
    | map(select(length > 0))
    | if length == 1 then .[0] else empty end
  ' 2>/dev/null || true)
  if [ -z "$ns" ] && [ -n "${XDG_CONFIG_HOME:-}" ]; then
    ns="$XDG_CONFIG_HOME/herdr"
  fi
  [ -n "$ns" ] || die "cannot determine Herdr session namespace for snapshot binding"
  printf '%s\n' "$ns"
}

is_lab_name() {
  local name=$1
  [[ "$name" =~ ^fm-lab-[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]
}

case "$cmd" in
  snapshot)
    sessions_json=$(list_sessions_json)
    namespace=$(session_namespace "$sessions_json")
    printf '%s' "$sessions_json" \
      | jq -c --arg bin "$HERDR_BIN" --arg ns "$namespace" '{
          version: 2,
          herdr_bin: $bin,
          namespace: $ns,
          sessions: ([.sessions[]? | .name] | unique | sort)
        }' >"$path" \
      || die "failed to write session snapshot to $path"
    log "wrote session snapshot to $path ($(jq -r '.sessions | length' "$path") names, namespace=$namespace)"
    ;;
  teardown)
    [ -f "$path" ] || die "snapshot file not found: $path"
    snap_json=$(cat "$path")
    printf '%s' "$snap_json" | jq -e '
      type == "object"
      and .version == 2
      and (.herdr_bin | type == "string" and length > 0)
      and (.namespace | type == "string" and length > 0)
      and (.sessions | type == "array")
    ' >/dev/null 2>&1 || die "refusing teardown: invalid or unbound snapshot file $path"
    snap_bin=$(printf '%s' "$snap_json" | jq -r '.herdr_bin')
    snap_ns=$(printf '%s' "$snap_json" | jq -r '.namespace')
    [ "$snap_bin" = "$HERDR_BIN" ] \
      || die "refusing teardown: snapshot herdr_bin '$snap_bin' does not match active '$HERDR_BIN'"
    after_json=$(list_sessions_json)
    current_ns=$(session_namespace "$after_json")
    [ "$snap_ns" = "$current_ns" ] \
      || die "refusing teardown: snapshot namespace '$snap_ns' does not match active '$current_ns'"
    before=$(printf '%s' "$snap_json" | jq -c '.sessions')
    # Candidates: lab-named, default:false, in this namespace, not in pre-suite snapshot.
    candidates=$(printf '%s' "$after_json" | jq -r --argjson before "$before" --arg ns "$snap_ns" '
      .sessions[]?
      | select(.default == false)
      | select(.name | test("^fm-lab-[a-zA-Z0-9][a-zA-Z0-9_-]*$"))
      | select((.session_dir // "") == "" or (.session_dir | startswith($ns + "/")) or .session_dir == $ns)
      | select((.name as $n | $before | index($n) | not))
      | .name
    ')
    failed=0
    if [ -z "$candidates" ]; then
      log "no job-owned fm-lab-* sessions to clean"
      exit 0
    fi
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      is_lab_name "$name" || {
        log "refusing non-lab name from candidate set: $name"
        failed=1
        continue
      }
      # Fresh refuse-default check immediately before each destructive call.
      flag=$("$HERDR_BIN" session list --json 2>/dev/null \
        | jq -r --arg n "$name" '.sessions[]? | select(.name == $n) | .default' 2>/dev/null || true)
      if [ "$flag" != "false" ]; then
        log "refusing cleanup of '$name' (default=${flag:-<not found>})"
        failed=1
        continue
      fi
      log "stopping job-owned lab session $name"
      "$HERDR_BIN" session stop "$name" --json >/dev/null 2>&1 || true
      sleep 0.3
      flag=$("$HERDR_BIN" session list --json 2>/dev/null \
        | jq -r --arg n "$name" '.sessions[]? | select(.name == $n) | .default' 2>/dev/null || true)
      if [ "$flag" != "false" ]; then
        log "refusing delete of '$name' after stop (default=${flag:-<not found>})"
        failed=1
        continue
      fi
      if "$HERDR_BIN" session delete "$name" --json >/dev/null 2>&1; then
        log "deleted job-owned lab session $name"
      else
        # Already gone is success; still present is failure.
        still=$("$HERDR_BIN" session list --json 2>/dev/null \
          | jq -r --arg n "$name" '.sessions[]? | select(.name == $n) | .name' 2>/dev/null || true)
        if [ -n "$still" ]; then
          log "failed to delete lab session $name"
          failed=1
        else
          log "lab session $name already absent after stop"
        fi
      fi
    done <<<"$candidates"
    [ "$failed" -eq 0 ] || die "one or more job-owned lab sessions could not be cleaned"
    ;;
  *)
    die "unknown command: $cmd (use snapshot or teardown)"
    ;;
esac
