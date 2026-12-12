#!/usr/bin/env bash
# Claude UserPromptSubmit and StopFailure hook: release main's presentation hold.
#
# Registered in tracked .claude/settings.json for both events. StopFailure ends
# a main turn on an API error, which fires no Stop hook. A submitted prompt opens
# a new main turn - a typed prompt, a steer, or the turn an asyncRewake Stop hook
# wakes (docs/verification/runtime-backends.md) - so the previous turn has ended
# by some route, including a mid-stream Escape, which fires no hook at all.
# .agents/skills/harness-adapters/references/harness/claude.md records both
# events. Whatever presentation hold that turn left
# (fm_wake_main_presentation_hold in bin/fm-wake-lib.sh) no longer holds its
# rows, so a later supervision-host close for them is delivered, and the next
# Stop firing rewakes main for any still queued (bin/fm-claude-stop-autoarm.sh).
# A message typed while a turn still runs also fires UserPromptSubmit
# (docs/verification/supervision.md), so that turn's hold ends early, and the
# cost is a duplicate wake that main handles idempotently.
#
# Only the genuine primary's session-lock owner releases it, never a
# non-supervisor session, and a home without a hold is untouched. The hook is always silent and exits 0: its stdout would
# become prompt context, and it never blocks a prompt.
set -u
[ "$#" -eq 0 ] || exit 0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
HOLD="$STATE/.main-eligible-rows.held"

cat >/dev/null 2>&1 || true
[ -e "$HOLD" ] || exit 0
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_supervisor_hook_active "$FM_ROOT" "$FM_HOME" "$STATE" || exit 0
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
if [ -r "$SCRIPT_DIR/fm-claude-fast-lock-lib.sh" ]; then
  # shellcheck source=bin/fm-claude-fast-lock-lib.sh
  . "$SCRIPT_DIR/fm-claude-fast-lock-lib.sh"
  fm_claude_fast_owned_by_self "$STATE" || exit 0
else
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  fm_session_lock_owned_by_self "$STATE" || exit 0
fi

fm_wake_main_presentation_release "$(cat "$HOLD" 2>/dev/null || true)" >/dev/null 2>&1 || true
exit 0
