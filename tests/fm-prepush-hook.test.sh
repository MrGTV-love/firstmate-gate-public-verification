#!/usr/bin/env bash
# Behavior tests for bin/fm-fast-guards.sh and bin/fm-prepush-hook.sh.
#
# Invariant: when installed as a Git pre-push hook, git push refuses locally
# before advancing the remote ref if any fast CI guard fails, and succeeds when
# all fast CI guards pass. Hook management refuses unmanaged hooks, symlinks,
# and redirected core.hooksPath.
# Authority: D48, D50, D56, D60 in
# data/problem-statements/green-pr-merge-latency/decision-log.md.
# Boundary: real `git push` into a disposable bare remote with the managed
# pre-push hook installed.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-prepush-hook)
HOOK="$ROOT/bin/fm-prepush-hook.sh"
FAST="$ROOT/bin/fm-fast-guards.sh"

make_repo_and_remote() {
  local name=$1
  local base="$TMP/$name"
  local remote="$base/remote.git"
  local work="$base/work"
  mkdir -p "$remote" "$work/bin"
  git init -q --bare "$remote"
  git -C "$work" init -q -b main
  cp "$FAST" "$work/bin/fm-fast-guards.sh"
  cp "$HOOK" "$work/bin/fm-prepush-hook.sh"
  chmod +x "$work/bin/fm-fast-guards.sh" "$work/bin/fm-prepush-hook.sh"

  # Stub fast guard script in the disposable repo so tests run in milliseconds
  # while exercising the real bin/fm-fast-guards.sh + git pre-push boundary.
  cat >"$work/bin/fm-pr-guards.sh" <<'SH'
#!/usr/bin/env bash
set -eu
if [ -f "$PWD/.fail-guard" ]; then
  echo "PR_GUARD refcheck rc=1"
  echo "RESURRECTED fixture-retired-guard bin/fm-guard-workarounds.py:12" >&2
  exit 1
fi
echo "PR_GUARD refcheck rc=0"
echo "PR_GUARDS_SUMMARY checks=1 failed=0 base=main"
SH
  chmod +x "$work/bin/fm-pr-guards.sh"

  git -C "$work" add -A
  git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -q -m base
  git -C "$work" remote add origin "$remote"
  git -C "$work" push -q -u origin main
  printf '%s\n' "$work"
}

test_install_status_remove_and_safety_refusals() {
  local work
  work=$(make_repo_and_remote lifecycle)
  local hook_file="$work/.git/hooks/pre-push"

  # Install succeeds and status reports installed.
  bash "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null
  bash "$work/bin/fm-prepush-hook.sh" status --repo "$work" >/dev/null
  [ -x "$hook_file" ] || fail "pre-push hook was not installed"

  # Remove deletes managed hook cleanly.
  bash "$work/bin/fm-prepush-hook.sh" remove --repo "$work" >/dev/null
  [ ! -e "$hook_file" ] || fail "managed hook was not removed"

  # Unmanaged hook refuses both install and remove.
  printf '#!/usr/bin/env bash\nexit 0\n' >"$hook_file"
  chmod +x "$hook_file"
  local rc=0
  bash "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "install must refuse unmanaged pre-push hook"
  rc=0
  bash "$work/bin/fm-prepush-hook.sh" remove --repo "$work" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "remove must refuse unmanaged pre-push hook"
  rm -f "$hook_file"

  # Redirected core.hooksPath refuses install.
  mkdir -p "$TMP/custom-hooks"
  git -C "$work" config core.hooksPath "$TMP/custom-hooks"
  rc=0
  bash "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "install must refuse redirected core.hooksPath"

  pass "install/status/remove succeed and refuse unmanaged hooks and redirected core.hooksPath"
}

test_git_push_refuses_on_fast_guard_failure_and_allows_clean_push() {
  local work
  work=$(make_repo_and_remote push-check)
  bash "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null

  git -C "$work" checkout -q -b topic
  : >"$work/.fail-guard"
  git -C "$work" add .fail-guard
  git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -q -m "introduce guard violation"

  local rc=0 out
  out=$(git -C "$work" push origin topic 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "git push must fail locally when a fast CI guard fails: $out"
  case "$out" in
    *"fm-prepush-hook: refused: fast CI guards failed locally"*"bin/fm-fast-guards.sh"*) ;;
    *) fail "git push refusal lacked actionable message: $out" ;;
  esac
  # Remote must NOT have received the broken branch.
  if git -C "$TMP/push-check/remote.git" show-ref --verify --quiet refs/heads/topic; then
    fail "remote ref refs/heads/topic advanced despite pre-push refusal"
  fi

  # Emergency override explicitly permits push.
  FM_ALLOW_UNCHECKED_PUSH=1 git -C "$work" push -q origin topic \
    || fail "FM_ALLOW_UNCHECKED_PUSH=1 override must permit emergency push"

  # Fixing the violation allows normal push with no override.
  git -C "$work" rm -q .fail-guard
  git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -q -m "fix guard violation"
  git -C "$work" push -q origin topic \
    || fail "clean push after fixing fast CI guard must succeed"

  pass "real git push refuses failing fast guards before advancing remote and allows clean push"
}

fm_test_run_cases \
  test_install_status_remove_and_safety_refusals \
  test_git_push_refuses_on_fast_guard_failure_and_allows_clean_push \
  -- "$@"
