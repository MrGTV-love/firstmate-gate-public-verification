#!/usr/bin/env bash
# Contract regressions for bin/fm-test-size-guard.sh, the advisory 1,000-line
# test-file report.
#
# Invariant: the guard names every test file over 1,000 lines and never fails on
# size; with --base it names only the test files the branch touched.
# Authority: the owner decision of 2026-12-06 that test size is advisory, as the
# PR size limit already is.
# Boundary: the guard's exit status and report lines, run on a fixture tree.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GUARD="$ROOT/bin/fm-test-size-guard.sh"
TMP_ROOT=$(fm_test_tmproot fm-test-size-guard)

make_test_file() {  # <path> <line-count>
  mkdir -p "$(dirname "$1")"
  awk -v n="$2" 'BEGIN { print "#!/usr/bin/env bash"; for (i = 1; i < n; i++) print "# line " i }' >"$1"
}

gitc() { git -C "$repo" -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }

repo="$TMP_ROOT/repo"
make_test_file "$repo/tests/fm-small.test.sh" 1000
make_test_file "$repo/tests/fm-legacy.test.sh" 1500
make_test_file "$repo/tests/nested/fm-deep.test.sh" 2000

# 1. Whole tree: the over-target file is named, the at-target and nested files
# are not, and the run still exits 0.
out=$("$GUARD" --root "$repo" 2>&1) || fail "an over-target file must not fail the guard: $out"
assert_contains "$out" "advisory: tests/fm-legacy.test.sh: 1500 lines is over the 1000-line target" \
  "the over-target file must be named"
assert_not_contains "$out" "fm-small.test.sh" "a file at exactly 1000 lines is within the target"
assert_not_contains "$out" "fm-deep.test.sh" "only top-level test files are checked"
assert_contains "$out" "FM_TEST_SIZE_GUARD advisory checked=2 over=1 max_lines=1000" "summary"
pass "an over-target test file is reported and the guard exits 0"

# 2. --base: only the branch's touched test files are reported, still exit 0.
gitc init -q -b main
gitc add -A
gitc commit -q -m base
gitc checkout -q -b topic
make_test_file "$repo/tests/fm-small.test.sh" 1001
make_test_file "$repo/tests/fm-new.test.sh" 1200
gitc add -A
gitc commit -q -m grow
out=$("$GUARD" --root "$repo" --base main 2>&1) || fail "touched over-target files must not fail the guard: $out"
assert_contains "$out" "advisory: tests/fm-small.test.sh: 1001 lines" "a file grown past the target must be named"
assert_contains "$out" "advisory: tests/fm-new.test.sh: 1200 lines" "a new over-target file must be named"
assert_not_contains "$out" "fm-legacy.test.sh" "an untouched over-target file must not be named"
assert_contains "$out" "FM_TEST_SIZE_GUARD advisory checked=2 over=2 max_lines=1000" "summary"
pass "--base reports only the touched test files and exits 0"

# 3. Usage errors are the only non-zero exits.
rc=0
out=$("$GUARD" --root "$repo" --base no-such-ref 2>&1) || rc=$?
expect_code 2 "$rc" "an unresolvable base must be a usage error: $out"
rc=0
out=$("$GUARD" --bogus 2>&1) || rc=$?
expect_code 2 "$rc" "an unknown argument must be a usage error: $out"
pass "usage errors exit 2"
