#!/usr/bin/env bash
# Opt-in Git pre-push hook running Firstmate's fast CI guards locally before any
# git push reaches the remote, so seconds-long CI guards (coverage, pr-guards,
# doc-audience, changed-file lint) fail locally instead of wasting a CI cycle.
#
# Usage:
#   fm-prepush-hook.sh check [--repo DIR] [--base REF]
#   fm-prepush-hook.sh install [--repo DIR]
#   fm-prepush-hook.sh remove [--repo DIR]
#   fm-prepush-hook.sh status [--repo DIR]
#
# Environment:
#   FM_ALLOW_UNCHECKED_PUSH=1  Emergency override bypassing the local pre-push
#                              fast-guard check (recorded as a guard event).
#
# Safety:
#   - `check` fails closed if Git worktree or fast-guards runner cannot be resolved.
#   - `install` and `remove` only manage files carrying the Firstmate marker and
#     never overwrite or delete unmanaged hooks or symbolic links.
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SELF="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
MARKER="# FIRSTMATE-MANAGED-PREPUSH-HOOK"
HOOK_NAME="pre-push"

usage() {
  sed -n '2,19{s/^# \{0,1\}//;p;}' "$0"
}

emit_event() {
  [ -x "$SCRIPT_DIR/fm-guard-event.sh" ] || return 0
  "$SCRIPT_DIR/fm-guard-event.sh" prepush-fast-ci-guards "$@" >/dev/null 2>&1 || true
}

ACTION=${1:-}
case "$ACTION" in
  check|install|remove|status)
    shift
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    printf 'usage: %s check|install|remove|status [--repo DIR] [--base REF]\n' "${0##*/}" >&2
    exit 2
    ;;
esac

REPO_ARG=""
BASE_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      [ $# -ge 2 ] || { printf 'usage: %s %s [--repo DIR] [--base REF]\n' "${0##*/}" "$ACTION" >&2; exit 2; }
      REPO_ARG=$2
      shift 2
      ;;
    --base)
      [ $# -ge 2 ] || { printf 'usage: %s %s [--repo DIR] [--base REF]\n' "${0##*/}" "$ACTION" >&2; exit 2; }
      BASE_ARG=$2
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'usage: %s check|install|remove|status [--repo DIR] [--base REF]\n' "${0##*/}" >&2
      exit 2
      ;;
  esac
done

git_in_target() {
  if [ -n "$REPO_ARG" ]; then
    env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
      git -C "$REPO_ARG" "$@"
  else
    git "$@"
  fi
}

git_at() {
  local dir=$1
  shift
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
    git -C "$dir" "$@"
}

resolve_git_dirs() {
  if [ -n "$REPO_ARG" ] && [ ! -d "$REPO_ARG" ]; then
    return 1
  fi
  local raw_gd raw_cd raw_top
  raw_gd=$(git_in_target rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
  raw_cd=$(git_in_target rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  raw_top=$(git_in_target rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$raw_gd" ] && [ -d "$raw_gd" ] || return 1
  [ -n "$raw_cd" ] && [ -d "$raw_cd" ] || return 1
  [ -n "$raw_top" ] && [ -d "$raw_top" ] || return 1
  RESOLVED_CD=$(cd "$raw_cd" && pwd -P) || return 1
  RESOLVED_TOP=$(cd "$raw_top" && pwd -P) || return 1
  return 0
}

resolve_hooks_dir() {
  HOOKS_DIR="$RESOLVED_CD/hooks"
  local raw_eff eff_parent
  raw_eff=$(unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS
    git_in_target rev-parse --path-format=absolute --git-path hooks 2>/dev/null) || {
    EFFECTIVE_HOOKS_DIR="(unresolvable core.hooksPath)"
    return 1
  }
  EFFECTIVE_HOOKS_DIR=$raw_eff
  eff_parent=$(cd "$(dirname "$raw_eff")" 2>/dev/null && pwd -P) || return 1
  EFFECTIVE_HOOKS_DIR="$eff_parent/$(basename "$raw_eff")"
  [ "$EFFECTIVE_HOOKS_DIR" = "$HOOKS_DIR" ]
}

resolve_stable_self() {
  STABLE_SELF=$SELF
  local self_gd self_cd prefix first_block primary
  self_gd=$(git_at "$SCRIPT_DIR" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 0
  self_cd=$(git_at "$SCRIPT_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 0
  self_gd=$(cd "$self_gd" && pwd -P) || return 1
  self_cd=$(cd "$self_cd" && pwd -P) || return 1
  [ "$self_gd" != "$self_cd" ] || return 0
  prefix=$(git_at "$SCRIPT_DIR" rev-parse --show-prefix 2>/dev/null) || return 1
  first_block=$(git_at "$SCRIPT_DIR" worktree list --porcelain 2>/dev/null | sed '/^$/q') || return 1
  case $'\n'"$first_block"$'\n' in
    *$'\n'bare$'\n'*) return 1 ;;
  esac
  primary=$(printf '%s\n' "$first_block" | sed -n 's/^worktree //p')
  [ -n "$primary" ] || return 1
  if [ -f "$primary/$prefix$(basename "$SELF")" ] && [ -x "$primary/$prefix$(basename "$SELF")" ]; then
    STABLE_SELF="$primary/$prefix$(basename "$SELF")"
  fi
  return 0
}

classify_hook() {
  local path=$1
  if [ -L "$path" ]; then
    printf 'symlink'
  elif [ ! -e "$path" ]; then
    printf 'absent'
  elif [ ! -f "$path" ]; then
    printf 'unmanaged'
  elif grep -qxF "$MARKER" "$path" 2>/dev/null; then
    printf 'installed'
  else
    printf 'unmanaged'
  fi
}

shell_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

do_check() {
  if [ "${FM_ALLOW_UNCHECKED_PUSH:-0}" = "1" ]; then
    emit_event allow --override --cleared-by env
    exit 0
  fi

  if ! resolve_git_dirs; then
    emit_event deny --source-ok false
    printf 'fm-prepush-hook: refused: cannot resolve git worktree identity; push from a valid worktree or run bin/fm-fast-guards.sh directly.\n' >&2
    exit 1
  fi

  # Skip fast guards when deleting a remote branch (all stdin lines push zero SHA).
  if [ ! -t 0 ]; then
    local has_non_delete=0 local_ref local_sha _rest zero_sha="0000000000000000000000000000000000000000"
    local saw_line=0
    while read -r local_ref local_sha _rest; do
      [ -n "${local_ref:-}" ] || continue
      saw_line=1
      if [ "$local_sha" != "$zero_sha" ] && [ "$local_sha" != "${zero_sha}000000000000000000000000" ]; then
        has_non_delete=1
      fi
    done
    if [ "$saw_line" -eq 1 ] && [ "$has_non_delete" -eq 0 ]; then
      emit_event allow
      exit 0
    fi
  fi

  local runner="$RESOLVED_TOP/bin/fm-fast-guards.sh"
  if [ ! -x "$runner" ]; then
    runner="$SCRIPT_DIR/fm-fast-guards.sh"
  fi
  if [ ! -x "$runner" ]; then
    emit_event deny --source-ok false
    printf 'fm-prepush-hook: refused: fast-guards entrypoint bin/fm-fast-guards.sh is missing or not executable.\n' >&2
    exit 1
  fi

  local args=(--root "$RESOLVED_TOP")
  [ -z "$BASE_ARG" ] || args+=(--base "$BASE_ARG")

  local rc=0
  bash "$runner" "${args[@]}" || rc=$?
  if [ "$rc" -ne 0 ]; then
    emit_event deny
    printf 'fm-prepush-hook: refused: fast CI guards failed locally (rc=%s); fix the violations above and re-verify with bin/fm-fast-guards.sh before pushing (emergency override: FM_ALLOW_UNCHECKED_PUSH=1).\n' "$rc" >&2
    exit 1
  fi
  emit_event allow
  exit 0
}

do_install() {
  if ! resolve_git_dirs; then
    printf 'fm-prepush-hook: refused: cannot resolve target git repository.\n' >&2
    exit 1
  fi
  if ! resolve_hooks_dir; then
    printf 'fm-prepush-hook: refused: core.hooksPath makes Git run hooks from %s, not %s; unset core.hooksPath or integrate the guard there manually.\n' "$EFFECTIVE_HOOKS_DIR" "$HOOKS_DIR" >&2
    exit 1
  fi
  resolve_stable_self || {
    printf 'fm-prepush-hook: refused: could not resolve stable hook script path.\n' >&2
    exit 1
  }
  local hooks_dir="$HOOKS_DIR"
  if [ -L "$hooks_dir" ]; then
    printf 'fm-prepush-hook: refused: hooks directory is a symbolic link (%s).\n' "$hooks_dir" >&2
    exit 1
  fi
  if [ -e "$hooks_dir" ] && [ ! -d "$hooks_dir" ]; then
    printf 'fm-prepush-hook: refused: hooks path is not a directory (%s).\n' "$hooks_dir" >&2
    exit 1
  fi

  local path="$hooks_dir/$HOOK_NAME" state
  state=$(classify_hook "$path")
  case "$state" in
    absent|installed) ;;
    *)
      printf 'fm-prepush-hook: refused: existing %s hook at %s is %s; remove or integrate it manually before running bin/fm-prepush-hook.sh install.\n' "$HOOK_NAME" "$path" "$state" >&2
      exit 1
      ;;
  esac

  mkdir -p "$hooks_dir" || {
    printf 'fm-prepush-hook: refused: could not create hooks directory (%s).\n' "$hooks_dir" >&2
    exit 1
  }

  local quoted_self tmp
  quoted_self=$(shell_quote "$STABLE_SELF")
  tmp=$(mktemp "$hooks_dir/.fm-prepush-hook.XXXXXX") || {
    printf 'fm-prepush-hook: refused: could not create temp file in %s.\n' "$hooks_dir" >&2
    exit 1
  }
  cat > "$tmp" <<EOF
#!/usr/bin/env bash
$MARKER
guard=$quoted_self
if [ ! -x "\$guard" ]; then
  printf 'fm-prepush-hook: refused: guard script %s is missing or not executable; reinstall with bin/fm-prepush-hook.sh install or remove with bin/fm-prepush-hook.sh remove.\\n' "\$guard" >&2
  exit 1
fi
exec "\$guard" check
EOF
  if ! chmod 0755 "$tmp" || ! mv -f "$tmp" "$path"; then
    rm -f "$tmp"
    printf 'fm-prepush-hook: refused: could not write hook %s.\n' "$path" >&2
    exit 1
  fi
  printf 'fm-prepush-hook: installed %s hook in %s\n' "$HOOK_NAME" "$hooks_dir"
}

do_remove() {
  if ! resolve_git_dirs; then
    printf 'fm-prepush-hook: refused: cannot resolve target git repository.\n' >&2
    exit 1
  fi
  if ! resolve_hooks_dir; then
    printf 'fm-prepush-hook: refused: core.hooksPath makes Git run hooks from %s, not %s; unset core.hooksPath before running bin/fm-prepush-hook.sh remove.\n' "$EFFECTIVE_HOOKS_DIR" "$HOOKS_DIR" >&2
    exit 1
  fi
  local hooks_dir="$HOOKS_DIR"
  if [ -L "$hooks_dir" ]; then
    printf 'fm-prepush-hook: refused: hooks directory is a symbolic link (%s).\n' "$hooks_dir" >&2
    exit 1
  fi
  if [ ! -e "$hooks_dir" ]; then
    printf 'fm-prepush-hook: hook already absent in %s\n' "$hooks_dir"
    exit 0
  fi

  local path="$hooks_dir/$HOOK_NAME" state
  state=$(classify_hook "$path")
  case "$state" in
    absent|installed) ;;
    *)
      printf 'fm-prepush-hook: refused: hook at %s is %s and not managed by Firstmate.\n' "$path" "$state" >&2
      exit 1
      ;;
  esac
  if [ "$state" = "installed" ]; then
    rm -f "$path"
  fi
  printf 'fm-prepush-hook: removed managed hook in %s\n' "$hooks_dir"
}

do_status() {
  if ! resolve_git_dirs; then
    printf 'fm-prepush-hook: error: cannot resolve target git repository.\n' >&2
    exit 1
  fi
  if ! resolve_hooks_dir; then
    printf 'hooks: inactive (core.hooksPath makes Git run hooks from %s, not %s)\n' "$EFFECTIVE_HOOKS_DIR" "$HOOKS_DIR"
    exit 1
  fi
  local path="$HOOKS_DIR/$HOOK_NAME" state
  if [ -L "$HOOKS_DIR" ]; then
    state="symlink-dir"
  else
    state=$(classify_hook "$path")
  fi
  printf '%s: %s (%s)\n' "$HOOK_NAME" "$state" "$path"
  [ "$state" = "installed" ] && exit 0
  exit 1
}

case "$ACTION" in
  check) do_check ;;
  install) do_install ;;
  remove) do_remove ;;
  status) do_status ;;
esac
