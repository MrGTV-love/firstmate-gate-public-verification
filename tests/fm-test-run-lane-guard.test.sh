#!/usr/bin/env bash
# Contract tests for the per-script no-progress guard that bin/fm-test-run.sh
# applies to every --lane run, the selection mode every CI test lane uses.
#
# Each case runs the real runner on a fixture checkout whose stand-in tests
# carry real lane members' basenames, so the real lane composition applies.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"

# Every CI lane runs each script under the --changed no-progress guard, so a
# hung script fails by name instead of holding its job until the job timeout.
# A lane script with no output and no CPU progress for the guard window is
# stopped as exit 124 with a not ok line naming it and its last output line, on
# the concurrent path (a portable parallel lane at the CI job count) and the
# streamed serial path (a portable serial shard). A script that is busy on the
# CPU but prints nothing for three windows (6 CPU seconds against a 2-second
# window) is progressing and must finish green.
test_lane_progress_guard_stops_a_hang_and_spares_busy_silent_work() {
  local tmp repo runner hung busy serial_lane serial_hung pid rc
  tmp=$(fm_test_tmproot fm-test-run-lane-guard)
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner" && cp -R "$ROOT/tests/manifests" "$repo/tests/"
  cp "$ROOT/bin/fm-duration.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  hung=$("$RUNNER" --list --lane portable-parallel-1 | sed -n 1p)
  busy=$("$RUNNER" --list --lane portable-parallel-1 | sed -n 2p)
  serial_lane=$("$RUNNER" --list-lanes | grep -m1 '^portable-serial-1of')
  serial_hung=$("$RUNNER" --list --lane "$serial_lane" | sed -n 1p)
  [ -n "$hung" ] && [ -n "$busy" ] && [ -n "$serial_hung" ] || fail "could not read lane members"
  for script in "$hung" "$serial_hung"; do
    cat >"$repo/$script" <<SH
#!/usr/bin/env bash
echo "ok - setup reached"
echo "waiting on a peer that never answers"
sleep 120 &
echo \$! >"$tmp/$(basename "$script").pid"
wait
SH
  done
  cat >"$repo/$busy" <<'SH'
#!/usr/bin/env bash
python3 -c 'import time
while time.process_time() < 6:
    pass'
echo "ok - busy but silent"
SH
  printf '%s\n%s\n' "$hung" "$busy" >"$tmp/parallel.only"
  printf '%s\n' "$serial_hung" >"$tmp/serial.only"

  rc=0
  (cd "$repo" && FM_TEST_ALLOW_LOCAL_SWEEP=1 FM_TEST_KEY_SLOTS=0 FM_DURATION_NO_PROGRESS_SECS=2 FM_DURATION_FILE="$tmp/durations.jsonl" \
    "$runner" --lane portable-parallel-1 --jobs 3 --only-file "$tmp/parallel.only") \
    >"$tmp/parallel.out" 2>"$tmp/parallel.err" || rc=$?
  [ "$rc" -eq 1 ] || fail "a hung lane script must fail the lane, got $rc: $(cat "$tmp/parallel.out" "$tmp/parallel.err")"
  grep -Eq "^FM_TEST_END .+ $hung exit=124 " "$tmp/parallel.out" \
    || fail "the hung parallel-lane script was not stopped by the progress guard: $(cat "$tmp/parallel.out")"
  assert_contains "$(cat "$tmp/parallel.out")" \
    "not ok - $hung exited 124 under the no-progress guard; last output line: waiting on a peer that never answers" \
    "the stop must name the script and its last output line"
  assert_contains "$(cat "$tmp/parallel.err")" "no_progress" "the guard did not report why it stopped the script"
  grep -Eq "^FM_TEST_END .+ $busy exit=0 " "$tmp/parallel.out" \
    || fail "a busy but silent script was stopped: $(cat "$tmp/parallel.out" "$tmp/parallel.err")"
  if grep -Eq "^no_progress: .*test\.$busy " "$tmp/parallel.err"; then
    fail "the guard judged a CPU-busy script as stalled: $(cat "$tmp/parallel.err")"
  fi

  rc=0
  (cd "$repo" && FM_TEST_ALLOW_LOCAL_SWEEP=1 FM_TEST_KEY_SLOTS=0 FM_DURATION_NO_PROGRESS_SECS=2 FM_DURATION_FILE="$tmp/durations.jsonl" \
    "$runner" --lane "$serial_lane" --only-file "$tmp/serial.only") \
    >"$tmp/serial.out" 2>"$tmp/serial.err" || rc=$?
  [ "$rc" -eq 1 ] || fail "a hung serial-shard script must fail the lane, got $rc: $(cat "$tmp/serial.out" "$tmp/serial.err")"
  grep -Eq "^FM_TEST_END .+ $serial_hung exit=124 " "$tmp/serial.out" \
    || fail "the hung serial-shard script was not stopped by the progress guard: $(cat "$tmp/serial.out")"
  assert_contains "$(cat "$tmp/serial.out")" \
    "not ok - $serial_hung exited 124 under the no-progress guard; last output line: waiting on a peer that never answers" \
    "the streamed stop must name the script and its last output line"

  # The stop is containment, not a status: the hung scripts' waits are gone.
  for script in "$hung" "$serial_hung"; do
    read -r pid <"$tmp/$(basename "$script").pid" || fail "$script never recorded its wait"
    if kill -0 "$pid" 2>/dev/null; then
      fail "the guard reported $script stopped but its wait (pid $pid) is still running"
    fi
  done
  rm -rf "$tmp"
  pass "every lane stops a script with no output and no CPU progress and spares a busy silent one"
}

test_lane_progress_guard_stops_a_hang_and_spares_busy_silent_work
