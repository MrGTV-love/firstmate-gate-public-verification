#!/usr/bin/env bash
# Behavior tests for bin/fm-direct-pr-cutover.sh: read-only --check detection,
# idempotent --apply migration of projects.md and global no-mistakes skills,
# and clean convergence on repeated runs.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"

SCRIPT="$ROOT/bin/fm-direct-pr-cutover.sh"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-direct-pr-cutover.XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT

test_help_renders() {
  local out
  out=$(bash "$SCRIPT" --help)
  assert_contains "$out" "Usage: fm-direct-pr-cutover.sh" "help should print usage"
  pass "fm-direct-pr-cutover: --help renders usage"
}

test_check_and_apply_idempotent() {
  local tmp fake_home fake_fm out rc
  tmp=$(mktemp -d "$TMP_ROOT/cutover.XXXXXX")
  fake_home="$tmp/user-home"
  fake_fm="$tmp/fm-home"
  mkdir -p "$fake_home/.agents/skills/no-mistakes" "$fake_home/.claude/skills" "$fake_fm/data"
  printf '%s\n' "# fake skill" > "$fake_home/.agents/skills/no-mistakes/SKILL.md"
  ln -s "../../.agents/skills/no-mistakes" "$fake_home/.claude/skills/no-mistakes"
  cat > "$fake_fm/data/projects.md" <<'EOF'
- vernant [no-mistakes-prod-only +yolo] - product repo (added 2026-09-14)
- firstmate [no-mistakes +yolo branch=fm/] - supervisor repo (added 2026-10-19)
- graft [local-only] - local repo (added 2026-11-01)
EOF

  rc=0
  out=$(HOME="$fake_home" FM_HOME="$fake_fm" bash "$SCRIPT" --check 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected --check exit 1 before cutover, got $rc: $out"
  assert_contains "$out" "status=needs-cutover" "check should report needs-cutover"
  assert_contains "$out" "projects.md still has" "check should flag projects.md"
  assert_contains "$out" "global no-mistakes skill" "check should flag global skill"

  out=$(HOME="$fake_home" FM_HOME="$fake_fm" bash "$SCRIPT" --apply 2>&1)
  assert_contains "$out" "status=clean" "apply should converge to clean"
  assert_grep '- vernant [direct-PR +yolo]' "$fake_fm/data/projects.md" "vernant mode should migrate and keep +yolo"
  assert_grep '- firstmate [direct-PR +yolo branch=fm/]' "$fake_fm/data/projects.md" "firstmate mode should migrate and keep tokens"
  assert_grep '- graft [local-only]' "$fake_fm/data/projects.md" "local-only entry must stay unchanged"
  [ ! -e "$fake_home/.agents/skills/no-mistakes" ] || fail "global .agents skill should be retired"
  [ ! -L "$fake_home/.claude/skills/no-mistakes" ] || fail "global .claude skill symlink should be removed"
  [ -f "$fake_home/.agents/skills-retired/no-mistakes/SKILL.md" ] || fail "retired skill copy should be preserved"

  # Idempotency: a second --apply and --check both exit 0 with status=clean.
  out=$(HOME="$fake_home" FM_HOME="$fake_fm" bash "$SCRIPT" --apply 2>&1)
  assert_contains "$out" "status=clean" "second apply must stay clean"
  out=$(HOME="$fake_home" FM_HOME="$fake_fm" bash "$SCRIPT" --check 2>&1)
  assert_contains "$out" "status=clean" "post-apply check must be clean"
  pass "fm-direct-pr-cutover: --check detects legacy debt and --apply converges idempotently"
}

test_detects_no_mistakes_prepush_shim() {
  local tmp fake_home fake_fm out rc
  tmp=$(mktemp -d "$TMP_ROOT/cutover-shim.XXXXXX")
  fake_home="$tmp/user-home"
  fake_fm="$tmp/fm-home"
  mkdir -p "$fake_home" "$fake_fm/data" "$fake_fm/projects/app/.git/hooks"
  printf '%s\n' '- app [direct-PR] - test (added 2026-12-07)' > "$fake_fm/data/projects.md"
  printf '#!/bin/sh\nexec no-mistakes pre-push "$@"\n' > "$fake_fm/projects/app/.git/hooks/pre-push"
  chmod +x "$fake_fm/projects/app/.git/hooks/pre-push"

  rc=0
  out=$(HOME="$fake_home" FM_HOME="$fake_fm" bash "$SCRIPT" --check 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected --check exit 1 on pre-push shim, got $rc: $out"
  assert_contains "$out" "legacy no-mistakes pre-push shim" "check should flag project pre-push shim"
  pass "fm-direct-pr-cutover: detects legacy no-mistakes pre-push shims in project clones"
}

test_preserves_existing_retired_skill_and_flags_claude_settings() {
  local tmp fake_home fake_fm out rc
  tmp=$(mktemp -d "$TMP_ROOT/cutover-preserve.XXXXXX")
  fake_home="$tmp/user-home"
  fake_fm="$tmp/fm-home"
  mkdir -p "$fake_home/.agents/skills/no-mistakes" "$fake_home/.agents/skills-retired/no-mistakes" "$fake_home/.claude" "$fake_fm/data"
  printf '%s\n' "old retired" > "$fake_home/.agents/skills-retired/no-mistakes/SKILL.md"
  printf '%s\n' "newer active" > "$fake_home/.agents/skills/no-mistakes/SKILL.md"
  printf '%s\n' '- app [direct-PR] - test (added 2026-12-07)' > "$fake_fm/data/projects.md"
  printf '%s\n' '{"note":"firstmate: the no-mistakes pipeline passed"}' > "$fake_home/.claude/settings.json"

  rc=0
  out=$(HOME="$fake_home" FM_HOME="$fake_fm" bash "$SCRIPT" --apply 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 when manual claude settings remain, got $rc: $out"
  assert_contains "$out" "status=needs-cutover" "manual claude settings item must keep status=needs-cutover"
  assert_grep 'old retired' "$fake_home/.agents/skills-retired/no-mistakes/SKILL.md" "existing retired copy must be preserved"
  grep -Fq 'newer active' "$fake_home/.agents/skills-retired"/no-mistakes.*/SKILL.md \
    || fail "newer active skill must be preserved under a timestamped retired path"
  pass "fm-direct-pr-cutover: preserves colliding retired skill copy and fails check on stale claude settings"
}

test_detects_worktree_git_file_and_preserves_custom_hook() {
  local tmp fake_home fake_fm base_repo wt_proj out rc
  tmp=$(mktemp -d "$TMP_ROOT/cutover-wt.XXXXXX")
  fake_home="$tmp/user-home"
  fake_fm="$tmp/fm-home"
  base_repo="$tmp/base-repo"
  wt_proj="$fake_fm/projects/wt-app"
  mkdir -p "$fake_home" "$fake_fm/data" "$fake_fm/projects" "$base_repo"
  printf '%s\n' '- wt-app [direct-PR] - test (added 2026-12-07)' > "$fake_fm/data/projects.md"

  git -C "$base_repo" init -q
  git -C "$base_repo" config user.email "test@example.com"
  git -C "$base_repo" config user.name "Test"
  printf 'x\n' > "$base_repo/a.txt"
  git -C "$base_repo" add a.txt
  git -C "$base_repo" commit -q -m "init"
  git -C "$base_repo" worktree add -q -b wt-branch "$wt_proj"
  [ -f "$wt_proj/.git" ] || fail "expected file-form .git in project worktree"
  printf '#!/bin/sh\nexec no-mistakes pre-push "$@"\n' > "$base_repo/.git/hooks/pre-push"
  chmod +x "$base_repo/.git/hooks/pre-push"

  # Also test that a hook chaining no-mistakes with another check is never overwritten.
  git -C "$fake_fm" init -q
  printf '#!/bin/sh\nno-mistakes pre-push "$@" && ./custom-security-check.sh\n' > "$fake_fm/.git/hooks/pre-push"
  chmod +x "$fake_fm/.git/hooks/pre-push"

  rc=0
  out=$(HOME="$fake_home" FM_HOME="$fake_fm" bash "$SCRIPT" --apply 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 for worktree shim and custom hook, got $rc: $out"
  assert_contains "$out" "$base_repo/.git/hooks/pre-push" "worktree .git file hook must be detected"
  assert_grep './custom-security-check.sh' "$fake_fm/.git/hooks/pre-push" "custom hook with other checks must never be overwritten"
  pass "fm-direct-pr-cutover: detects worktree .git file shims and preserves custom multi-check hooks"
}

fm_test_run_cases \
  test_help_renders \
  test_check_and_apply_idempotent \
  test_detects_no_mistakes_prepush_shim \
  test_preserves_existing_retired_skill_and_flags_claude_settings \
  test_detects_worktree_git_file_and_preserves_custom_hook \
  -- "$@"
