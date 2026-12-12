#!/usr/bin/env bash
# Contract tests for externalized test manifests (tests/manifests/weight-hints.tsv,
# tests/manifests/families/*.tests, tests/manifests/families/*.paths) and
# bin/fm-refresh-test-hints.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"
REFRESHER="$ROOT/bin/fm-refresh-test-hints.sh"

assert_present "$RUNNER" "bin/fm-test-run.sh is missing"
assert_present "$REFRESHER" "bin/fm-refresh-test-hints.sh is missing"
[ -x "$REFRESHER" ] || fail "bin/fm-refresh-test-hints.sh must be executable"

test_checked_out_manifests_pass_coverage() {
  local out
  out=$(FM_CPU_PASS_HELD=0 bash "$RUNNER" --check-coverage 2>&1) \
    || fail "the checked-out manifests must pass --check-coverage: $out"
  assert_contains "$out" "FM_TEST_COVERAGE ok" "coverage guard success marker for the checked-out manifests"
  pass "the checked-out manifests pass the coverage guard"
}

test_list_scheduled_proven_isolated_uses_serial_weights() {
  local tmp repo script
  tmp=$(fm_test_tmproot fm-test-run-proven-schedule)
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh" && cp -R "$ROOT/tests/manifests" "$repo/tests/"
  while IFS= read -r script; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/$script"
    chmod +x "$repo/$script"
  done < <("$RUNNER" --list --proven-isolated)
  printf '%s\t%s\t%s\n' \
    portable-serial tests/fm-x-mode.test.sh 90000 \
    portable-serial tests/fm-test-run.test.sh 80000 \
    portable-serial tests/fm-arm-pretool-check.test.sh 1000 \
    portable-parallel tests/fm-arm-pretool-check.test.sh 900000 \
    portable-parallel tests/fm-brief.test.sh 800000 >"$repo/tests/manifests/weight-hints.tsv"
  {
    printf '%s\n' tests/fm-x-mode.test.sh tests/fm-test-run.test.sh
    "$RUNNER" --list --proven-isolated \
      | grep -Fxv -e tests/fm-x-mode.test.sh -e tests/fm-test-run.test.sh -e tests/fm-arm-pretool-check.test.sh \
      | LC_ALL=C sort
    printf '%s\n' tests/fm-arm-pretool-check.test.sh
  } >"$tmp/expected"
  "$repo/bin/fm-test-run.sh" --list-scheduled --proven-isolated >"$tmp/actual" \
    || fail "--list-scheduled --proven-isolated failed"
  cmp -s "$tmp/expected" "$tmp/actual" \
    || fail "proven-isolated scheduling must use serial hints and path-ordered default ties"
  pass "proven-isolated scheduling ignores parallel hints"
}

test_parallel_hint_contracts_fail_closed() {
  local tmp repo name out first
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-parallel-contract.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  for name in "$ROOT"/tests/*.test.sh; do
    : >"$repo/tests/${name##*/}"
  done
  first=$(cd "$repo" && bash bin/fm-test-run.sh --list --lane portable-parallel-1 | sed -n 1p)
  [ -n "$first" ] || fail "the portable-parallel-1 lane lists no member"

  awk -F '\t' -v s="$first" '!($1 == "portable-parallel" && $2 == s)' "$ROOT/tests/manifests/weight-hints.tsv" \
    >"$repo/tests/manifests/weight-hints.tsv"
  if out=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "a portable parallel member without a hint must fail --check-coverage: $out"
  fi
  assert_contains "$out" "have no portable-parallel hint" "unhinted refusal must explain why"

  awk -F '\t' '$1 != "portable-parallel"' "$ROOT/tests/manifests/weight-hints.tsv" >"$repo/tests/manifests/weight-hints.tsv"
  if out=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "portable parallel lanes with no hint rows at all must fail --check-coverage: $out"
  fi
  assert_contains "$out" "have no portable-parallel hint" "empty-table refusal must explain why"

  awk -F '\t' -v s="$first" 'BEGIN { OFS = "\t" } $1 == "portable-parallel" { sum += $3 } { rows[NR] = $0 } END { for (i = 1; i <= NR; i++) { $0 = rows[i]; if ($1 == "portable-parallel" && $2 == s) $3 = sum * 100; print } }' \
    "$ROOT/tests/manifests/weight-hints.tsv" >"$repo/tests/manifests/weight-hints.tsv"
  if out=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "portable parallel lanes more than 5% apart must fail --check-coverage: $out"
  fi
  assert_contains "$out" "more than 5%" "imbalance refusal must explain why"

  {
    awk -F '\t' '$1 != "portable-serial"' "$ROOT/tests/manifests/weight-hints.tsv"
    bash "$repo/bin/fm-test-run.sh" --list --lane portable-serial | awk '{ print "portable-serial\t" $0 "\t1" }'
  } >"$repo/tests/manifests/weight-hints.tsv"
  : >"$repo/tests/fm-zz-unmeasured-serial.test.sh"
  out=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) \
    || fail "a new unmeasured serial test must still pass --check-coverage: $out"
  assert_contains "$out" "serial_unhinted=1 " "the new serial test must be admitted as unmeasured"

  pass "the coverage guard refuses unhinted or unbalanced portable parallel lanes and admits a new unmeasured serial test"
}

test_manifest_validation_fails_closed() {
  local tmp repo out row
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-manifests.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"

  # Duplicate test across two family manifests fails closed.
  printf '%s\n' 'fm-brief.test.sh' >>"$repo/tests/manifests/families/standalone.tests"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "duplicate test across family manifests must fail --check-coverage"
  fi
  assert_contains "$out" "duplicate test entries across family manifests" "duplicate refusal must explain why"
  cp "$ROOT/tests/manifests/families/standalone.tests" "$repo/tests/manifests/families/standalone.tests"

  # Unknown family manifest fails closed.
  printf '%s\n' 'fm-brief.test.sh' >"$repo/tests/manifests/families/bogus-family.tests"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "unknown family manifest must fail --check-coverage"
  fi
  assert_contains "$out" "unknown family manifest" "unknown family refusal must explain why"
  rm -f "$repo/tests/manifests/families/bogus-family.tests"

  # A missing primary family manifest fails closed.
  rm -f "$repo/tests/manifests/families/orca.tests"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "a missing family manifest must fail --check-coverage"
  fi
  assert_contains "$out" "missing family manifest: $repo/tests/manifests/families/orca.tests" "missing family refusal must name the file"
  cp "$ROOT/tests/manifests/families/orca.tests" "$repo/tests/manifests/families/orca.tests"

  # A family row that is not exactly one test basename fails closed.
  for row in 'tests/fm-backend-orca.test.sh' 'fm-backend-orca.test.sh fm-brief.test.sh'; do
    printf '%s\n' "$row" >"$repo/tests/manifests/families/orca.tests"
    if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
      fail "family row '$row' must fail --check-coverage"
    fi
    assert_contains "$out" "family manifest rows must each be exactly one test basename" "family row '$row' refusal must explain why"
  done
  cp "$ROOT/tests/manifests/families/orca.tests" "$repo/tests/manifests/families/orca.tests"

  # A path rule with no tab or an unresolved target fails closed.
  for row in 'bin/fm-no-tab.sh' "bin/fm-x.sh	pure-contract-unt" "bin/fm-x.sh	__script__:lib.sh"; do
    printf '%s\n' "$row" >"$repo/tests/manifests/families/orca.paths"
    if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
      fail "path rule '$row' must fail --check-coverage"
    fi
    assert_contains "$out" "invalid path rule in $repo/tests/manifests/families/orca.paths" "path rule '$row' refusal must name the file"
  done
  rm -f "$repo/tests/manifests/families/orca.paths"

  # A hint script field carrying whitespace fails closed.
  printf 'portable-serial\ttests/fm-brief.test.sh other.test.sh\t100\n' >>"$repo/tests/manifests/weight-hints.tsv"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "a hint script field with whitespace must fail --check-coverage"
  fi
  assert_contains "$out" "invalid script" "whitespace hint refusal must explain why"
  cp "$ROOT/tests/manifests/weight-hints.tsv" "$repo/tests/manifests/weight-hints.tsv"

  # A duplicate lane/script hint row fails closed even when its duration differs.
  awk -F '\t' '!/^#/ && NF == 3 { print $1 "\t" $2 "\t1"; exit }' "$ROOT/tests/manifests/weight-hints.tsv" \
    >>"$repo/tests/manifests/weight-hints.tsv"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "a duplicate lane/script hint row must fail --check-coverage"
  fi
  assert_contains "$out" "malformed weight hints manifest" "duplicate hint refusal must explain why"
  assert_contains "$out" "duplicate" "duplicate hint refusal must name the duplicate"
  cp "$ROOT/tests/manifests/weight-hints.tsv" "$repo/tests/manifests/weight-hints.tsv"

  # Malformed weight-hints.tsv fails closed.
  printf 'bad-lane\ttests/fm-brief.test.sh\t100\n' >>"$repo/tests/manifests/weight-hints.tsv"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "malformed weight-hints.tsv must fail --check-coverage"
  fi
  assert_contains "$out" "malformed weight hints manifest" "malformed hints refusal must explain why"

  # Missing weight-hints.tsv fails closed.
  rm -f "$repo/tests/manifests/weight-hints.tsv"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "missing weight-hints.tsv must fail --check-coverage"
  fi
  assert_contains "$out" "missing weight hints manifest" "missing hints refusal must explain why"

  pass "external manifests fail closed on missing, malformed, duplicate, missing-family, and unknown-family entries"
}

test_manifest_paths_and_changed_selection() {
  local tmp repo out script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-manifest-paths.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-brief.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-test-manifests.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-ci-workflow.test.sh"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/tests/"*.test.sh

  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid
  printf '%s\t%s\n' \
    bin/fm-custom-manifest.sh __script__:fm-brief.test.sh \
    bin/fm-tier1-reap.sh __script__:fm-brief.test.sh \
    bin/fm-misspelled-family.sh pure-contract-unt \
    bin/fm-missing-script.sh __script__:fm-absent.test.sh \
    bin/fm-helper-target.sh __script__:git-config-helpers.sh \
    >"$repo/tests/manifests/families/pure-contract-unit.paths"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-custom-manifest.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-misspelled-family.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-missing-script.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-helper-target.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-tier1-reap.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-tier1-reap.test.sh"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init

  printf '# tweak\n' >>"$repo/bin/fm-custom-manifest.sh"
  git -C "$repo" commit -q -am "touch custom script"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "custom .paths manifest selection failed"
  assert_contains "$out" "tests/fm-brief.test.sh" "custom .paths rule must select mapped script"

  printf '# tweak\n' >>"$repo/bin/fm-tier1-reap.sh"
  git -C "$repo" commit -q -am "touch curated script"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "curated mapping selection with a .paths rule failed"
  assert_contains "$out" "tests/fm-tier1-reap.test.sh" "a .paths rule must not suppress the curated mapping"

  for script in fm-misspelled-family fm-missing-script fm-helper-target; do
    printf '# tweak\n' >>"$repo/bin/$script.sh"
    git -C "$repo" commit -q -am "touch $script"
    if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list 2>&1); then
      fail "a .paths rule with an unresolved target must refuse $script.sh: $out"
    fi
    assert_contains "$out" "invalid path rule in" "$script.sh refusal must name the invalid rule"
    assert_contains "$out" "invalid path rule matched source path: bin/$script.sh" "$script.sh refusal must name the source path"
  done

  printf '# touch\n' >>"$repo/tests/manifests/weight-hints.tsv"
  git -C "$repo" commit -q -am "touch hints"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "weight-hints.tsv --changed selection failed"
  assert_contains "$out" "tests/fm-test-manifests.test.sh" "weight-hints change must select manifest suite"
  assert_contains "$out" "tests/fm-ci-workflow.test.sh" "weight-hints change must select CI workflow suite"

  pass "per-family .paths and weight-hints.tsv drive --changed selection, and unresolved rule targets fail closed"
}

make_refresh_fixture() {
  local repo=$1 name
  mkdir -p "$repo/bin" "$repo/tests/manifests"
  cp "$REFRESHER" "$repo/bin/"
  cat >"$repo/bin/fm-test-run.sh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  --list-lanes)
    [ -z "${FAKE_LIST_LANES_FAIL:-}" ] || exit 1
    printf '%s\n' portable-parallel-1 portable-family-parallel portable-family-parallel-1of2 \
      portable-serial portable-serial-1of2 real-herdr-gated
    exit 0
    ;;
  --list)
    awk -F '\t' -v lane="$3" '$1 == lane { print $2 }' "${0%/bin/*}/lane-members"
    exit 0
    ;;
esac
printf '%s\n' "$*" >>"${0%/bin/*}/coverage-calls"
exit "${FAKE_COVERAGE_RC:-0}"
EOF
  printf '%s\t%s\n' \
    portable-parallel-1 tests/fm-brief.test.sh \
    portable-family-parallel tests/fm-lint.test.sh \
    portable-serial tests/fm-lint.test.sh \
    real-herdr-gated tests/fm-gated.test.sh >"$repo/lane-members"
  for name in fm-brief fm-lint fm-gated; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/$name.test.sh"
  done
  cat >"$repo/tests/manifests/weight-hints.tsv" <<'EOF'
# existing hints
portable-serial	tests/fm-brief.test.sh	1000
portable-serial	tests/fm-lint.test.sh	2000
portable-serial	tests/fm-gated.test.sh	5000
portable-serial	tests/fm-deleted-nonexistent.test.sh	3000
portable-parallel	tests/fm-lint.test.sh	7000
portable-family-parallel	tests/fm-lint.test.sh	6000
real-herdr	tests/fm-brief.test.sh	8000
EOF
}

test_refresh_test_hints_script() {
  local tmp repo art hints out content rc row before
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-refresh-hints-test.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  make_refresh_fixture "$repo"
  hints="$repo/tests/manifests/weight-hints.tsv"
  art="$tmp/artifacts"
  mkdir -p "$art/run1" "$art/run2" "$art/run3"
  cat >"$art/run1/fm-test-timing-portable-serial-1.json" <<'EOF'
{
  "selection": "lane=portable-serial-1of14",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 1500, "exit": 0, "gate_skip": false},
    {"path": "tests/fm-lint.test.sh", "duration_ms": 99999, "exit": 1, "gate_skip": false},
    {"path": "tests/fm-gated.test.sh", "duration_ms": 12, "exit": 0, "gate_skip": true}
  ]
}
EOF
  cat >"$art/run2/fm-test-timing-portable-serial-1.json" <<'EOF'
{
  "selection": "lane=portable-serial-1of14",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 2400, "exit": 0, "gate_skip": false}
  ]
}
EOF
  cat >"$art/run3/fm-test-timing-pr-changed.json" <<'EOF'
{
  "selection": "changed:base=HEAD^1;exclude-family=real-herdr-gated",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 77777, "exit": 0, "gate_skip": false}
  ]
}
EOF
  cat >"$art/run1/fm-test-timing-portable-parallel-1.json" <<'EOF'
{
  "selection": "lane=portable-parallel-1;jobs=3",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 4000, "exit": 0, "gate_skip": false},
    {"path": "tests/fm-lint.test.sh", "duration_ms": 9000, "exit": 0, "gate_skip": false}
  ]
}
EOF
  cat >"$art/run3/fm-test-timing-portable-parallel-2.json" <<'EOF'
{
  "selection": "lane=portable-parallel-2",
  "scripts": [
    {"path": "tests/fm-lint.test.sh", "duration_ms": 88888, "exit": 0, "gate_skip": false}
  ]
}
EOF

  for flag in "--hints-file $hints" --no-check-coverage --no-prune --dry-run "--branch main"; do
    # shellcheck disable=SC2086
    if out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" $flag 2>&1); then
      fail "refresher must refuse the removed $flag option"
    fi
    assert_contains "$out" "unknown argument" "removed $flag option must be refused as unknown"
  done
  assert_contains "$(cat "$hints")" "tests/fm-brief.test.sh	1000" "a refused option must not mutate hints file"

  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) \
    || fail "refresh with passing coverage failed: $out"
  assert_equals "--check-coverage" "$(cat "$repo/coverage-calls")" "refresh must check coverage once"
  assert_contains "$out" "fm-refresh-test-hints: candidate_written=true" "refresh must report the written candidate"
  content=$(cat "$hints")
  assert_contains "$content" "portable-serial	tests/fm-brief.test.sh	2400" "must take max successful duration"
  assert_contains "$content" "portable-serial	tests/fm-lint.test.sh	2000" "must exclude failed exit!=0 sample and keep prior hint"
  assert_contains "$content" "portable-serial	tests/fm-gated.test.sh	5000" "must exclude gate-skipped sample and keep prior hint"
  assert_contains "$content" "portable-parallel	tests/fm-brief.test.sh	4000" "must take a parallel sample recorded at jobs=3"
  if printf '%s\n' "$content" | grep -Fq '77777'; then
    fail "a non-lane selection excluding real-herdr-gated must not be read as a lane sample"
  fi
  if printf '%s\n' "$content" | grep -Fq '88888'; then
    fail "a parallel-lane sample recorded without jobs=3 must not be read as a parallel hint"
  fi
  if printf '%s\n' "$content" | grep -Fq 'fm-deleted-nonexistent.test.sh'; then
    fail "must prune hints for deleted tests"
  fi
  if printf '%s\n' "$content" | grep -Fq 'portable-parallel	tests/fm-lint.test.sh'; then
    fail "must drop a parallel row, retained or freshly sampled, for a script no longer in a parallel lane"
  fi
  if printf '%s\n' "$content" | grep -Fq 'real-herdr	tests/fm-brief.test.sh'; then
    fail "must drop a real-herdr row for a script outside the real-herdr lane"
  fi
  assert_contains "$content" "portable-family-parallel	tests/fm-lint.test.sh	6000" \
    "must keep the family-parallel row of a script still in that lane"

  cp "$hints" "$tmp/hints.before"
  rc=0
  out=$(FAKE_LIST_LANES_FAIL=1 bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "refresh must fail when the runner cannot list its lanes: $out"
  assert_contains "$out" "--list-lanes failed" "a lane-listing refusal must explain why"
  if printf '%s\n' "$out" | grep -Fq 'candidate_written=true'; then
    fail "a refresh that cannot list lane membership must not write a candidate"
  fi
  cmp -s "$tmp/hints.before" "$hints" || fail "a refresh that cannot list lane membership must not rewrite the hints"

  rc=0
  out=$(FAKE_COVERAGE_RC=1 bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "refresh must fail when the refreshed hints fail --check-coverage: $out"
  assert_contains "$out" "fm-refresh-test-hints: candidate_written=true" "a coverage failure must still report the written candidate"

  printf 'portable-serial\ttests/fm-brief.test.sh\t1\n' >>"$hints"
  rc=0
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "refresh must refuse a duplicate lane/script hint row: $out"
  assert_contains "$out" "duplicate lane/script row" "duplicate hint refusal must explain why"

  for row in 'portable-serial\ttests/fm-lint.test.sh\t2000\textra' 'portable-serial\ttests/fm-lint.test.sh\t2000\t' \
    ' portable-serial\ttests/fm-lint.test.sh\t2000' 'portable-serial\ttests/fm-lint.test.sh\t2000 ' \
    'portable-serial\ttests/fm-lint.test.sh \t2000' 'portable-serial\t tests/fm-lint.test.sh\t2000' \
    'portable-serial\ttests/fm-lint.test.sh other.test.sh\t2000' 'portable-serial \ttests/fm-lint.test.sh\t2000' \
    'portable-serial\ttests/fm-lint.test.sh\t 2000'; do
    printf "%b\n" "$row" >"$hints"
    before=$(cksum <"$hints")
    rc=0
    out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "refresh must refuse the malformed hint row '$row': $out"
    assert_contains "$out" "row in" "malformed row '$row' refusal must explain why"
    assert_equals "$before" "$(cksum <"$hints")" "a refused refresh must not rewrite the malformed row '$row'"
  done

  pass "bin/fm-refresh-test-hints.sh takes max green samples at the modeled concurrency, excludes failures and gate skips, reads only lane selections, prunes deleted tests and rows for scripts outside their lane, and fails with coverage"
}

test_refresh_test_hints_from_github() {
  local tmp repo stub out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-refresh-hints-gh.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  make_refresh_fixture "$repo"
  stub="$tmp/stub"
  mkdir -p "$stub"
  cat >"$stub/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "run list") printf '%s\n' 101 102 ;;
  "run download")
    rid=$3 dir="" gate=false
    while [ "$#" -gt 0 ]; do
      [ "$1" = --dir ] && dir=$2
      shift
    done
    if [ "$rid" = "${GH_STUB_FAIL_RUN:-}" ]; then
      echo "stub download failure" >&2
      exit 1
    fi
    [ "$rid" = "${GH_STUB_SKIP_RUN:-}" ] && gate=true
    mkdir -p "$dir/fm-test-timing-portable-serial-1"
    printf '{"selection":"lane=portable-serial-1of14","scripts":[{"path":"tests/fm-brief.test.sh","duration_ms":%s,"exit":0,"gate_skip":%s}]}\n' \
      "${rid}0" "$gate" >"$dir/fm-test-timing-portable-serial-1/fm-test-timing-portable-serial-1.json"
    ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$stub/gh"

  out=$(PATH="$stub:$PATH" bash "$repo/bin/fm-refresh-test-hints.sh" --from-github 2>&1) \
    || fail "--from-github without --repo failed: $out"
  assert_contains "$out" "branch=main runs=101 102" "--from-github must report the aggregated run IDs"
  assert_contains "$out" "used=2" "--from-github must aggregate every selected run"
  assert_contains "$(cat "$repo/tests/manifests/weight-hints.tsv")" "portable-serial	tests/fm-brief.test.sh	1020" \
    "--from-github must write the slowest sample across the selected runs"

  rc=0
  out=$(GH_STUB_FAIL_RUN=102 PATH="$stub:$PATH" bash "$repo/bin/fm-refresh-test-hints.sh" --from-github 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failed run download must fail the refresh: $out"
  assert_contains "$out" "failed to download timing artifacts for run 102" "download refusal must name the run"
  if printf '%s\n' "$out" | grep -Fq 'candidate_written=true'; then
    fail "a refresh that fails before writing must not report a written candidate"
  fi

  rc=0
  out=$(GH_STUB_SKIP_RUN=101 PATH="$stub:$PATH" bash "$repo/bin/fm-refresh-test-hints.sh" --from-github 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a selected run with no usable timing record must fail the refresh: $out"
  assert_contains "$out" "no usable successful timing records for run(s): 101" "unusable-run refusal must name the run"

  pass "bin/fm-refresh-test-hints.sh --from-github reports provenance and requires usable timings from every selected run"
}

# Lays out one complete green run as CI uploads it: every lane family, each
# lane artifact in its own directory, the Herdr lane nested under fm-test/
# beside a non-timing JSON.
make_lane_artifacts() {
  local run=$1 name
  for name in portable-parallel-1 portable-family-parallel-1 portable-serial-1 portable-serial-2; do
    mkdir -p "$run/fm-test-timing-$name"
  done
  printf '{"selection":"lane=portable-parallel-1;jobs=3","summary":{"total":1},"scripts":[{"path":"tests/fm-brief.test.sh","duration_ms":4000,"exit":0,"gate_skip":false}]}\n' \
    >"$run/fm-test-timing-portable-parallel-1/fm-test-timing-portable-parallel-1.json"
  printf '{"selection":"lane=portable-family-parallel-1of1;jobs=3","summary":{"total":1},"scripts":[{"path":"tests/fm-lint.test.sh","duration_ms":3000,"exit":0,"gate_skip":false}]}\n' \
    >"$run/fm-test-timing-portable-family-parallel-1/fm-test-timing-portable-family-parallel-1.json"
  printf '{"selection":"lane=portable-serial-1of2","summary":{"total":1},"scripts":[{"path":"tests/fm-brief.test.sh","duration_ms":1500,"exit":0,"gate_skip":false}]}\n' \
    >"$run/fm-test-timing-portable-serial-1/fm-test-timing-portable-serial-1.json"
  printf '{"selection":"lane=portable-serial-2of2","summary":{"total":1},"scripts":[{"path":"tests/fm-lint.test.sh","duration_ms":2500,"exit":0,"gate_skip":false}]}\n' \
    >"$run/fm-test-timing-portable-serial-2/fm-test-timing-portable-serial-2.json"
  mkdir -p "$run/fm-test-timing-herdr-1/fm-test" "$run/fm-test-timing-herdr-1/fm-herdr"
  printf '{"selection":"lane=real-herdr-gated-1of1;fail-on-gate-skip=herdr not found","summary":{"total":1},"scripts":[{"path":"tests/fm-gated.test.sh","duration_ms":6000,"exit":0,"gate_skip":false}]}\n' \
    >"$run/fm-test-timing-herdr-1/fm-test/fm-test-timing-herdr-1.json"
  printf '[{"id":"lab"}]\n' >"$run/fm-test-timing-herdr-1/fm-herdr/sessions-before.json"
}

test_refresh_test_hints_lane_evidence() {
  local tmp repo hints prior lanes both broken partial direct out lanes_out lanes_hints rc body before
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-refresh-hints-lanes.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  make_refresh_fixture "$repo"
  hints="$repo/tests/manifests/weight-hints.tsv"
  prior=$(cat "$hints")
  lanes="$tmp/lanes"
  make_lane_artifacts "$lanes/run"

  lanes_out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$lanes" 2>&1) \
    || fail "refresh from lane artifacts without an aggregate failed: $lanes_out"
  lanes_hints=$(cat "$hints")
  assert_contains "$lanes_hints" "portable-serial	tests/fm-brief.test.sh	1500" "lane artifacts alone must refresh serial shard 1"
  assert_contains "$lanes_hints" "portable-serial	tests/fm-lint.test.sh	2500" "lane artifacts alone must refresh serial shard 2"
  assert_contains "$lanes_hints" "real-herdr	tests/fm-gated.test.sh	6000" "a Herdr lane nested under fm-test/ must refresh its hint"
  assert_contains "$lanes_hints" "portable-parallel	tests/fm-brief.test.sh	4000" "lane artifacts alone must refresh a parallel lane"
  assert_contains "$lanes_hints" "portable-family-parallel	tests/fm-lint.test.sh	3000" "lane artifacts alone must refresh a family-parallel lane"

  # The aggregate as CI builds it: the real aggregator over the top-level lane files only.
  both="$tmp/both"
  cp -R "$lanes" "$both"
  out=$(bash "$RUNNER" --aggregate-json "$both/run/fm-test-timing-aggregate/fm-test-timing-aggregate.json" \
    "$both/run/fm-test-timing-portable-parallel-1/fm-test-timing-portable-parallel-1.json" \
    "$both/run/fm-test-timing-portable-family-parallel-1/fm-test-timing-portable-family-parallel-1.json" \
    "$both/run/fm-test-timing-portable-serial-1/fm-test-timing-portable-serial-1.json" \
    "$both/run/fm-test-timing-portable-serial-2/fm-test-timing-portable-serial-2.json" 2>&1) \
    || fail "building the fixture aggregate failed: $out"
  printf '%s\n' "$prior" >"$hints"
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$both" 2>&1) \
    || fail "refresh from lane artifacts with an aggregate failed: $out"
  assert_equals "$lanes_hints" "$(cat "$hints")" "a run must refresh the same hints with or without its aggregate"
  assert_equals "$lanes_out" "$out" "a run must report the same refresh with or without its aggregate"

  for body in '{"selection":"lane=portable-serial-2of2","scripts":[' '{"kind":"aggregate","scripts":{}}'; do
    rm -rf "$both"
    cp -R "$lanes" "$both"
    mkdir -p "$both/run/fm-test-timing-aggregate"
    printf '%s\n' "$body" >"$both/run/fm-test-timing-aggregate/fm-test-timing-aggregate.json"
    printf '%s\n' "$prior" >"$hints"
    out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$both" 2>&1) \
      || fail "a malformed aggregate '$body' must not fail the refresh: $out"
    assert_equals "$lanes_hints" "$(cat "$hints")" "a malformed aggregate '$body' must not change the refreshed hints"
    assert_equals "$lanes_out" "$out" "a malformed aggregate '$body' must not change the report"
  done

  rm -rf "$both"
  cp -R "$lanes" "$both"
  mkdir -p "$both/run/fm-test-timing-aggregate-copy"
  printf '%s\n' '{"kind":"aggregate","scripts":{}}' >"$both/run/fm-test-timing-aggregate-copy/fm-test-timing-aggregate-copy.json"
  printf '%s\n' "$prior" >"$hints"
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$both" 2>&1) \
    || fail "an aggregate under another timing filename must not fail the refresh: $out"
  assert_equals "$lanes_hints" "$(cat "$hints")" "an aggregate under another timing filename must not change the refreshed hints"
  assert_equals "$lanes_out" "$out" "an aggregate under another timing filename must not change the report"

  broken="$tmp/broken"
  for body in '{"selection":"lane=portable-serial-2of2","scripts":[' \
    '{"selection":"lane=portable-serial-2of2","scripts":{}}' \
    '{"selection":"lane=portable-serial-2of2","scripts":[1]}' \
    '{"selection":"lane=portable-serial-2of2","scripts":[{"path":"tests/fm-lint.test.sh","duration_ms":2500,"exit":false,"gate_skip":false}]}' \
    '{"selection":"lane=portable-serial-2of2","scripts":[{"path":"tests/fm-lint.test.sh","duration_ms":true,"exit":0,"gate_skip":false}]}' \
    '{"selection":"lane=portable-serial-2of2","scripts":[{"path":"tests/fm-lint.test.sh","duration_ms":2500,"exit":0,"gate_skip":0}]}' \
    '{"selection":"lane=portable-serial-2of2","scripts":[{"path":"tests/lib.sh","duration_ms":2500,"exit":0,"gate_skip":false}]}' \
    '{"selection":"lane=portable-serial-2of2","scripts":[{"path":"bin/fm-lint.test.sh","duration_ms":2500,"exit":0,"gate_skip":false}]}' \
    '{"selection":"lane=portable-serial-2of2","summary":{"total":true},"scripts":[]}' \
    '{"selection":"lane=portable-serial-2of2","summary":{"total":0},"scripts":[{"path":"tests/fm-lint.test.sh","duration_ms":2500,"exit":0,"gate_skip":false}]}' \
    '{"selection":"lane=portable-serial-2of2","summary":{"total":-1},"scripts":[]}'; do
    rm -rf "$broken"
    cp -R "$lanes" "$broken"
    printf '%s\n' "$body" >"$broken/run/fm-test-timing-portable-serial-2/fm-test-timing-portable-serial-2.json"
    printf '%s\n' "$prior" >"$hints"
    before=$(cksum <"$hints")
    rc=0
    out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$broken" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "refresh must refuse the malformed timing artifact '$body': $out"
    assert_contains "$out" "malformed timing artifact" "malformed artifact '$body' refusal must explain why"
    assert_contains "$out" "fm-test-timing-portable-serial-2.json" "malformed artifact '$body' refusal must name the file"
    assert_equals "$before" "$(cksum <"$hints")" "a refused refresh must not rewrite hints for '$body'"
  done

  partial="$tmp/partial"
  cp -R "$lanes" "$partial"
  rm -rf "$partial/run/fm-test-timing-portable-serial-2"
  printf '%s\n' "$prior" >"$hints"
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$partial" 2>&1) \
    || fail "refresh from a run missing one shard failed: $out"
  assert_contains "$out" "partial evidence run=run lane=portable-serial shards=1/2 missing=2" \
    "a run missing a serial shard must be reported"
  assert_contains "$(cat "$hints")" "portable-serial	tests/fm-brief.test.sh	1500" "the shards present must still refresh"
  assert_contains "$(cat "$hints")" "portable-serial	tests/fm-lint.test.sh	2000" "the missing shard's scripts must keep their prior hint"
  if printf '%s\n' "$lanes_out" | grep -Fq 'partial evidence'; then
    fail "a run with every shard must not be reported as partial: $lanes_out"
  fi

  rm -rf "$partial"
  cp -R "$lanes" "$partial"
  printf '%s\n' '{"selection":"lane=portable-serial-2of2","summary":{"total":1},"scripts":[]}' \
    >"$partial/run/fm-test-timing-portable-serial-2/fm-test-timing-portable-serial-2.json"
  printf '%s\n' "$prior" >"$hints"
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$partial" 2>&1) \
    || fail "refresh from a run with a short shard file failed: $out"
  assert_contains "$out" \
    "partial evidence run=run file=run/fm-test-timing-portable-serial-2/fm-test-timing-portable-serial-2.json scripts=0/1" \
    "a shard file with fewer script records than its summary total must be reported"
  assert_contains "$(cat "$hints")" "portable-serial	tests/fm-lint.test.sh	2000" "the short shard's scripts must keep their prior hint"

  rm -rf "$partial"
  cp -R "$lanes" "$partial"
  rm -f "$partial/run/fm-test-timing-herdr-1/fm-test/fm-test-timing-herdr-1.json"
  printf '%s\n' "$prior" >"$hints"
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$partial" 2>&1) \
    || fail "refresh from a run with no Herdr timing file failed: $out"
  assert_contains "$out" "partial evidence run=run lane=real-herdr-gated missing=all" \
    "a run whose Herdr artifact holds only diagnostics must report the whole lane missing"

  direct="$tmp/direct"
  make_lane_artifacts "$direct"
  printf '%s\n' "$prior" >"$hints"
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$direct" 2>&1) \
    || fail "refresh from a directly downloaded run failed: $out"
  if printf '%s\n' "$out" | grep -Fq 'partial evidence'; then
    fail "a directly downloaded run with every shard must not be reported as partial: $out"
  fi
  rm -rf "$direct/fm-test-timing-portable-serial-2"
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$direct" 2>&1) \
    || fail "refresh from a directly downloaded partial run failed: $out"
  assert_contains "$out" "partial evidence run=. lane=portable-serial shards=1/2 missing=2" \
    "a directly downloaded run missing a shard must be reported once as one run"

  pass "bin/fm-refresh-test-hints.sh refreshes from lane artifacts alone, matches the aggregate run, refuses malformed timing artifacts, and reports short files, missing shards and missing lanes"
}

test_family_index_is_injective() {
  local tmp repo out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-family-index.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-brief.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm_brief.test.sh"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --family pure-contract-unit --list) \
    || fail "--family pure-contract-unit --list failed"
  assert_contains "$out" "tests/fm-brief.test.sh" "listed member must stay in its family"
  if printf '%s\n' "$out" | grep -Fxq 'tests/fm_brief.test.sh'; then
    fail "an unlisted fm_brief.test.sh must not inherit fm-brief.test.sh's family"
  fi
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --family unclassified --list) \
    || fail "--family unclassified --list failed"
  assert_contains "$out" "tests/fm_brief.test.sh" "an unlisted script must stay unclassified"

  pass "family manifest lookup keeps distinct basenames distinct"
}

test_manifests_check_out_with_lf() {
  local attrs
  attrs=$(git -C "$ROOT" check-attr eol -- tests/manifests/weight-hints.tsv \
    tests/manifests/families/pure-contract-unit.tests tests/manifests/families/pure-contract-unit.paths)
  assert_contains "$attrs" "tests/manifests/weight-hints.tsv: eol: lf" "weight-hints.tsv must check out with LF"
  assert_contains "$attrs" "tests/manifests/families/pure-contract-unit.tests: eol: lf" ".tests manifests must check out with LF"
  assert_contains "$attrs" "tests/manifests/families/pure-contract-unit.paths: eol: lf" ".paths manifests must check out with LF"
  pass "test manifests are pinned to LF line endings"
}

fm_test_only

test_checked_out_manifests_pass_coverage
test_list_scheduled_proven_isolated_uses_serial_weights
test_parallel_hint_contracts_fail_closed
test_manifest_validation_fails_closed
test_manifest_paths_and_changed_selection
test_refresh_test_hints_script
test_refresh_test_hints_from_github
test_refresh_test_hints_lane_evidence
test_family_index_is_injective
test_manifests_check_out_with_lf
