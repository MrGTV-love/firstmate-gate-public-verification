#!/usr/bin/env bash
# Behaviour tests for bin/fm-pr-guards.sh, the one guard entrypoint the
# no-mistakes lint step and CI's test-coverage job both run.
#
# Invariant: the entrypoint passes a tree its guards accept and fails on each
# guard violation a past branch first met in CI, running every guard so one
# pass reports all of them; a test file over the size target is reported, never
# failed.
# Authority: the guard contracts in bin/fm-guard-lint.sh and the CI failure it
# produced (refusal sites in a new runtime file mapped to no guard), and the
# owner decision of 2026-12-06 that test size is advisory.
# Boundary: the entrypoint run from a committed copy of this checkout on a topic
# branch, as the lint step runs it in a run worktree.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-pr-guards)
COPY="$TMP/repo"
GUARDS="$COPY/bin/fm-pr-guards.sh"

gitc() { git -C "$COPY" -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }

# Copy this checkout's present files (tracked and untracked, not ignored) into a
# fresh repository whose main branch is the merge base.
mkdir -p "$COPY"
(cd "$ROOT" && git ls-files -z --cached --others --exclude-standard \
  | while IFS= read -r -d '' path; do [ -e "$path" ] && printf '%s\0' "$path"; done \
  | tar --null -T - -cf -) | tar -C "$COPY" -xf -
gitc init -q -b main
gitc add -A
gitc commit -q -m base
gitc checkout -q -b topic

reset_topic() { gitc reset -q --hard main; gitc clean -q -fd; }

run_guards() {  # [args...] -> sets OUT and RC
  RC=0
  OUT=$("$GUARDS" "$@" 2>&1) || RC=$?
}

expect_in_out() {  # <label> <needle>
  case "$OUT" in
    *"$2"*) ;;
    *) fail "$1: output lacks '$2': $OUT" ;;
  esac
}

# The size overrun that used to fail CI: a branch adds a test file over the
# 1,000-line target.
add_oversized_test() {
  awk 'BEGIN { print "#!/usr/bin/env bash"; for (i = 0; i < 1004; i++) print "# grown" }' \
    >"$COPY/tests/fm-fixture-oversized.test.sh"
}

# The unmapped-site violation: a new runtime file emits refusal text that no
# guard's sites marker maps.
add_unmapped_site() {
  cat >"$COPY/bin/fm-fixture-skill-picker.mjs" <<'JS'
export function refusedNotice(lines, names) {
  lines.push('', '## Refused skills (not loaded; do not act as if you had read them)');
  return lines.concat(names);
}
JS
}

commit_topic() { gitc add -A; gitc commit -q -m "$1"; }

test_clean_branch_passes_every_guard() {
  reset_topic
  run_guards
  [ "$RC" -eq 0 ] || fail "a clean branch must pass (rc=$RC): $OUT"
  local check
  for check in size refcheck sweep defaults correct enforce touched; do
    expect_in_out "clean branch" "PR_GUARD $check rc=0"
  done
  expect_in_out "clean branch" "PR_GUARDS_SUMMARY checks=7 failed=0 base=$(gitc rev-parse main)"
  pass "a clean branch passes every guard against the default base"
}

test_oversized_test_file_is_reported_not_failed() {
  reset_topic
  add_oversized_test
  commit_topic "add an oversized test file"
  run_guards --base main
  [ "$RC" -eq 0 ] || fail "an oversized test file must not fail the guards (rc=$RC): $OUT"
  expect_in_out "size advisory" "advisory: tests/fm-fixture-oversized.test.sh: 1005 lines is over the 1000-line target"
  expect_in_out "size advisory" "PR_GUARD size rc=0"
  expect_in_out "size advisory" "PR_GUARDS_SUMMARY checks=7 failed=0"
  case "$OUT" in *"advisory: tests/fm-backend-herdr.test.sh"*) fail "an untouched oversized file must not be reported: $OUT" ;; esac
  pass "an oversized test file the branch adds is reported and every guard passes"
}

test_unmapped_refusal_site_fails() {
  reset_topic
  add_unmapped_site
  commit_topic "add an unmapped refusal site"
  run_guards --base main
  [ "$RC" -eq 1 ] || fail "an unmapped refusal site must fail with 1 (rc=$RC): $OUT"
  expect_in_out "unmapped site" "VIOLATION S1 site:bin/fm-fixture-skill-picker.mjs:"
  expect_in_out "unmapped site" "PR_GUARD enforce rc=1"
  expect_in_out "unmapped site" "PR_GUARD touched rc=1"
  expect_in_out "unmapped site" "PR_GUARDS_SUMMARY checks=7 failed=2"
  pass "a refusal site in a new runtime file that maps to no guard fails"
}

test_unresolvable_base_is_a_usage_error() {
  reset_topic
  run_guards --base no-such-ref
  [ "$RC" -eq 2 ] || fail "an unresolvable base must exit 2 (rc=$RC): $OUT"
  expect_in_out "bad base" "no-such-ref"
  case "$OUT" in *"PR_GUARD "*) fail "no guard may run without a merge-base: $OUT" ;; esac
  pass "an unresolvable base exits 2 before any guard runs"
}

fm_test_run_cases \
  test_clean_branch_passes_every_guard \
  test_oversized_test_file_is_reported_not_failed \
  test_unmapped_refusal_site_fails \
  test_unresolvable_base_is_a_usage_error \
  -- "$@"
