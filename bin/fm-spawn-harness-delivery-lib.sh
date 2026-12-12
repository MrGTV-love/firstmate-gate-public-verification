#!/usr/bin/env bash
# fm-spawn-harness-delivery-lib.sh - pane transport and fail/cleanup helpers for
# bin/fm-spawn.sh.
#
# Extracted from bin/fm-spawn.sh with zero behavioral changes so source-aware
# ShellCheck stays under its per-root memory cap.

spawn_send_text_line() { # <target> <text>
  case "$BACKEND" in
  tmux) fm_backend_tmux_send_text_line "$1" "$2" ;;
  herdr) fm_backend_herdr_send_text_line "$1" "$2" ;;
  zellij) fm_backend_zellij_send_text_line "$1" "$2" "$W" ;;
  orca) fm_backend_orca_send_text_line "$1" "$2" ;;
  cmux) fm_backend_cmux_send_text_line "$1" "$2" "$W" ;;
  esac
}
spawn_current_path() { # <target>
  case "$BACKEND" in
  tmux) fm_backend_tmux_current_path "$1" ;;
  herdr) fm_backend_herdr_current_path "$1" ;;
  zellij) fm_backend_zellij_current_path "$1" "$W" ;;
  cmux) fm_backend_cmux_current_path "$1" "$W" ;;
  esac
}
spawn_send_literal() { # <target> <text>
  case "$BACKEND" in
  tmux) fm_backend_tmux_send_literal "$1" "$2" ;;
  herdr) fm_backend_herdr_send_literal "$1" "$2" ;;
  zellij) fm_backend_zellij_send_literal "$1" "$2" "$W" ;;
  orca) fm_backend_orca_send_literal "$1" "$2" ;;
  cmux) fm_backend_cmux_send_literal "$1" "$2" "$W" ;;
  esac
}
spawn_send_key() { # <target> <key>
  case "$BACKEND" in
  tmux) fm_backend_tmux_send_key "$1" "$2" ;;
  herdr) fm_backend_herdr_send_key "$1" "$2" ;;
  zellij) fm_backend_zellij_send_key "$1" "$2" "$W" ;;
  orca) fm_backend_orca_send_key "$1" "$2" ;;
  cmux) fm_backend_cmux_send_key "$1" "$2" "$W" ;;
  esac
}

# Run one backend send whose failure ends the spawn. Under `set -e` a failed send
# would otherwise end the script with exit 1, and a backend wrapper such as
# Orca's adds no text saying why; name the backend and the send instead.
spawn_send_or_abort() { # <what> <send-function> <arg>...
  local what=$1
  shift
  "$@" && return 0
  echo "error: $BACKEND backend send failed for task $ID ($what); spawn aborted" >&2
  exit 1
}

kimi_capture() {
  fm_backend_capture "$BACKEND" "$T" 120 "$W" 2>/dev/null || true
}

# Trust decisions read the visible pane only. The dialog is a TUI frame, so a
# scrollback-backed capture keeps reporting it long after Kimi redrew past it -
# which would storm Enter into a live composer and then fail an already trusted
# spawn for a dialog that did clear. There is deliberately no fallback to the
# bounded capture: the spawn refuses at preflight on a backend that cannot read
# the viewport, a read that fails outright fails readiness with its exit status
# and the backend's own error on stderr, and only a successful empty read is
# absence of evidence, which the poll loop treats as a skipped poll.
kimi_visible_capture() {
  fm_backend_visible_capture "$BACKEND" "$T" "$W"
}

# Kimi launch-readiness and delivery route their composer-emptiness half
# through the shared classifier (bin/fm-composer-lib.sh via
# fm_backend_composer_state), the same owner every steer and injection guard
# reads. This retired a fourth, spawn-local copy of composer shape knowledge -
# a hardcoded bordered `│ > │` regex that would have silently broken kimi
# spawn readiness fleet-wide the day kimi's TUI goes borderless the way
# claude's did. The banner and brief-echo greps below are launch-progress
# signals, not composer shapes, so they stay here.
kimi_composer_is_empty() {
  [ "$(fm_backend_composer_state "$BACKEND" "$T" "$W" 2>/dev/null)" = empty ]
}

# The navigation hint is matched as its two distinctive tokens rather than as
# one row: a pane narrower than the row wraps it, and a wrapped hint is still
# the complete dialog waiting for an answer.
kimi_trust_dialog_is_visible() { # <plain-pane-capture>
  local pane=$1
  case "$pane" in *'Trust this folder?'*) ;; *) return 1 ;; esac
  case "$pane" in *'↑↓ navigate'*) ;; *) return 1 ;; esac
  case "$pane" in *'Enter select'*) ;; *) return 1 ;; esac
  case "$pane" in *'❯ Trust this folder'*) ;; *) return 1 ;; esac
  case "$pane" in *"Don't trust"*) ;; *) return 1 ;; esac
}

# The complete dialog above decides whether to press Enter. Any single marker
# of it on the visible pane decides whether that pane is safe to call ready: a
# capture caught mid-redraw and one that has painted only the dialog's box
# title both fail the complete-dialog test while the dialog is still up and
# waiting, with Kimi's startup banner sitting above it in that same capture.
# Treating such a pane as ready would type the brief pointer into the dialog
# and lose it.
kimi_trust_marker_is_present() { # <plain-pane-capture>
  case "$1" in *'Trust this folder'* | *"Don't trust"*) return 0 ;; esac
  return 1
}

# A successful key send is not evidence that Kimi accepted trust. Only the
# ordinary readiness signals in a later capture prove advancement.
kimi_ready_signal_is_present() { # <plain-pane-capture>
  case "$1" in *'Welcome to Kimi Code!'*) return 0 ;; esac
  kimi_composer_is_empty
}

kimi_delivery_is_confirmed() { # <plain-pane-capture>
  local pane=$1
  kimi_composer_is_empty || return 1
  if { grep -Fq '✨' <<<"$pane" &&
    grep -Fq 'Read the brief at' <<<"$pane"; } ||
    grep -qiE 'context:[[:space:]]*(0\.[0-9]*[1-9][0-9]*|[1-9][0-9]*([.][0-9]+)?)[[:space:]]*%' <<<"$pane"; then
    return 0
  fi
  return 1
}

spawn_status_append() { # <status-line>
  local rc=0
  fm_status_append_line "$STATE/$ID.status" "$1" || rc=$?
  [ "$rc" -eq 0 ] || echo "warning: could not record the status line in $STATE/$ID.status (exit $rc): $1" >&2
  return 0
}

kimi_spawn_fail() { # <detail>
  SPAWN_BRIEF_FAILURE_REASON=$1
  spawn_status_append "$(status_stamp_line "failed: $1")"
  echo "error: $1; inspect window $T" >&2
}

rovo_capture() {
  fm_backend_capture "$BACKEND" "$T" 120 "$W" 2>/dev/null || true
}

rovo_composer_is_empty() {
  [ "$(fm_backend_composer_state "$BACKEND" "$T" "$W" 2>/dev/null)" = empty ]
}

rovo_spawn_fail() { # <detail>
  # shellcheck disable=SC2034 # Read by bin/fm-spawn.sh exit cleanup.
  SPAWN_BRIEF_FAILURE_REASON=$1
  spawn_status_append "$(status_stamp_line "failed: $1")"
  echo "error: $1; inspect window $T" >&2
  rovo_endpoint_cleanup
}

# The launch-then-confirm gates run after the task record is published, when
# ORCA_ABORT_CLEANUP is already cleared and neither the abort trap nor a
# teardown owns this endpoint yet, so a gate failure must close the launched
# process here or it keeps running as an orphaned autonomous agent outside
# task control. Mirrors fm-teardown.sh's own generic kill call. On orca only
# the exact terminal is closed: that stops the CLI while its worktree stays
# for the record's own teardown, which owns worktree deletion.
rovo_endpoint_cleanup() {
  if [ "$BACKEND" = orca ]; then
    # shellcheck disable=SC2034 # Read by bin/fm-spawn.sh exit cleanup.
    fm_backend_kill orca "$T" 2>/dev/null && SPAWN_ENDPOINT_CLOSED=1 || true
    return 0
  fi
  local tab_id=
  [ "$BACKEND" = zellij ] && tab_id=$ZELLIJ_TAB_ID
  # shellcheck disable=SC2034 # Read by bin/fm-spawn.sh exit cleanup.
  fm_backend_kill "$BACKEND" "$T" "$tab_id" "fm-$ID" 2>/dev/null && SPAWN_ENDPOINT_CLOSED=1 || true
}


# agy carries its brief on the launch command, so it needs no delivery gate,
# but a worktree agy does not trust parks the TUI on the folder-trust dialog
# and an unanswered dialog sends the turn into agy's scratch directory instead
# of the worktree. The trust is pre-registered before launch
# (bin/fm-agy-trust.sh, verified to remove the dialog), and this gate is the
# backstop in the rovo/kimi launch-then-confirm shape: answer the dialog once
# with the preselected safe default if it renders anyway, then require
# positive proof that the brief is being processed - the same verdict the
# supervisor reads (Herdr's native working state or the pinned `esc to cancel`
# status row through fm_busy_classify) - before the spawn reports success.
# The gate is strict about ordering because on Herdr the native working
# verdict is known to coexist with an unanswered dialog: a busy verdict counts
# only when the path was pre-registered or the dialog has been seen and
# answered; on an unregistered path it keeps polling for the dialog instead.
AGY_TRUST_DIALOG='Do you trust the contents of this project?'
# shellcheck disable=SC2034 # Updated by agy_wait_for_working in bin/fm-spawn.sh.
AGY_TRUST_ANSWERED=0

agy_capture() {
  fm_backend_rendered_capture "$BACKEND" "$T" 120 "$W" 2>/dev/null || true
}

agy_pane_shows_trust_dialog() {  # <plain-pane-capture>
  grep -Fq "$AGY_TRUST_DIALOG" <<<"$1"
}

agy_pane_is_working() {  # <plain-pane-capture>
  case "$(fm_busy_classify "$BACKEND" "$T" agy "$ID" "$STATE" "$1" rendered)" in
    busy*) return 0 ;;
  esac
  return 1
}

agy_spawn_fail() {  # <detail>
  spawn_status_append "$(status_stamp_line "failed: $1")"
  echo "error: $1; inspect window $T" >&2
  rovo_endpoint_cleanup
}

dsh_spawn_fail() {  # <detail>
  spawn_status_append "$(status_stamp_line "failed: $1")"
  echo "error: $1; inspect window $T" >&2
  rovo_endpoint_cleanup
}
