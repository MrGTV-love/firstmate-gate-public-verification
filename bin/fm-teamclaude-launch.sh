#!/usr/bin/env bash
# Launch Claude only through a live local TeamClaude proxy.
#
# Usage:
#   fm-teamclaude-launch.sh --check
#   fm-teamclaude-launch.sh --check-capability <capability>
#   fm-teamclaude-launch.sh <claude-argument>...
#   fm-teamclaude-launch.sh --exec <command>...
#
# config/claude-launcher=teamclaude makes fm-spawn's Claude launch command run
# this wrapper in place of `claude`, so every path that builds that command -
# fresh spawn, --relaunch, fm-control relaunch, the session-end auto-relaunch,
# and secondmate launch and restart - reaches Claude through the proxy on every
# runtime backend, with no dependence on a shell alias in the pane. A raw
# launch command whose harness is claude runs through --exec, which applies the
# same environment and then replaces itself with that command, unchanged.
#
# The wrapper resolves TeamClaude on each host, requires its status endpoint to
# answer, takes the client environment from `teamclaude env` (TeamClaude's own
# eval-safe export lines for a tool that starts Claude itself, which must set
# HTTPS_PROXY), and then replaces itself with `claude`, so the pane's process is
# Claude exactly as in a direct launch.
# `teamclaude run` is not used because it keeps a Node parent process between
# the pane and Claude.
# Any failure exits non-zero before Claude starts; it never launches unproxied.
# --check performs every step except starting Claude, and fm-spawn runs it
# before any task state exists.
#
# TeamClaude's own configuration owns the port and proxy credentials.
# FM_TC_CONFIG_SNAPSHOT pins both the presence and absence of the caller's
# selectors via FM_TC_XDG_CONFIG_HOME and FM_TC_TEAMCLAUDE_CONFIG, for
# teamclaude calls only, so stale pane selectors cannot change proxy or CA.
# Claude keeps its own selectors; the private snapshot variables are removed
# before exec.
# This wrapper never prints the environment it applies.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

# Bounds each teamclaude call. A stopped proxy refuses its connection at once,
# so the bound only matters for a proxy that answers slowly or hangs. It stays
# well above what a loaded host shows: `teamclaude status` took up to 7 seconds
# under heavy load, and a 10-second bound refused a live proxy.
FM_TEAMCLAUDE_TIMEOUT=30

fail() {
  printf 'error: TeamClaude %s; refusing to launch Claude without it\n' "$1" >&2
  exit 1
}

teamclaude_bin() {
  local candidate
  candidate=$(type -P teamclaude || true)
  if [ -n "$candidate" ] && [ -f "$candidate" ] && [ -x "$candidate" ]; then
    printf '%s\n' "$candidate"
    return 0
  fi

  local found='' count=0
  for candidate in "$HOME"/.nvm/versions/node/*/bin/teamclaude; do
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
      found=$candidate
      count=$((count + 1))
    fi
  done
  case $count in
    1) printf '%s\n' "$found" ;;
    0) fail 'is not installed: install an executable teamclaude on PATH or under one Node version in ~/.nvm/versions/node' ;;
    *) fail 'is ambiguous: expose one teamclaude executable on PATH' ;;
  esac
}

# An nvm-installed teamclaude is a `#!/usr/bin/env node` script whose node lives
# beside it, and a pane PATH need not include that directory.
run_teamclaude() (
  if [ "${FM_TC_CONFIG_SNAPSHOT:-}" = 1 ]; then
    unset XDG_CONFIG_HOME TEAMCLAUDE_CONFIG
    [ "${FM_TC_XDG_CONFIG_HOME+x}" != x ] || export XDG_CONFIG_HOME="$FM_TC_XDG_CONFIG_HOME"
    [ "${FM_TC_TEAMCLAUDE_CONFIG+x}" != x ] || export TEAMCLAUDE_CONFIG="$FM_TC_TEAMCLAUDE_CONFIG"
  fi
  PATH="$TC_DIR:$PATH" fm_run_timed "$FM_TEAMCLAUDE_TIMEOUT" "$TC_BIN" "$@"
)

apply_proxy_env() {
  local status=0 lines
  TC_BIN=$(teamclaude_bin)
  TC_DIR=$(dirname "$TC_BIN")

  run_teamclaude status >/dev/null 2>&1 || status=$?
  if [ "$status" -ne 0 ]; then
    fm_timed_out "$status" && fail 'proxy status check timed out'
    fail 'proxy is not running or did not answer its status check (start it with: teamclaude server)'
  fi

  status=0
  lines=$(run_teamclaude env 2>/dev/null) || status=$?
  if [ "$status" -ne 0 ]; then
    fm_timed_out "$status" && fail 'client environment export timed out'
    fail 'could not export its client environment (teamclaude env failed)'
  fi
  unset HTTPS_PROXY
  eval "$lines"
  [ -n "${HTTPS_PROXY:-}" ] || fail 'client environment did not set HTTPS_PROXY'
}

check_capability() {
  local cap=$1 status_rc=0 status_json
  status_json=$(run_teamclaude status --json 2>/dev/null) || status_rc=$?
  if [ "$status_rc" -ne 0 ]; then
    fm_timed_out "$status_rc" && fail 'proxy status check timed out'
    fail 'proxy is not running or did not answer its status check (start it with: teamclaude server)'
  fi
  jq -e --arg cap "$cap" '.capabilities[$cap] == true' <<<"$status_json" >/dev/null 2>&1 ||
    fail "proxy does not advertise capability '$cap'"
}

if [ "${1:-}" = --check ]; then
  [ "$#" -eq 1 ] || fail '--check accepts no Claude arguments'
  apply_proxy_env
  exit 0
fi

if [ "${1:-}" = --check-capability ]; then
  [ "$#" -eq 2 ] && [ -n "$2" ] || fail '--check-capability requires a capability name'
  TC_BIN=$(teamclaude_bin)
  TC_DIR=$(dirname "$TC_BIN")
  check_capability "$2"
  exit 0
fi

if [ "${1:-}" = --exec ]; then
  shift
  [ "$#" -gt 0 ] || fail '--exec needs a command to run'
else
  set -- claude "$@"
fi
apply_proxy_env
if [ "${FM_TC_ZERO_CTX_SKILLS:-0}" = 1 ]; then
  check_capability zeroContextSkills
  tc_custom_headers=${ANTHROPIC_CUSTOM_HEADERS:-}
  if [ -n "$tc_custom_headers" ]; then
    tc_custom_headers+=$'\n'
  fi
  tc_custom_headers+="x-teamclaude-zero-ctx-skills: 1"
  if [ -n "${FM_TC_SKILL_HANDOFF_DIR:-}" ]; then
    tc_custom_headers+=$'\n'"x-teamclaude-skill-handoff-dir: $FM_TC_SKILL_HANDOFF_DIR"
  fi
  export ANTHROPIC_CUSTOM_HEADERS="$tc_custom_headers"
fi
unset FM_TC_CONFIG_SNAPSHOT FM_TC_XDG_CONFIG_HOME FM_TC_TEAMCLAUDE_CONFIG FM_TC_ZERO_CTX_SKILLS FM_TC_SKILL_HANDOFF_DIR
exec "$@"
