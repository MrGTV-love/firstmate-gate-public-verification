#!/usr/bin/env bash
# Shared host and non-supervisor session predicates for the tracked Claude-shaped
# hook entries.
# This file is sourced by hook entrypoints and has no side effects on source.
#
# Why it exists: Cursor Agent CLI loads `<project>/.claude/settings.json` in
# addition to its own `<project>/.cursor/hooks.json` (verified live, cursor-agent
# 2026.08.11-e8db854). A Cursor primary running in a Firstmate checkout therefore
# fires BOTH registrations for every event Cursor's Claude-compatibility map
# covers, which would run session start twice and evaluate each PreToolUse
# seatbelt twice. Firstmate's Cursor registration owns those events, so the
# tracked Claude-shaped entry must stand down.
#
# For foreign-host detection the signal is the PAYLOAD, not child-inherited IDE
# environment variables. Cursor exports CURSOR_INVOKED_AS, CURSOR_PROJECT_DIR, and
# CURSOR_VERSION into every child process, so an environment guard would also
# fire inside a Claude session a human started by hand from a Cursor pane and
# would silently disable Claude's own supervision - the exact hazard
# docs/turnend-guard.md records for GROK_SESSION_ID. The delivered payload
# describes THIS event and cannot be inherited: Cursor stamps every hook payload
# with its own `cursor_version`, and Claude never emits that key.
#
# Fail direction: when the host cannot be determined (no payload, no jq), the
# caller RUNS. A redundant run under Cursor wastes work; a skipped run under
# Claude breaks the primary's supervision, which is the worse failure.
#
# Separate from host identity, standalone background jobs (for example Claude
# sessions carrying non-empty CLAUDE_BG_SESSION_CREDENTIAL) and explicit
# FM_NON_SUPERVISOR=1 tasks running inside a home directory are non-supervisor
# jobs rather than primary supervisors. fm_is_non_supervisor_session stands them
# down unless FM_SUPERVISOR=1 explicitly opts the session into supervision.

# Return 0 when payload $1 was delivered by a foreign host whose own tracked
# Firstmate registration already covers this event.
fm_hook_payload_is_foreign_host() {  # <payload>
  local payload=${1-}
  [ -n "$payload" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  printf '%s' "$payload" | jq -e '
    type == "object" and has("cursor_version") and (.cursor_version | type) == "string"
  ' >/dev/null 2>&1
}

# Return 0 when this process is an explicit or standalone background
# non-supervisor session that must stand down on primary session-start and
# turn-end hooks, unless FM_SUPERVISOR=1 explicitly opts into supervision.
fm_is_non_supervisor_session() {
  [ "${FM_SUPERVISOR:-}" != 1 ] || return 1
  [ "${FM_NON_SUPERVISOR:-}" = 1 ] || [ -n "${CLAUDE_BG_SESSION_CREDENTIAL:-}" ]
}
