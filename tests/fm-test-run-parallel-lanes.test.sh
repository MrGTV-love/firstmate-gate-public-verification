#!/usr/bin/env bash
# Portable parallel lanes: shard union and coverage, hint balance, bounded
# concurrent execution, and longest-first run order, plus the serial weights
# every non-lane --list-scheduled selection uses.
# Shared setup: tests/fm-test-run-helpers.sh.

# shellcheck source=tests/fm-test-run-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-test-run-helpers.sh"

test_list_scheduled_non_lane_selections_use_serial_weights() {
  local tmp repo script selection
  local -a scripts=(
    tests/fm-operational-input.test.sh
    tests/fm-lint.test.sh
    tests/fm-muse-harness.test.sh
    tests/fm-captain-hold-lifecycle.test.sh
    tests/fm-kimi-harness.test.sh
    tests/fm-brief.test.sh
  )
  tmp=$(fm_test_tmproot fm-test-run-non-lane-schedule)
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh" && cp -R "$ROOT/tests/manifests" "$repo/tests/"
  for script in "${scripts[@]}"; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/$script"
    chmod +x "$repo/$script"
  done
  printf '%s\t%s\t%s\n' \
    portable-serial tests/fm-kimi-harness.test.sh 90000 \
    portable-serial tests/fm-muse-harness.test.sh 80000 \
    portable-serial tests/fm-operational-input.test.sh 1000 \
    portable-parallel tests/fm-lint.test.sh 900000 \
    portable-parallel tests/fm-captain-hold-lifecycle.test.sh 800000 >"$repo/tests/manifests/weight-hints.tsv"
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  for script in "${scripts[@]}"; do
    printf '\n' >>"$repo/$script"
  done
  printf '%s\n' \
    tests/fm-kimi-harness.test.sh \
    tests/fm-muse-harness.test.sh \
    tests/fm-brief.test.sh \
    tests/fm-captain-hold-lifecycle.test.sh \
    tests/fm-lint.test.sh \
    tests/fm-operational-input.test.sh >"$tmp/expected"
  for selection in family all changed scripts; do
    case "$selection" in
      family) set -- --family pure-contract-unit ;;
      all) set -- --all ;;
      changed) set -- --changed --base HEAD ;;
      scripts) set -- "${scripts[@]}" ;;
    esac
    "$repo/bin/fm-test-run.sh" --list-scheduled "$@" >"$tmp/actual" \
      || fail "--list-scheduled $selection failed"
    cmp -s "$tmp/expected" "$tmp/actual" \
      || fail "$selection scheduling must use serial hints and path-ordered default ties"
  done
  pass "family, all, changed, and script selections ignore parallel hints"
}

test_portable_shard_union_and_coverage_guard() {
  local parallel='' selected proven family_parallel serial herdr all_count union_count out lane lanes
  lanes=$("$RUNNER" --list-lanes | grep '^portable-parallel-[0-9][0-9]*$')
  for lane in $lanes; do
    selected=$("$RUNNER" --list --lane "$lane")
    [ -n "$selected" ] || fail "$lane must be non-empty"
    parallel="${parallel:+$parallel$'\n'}$selected"
  done
  proven=$("$RUNNER" --list --proven-isolated)
  family_parallel=$("$RUNNER" --list --lane portable-family-parallel)
  serial=$("$RUNNER" --list --lane portable-serial)
  herdr=$("$RUNNER" --list --family real-herdr-gated)
  [ -n "$parallel" ] && [ -n "$family_parallel" ] || fail "portable parallel and family-parallel lanes must be non-empty"
  [ "$(printf '%s\n' "$parallel" | LC_ALL=C sort -u)" = \
    "$(printf '%s\n' "$proven" | grep -Fxv 'tests/fm-test-run.test.sh' | LC_ALL=C sort -u)" ] \
    || fail "parallel shards must cover the proven set except the oversized runner suite"
  grep -Fxq 'tests/fm-test-run.test.sh' <<<"$serial" \
    || fail "the oversized runner suite must execute in the serial lane"
  # No herdr in portable lanes.
  grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' < <(printf '%s\n' "$parallel" "$family_parallel" "$serial") \
    && fail "portable lanes must not include real-herdr-gated smoke"
  grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' <<<"$herdr" \
    || fail "herdr family must include smoke"
  out=$("$RUNNER" --check-coverage)
  assert_contains "$out" "FM_TEST_COVERAGE ok" "coverage guard success marker"
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  union_count=$(printf '%s\n' "$parallel" "$family_parallel" "$serial" "$herdr" | LC_ALL=C sort -u | wc -l | tr -d ' ')
  [ "$union_count" = "$all_count" ] \
    || fail "union of lanes ($union_count) must equal --all ($all_count)"
  # No duplicates across the partitions.
  [ "$(printf '%s\n' "$parallel" "$family_parallel" "$serial" "$herdr" | LC_ALL=C sort | uniq -d | wc -l | tr -d ' ')" = "0" ] \
    || fail "lanes must not duplicate scripts"
  # Scheduled order and ordinary selection must cover the same assignment.
  for lane in $lanes; do
    [ "$("$RUNNER" --list --lane "$lane" | LC_ALL=C sort)" = "$("$RUNNER" --list-scheduled --lane "$lane" | LC_ALL=C sort)" ] \
      || fail "$lane --list-scheduled must preserve its assignment"
  done
  pass "portable shard union, disjointness, and coverage guard hold"
}

# The parallel lanes are only "duration-balanced" while every member has a
# measured hint and the packing over those hints stays even. Both halves went
# unchecked until one lane grew past its CI job cap and was cancelled on every
# run, so assert them through the guard's own reported numbers.
test_portable_parallel_lanes_stay_duration_balanced() {
  local out max imbalance unhinted
  out=$("$RUNNER" --check-coverage)
  unhinted=$(printf '%s\n' "$out" | sed -n 's/.*parallel_unhinted=\([0-9]*\).*/\1/p')
  max=$(printf '%s\n' "$out" | sed -n 's/.*parallel_max_ms=\([0-9]*\).*/\1/p')
  imbalance=$(printf '%s\n' "$out" | sed -n 's/.*parallel_imbalance_ms=\([0-9]*\).*/\1/p')
  [ -n "$unhinted" ] && [ -n "$max" ] && [ -n "$imbalance" ] \
    || fail "coverage guard must report parallel_unhinted, parallel_max_ms, parallel_imbalance_ms: $out"
  [ "$unhinted" = "0" ] \
    || fail "$unhinted proven-isolated scripts have no measured parallel hint, so the lanes are packed on a guess"
  [ "$max" -gt 0 ] || fail "parallel_max_ms must be a positive packed duration, got $max"
  # 5% of the worst lane: wide enough that one script's growth does not trip it,
  # narrow enough that a lopsided partition cannot call itself balanced.
  [ "$((imbalance * 20))" -le "$max" ] \
    || fail "parallel lanes differ by ${imbalance}ms against a ${max}ms worst lane, more than 5%"
  pass "portable parallel lanes are fully hinted and packed within 5% of each other"
}

test_portable_parallel_lanes_run_bounded_and_concurrently() {
  local out jobs effective makespan budget
  out=$("$RUNNER" --check-coverage)
  jobs=$(printf '%s\n' "$out" | sed -n 's/.*parallel_jobs=\([0-9]*\).*/\1/p')
  effective=$(printf '%s\n' "$out" | sed -n 's/.*parallel_effective_jobs=\([0-9]*\).*/\1/p')
  makespan=$(printf '%s\n' "$out" | sed -n 's/.*parallel_makespan_ms=\([0-9]*\).*/\1/p')
  budget=$(printf '%s\n' "$out" | sed -n 's/.*parallel_budget_ms=\([0-9]*\).*/\1/p')
  [ -n "$jobs" ] && [ -n "$makespan" ] && [ -n "$budget" ] \
    || fail "coverage guard must report parallel_jobs, parallel_makespan_ms, parallel_budget_ms: $out"
  # These are the only CI jobs whose members run beside each other, so the model
  # has to bound the makespan the concurrency produces, not the summed hints.
  [ "$jobs" -gt 1 ] \
    || fail "portable parallel lanes must run more than one script at a time, got $jobs"
  [ "$jobs" -le 4 ] \
    || fail "$jobs exceeds the recorded four-way isolation proof; re-prove the set before running wider"
  [ -n "$effective" ] && [ "$effective" -ge 1 ] && [ "$effective" -le "$jobs" ] \
    || fail "parallel_effective_jobs must be the bin count the model packed, between 1 and parallel_jobs=$jobs, got ${effective:-none}"
  [ "$makespan" -gt 0 ] || fail "parallel_makespan_ms must be a positive modeled duration, got $makespan"
  [ "$makespan" -le "$budget" ] \
    || fail "modeled parallel makespan ${makespan}ms exceeds the ${budget}ms budget"

  # The reported bin count must be the one the model actually packed: no
  # partition can beat total/bins, so a makespan below that bound means the
  # reported count and the packing disagree.
  local work
  work=$(printf '%s\n' "$out" | sed -n 's/.*parallel_max_ms=\([0-9]*\).*/\1/p')
  [ -n "$work" ] || fail "coverage summary must carry parallel_max_ms: $out"
  [ "$((makespan * effective))" -ge "$work" ] \
    || fail "modeled makespan ${makespan}ms over ${work}ms of hinted work is below the ${effective}-bin lower bound, so the reported bin count is not the one packed"

  # A wider job count must not widen the model, and a budget below it must refuse
  # with the packed bin count in the message.
  local tmp repo rc wide narrow out2
  tmp=$(fm_test_tmproot fm-test-run-parallel-bound)
  repo="$tmp/repo"
  shard_fixture_init "$repo" 1
  sed -i.bak 's/^PORTABLE_PARALLEL_JOBS=.*/PORTABLE_PARALLEL_JOBS=4/' "$repo/bin/fm-test-run.sh"
  rc=0
  out2=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "the fixture coverage check failed: $out2"
  wide=$(printf '%s\n' "$out2" | sed -n 's/.*parallel_effective_jobs=\([0-9]*\).*/\1/p')
  [ "${wide:-none}" = "$effective" ] \
    || fail "raising PORTABLE_PARALLEL_JOBS to 4 changed the modeled bins from $effective to ${wide:-none}; the clamp must hold the effective count"
  narrow=$(printf '%s\n' "$out2" | sed -n 's/.*parallel_makespan_ms=\([0-9]*\).*/\1/p')
  [ "${narrow:-none}" = "$makespan" ] \
    || fail "raising PORTABLE_PARALLEL_JOBS to 4 changed the makespan from $makespan to ${narrow:-none}; the model must not assume perfect scaling"

  sed -i.bak 's/^PORTABLE_PARALLEL_MAX_MSPAN_MS=.*/PORTABLE_PARALLEL_MAX_MSPAN_MS=1/' "$repo/bin/fm-test-run.sh"
  rc=0
  out2=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a budget below the modeled makespan must be refused"
  grep -Fq "packed into ${effective} bins" <<<"$out2" \
    || fail "the refusal must name the packed bin count: $out2"
  pass "portable parallel lanes are bounded by a modeled makespan packed into the effective bin count"
}

# The makespan model packs a lane longest-first over its parallel hints, so the
# concurrent run must start the lane's scripts in that same order. Run the real
# lane at the modeled job count in a fixture checkout and compare the order the
# runner dispatched them in against its own --list-scheduled output.
test_portable_parallel_run_order_matches_list_scheduled() {
  local tmp repo runner jobs lane script lanes
  tmp=$(fm_test_tmproot fm-test-run-parallel-order)
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  jobs=$("$RUNNER" --check-coverage | sed -n 's/.*parallel_jobs=\([0-9]*\).*/\1/p')
  [ -n "$jobs" ] || fail "coverage guard must report parallel_jobs"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner" && cp -R "$ROOT/tests/manifests" "$repo/tests/"
  cp "$ROOT/bin/fm-duration.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  lanes=$("$RUNNER" --list-lanes | grep '^portable-parallel-[0-9][0-9]*$')
  for lane in $lanes; do
    while IFS= read -r script; do
      printf '#!/usr/bin/env bash\necho "ok - %s"\n' "$script" >"$repo/$script"
      chmod +x "$repo/$script"
    done < <("$RUNNER" --list --lane "$lane")
  done
  for lane in $lanes; do
    "$runner" --list-scheduled --lane "$lane" >"$tmp/$lane.scheduled" \
      || fail "--list-scheduled --lane $lane failed"
    FM_TEST_ALLOW_LOCAL_SWEEP=1 FM_TEST_KEY_SLOTS=0 "$runner" --lane "$lane" --jobs "$jobs" >"$tmp/$lane.out" 2>"$tmp/$lane.err" \
      || { cat "$tmp/$lane.out" "$tmp/$lane.err"; fail "$lane must run at --jobs $jobs"; }
    awk '$1 == "FM_TEST_BEGIN" { print $3 }' "$tmp/$lane.out" >"$tmp/$lane.started"
    cmp -s "$tmp/$lane.scheduled" "$tmp/$lane.started" \
      || fail "$lane at --jobs $jobs must start scripts in its --list-scheduled order"$'\n'"$(diff "$tmp/$lane.scheduled" "$tmp/$lane.started" || true)"
  done
  rm -rf "$tmp"
  pass "portable parallel lanes start their scripts in the order the makespan model packs"
}

runner_test_cases=(
test_list_scheduled_non_lane_selections_use_serial_weights
test_portable_shard_union_and_coverage_guard
test_portable_parallel_lanes_stay_duration_balanced
test_portable_parallel_lanes_run_bounded_and_concurrently
test_portable_parallel_run_order_matches_list_scheduled
)
runner_cases_run "$@"
