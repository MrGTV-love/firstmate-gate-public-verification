#!/usr/bin/env bash
# Turn-end guard for any firstmate PRIMARY session: the main home OR a
# secondmate's own home. A secondmate runs its own primary firstmate session and
# is guarded exactly like the main primary; only child crew/scout worktrees are
# exempt (see the scoping block below and docs/turnend-guard.md).
#
# fm-guard.sh (bin/fm-guard.sh) is pull-based: it only warns when some other
# supervision script happens to run. A primary session that ends a turn without
# resuming its harness supervision protocol, and then never runs another
# fleet-touching command itself, can sit blind for hours.
# This script is push-based: verified harness turn-end hooks invoke it every time
# the primary is about to end a turn.
# Claude and codex can block directly by preserving exit status 2 and stderr.
# OpenCode and pi adapters use the same predicate and force one bounded
# follow-up because their turn-end events are passive. Grok delegates native
# blocking when its running Stop payload advertises that capability, with one
# bounded resume fallback for payloads from pre-native processes. Cursor calls
# this guard back with --cursor from bin/fm-turnend-guard-cursor.sh and renders
# exit 2 as one bounded follow-up, because exit 2 is a silent no-op on Cursor's
# stop step; without that flag a Cursor-shaped payload is the Claude-settings
# duplicate Cursor also loads, and this guard stands down.
# See docs/turnend-guard.md for the per-harness mechanics, validation evidence,
# and fail-open tradeoffs.
#
# Ships with TRACKED harness hook files at the repo root, so this file is
# checked out into every worktree of this repo: the primary checkout, every
# secondmate home (treehouse-leased or git-cloned), and any crewmate/scout task
# worktree spawned to work on firstmate itself (the recursive "firstmate
# improving itself" case). A secondmate home runs its OWN primary firstmate
# session, so it must be guarded like the main primary; only child crew/scout
# worktrees are exempt. It must therefore scope itself at runtime to a real
# primary checkout - the main home or a genuinely marked secondmate home - and
# stay a silent, fast no-op inside child task worktrees.
#
# Away mode (state/.afk): the away-mode daemon owns supervision and runs the
# watcher one-shot, restarting it after every wake, so the watch lock is
# regularly unheld at a turn boundary with nothing wrong. A live
# identity-matched daemon holding this home, plus a fresh beacon, is what
# proves supervision there. The verdict and its owner table live in
# bin/fm-supervision-liveness-lib.sh, which this guard branches on; that library
# owns the beacon-age, lock-owner, and daemon checks, while every
# harness-specific path below stays here. Every check on this page uses one
# grace, $GRACE (FM_GUARD_GRACE, else fm_poll_derived_grace, docs/turnend-guard.md
# "Guard grace and the poll cadence"), so a long poll cycle never reads as a
# lapse. A dead daemon pid or a beacon older than that grace still proves no
# live owner: they block, and on the Claude Stop-hook path only inside its block
# budget.
#
# Loop-guard, codex/Grok (default) mode: never block twice in the same turn.
# Codex uses stop_hook_active and Grok uses stopHookActive; typed camel-case
# takes precedence when both spellings are present. A true value means the
# current stop attempt already follows a block, so this guard always allows it.
# Passive harness adapters provide their own one-follow-up guard before calling
# this script.
# That bounds those harnesses to at most one forced continuation per turn -
# never a wedged, un-endable session - while still nagging again on a later turn
# if the problem persists.
#
# Supervision loop-guard, --claude mode (Stop-owned auto-arm cooperation): Claude Code
# marks EVERY stop after ANY stop-hook-driven continuation stop_hook_active=true,
# including turns started by the asyncRewake auto-arm, so the one-shot allow
# would re-open the exact blind window this guard exists to close
# (docs/turnend-guard.md records the 2026-07-21 incident). In --claude mode this
# guard ignores stop_hook_active and instead cooperates with the Stop-owned
# auto-arm (bin/fm-claude-stop-autoarm.sh), which fires on the same Stop event:
#   1. a live identity-matched watcher with a fresh beacon - or, in away mode, a
#      live identity-matched daemon with a fresh beacon - allows immediately;
#   2. an unhealthy session with a verified live session-lock owner it does not
#      own under the shared ancestry-or-trusted-id verdict exits with a read-only
#      diagnostic instead of blocking a session that cannot repair supervision
#      without stealing ownership;
#   3. otherwise wait (FM_CLAUDE_AUTOARM_SYNC_WAIT_MS, default 12000ms, set from
#      measured claim latency - docs/turnend-guard.md "Claude cooperative mode")
#      for the auto-arm to claim this home (a live OPEN generation claim in the
#      state/.claude-autoarm-epoch ledger - fm_autoarm_claim_open - or a legacy
#      build's lock-holding claim under the legacy abandonment proof) or to
#      record a fresh actionable exit-2 outcome
#      (state/.claude-autoarm-epoch) for this event epoch - either proof allows
#      without consuming a continuation, so one event epoch yields exactly one recovery turn;
#      the first fresh exhausted-failure epoch preserves the bounded progression,
#      while later fresh failed epochs consume it instead of resetting it;
#   4. only when neither materializes is the auto-arm genuinely absent: re-block
#      with the repair banner, bounded by the guard's own budget of
#      FM_CLAUDE_TURNEND_BLOCK_BUDGET (default 3) charged blocks per session
#      failure episode, then allow with a loud attended diagnostic and a warn
#      guard event. Only a verified failure episode (failure notice plus failed
#      epoch, outside away mode) records the attended alarm. A missing failure
#      notice or failed bookkeeping cannot extend that budget; a budget that
#      cannot be locked or written proves no bound, so that stop allows with one
#      repair warning and a warn guard event.
#      Positive supervision allows even if episode reset fails. At the recovery
#      checks only a live watcher or away daemon clears the episode, and an idle
#      verdict leaves it; a Stop with no need at guard entry clears the block
#      budget when no failure notice exists and keeps everything when one does.
#      The budget
#      charges each event epoch once, and it also charges every re-block
#      against an epoch the auto-arm never advanced past the previous
#      re-block (budget_account_current_epoch owns that rule), so an inert
#      hook that leaves the ledger frozen cannot hold the guard in an
#      unbounded re-block loop.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
WATCH="$SCRIPT_DIR/fm-watch.sh"
CLAUDE_MODE=0
CURSOR_MODE=0
AGY_MODE=0
SYNC_WAIT_MS=${FM_CLAUDE_AUTOARM_SYNC_WAIT_MS:-12000}
EPOCH_FRESH=${FM_CLAUDE_AUTOARM_EPOCH_FRESH:-15}
BLOCK_BUDGET=${FM_CLAUDE_TURNEND_BLOCK_BUDGET:-3}
case "$SYNC_WAIT_MS" in ''|*[!0-9]*) SYNC_WAIT_MS=12000 ;; esac
case "$EPOCH_FRESH" in ''|*[!0-9]*|0) EPOCH_FRESH=15 ;; esac
case "$BLOCK_BUDGET" in ''|*[!0-9]*|0) BLOCK_BUDGET=3 ;; esac

for arg in "$@"; do
  case "$arg" in
    --claude) CLAUDE_MODE=1 ;;
    --cursor) CURSOR_MODE=1 ;;
    --agy) AGY_MODE=1 ;;
    *) echo "usage: $(basename "$0") [--claude|--cursor|--agy]" >&2; exit 2 ;;
  esac
done

allow_exit() {
  [ "$AGY_MODE" -eq 1 ] && printf '{}\n'
  exit 0
}

# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"

# Standalone Claude background jobs (CLAUDE_BG_SESSION_CREDENTIAL non-empty) and
# explicit FM_NON_SUPERVISOR=1 tasks running inside a home checkout are not
# primary supervisors unless FM_SUPERVISOR=1 is set; drain piped hook input so
# large payloads never trigger EPIPE, skip parent busy-state updates, and exit 0.
if fm_is_non_supervisor_session; then
  [ -t 0 ] || cat >/dev/null 2>&1 || true
  allow_exit
fi

# A task worker pane marked with FM_TASK_ID must stand down before the EXIT
# trap below is armed, otherwise exiting 0 inside a secondmate checkout would
# still write `idle` to the secondmate's parent busy record.
[ -z "${FM_TASK_ID:-}" ] || { cat >/dev/null 2>&1; allow_exit; }

# A Claude secondmate's home carries .fm-busy-stop (bin/fm-spawn.sh), and this
# guard is then the only Stop writer of the parent home's busy record for that
# gen: every exit records the Stop's outcome, busy when exit 2 blocks it into a
# continuation and idle otherwise. Claude runs Stop hooks in parallel, so a
# second Stop writer could land after this one and flip the verdict.
# shellcheck disable=SC2329 # Invoked by the EXIT trap below.
record_parent_stop_state() {
  local status=$? pointer="$FM_ROOT/.fm-busy-stop" key value writer='' state='' id='' gen='' verdict=idle event=stop
  [ "$CLAUDE_MODE" -eq 1 ] || return 0
  [ -f "$pointer" ] && [ ! -L "$pointer" ] || return 0
  while IFS='=' read -r key value; do
    case "$key" in
      writer) writer=$value ;;
      state) state=$value ;;
      id) id=$value ;;
      gen) gen=$value ;;
    esac
  done < "$pointer"
  [ -n "$state" ] && [ -n "$id" ] && [ -n "$gen" ] && [ -x "$writer" ] || return 0
  if [ "$status" -eq 2 ]; then
    verdict=busy
    event=stop-blocked
  fi
  "$writer" apply "$state" "$id" "$verdict" --gen "$gen" --source claude-hook --event "$event" >/dev/null 2>&1 || true
}
trap record_parent_stop_state EXIT

# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"

# Read the whole turn-end hook payload once; never block on unreadable/absent
# stdin.
PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] || allow_exit

# jq is the repo's established JSON dependency (bin/fm-x-poll.sh uses the same
# "missing jq -> silent no-op" degrade). Without it we cannot safely read the
# loop-guard field, so we must never block - fail open, not noisy.
command -v jq >/dev/null 2>&1 || allow_exit

# A Cursor primary also loads the tracked Claude settings, and Cursor's own
# registration owns its turn boundary through bin/fm-turnend-guard-cursor.sh,
# which calls this guard back with --cursor. Without that flag a Cursor-delivered
# payload is the Claude-compatibility duplicate and must not create a second
# continuation path (docs/turnend-guard.md "Harness integrations").
if [ "$CURSOR_MODE" -eq 0 ] && [ "$AGY_MODE" -eq 0 ] && fm_hook_payload_is_foreign_host "$PAYLOAD"; then
  allow_exit
fi

STOP_HOOK_ACTIVE=$(printf '%s' "$PAYLOAD" | jq -r '
  if type != "object" then error("payload")
  elif has("stopHookActive") then
    if ((.stopHookActive | type) == "boolean") then .stopHookActive else error("stopHookActive") end
  elif has("stop_hook_active") then
    if ((.stop_hook_active | type) == "boolean") then .stop_hook_active else error("stop_hook_active") end
  else false
  end
' 2>/dev/null) || allow_exit
if [ "$CLAUDE_MODE" -eq 0 ] && [ "$AGY_MODE" -eq 0 ] && [ "$STOP_HOOK_ACTIVE" = "true" ]; then
  allow_exit
fi

# --- scope precisely to a PRIMARY checkout ----------------------------------
# A genuinely-marked secondmate home runs its OWN primary firstmate session, so
# force-INCLUDE it as a guarded primary whether treehouse leased it as a linked
# worktree (git-dir != git-common-dir) or it is a git-cloned plain checkout.
# Only an UNMARKED checkout (or one with an invalid marker) falls
# through to the linked-worktree exemption: firstmate hands out crewmate/scout
# task worktrees as genuine linked `git worktree`s (bin/fm-spawn.sh aborts
# otherwise), whose git-dir lives under the parent repo's .git/worktrees/<name>
# and differs from the common (shared) git-dir, while a main, non-worktree
# checkout has the two equal. Child worktrees never carry the gitignored marker,
# so this exempts them while guarding every real secondmate home.
fm_supervisor_hook_active "$FM_ROOT" "$FM_HOME" "$STATE" || allow_exit

# --- the actual predicate ----------------------------------------------------
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# The shared verdict this guard blocks on, and the reason vocabulary every
# supervision guard now shares. Sourced only after the primary-scope check:
# bin/fm-wake-lib.sh creates the state directory on load, and an exempt child
# worktree must stay untouched.
# shellcheck source=bin/fm-supervision-liveness-lib.sh
. "$SCRIPT_DIR/fm-supervision-liveness-lib.sh"
GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
if [ "$CLAUDE_MODE" -eq 1 ]; then
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
fi

BUDGET_FILE="$STATE/.turnend-claude-blocks"
BUDGET_LOCK="$STATE/.turnend-claude-blocks.lock"
OWNER_LOCK="$STATE/.claude-autoarm.lock"
FAILURE_NOTICE="$STATE/.claude-autoarm-failure-notified"
FAILURE_ALARM="$STATE/.claude-autoarm-failure-alarmed"
SESSION_ID=$(printf '%s' "$PAYLOAD" | jq -r '.session_id // "unknown"' 2>/dev/null || printf 'unknown')
budget_reset() {
  [ "$CLAUDE_MODE" -eq 1 ] || return 0
  fm_lock_try_acquire "$BUDGET_LOCK" || return 0
  rm -f "$BUDGET_FILE" 2>/dev/null || true
  fm_lock_release "$BUDGET_LOCK"
}

if ! fm_supervision_needed "$STATE"; then
  [ -e "$FAILURE_NOTICE" ] || budget_reset
  [ "$AGY_MODE" -ne 1 ] \
    || fm_agy_repair_budget_reset_when "$STATE" fm_agy_not fm_supervision_needed "$STATE"
  allow_exit
fi
SUP_EPISODE_UNHEALTHY=0

# Guard telemetry (docs/guard-spec.md "Instrumentation"). bin/fm-guard-event.sh
# is the single writer and always exits 0, and both calls are best-effort, so
# telemetry can never change this guard's decision or output.
# Every row carries the supervision need as its rule, from a fixed set and in
# the precedence the refusal text names it, so metrics can split blocks by
# cause; a recovery allow carries the same rule, because bin/fm-guard-metrics.sh
# pairs an allow only with denies of its own rule.
need_rule() {
  if [ "${FM_SUP_IN_FLIGHT:-0}" -gt 0 ]; then
    printf 'tasks-in-flight'
  elif [ "${FM_SUP_SOURCES:-0}" -gt 0 ]; then
    printf 'process-event-sources'
  elif [ "${FM_SUP_CHECKS:-0}" -gt 0 ]; then
    printf 'custom-checks'
  elif [ "${FM_SUP_QUEUE_PENDING:-false}" = true ]; then
    printf 'queued-wakes'
  else
    printf 'relay-polling'
  fi
}
guard_event() {
  "$SCRIPT_DIR/fm-guard-event.sh" turnend-supervision-block "$@" --rule "$(need_rule)" --session "$SESSION_ID" 2>/dev/null || true
}

# An allow is a recovery only when this episode was unhealthy earlier: either
# this stop found supervision off, or a Claude block budget/notice from an
# earlier stop in the same episode is still open. A stop that was healthy from
# the start is not a recovery and emits nothing (the non-Claude path keeps no
# episode state, so it emits only its deny).
guard_event_allow() {
  [ "$SUP_EPISODE_UNHEALTHY" -eq 1 ] || return 0
  guard_event allow --source-ok "${FM_SUP_SOURCE_OK:-true}" --cleared-by continue
}

# Episode state is bookkeeping, not a supervision proof. At these recovery checks
# only a live watcher or away daemon ends the episode: an idle verdict leaves it
# open. Leave it intact for a later reset when contended or unwritable; never
# block a live owner.
episode_reset_if_supervised() {  # [held]
  case "$FM_SUP_REASON" in
    watcher|away-daemon) fm_failure_episode_reset "$STATE" "$@" || true ;;
  esac
}

# shellcheck disable=SC2329 # Invoked by name through fm_agy_repair_budget_reset_when.
supervision_is_live() {
  fm_supervision_liveness "$STATE" "$GRACE" "$WATCH" "$FM_HOME"
  [ "$FM_SUP_LIVE" = live ]
}

# One owner of the "supervision is on, let this turn end" exit contract, shared
# by every proof of supervision below.
allow_supervised_stop() {
  if [ "$AGY_MODE" -eq 1 ]; then
    fm_agy_repair_budget_reset_when "$STATE" supervision_is_live
    printf '{}\n'
    exit 0
  fi
  [ "$CLAUDE_MODE" -eq 1 ] || exit 0
  guard_event_allow
  episode_reset_if_supervised
  exit 0
}

# The boundary verdict in bin/fm-supervision-liveness-lib.sh owns the
# beacon-age, lock-owner, and away/quiet-daemon checks: a live identity-matched
# watcher, or away/quiet mode's live daemon with a beacon inside $GRACE. A live
# verdict is the only
# thing that lets this turn end here; off and unknown continue below, where a
# non-Claude harness blocks and the Claude Stop-hook path blocks inside its budget.
fm_supervision_liveness "$STATE" "$GRACE" "$WATCH" "$FM_HOME"
if [ "$FM_SUP_LIVE" != live ]; then
  SUP_EPISODE_UNHEALTHY=1
elif [ "$CLAUDE_MODE" -eq 1 ] \
  && { [ -e "$BUDGET_FILE" ] || [ -e "$FAILURE_NOTICE" ]; }; then
  SUP_EPISODE_UNHEALTHY=1
fi
if [ "$FM_SUP_LIVE" = live ]; then
  allow_supervised_stop
fi

repair_line() {
  local afk x_mode
  afk=0
  [ -e "$STATE/.afk" ] && afk=1
  x_mode=0
  [ -f "$CONFIG/x-mode.env" ] && x_mode=1
  if [ "$AGY_MODE" -eq 1 ]; then
    "$SCRIPT_DIR/fm-supervision-instructions.sh" --harness agy --afk "$afk" --x-mode "$x_mode" --repair-line 2>/dev/null \
      || printf '%s\n' 'tasks in flight, no live watcher - repair missing watcher supervision according to the session-start operating block before ending the turn'
  else
    "$SCRIPT_DIR/fm-supervision-instructions.sh" --afk "$afk" --x-mode "$x_mode" --repair-line 2>/dev/null \
      || printf '%s\n' 'tasks in flight, no live watcher - repair missing watcher supervision according to the session-start operating block before ending the turn'
  fi
}

block_stop() {
  local reason rule msg repeat source_ok
  if [ "$AGY_MODE" -eq 1 ] && ! fm_agy_repair_budget_charge "$STATE"; then
    printf '{}\n'
    exit 0
  fi
  reason=$(repair_line)
  rule='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
  msg=$(
    printf '●%s\n' "$rule"
    printf '●  TURN WOULD END BLIND - SUPERVISION IS OFF\n'
    if [ "$FM_SUP_IN_FLIGHT" -gt 0 ]; then
      printf '●  %s task(s) in flight, but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_IN_FLIGHT" "$FM_SUP_BEACON_DESC"
    elif [ "$FM_SUP_SOURCES" -gt 0 ]; then
      printf '●  %s process-event source(s) registered, but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_SOURCES" "$FM_SUP_BEACON_DESC"
    elif [ "$FM_SUP_CHECKS" -gt 0 ]; then
      printf '●  %s registered custom check(s), but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_CHECKS" "$FM_SUP_BEACON_DESC"
    elif [ "$FM_SUP_QUEUE_PENDING" = true ]; then
      printf '●  Unread wake(s) queued, but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_BEACON_DESC"
    else
      printf '●  X-mode relay polling needs supervision, but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_BEACON_DESC"
    fi
    if [ "$CLAUDE_MODE" -eq 1 ]; then
      printf '●  The Stop-owned auto-arm did not claim this home either, so recovery is NOT already under way.\n'
    fi
    printf '●  %s\n' "$reason"
    printf '●%s\n' "$rule"
  )
  # One deny row per blocked stop. --repeat is this guard's own attempt count:
  # the Claude or agy continuation count when charged, else 1.
  if [ "$AGY_MODE" -eq 1 ]; then
    repeat=${cur_blocks:-1}
  else
    repeat=${COUNT:-1}
  fi
  case "$repeat" in ''|*[!0-9]*|0) repeat=1 ;; esac
  source_ok=true
  [ "${FM_SUP_SOURCE_OK:-true}" = false ] && source_ok=false
  guard_event deny --source-ok "$source_ok" --repeat "$repeat"
  if [ "$AGY_MODE" -eq 1 ]; then
    jq -cn --arg r "$msg" '{decision:"continue",reason:$r}'
    exit 0
  fi
  printf '%s\n' "$msg" >&2
  exit 2
}

# Another verified live session owns the home lock under the shared
# ancestry-or-trusted-id verdict. This session is read-only and cannot arm or
# repair supervision without
# stealing ownership, so blocking its Stop would create an impossible loop.
# Report the ownership conflict as a diagnostic and let this turn end safely;
# the owning session remains responsible for restoring the watcher.
# This is the one allow that is deliberately not a "cleared by continue"
# recovery - the read-only session cannot act, and the owning session's own
# continuation owns the recovery - so it emits no allow event. It is the
# shared API's documented carve-out for this guard, kept here because the
# foreign-owner identity proof is Claude's cooperative-mode decision, not a
# liveness verdict.
if [ "$CLAUDE_MODE" -eq 1 ] && fm_session_lock_foreign_owner_live "$STATE"; then
  printf '{"systemMessage":"FIRSTMATE SUPERVISION IS OWNED BY ANOTHER LIVE SESSION: this read-only session cannot and should not arm or repair the watcher (lock owner pid %s). Allowing this turn to end safely; the owning session must restore supervision."}\n' \
    "$FM_SESSION_LOCK_FOREIGN_OWNER_PID"
  exit 0
fi

if [ "$CLAUDE_MODE" -eq 0 ]; then
  block_stop
fi

# --- --claude cooperative path -----------------------------------------------
# The Stop-owned auto-arm fires on the same Stop event. Give it a brief bounded
# window to prove it owns recovery for this event epoch before consuming one of
# Claude's bounded continuations.
#
# Budget accounting, under the budget lock. Sets COUNT (the session's
# consumed continuations, including this one) and BUDGET_INITIALIZED_FAILURE.
# The ledger's epoch identity is what is charged: a new epoch charges once,
# and an epoch this same invocation already charged is never charged again,
# because the wait loop above can observe one fresh terminal epoch many times
# before the block decision. Across Stops the two callers differ:
#   - observe (the allow paths in autoarm_owns_recovery): seeing an
#     already-charged epoch again is free - it is the same claim, seen again.
#   - block (the re-block path): a re-block against the epoch the previous
#     re-block already charged is a new consumed continuation, because the
#     auto-arm advanced nothing between the two Stops - it did not participate
#     at all, which is exactly the absence this budget bounds. Charging only
#     epoch changes let an inert hook (identity-gated, never fired, or failing
#     before its generation claim) freeze the ledger and the count together,
#     so the guard re-blocked without limit and the attended fail-open below
#     never became reachable.
BUDGET_CHARGED_EPOCH=
budget_account_current_epoch() {  # [observe|block]
  local mode=${1:-observe} current_epoch outcome old_session old_count old_epoch tmp initialized charged
  fm_lock_try_acquire "$BUDGET_LOCK" || return 1
  if [ -d "$BUDGET_FILE" ]; then
    fm_lock_release "$BUDGET_LOCK"
    return 1
  fi
  current_epoch=$(sed -n '1s/^epoch=\([0-9][0-9]*\) .*/\1/p' "$STATE/.claude-autoarm-epoch" 2>/dev/null || true)
  outcome=$(sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$STATE/.claude-autoarm-epoch" 2>/dev/null || true)
  initialized=0
  charged=0
  COUNT=0
  if [ -f "$BUDGET_FILE" ]; then
    old_session=$(sed -n '1s/^session=//p' "$BUDGET_FILE" 2>/dev/null || true)
    old_count=$(sed -n '2s/^count=//p' "$BUDGET_FILE" 2>/dev/null || true)
    old_epoch=$(sed -n '3s/^epoch=//p' "$BUDGET_FILE" 2>/dev/null || true)
    case "$old_count" in
      ''|*[!0-9]*) old_count=0 ;;
    esac
    if [ "$old_session" = "$SESSION_ID" ]; then
      COUNT=$old_count
      if [ -n "$current_epoch" ] && [ "$old_epoch" = "$current_epoch" ]; then
        if [ "$mode" = block ] && [ "$BUDGET_CHARGED_EPOCH" != "$current_epoch" ]; then
          COUNT=$((COUNT + 1))
          charged=1
        fi
      else
        COUNT=$((COUNT + 1))
        charged=1
      fi
    fi
  fi
  if [ ! -f "$BUDGET_FILE" ] || [ "${old_session:-}" != "$SESSION_ID" ]; then
    charged=1
    case "$outcome" in
      failed|failed-suppressed)
        if [ -e "$FAILURE_NOTICE" ] && [ "$mode" != block ]; then
          initialized=1
          charged=0
          COUNT=0
        else
          COUNT=1
        fi
        ;;
      *) COUNT=1 ;;
    esac
  fi
  tmp="$BUDGET_FILE.tmp.$$"
  if ! printf 'session=%s\ncount=%s\nepoch=%s\n' "$SESSION_ID" "$COUNT" "$current_epoch" > "$tmp" 2>/dev/null \
    || ! mv -f "$tmp" "$BUDGET_FILE" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    fm_lock_release "$BUDGET_LOCK"
    return 1
  fi
  rm -f "$tmp" 2>/dev/null || true
  [ "$charged" -eq 0 ] || BUDGET_CHARGED_EPOCH=$current_epoch
  BUDGET_INITIALIZED_FAILURE=$initialized
  fm_lock_release "$BUDGET_LOCK"
  return 0
}

supervision_live() {
  fm_supervision_liveness "$STATE" "$GRACE" "$WATCH" "$FM_HOME"
  [ "$FM_SUP_LIVE" = live ]
}

autoarm_owns_recovery() {
  local pid role outcome age
  supervision_live && return 0
  # A live OPEN generation claim owns recovery: the ledger names a live,
  # identity-matched owner still arming that is not stuck (fm_autoarm_claim_open
  # in bin/fm-wake-lib.sh owns that predicate, including session reachability).
  # A finished, dead, identity-mismatched, or stuck claim deliberately fails it
  # and falls through, because treating such a claim as ownership is what let a
  # dead watcher go unnoticed for turn after turn; the outcome cases below still
  # cover a claim that finished moments ago, so a genuine handoff is not
  # duplicated, while a stale one now reaches the block.
  if fm_autoarm_claim_open "$STATE" "$GRACE"; then
    [ ! -e "$FAILURE_NOTICE" ] || budget_account_current_epoch || true
    return 0
  fi
  # Legacy shim: a pre-generation build's claim holds the owner lock with the
  # autoarm role for its whole cycle; defer to it under the legacy abandonment
  # proof so an upgrade mid-session cannot double-arm.
  pid=$(cat "$OWNER_LOCK/pid" 2>/dev/null || true)
  role=$(fm_lock_role "$OWNER_LOCK" 2>/dev/null || true)
  if fm_pid_alive "$pid" && [ "$role" = autoarm ] \
    && ! fm_autoarm_claim_abandoned "$STATE" "$GRACE"; then
    [ ! -e "$FAILURE_NOTICE" ] || budget_account_current_epoch || true
    return 0
  fi
  outcome=$(sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$STATE/.claude-autoarm-epoch" 2>/dev/null || true)
  case "$outcome" in
    rewake)
      age=$(fm_path_age "$STATE/.claude-autoarm-epoch")
      if [ "$age" -lt "$EPOCH_FRESH" ]; then
        [ ! -e "$FAILURE_NOTICE" ] || budget_account_current_epoch || true
        return 0
      fi
      ;;
    failed)
      age=$(fm_path_age "$STATE/.claude-autoarm-epoch")
      if [ "$age" -lt "$EPOCH_FRESH" ] && [ -e "$FAILURE_NOTICE" ] \
        && budget_account_current_epoch; then
        [ "$BUDGET_INITIALIZED_FAILURE" -eq 1 ] && return 0
      fi
      ;;
    failed-suppressed)
      age=$(fm_path_age "$STATE/.claude-autoarm-epoch")
      if [ "$age" -lt "$EPOCH_FRESH" ] && [ -e "$FAILURE_NOTICE" ] \
        && budget_account_current_epoch; then
        :
      fi
      ;;
  esac
  return 1
}

terminal_fail_open() {
  local pid role old_session old_count
  [ "$COUNT" -gt "$BLOCK_BUDGET" ] || return 1
  failure_episode_verified || return 1
  [ ! -e "$FAILURE_ALARM" ] || return 1
  # A live open generation claim is a concurrent recovery decision to step
  # aside for, exactly like the legacy live-owner case below.
  fm_autoarm_claim_open "$STATE" "$GRACE" && return 2
  if ! fm_lock_try_acquire "$OWNER_LOCK"; then
    pid=$(cat "$OWNER_LOCK/pid" 2>/dev/null || true)
    role=$(fm_lock_role "$OWNER_LOCK" 2>/dev/null || true)
    # Same legacy abandonment test as autoarm_owns_recovery: a claim whose
    # ledger entry is already terminal, or whose recorded pid-identity no
    # longer matches the live pid, is not a concurrent owner to step aside
    # for. Stepping aside for one here allows the stop silently, and the
    # episode's one attended alarm would never fire, so clear the abandoned
    # claim and let this decision finish instead. Failing to clear it takes the
    # loud attended diagnostic rather than a silent allow.
    if fm_pid_alive "$pid" && [ "$role" = autoarm ] \
      && ! fm_autoarm_claim_abandoned "$STATE" "$GRACE"; then
      return 2
    fi
    fm_autoarm_release_abandoned "$STATE" "$GRACE" || return 1
    fm_lock_try_acquire "$OWNER_LOCK" || return 1
  fi
  if ! fm_lock_set_role "$OWNER_LOCK" terminal-check; then
    fm_lock_release "$OWNER_LOCK"
    return 1
  fi
  if ! fm_lock_try_acquire "$BUDGET_LOCK"; then
    fm_lock_release "$OWNER_LOCK"
    return 1
  fi
  old_session=$(sed -n '1s/^session=//p' "$BUDGET_FILE" 2>/dev/null || true)
  old_count=$(sed -n '2s/^count=//p' "$BUDGET_FILE" 2>/dev/null || true)
  case "$old_count" in
    ''|*[!0-9]*) old_count=0 ;;
  esac
  role=$(fm_lock_role "$OWNER_LOCK" 2>/dev/null || true)
  if [ "$role" != terminal-check ] || [ "$old_session" != "$SESSION_ID" ] \
    || [ "$old_count" -le "$BLOCK_BUDGET" ] || ! failure_episode_verified \
    || [ -e "$FAILURE_ALARM" ]; then
    fm_lock_release "$BUDGET_LOCK"
    fm_lock_release "$OWNER_LOCK"
    return 1
  fi
  if supervision_live; then
    episode_reset_if_supervised held
    fm_lock_release "$BUDGET_LOCK"
    fm_lock_release "$OWNER_LOCK"
    return 2
  fi
  # Re-check for a live open generation claim now that both locks are held: a
  # claimant that published "arming" between the pre-check above and the lock
  # acquisition is active recovery, and alarming over it would fire the
  # episode's one attended fail-open while a continuation is under way.
  if fm_autoarm_claim_open "$STATE" "$GRACE"; then
    fm_lock_release "$BUDGET_LOCK"
    fm_lock_release "$OWNER_LOCK"
    return 2
  fi
  if ! (set -C; : > "$FAILURE_ALARM") 2>/dev/null; then
    fm_lock_release "$BUDGET_LOCK"
    fm_lock_release "$OWNER_LOCK"
    return 1
  fi
  fm_lock_release "$BUDGET_LOCK"
  fm_lock_release "$OWNER_LOCK"
  return 0
}

failure_episode_verified() {
  local outcome
  [ ! -e "$STATE/.afk" ] || return 1
  [ -e "$FAILURE_NOTICE" ] || return 1
  outcome=$(sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$STATE/.claude-autoarm-epoch" 2>/dev/null || true)
  case "$outcome" in
    failed|failed-suppressed) return 0 ;;
    *) return 1 ;;
  esac
}

i=0
while [ "$i" -lt $((SYNC_WAIT_MS / 100)) ]; do
  if autoarm_owns_recovery; then
    if supervision_live; then
      episode_reset_if_supervised
    fi
    guard_event_allow
    exit 0
  fi
  sleep 0.1
  i=$((i + 1))
done
if autoarm_owns_recovery; then
  if supervision_live; then
    episode_reset_if_supervised
  fi
  guard_event_allow
  exit 0
fi

# No automatic recovery was proved: every re-block on this Claude Stop-hook
# path consumes the same budget.
# A budget that cannot be locked or written cannot prove a bound on another
# block, and an unbounded repair/Stop loop is the worse harm, so that stop
# allows with the repair command once as a warning and a reasoned warn event.
allow_unbudgeted_stop() {
  jq -cn --arg repair "$(repair_line)" \
    '{systemMessage: ("FIRSTMATE SUPERVISION IS OFF and the turn-end block budget cannot be locked or written, so this stop is allowed instead of blocked. Repair: " + $repair)}'
  guard_event warn --source-ok "${FM_SUP_SOURCE_OK:-true}" --cleared-by budget-unavailable
  exit 0
}
budget_account_current_epoch block || allow_unbudgeted_stop
[ "$COUNT" -gt "$BLOCK_BUDGET" ] || block_stop
terminal_fail_open
terminal_status=$?
if [ "$terminal_status" -eq 2 ]; then
  guard_event_allow
  exit 0
fi
if [ "$FM_SUP_IN_FLIGHT" -gt 0 ]; then
  NEED_DESC="$FM_SUP_IN_FLIGHT task(s) in flight"
elif [ "$FM_SUP_SOURCES" -gt 0 ]; then
  NEED_DESC="$FM_SUP_SOURCES process-event source(s) registered"
elif [ "$FM_SUP_CHECKS" -gt 0 ]; then
  NEED_DESC="$FM_SUP_CHECKS registered custom check(s)"
elif [ "$FM_SUP_QUEUE_PENDING" = true ]; then
  NEED_DESC="unread wake(s) queued"
else
  NEED_DESC="X-mode relay polling active"
fi
printf '{"systemMessage":"FIRSTMATE SUPERVISION IS GENUINELY DOWN: %s, no live supervisor or automatic recovery was proved, and the block budget is exhausted. Keep this session attended and diagnose the automatic Stop-hook and watcher startup, including episode bookkeeping, before relying on unattended supervision."}\n' "$NEED_DESC"
guard_event warn --source-ok "${FM_SUP_SOURCE_OK:-true}" --cleared-by budget-exhausted
exit 0
