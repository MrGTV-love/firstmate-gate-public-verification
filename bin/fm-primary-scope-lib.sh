#!/usr/bin/env bash
# Shared checkout-vs-home and supervisor-hook eligibility predicates for tracked
# hooks that must act only in a genuine firstmate operational home.
# This file is sourced by hook entrypoints and has no side effects on source.
#
# Domain model:
#   - Code root ($root): holds tracked AGENTS.md and bin/.
#   - Operational home ($home, with $state): holds state/, data/, config/, and
#     projects/. A plain git clone without state/ is an inert code checkout by
#     default; bin/fm-init-home.sh stamps .fm-primary-home and creates state/.
#   - .fm-dev-checkout at $home explicitly marks a directory (including one with
#     pre-existing state/) as a non-home code checkout so supervisor hooks stand
#     down cleanly.
#   - .fm-secondmate-home force-includes a seeded linked secondmate home.
#   - Legacy primary homes (plain git checkout with existing state/ and no
#     .fm-dev-checkout) remain eligible without manual migration.

_FM_PRIMARY_SCOPE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Return 0 when $1 carries a genuine secondmate-home marker.
fm_root_is_secondmate_home() {
  local marker="$1/.fm-secondmate-home" id LC_ALL=C
  [ -L "$marker" ] && return 1
  [ -f "$marker" ] || return 1
  IFS= read -r id < "$marker" 2>/dev/null || return 1
  id=${id//[[:space:]]/}
  [ -n "$id" ] || return 1
  case "$id" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

# Return 0 when $1 carries an explicit primary-home marker written by
# bin/fm-init-home.sh.
fm_root_is_primary_home() {
  local marker="$1/.fm-primary-home"
  [ ! -L "$marker" ] && [ -f "$marker" ]
}

# Return 0 when $1 is explicitly marked as a code-only dev/repair checkout.
fm_root_is_dev_checkout() {
  local marker="$1/.fm-dev-checkout"
  [ ! -L "$marker" ] && [ -f "$marker" ]
}

# Return 0 when $1 is a valid Firstmate code root and $2 (default $1) qualifies
# as an operational home identity, regardless of whether its state dir exists
# yet. A pane that FM_TASK_ID marks as a task worker never matches. A home
# carrying .fm-dev-checkout never matches. A valid .fm-secondmate-home or
# .fm-primary-home marker qualifies $home directly (supporting linked secondmate
# homes and decoupled FM_HOME paths outside a git checkout). Otherwise only a
# plain checkout qualifies (legacy primary home), never a linked task worktree.
fm_primary_root_matches() {
  local root=$1 home=${2:-$1} check_dir git_dir git_common_dir
  [ -z "${FM_TASK_ID:-}" ] || return 1
  [ -f "$root/AGENTS.md" ] || return 1
  [ -d "$root/bin" ] || return 1
  fm_root_is_dev_checkout "$home" && return 1
  if fm_root_is_secondmate_home "$home" || fm_root_is_primary_home "$home"; then
    return 0
  fi
  check_dir=$home
  if ! git -C "$home" rev-parse --git-dir >/dev/null 2>&1; then
    [ "$home" != "$root" ] || return 1
    fm_root_is_dev_checkout "$root" && return 1
    if fm_root_is_secondmate_home "$root" || fm_root_is_primary_home "$root"; then
      return 0
    fi
    check_dir=$root
  fi
  git_dir=$(git -C "$check_dir" rev-parse --git-dir 2>/dev/null) || return 1
  git_common_dir=$(git -C "$check_dir" rev-parse --git-common-dir 2>/dev/null) || return 1
  [ "$git_dir" = "$git_common_dir" ]
}

# Return 0 when $1 is a valid code root, $3 (default $1) is an operational home
# identity, and its effective state dir $2 already exists.
fm_primary_scope_matches() {
  local root=$1 state=$2 home=${3:-$1}
  fm_primary_root_matches "$root" "$home" && [ -d "$state" ]
}

# Single supervisor-hook eligibility gate for tracked hooks:
#   fm_supervisor_hook_active <root> <home> <state>
# Returns 0 only when this process is an eligible supervisor session operating
# on an initialized operational home (not a no-mistakes gate agent, not a
# non-supervisor session, not a task worker, not a dev checkout, and with $state
# already present).
fm_supervisor_hook_active() {
  local root=$1 home=$2 state=$3
  if ! declare -F fm_is_non_supervisor_session >/dev/null 2>&1 \
    && [ -r "$_FM_PRIMARY_SCOPE_DIR/fm-hook-host-lib.sh" ]; then
    # shellcheck source=bin/fm-hook-host-lib.sh
    . "$_FM_PRIMARY_SCOPE_DIR/fm-hook-host-lib.sh"
  fi
  if declare -F fm_is_non_supervisor_session >/dev/null 2>&1; then
    fm_is_non_supervisor_session && return 1
  fi
  fm_primary_scope_matches "$root" "$state" "$home"
}
