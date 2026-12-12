#!/usr/bin/env bash
# Check or apply the local/private 4-stage direct-PR cutover on a Firstmate home.
#
# Usage:
#   fm-direct-pr-cutover.sh [--check | --apply] [--home <dir>] [-h|--help]
#
# Behavior:
#   --check (default): read-only audit of the local surfaces git does not sync:
#     1. <FM_HOME>/data/projects.md entries still using [no-mistakes*] modes.
#     2. Global no-mistakes skills under $HOME/.agents/skills or $HOME/.claude/skills.
#     3. Legacy no-mistakes pre-push shims in <FM_HOME>/.git/hooks/pre-push or
#        <FM_HOME>/projects/*/.git/hooks/pre-push.
#     4. Stale no-mistakes references in $HOME/.claude/settings.json (reported as
#        manual guidance; never auto-edited without explicit user action).
#     Exits 0 when clean, 1 when any item still needs cutover.
#
#   --apply: idempotently migrates the safe local surfaces:
#     1. Rewrites [no-mistakes] and [no-mistakes-prod-only] in <FM_HOME>/data/projects.md
#        to [direct-PR] via atomic temp-file rename (preserving +yolo, branch=, forge=).
#     2. Removes $HOME/.claude/skills/no-mistakes symlink and moves
#        $HOME/.agents/skills/no-mistakes to $HOME/.agents/skills-retired/no-mistakes
#        (or a timestamped sibling if that destination already exists, never deleting).
#     3. Reports any legacy no-mistakes .git/hooks/pre-push shims and stale
#        $HOME/.claude/settings.json references for explicit operator update
#        (never overwrites existing git hooks) and exits 1 while any item remains.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: fm-direct-pr-cutover.sh [--check | --apply] [--home <dir>] [-h|--help]

Check or idempotently apply the local 4-stage direct-PR cutover on a Firstmate home.

Options:
  --check        Read-only audit (default); exits 0 if clean, 1 if cutover items remain
  --apply        Idempotently migrate projects.md, global no-mistakes skills, and pre-push shims
  --home <dir>   Target Firstmate home (default: $FM_HOME or repo root)
  -h, --help     Show this help message
EOF
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
TARGET_HOME="${FM_HOME:-$FM_ROOT}"
ACTION="check"

while [ $# -gt 0 ]; do
  case "$1" in
    --check) ACTION="check"; shift ;;
    --apply) ACTION="apply"; shift ;;
    --home)
      [ $# -ge 2 ] || { echo "fm-direct-pr-cutover: --home requires a directory" >&2; exit 2; }
      TARGET_HOME="$2"
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "fm-direct-pr-cutover: unknown argument '$1'" >&2; usage >&2; exit 2 ;;
  esac
done

PROJECTS_FILE="$TARGET_HOME/data/projects.md"
AGENTS_SKILL="$HOME/.agents/skills/no-mistakes"
CLAUDE_SKILL="$HOME/.claude/skills/no-mistakes"
RETIRED_DIR="$HOME/.agents/skills-retired"
CLAUDE_SETTINGS="$HOME/.claude/settings.json"

has_nm_project_mode() {
  [ -f "$PROJECTS_FILE" ] && grep -Eq '\[([^]]*[[:space:]])?no-mistakes(-prod-only)?([[:space:]]|\])' "$PROJECTS_FILE"
}

is_nm_prepush_shim() {
  local hook="$1"
  [ -f "$hook" ] && grep -qi 'no-mistakes' "$hook" && ! grep -q 'FIRSTMATE-MANAGED-PREPUSH-HOOK' "$hook"
}

resolve_prepush_hook() {
  local repo="$1" hook_path
  [ -e "$repo/.git" ] || return 1
  if hook_path=$(git -C "$repo" rev-parse --git-path hooks/pre-push 2>/dev/null) && [ -n "$hook_path" ]; then
    case "$hook_path" in
      /*) printf '%s\n' "$hook_path" ;;
      *) printf '%s/%s\n' "$repo" "$hook_path" ;;
    esac
    return 0
  fi
  [ -f "$repo/.git/hooks/pre-push" ] && printf '%s/.git/hooks/pre-push\n' "$repo"
}

apply_projects_cutover() {
  has_nm_project_mode || return 0
  local tmp
  tmp="$(mktemp "$PROJECTS_FILE.cutover.XXXXXX")"
  sed -E \
    -e 's/(\[[^]]*(\[|[[:space:]]))no-mistakes-prod-only([[:space:]]|\])/\1direct-PR\3/g' \
    -e 's/(\[)no-mistakes-prod-only([[:space:]]|\])/\1direct-PR\2/g' \
    -e 's/(\[[^]]*(\[|[[:space:]]))no-mistakes([[:space:]]|\])/\1direct-PR\3/g' \
    -e 's/(\[)no-mistakes([[:space:]]|\])/\1direct-PR\2/g' \
    "$PROJECTS_FILE" > "$tmp"
  mv "$tmp" "$PROJECTS_FILE"
  echo "applied: migrated [no-mistakes*] entries to [direct-PR] in $PROJECTS_FILE"
}

apply_global_skills_cutover() {
  if [ -L "$CLAUDE_SKILL" ]; then
    rm -f "$CLAUDE_SKILL"
    echo "applied: removed symlink $CLAUDE_SKILL"
  fi
  if [ -e "$AGENTS_SKILL" ] || [ -L "$AGENTS_SKILL" ]; then
    mkdir -p "$RETIRED_DIR"
    local dest="$RETIRED_DIR/no-mistakes"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
      dest="$RETIRED_DIR/no-mistakes.$(date +%s).$$"
    fi
    mv "$AGENTS_SKILL" "$dest"
    echo "applied: retired $AGENTS_SKILL to $dest"
  fi
}

if [ "$ACTION" = "apply" ]; then
  apply_projects_cutover
  apply_global_skills_cutover
fi

findings=0

if has_nm_project_mode; then
  echo "finding: $PROJECTS_FILE still has [no-mistakes*] project modes"
  findings=$((findings + 1))
fi

if [ -e "$AGENTS_SKILL" ] || [ -L "$AGENTS_SKILL" ]; then
  echo "finding: global no-mistakes skill still present at $AGENTS_SKILL"
  findings=$((findings + 1))
fi

if [ -e "$CLAUDE_SKILL" ] || [ -L "$CLAUDE_SKILL" ]; then
  echo "finding: global no-mistakes skill link still present at $CLAUDE_SKILL"
  findings=$((findings + 1))
fi

target_hook=$(resolve_prepush_hook "$TARGET_HOME" || true)
if [ -n "$target_hook" ] && is_nm_prepush_shim "$target_hook"; then
  echo "finding: legacy no-mistakes pre-push shim at $target_hook"
  findings=$((findings + 1))
fi

if [ -d "$TARGET_HOME/projects" ]; then
  for proj in "$TARGET_HOME/projects"/*; do
    [ -e "$proj/.git" ] || continue
    proj_hook=$(resolve_prepush_hook "$proj" || true)
    if [ -n "$proj_hook" ] && is_nm_prepush_shim "$proj_hook"; then
      echo "finding: legacy no-mistakes pre-push shim at $proj_hook"
      findings=$((findings + 1))
    fi
  done
fi

if [ -f "$CLAUDE_SETTINGS" ] && grep -Eq 'firstmate: the no-mistakes pipeline passed|no-mistakes daemon' "$CLAUDE_SETTINGS"; then
  echo "manual: $CLAUDE_SETTINGS still references no-mistakes in standing rules/services; update it to direct-PR"
  findings=$((findings + 1))
fi

if [ "$findings" -eq 0 ]; then
  echo "FM_DIRECT_PR_CUTOVER status=clean home=$TARGET_HOME"
  exit 0
fi

echo "FM_DIRECT_PR_CUTOVER status=needs-cutover findings=$findings home=$TARGET_HOME"
exit 1
