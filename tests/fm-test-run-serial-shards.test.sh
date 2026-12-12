#!/usr/bin/env bash
# Portable serial shards: the shards partition the serial lane, hint coverage
# and the packing budget, the coverage guard at every lane size, and the
# refusal of a mismatched, out-of-range, or countless shard name.
# Shared setup: tests/fm-test-run-helpers.sh.

# shellcheck source=tests/fm-test-run-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-test-run-helpers.sh"

test_portable_serial_shards_partition_the_serial_lane() {
  local lanes count serial shard listed union dups shard_lane total cap
  lanes=$("$RUNNER" --list-lanes)
  count=$(printf '%s\n' "$lanes" | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  [ "$count" -ge 2 ] || fail "expected at least two portable serial shard lanes, got $count"
  grep -q "^portable-serial-1of${count}\$" <<<"$lanes" \
    || fail "shard lane names must carry the shard count ${count}: $lanes"

  serial=$("$RUNNER" --list --lane portable-serial | LC_ALL=C sort)
  union=""
  shard=1
  while [ "$shard" -le "$count" ]; do
    shard_lane="portable-serial-${shard}of${count}"
    listed=$("$RUNNER" --list --lane "$shard_lane")
    [ -n "$listed" ] || fail "$shard_lane selected no tests"
    union=$(printf '%s\n%s' "$union" "$listed")
    shard=$((shard + 1))
  done
  union=$(printf '%s\n' "$union" | grep -v '^$' || true)

  dups=$(printf '%s\n' "$union" | LC_ALL=C sort | uniq -d || true)
  [ -z "$dups" ] || fail "portable serial shards run the same script twice: $dups"
  [ "$(printf '%s\n' "$union" | LC_ALL=C sort)" = "$serial" ] \
    || fail "portable serial shards must exactly cover the portable serial lane"

  # Every shard carries a real share of the lane, so no degenerate partition
  # leaves one runner doing nearly all of the work the split exists to spread.
  total=$(printf '%s\n' "$serial" | wc -l | tr -d ' ')
  cap=$((total * 6 / 10))
  shard=1
  while [ "$shard" -le "$count" ]; do
    listed=$("$RUNNER" --list --lane "portable-serial-${shard}of${count}" | wc -l | tr -d ' ')
    # One expensive suite can legitimately occupy a whole runner. Non-empty
    # coverage is asserted above; script counts are not duration weights.
    [ "$listed" -le "$cap" ] \
      || fail "portable-serial-${shard}of${count} holds $listed of $total scripts"
    shard=$((shard + 1))
  done

  # Assignment is deterministic across invocations.
  [ "$("$RUNNER" --list --lane "portable-serial-1of${count}")" = \
    "$("$RUNNER" --list --lane "portable-serial-1of${count}")" ] \
    || fail "portable serial shard membership must be deterministic"
  pass "portable serial shards are a deterministic disjoint cover of the serial lane"
}

test_portable_serial_hint_coverage_is_reported_and_bounded() {
  local out serial unhinted max budget indivisible
  # Shards are packed from measured duration hints, so an unmeasured script is
  # placed on a guess. Enough of them and the partition still looks balanced by
  # script count while one shard carries far more real work than another and
  # reaches its CI job cap. The coverage guard therefore reports the unmeasured
  # share and refuses past its bound; assert that contract is live rather than
  # trusting the hint table to stay fresh on its own.
  out=$("$RUNNER" --check-coverage)
  assert_contains "$out" "serial_unhinted=" "coverage guard must report the unmeasured serial share"
  serial=$(printf '%s\n' "$out" | sed -n 's/.*[^_]serial=\([0-9][0-9]*\).*/\1/p')
  unhinted=$(printf '%s\n' "$out" | sed -n 's/.*serial_unhinted=\([0-9][0-9]*\).*/\1/p')
  [ -n "$serial" ] && [ -n "$unhinted" ] \
    || fail "coverage summary must carry numeric serial counts: $out"
  [ "$serial" -gt 0 ] || fail "portable serial lane must be non-empty, got $serial"
  [ "$unhinted" -le "$serial" ] \
    || fail "unmeasured count $unhinted exceeds the serial lane size $serial"
  # 15% is the guard's own bound; staying well inside it is what keeps the
  # balance evidence-based. Refresh from a green run's timing artifacts when
  # this trips (docs/fm-test-portable-shards.md).
  [ "$((unhinted * 100))" -le "$((serial * 15))" ] \
    || fail "$unhinted of $serial portable serial scripts lack a measured hint; refresh them"
  # A complete partition can still overflow a CI job. Assert the runner's
  # modeled packing target through its executable interface, not source hints.
  max=$(printf '%s\n' "$out" | sed -n 's/.*serial_max_ms=\([0-9][0-9]*\).*/\1/p')
  budget=$(printf '%s\n' "$out" | sed -n 's/.*serial_budget_ms=\([0-9][0-9]*\).*/\1/p')
  [ -n "$max" ] && [ -n "$budget" ] \
    || fail "coverage summary must carry serial packing and budget: $out"
  indivisible=$(printf '%s\n' "$out" | sed -n 's/.*serial_indivisible_ms=\([0-9][0-9]*\).*/\1/p')
  [ -n "$indivisible" ] || fail "coverage summary must carry the indivisible-script floor: $out"
  [ "$budget" -eq 1200000 ] || fail "serial packing target must stay at twenty minutes, got ${budget}ms"
  [ "$max" -gt 0 ] || fail "largest serial shard must be a positive duration, got $max"
  # The target bounds packing, not an unsplittable suite: a shard may exceed it
  # only when it holds one script alone, so the largest shard is then exactly the
  # largest single script.
  [ "$max" -le "$budget" ] || [ "$max" -eq "$indivisible" ] \
    || fail "largest serial shard packs ${max}ms above the ${budget}ms target and is not the ${indivisible}ms largest script alone"
  pass "coverage guard bounds the unmeasured share and bounds serial packing by the target or one script alone"
}

test_portable_serial_packing_budget_boundary() {
  local tmp repo weight out rc base over
  tmp=$(fm_test_tmproot fm-test-run-packing-boundary)
  repo="$tmp/repo"

  for weight in 1200000 1500000; do
    shard_fixture_init "$repo" "$weight"
    out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) && rc=0 || rc=$?
    expect_code 0 "$rc" "a shard at or above the budget only through one indivisible script must be accepted"
    assert_contains "$out" "FM_TEST_COVERAGE ok" "boundary coverage did not pass"
    assert_contains "$out" "serial_max_ms=${weight}" "fixture did not pack the seeded script"
    assert_contains "$out" "serial_budget_ms=1200000" "fixture changed the packing budget"
    assert_contains "$out" "serial_indivisible_ms=${weight}" "fixture did not report the indivisible floor"
  done

  # One shard holds the whole lane, so its sum is the seeded script plus the
  # other members at their fixture weight. Read that base sum from the runner
  # and seed the script so the shard sums to exactly the target, then one
  # millisecond above it. The seeded script is the shard's largest, and the
  # shard is still more than that script, so the packed edge is the target.
  # Unmeasured members also take the filler weight, so new unhinted suites
  # cannot outweigh the seeded script as the shard's largest.
  shard_fixture_init "$repo" 1
  sed -i.bak \
    -e 's/^PORTABLE_SERIAL_SHARDS=.*/PORTABLE_SERIAL_SHARDS=1/' \
    -e 's/^PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=.*/PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=1/' \
    "$repo/bin/fm-test-run.sh"
  out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) \
    || fail "one-shard fixture must pass coverage before seeding: $out"
  base=$(printf '%s\n' "$out" | sed -n 's/.*serial_max_ms=\([0-9][0-9]*\).*/\1/p')
  [ -n "$base" ] || fail "one-shard fixture did not report serial_max_ms: $out"
  for over in 0 1; do
    weight=$((1200000 - base + 1 + over))
    shard_fixture_init "$repo" "$weight"
    sed -i.bak \
      -e 's/^PORTABLE_SERIAL_SHARDS=.*/PORTABLE_SERIAL_SHARDS=1/' \
      -e 's/^PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=.*/PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=1/' \
      "$repo/bin/fm-test-run.sh"
    out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) && rc=0 || rc=$?
    if [ "$over" -eq 0 ]; then
      expect_code 0 "$rc" "a packed shard summing exactly to the target must be accepted"
      assert_contains "$out" "serial_max_ms=1200000" "fixture did not pack exactly at the target"
    else
      expect_code 1 "$rc" "a packed shard one millisecond above the target must be refused"
      assert_contains "$out" "packs 1200001ms above the 1200000ms target and beyond its own largest script (${weight}ms)" \
        "packed-shard refusal did not name the shard's own largest script"
      assert_not_contains "$out" "FM_TEST_COVERAGE ok" "over-target packing reported success"
    fi
  done

  # Three shards: the 1500000 ms script fills one alone, two of the three
  # 700000 ms scripts must share another, and that 1400000 ms shard is packing.
  # The lane's larger single script elsewhere must not license it.
  # Other members weigh the 1 ms filler (a 0 ms hint is malformed); longest-first
  # packing adds them to the other shards, so the packed shard stays exact.
  shard_fixture_init "$repo" 1500000
  sed -i.bak \
    -e 's/^PORTABLE_SERIAL_SHARDS=.*/PORTABLE_SERIAL_SHARDS=3/' \
    -e 's/^PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=.*/PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=0/' \
    -e 's/^\(portable-serial[[:space:]]tests\/fm-control\.test\.sh[[:space:]]\)1$/\1700000/' \
    -e 's/^\(portable-serial[[:space:]]tests\/fm-supervision-host\.test\.sh[[:space:]]\)1$/\1700000/' \
    -e 's/^\(portable-serial[[:space:]]tests\/fm-control-relaunch\.test\.sh[[:space:]]\)1$/\1700000/' \
    "$repo/bin/fm-test-run.sh" "$repo/tests/manifests/weight-hints.tsv"
  out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) && rc=0 || rc=$?
  expect_code 1 "$rc" "a multi-script shard above the target must be refused beside a larger lone script"
  assert_contains "$out" "packs 1400000ms above the 1200000ms target and beyond its own largest script (700000ms)" \
    "packing refusal did not name the shard's own largest script"
  assert_not_contains "$out" "FM_TEST_COVERAGE ok" "over-budget packing reported success"
  pass "serial packing accepts a lone script above the target, accepts a packed shard at it, and refuses one a millisecond above"
}

# The serial shard lists are computed again for every shard and for the whole
# lane inside one coverage-guard process. macOS /bin/bash 3.2 loses lines from
# later reads once one long-lived shell has run enough per-script process
# substitutions, so a lane past a size threshold used to land the same script in
# two shards inside the guard while every standalone --list was correct. Build a
# fixture runner with extra scripts and require the guard and the shard lists to
# stay a disjoint cover of the serial lane whatever the lane size is.
#
# The corruption depends on the process environment's memory layout, so the
# guard runs under a scrubbed environment here: the exported variables the test
# harness adds are enough to hide it, and a regression test that cannot fail on
# the old code proves nothing.

# Grow the fixture's extra scripts to <count> (never shrinks).
shard_fixture_grow() {
  local dir=$1 count=$2 i=1
  while [ "$i" -le "$count" ]; do
    : >"$dir/tests/zz-shard-dummy-$i.test.sh"
    i=$((i + 1))
  done
}

shard_fixture_guard() {
  env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" \
    "$1/bin/fm-test-run.sh" --check-coverage 2>&1
}

assert_serial_shards_are_a_disjoint_cover() {
  local runner=$1 label=$2 shards shard serial union dups listed
  shards=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" \
    "$runner" --list-lanes | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  serial=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" \
    "$runner" --list --lane portable-serial | LC_ALL=C sort)
  union=""
  shard=1
  while [ "$shard" -le "$shards" ]; do
    listed=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" \
      "$runner" --list --lane "portable-serial-${shard}of${shards}") \
      || fail "$label: serial shard $shard listing failed"
    union=$(printf '%s\n%s' "$union" "$listed")
    shard=$((shard + 1))
  done
  union=$(printf '%s\n' "$union" | grep -v '^$' || true)
  dups=$(printf '%s\n' "$union" | LC_ALL=C sort | uniq -d || true)
  [ -z "$dups" ] || fail "$label: a script runs in two serial shards: $dups"
  [ "$(printf '%s\n' "$union" | LC_ALL=C sort)" = "$serial" ] \
    || fail "$label: serial shards must exactly cover the serial lane"
}

test_serial_shard_guard_holds_at_every_lane_size() {
  local tmp dir count out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-shard-sizes.XXXXXX")
  dir="$tmp/fixture"
  shard_fixture_init "$dir"
  # 5 and 6 extra scripts are the lane sizes that failed in the coverage guard;
  # 20 proves the result does not depend on one particular size.
  for count in 5 6 20; do
    shard_fixture_grow "$dir" "$count"
    rc=0
    out=$(shard_fixture_guard "$dir") || rc=$?
    assert_not_contains "$out" "serial shards share scripts" \
      "$count extra scripts: the guard put one script in two serial shards"
    assert_not_contains "$out" "serial shards must equal" \
      "$count extra scripts: serial shards no longer cover the serial lane"
    # The only other refusal an unmeasured new script may cause is the bounded
    # unmeasured share, which is the guard working as intended.
    if [ "$rc" -ne 0 ]; then
      assert_contains "$out" "have no measured duration hint" \
        "$count extra scripts: the guard refused for an unexpected reason"
    fi
    assert_serial_shards_are_a_disjoint_cover "$dir/bin/fm-test-run.sh" "$count extra scripts"
  done
  rm -rf "$tmp"
  pass "serial shards stay a disjoint cover of the serial lane with 5, 6, and 20 extra scripts"
}

test_serial_shard_generation_failure_is_not_a_partial_success() {
  local tmp dir real_sort rc shard_lane
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-shard-failure.XXXXXX")
  dir="$tmp/fixture"
  shard_fixture_init "$dir"
  shard_fixture_grow "$dir" 5
  shard_lane=$("$dir/bin/fm-test-run.sh" --list-lanes | grep -m1 '^portable-serial-[0-9]*of[0-9]*$')
  real_sort=$(command -v sort)
  mkdir -p "$tmp/fakebin"
  cat >"$tmp/fakebin/sort" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = "-k1,1nr" ]; then
    "$REAL_SORT" "$@" | awk 'NR == 1'
    exit 1
  fi
done
exec "$REAL_SORT" "$@"
SH
  chmod +x "$tmp/fakebin/sort"
  rc=0
  env -i PATH="$tmp/fakebin:$PATH" REAL_SORT="$real_sort" \
    HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" \
    "$dir/bin/fm-test-run.sh" --list --lane "$shard_lane" \
    >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -ne 0 ] || fail "failed shard generation returned successful partial coverage"
  [ ! -s "$tmp/out" ] || fail "failed shard generation published a partial script list"
  rm -rf "$tmp"
  pass "serial shard generation failures refuse rather than publish partial coverage"
}

test_coverage_guard_passes_with_extra_scripts() {
  local tmp dir out unmeasured script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-guard-pass.XXXXXX")
  dir="$tmp/fixture"
  shard_fixture_init "$dir"
  shard_fixture_grow "$dir" 5
  # Drop the scripts that have no measured duration hint so the five new ones
  # stay inside the guard's unmeasured-share bound; the guard then has nothing
  # left to refuse except a shard conflict.
  out=$(shard_fixture_guard "$dir") || true
  unmeasured=$(printf '%s\n' "$out" | grep '^tests/.*\.test\.sh$' | grep -v 'zz-shard-dummy' || true)
  for script in $unmeasured; do
    rm -f "$dir/$script"
  done
  out=$(shard_fixture_guard "$dir") \
    || fail "coverage guard refused a lane with five extra scripts: $out"
  assert_contains "$out" "FM_TEST_COVERAGE ok" "coverage guard success marker with five extra scripts"
  rm -rf "$tmp"
  pass "coverage guard passes with five extra scripts and no script in two shards"
}

test_coverage_guard_still_refuses_a_true_duplicate() {
  local tmp dir out rc dup
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-guard-dup.XXXXXX")
  dir="$tmp/fixture"
  shard_fixture_init "$dir"
  # The last shard is not exempt from the duplicate check.
  dup=$("$dir/bin/fm-test-run.sh" --list --lane portable-parallel-1 | head -n 1)
  awk -v dup="$dup" '
    /^list_proven_isolated\(\) \{/ { inside = 1 }
    { print }
    inside && /^  cat <<.EOF.$/ { print dup; inside = 0 }
  ' "$dir/bin/fm-test-run.sh" >"$dir/bin/fm-test-run.sh.new"
  mv "$dir/bin/fm-test-run.sh.new" "$dir/bin/fm-test-run.sh"
  chmod +x "$dir/bin/fm-test-run.sh"
  rc=0
  out=$(shard_fixture_guard "$dir") || rc=$?
  [ "$rc" -ne 0 ] || fail "coverage guard accepted a script that sits in two shards: $out"
  assert_contains "$out" "shards share scripts" "duplicate refusal names the shared scripts"
  assert_contains "$out" "$dup" "duplicate refusal names the duplicated script"
  rm -rf "$tmp"
  pass "coverage guard still refuses a script that sits in two shards"
}

test_portable_serial_shard_lane_refusals() {
  local tmp count rc other
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-shard-lane.XXXXXX")
  count=$("$RUNNER" --list-lanes | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  other=$((count + 1))

  # A lane built for a different shard count must refuse rather than run a
  # partial suite: this is what keeps a CI matrix from silently dropping tests.
  rc=0
  "$RUNNER" --list --lane "portable-serial-1of${other}" >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 2 ] || fail "mismatched shard count must refuse (exit 2), got $rc"
  [ ! -s "$tmp/out" ] || fail "mismatched shard count must not list tests"
  grep -Fq "configured for $count" "$tmp/err" \
    || fail "mismatch refusal must name the configured count: $(cat "$tmp/err")"

  rc=0
  "$RUNNER" --list --lane "portable-serial-$((count + 1))of${count}" >"$tmp/out2" 2>"$tmp/err2" || rc=$?
  [ "$rc" -eq 2 ] || fail "out-of-range shard index must refuse (exit 2), got $rc"
  grep -Fq "outside 1..$count" "$tmp/err2" \
    || fail "range refusal message missing: $(cat "$tmp/err2")"

  rc=0
  "$RUNNER" --list --lane portable-serial-1 >"$tmp/out3" 2>"$tmp/err3" || rc=$?
  [ "$rc" -eq 2 ] || fail "shard lane without a count must refuse (exit 2), got $rc"
  rm -rf "$tmp"
  pass "portable serial shard lanes refuse mismatched, out-of-range, and countless names"
}

runner_test_cases=(
test_portable_serial_shards_partition_the_serial_lane
test_portable_serial_hint_coverage_is_reported_and_bounded
test_portable_serial_packing_budget_boundary
test_serial_shard_guard_holds_at_every_lane_size
test_serial_shard_generation_failure_is_not_a_partial_success
test_coverage_guard_passes_with_extra_scripts
test_coverage_guard_still_refuses_a_true_duplicate
test_portable_serial_shard_lane_refusals
)
runner_cases_run "$@"
