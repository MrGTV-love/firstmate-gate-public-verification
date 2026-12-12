#!/usr/bin/env bash
# Bounds: the --changed progress guard, the per-script timeout, the reaper
# sweep after a killed script, the per-script process budget, --max-wall-ms,
# and the Herdr CI step timeout.
# Shared setup: tests/fm-test-run-helpers.sh.

# shellcheck source=tests/fm-test-run-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-test-run-helpers.sh"

# The progress guard wraps every automatic --changed script, and a parallel
# worker captures that wrapper's stderr beside the script's. The guard's own
# lines (calibration notes and heartbeats) must never reach the script's captured
# output: gate-skip detection reads that output's first line, so a skip printed
# after any of them, as a script slow to print on a loaded host does, would be a
# silent green. A gate-skipped run also stays out of calibration, as it always
# has. tests/fm-daemon.test.sh runs in the concurrent phase of this fixture.
test_changed_progress_guard_keeps_delayed_gate_skip_and_calibration_hygiene() {
  local tmp repo rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-guard-skip.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  cat >"$repo/tests/fm-daemon.test.sh" <<'SH'
#!/usr/bin/env bash
sleep 3
echo "skip: herdr not found"
SH
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixtures
  printf '\n' >>"$repo/bin/shared-probe-lib.sh"

  rc=0
  (cd "$repo" && FM_TEST_ALLOW_LOCAL_SWEEP=1 FM_DURATION_FILE="$tmp/durations.jsonl" \
    bin/fm-test-run.sh --changed --base HEAD) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "a delayed gate skip must still pass the run, got $rc: $(cat "$tmp/out" "$tmp/err")"
  grep -Eq '^FM_TEST_END .+ tests/fm-daemon\.test\.sh exit=0 .*gate_skip=true' "$tmp/out" \
    || fail "a gate skip printed after the guard's own lines was counted as a plain pass: $(cat "$tmp/out")"
  assert_contains "$(cat "$tmp/out")" "skipped_gate=1" "the delayed gate skip was not counted in the summary"
  assert_contains "$(cat "$tmp/err")" "gate skip: tests/fm-daemon.test.sh: herdr not found" \
    "the delayed gate skip's reason was lost"
  if grep -Eq '^(progress|calibration|fallback):' "$tmp/out"; then
    fail "the progress guard's own lines reached the replayed script output: $(cat "$tmp/out")"
  fi
  python3 - "$tmp/durations.jsonl" <<'PY' || fail "gate-skipped and ordinary guarded runs were not recorded as calibration hygiene requires: $(cat "$tmp/durations.jsonl" 2>&1)"
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
by_key = {}
for row in rows:
    by_key.setdefault(row["key"], []).append(row)
skip = by_key.get("test.tests/fm-daemon.test.sh", [])
assert len(skip) == 1 and skip[0]["exit"] == 0 and skip[0]["calibration"] is False, skip
ordinary = by_key.get("test.tests/fm-pi-watch-extension.test.sh", [])
assert len(ordinary) == 1 and ordinary[0]["calibration"] is True, ordinary
PY
  rm -rf "$tmp"
  pass "the changed progress guard keeps a delayed gate skip a gate skip and out of calibration"
}

# Output is progress as well as CPU time, in the concurrent path too. A script
# that prints steadily while it waits on something slow spends almost no CPU, and
# ps reports CPU time in whole seconds on Linux, so output is the only signal that
# keeps it alive. tests/fm-daemon.test.sh runs in the concurrent phase of this
# fixture beside other admissible scripts.
test_changed_parallel_guard_counts_low_cpu_script_output_as_progress() {
  local tmp repo rc shape
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-guard-talker.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  cat >"$repo/tests/fm-daemon.test.sh" <<'SH'
#!/usr/bin/env bash
python3 -c 'import time
for tick in range(40):  # fixed-wait: pacing - the fixture prints 40 steady ticks to prove output counts as progress
    print("tick", tick, flush=True)
    time.sleep(0.25)'
echo "ok - patient low-CPU script"
SH
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixtures
  printf '\n' >>"$repo/bin/shared-probe-lib.sh"

  rc=0
  (cd "$repo" && FM_TEST_ALLOW_LOCAL_SWEEP=1 FM_DURATION_NO_PROGRESS_SECS=4 FM_DURATION_FILE="$tmp/durations.jsonl" \
    bin/fm-test-run.sh --changed --base HEAD) >"$tmp/out" 2>"$tmp/err" || rc=$?
  shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$shape" = FM_TEST_BEGIN,FM_TEST_BEGIN ] \
    || fail "the fixture did not take the concurrent path: $shape"
  [ "$rc" -eq 0 ] || fail "a script whose output keeps coming must not be stopped, got $rc: $(cat "$tmp/err")"
  grep -Eq '^FM_TEST_END .+ tests/fm-daemon\.test\.sh exit=0 ' "$tmp/out" \
    || fail "the patient low-CPU script did not finish green: $(cat "$tmp/out")"
  assert_contains "$(cat "$tmp/out")" "ok - patient low-CPU script" "the script's output was not replayed"
  if grep -q 'no_progress' "$tmp/err"; then
    fail "the progress guard stopped a script that was printing: $(cat "$tmp/err")"
  fi
  rm -rf "$tmp"
  pass "the concurrent changed progress guard treats a low-CPU script's output as progress"
}

# Native Windows Python cannot start bin/fm-duration.py run (it has no POSIX
# process groups), so plain --changed must run the selected scripts itself on a
# Windows bash host instead of routing each one through that runner. The fixture
# helper refuses `run` the way that Python does and hands every other subcommand
# to the real helper, and a fake uname emulates the host. The same fixture on a
# POSIX host still sends every script through the progress runner, so the guard
# is gone only where the runner cannot exist.
test_changed_runs_unguarded_on_native_windows_bash() {
  local tmp repo fakebin script out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-windows-guard.XXXXXX")
  repo="$tmp/repo"
  fakebin="$tmp/fakebin"
  init_changed_fixture_repo "$repo"
  mkdir -p "$fakebin"
  cat >"$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_UNAME:-MINGW64_NT-10.0}"
SH
  chmod +x "$fakebin/uname"
  cat >"$repo/bin/fm-duration.py" <<'PY'
import os, sys
if sys.argv[1:2] == ['run']:
    with open(os.environ['FM_TEST_RUN_LOG'], 'a') as log:
        log.write(' '.join(sys.argv[1:3]) + '\n')
    sys.exit('error: progress runner requires the Firstmate POSIX shell and POSIX Python process groups')
os.execv(sys.executable, [sys.executable, os.environ['FM_TEST_REAL_DURATION'], *sys.argv[1:]])
PY
  for script in fm-daemon.test.sh fm-pi-watch-extension.test.sh; do
    printf '#!/usr/bin/env bash\n: >"%s/ran.%s"\necho "ok - windows guard fixture"\n' \
      "$tmp" "$script" >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixtures
  printf '\n' >>"$repo/bin/shared-probe-lib.sh"

  : >"$tmp/run.log"
  rc=0
  rc=0
  out=$(cd "$repo" && FM_TEST_ALLOW_LOCAL_SWEEP=1 PATH="$fakebin:$PATH" FM_DURATION_FILE="$tmp/durations.jsonl" \
    FM_TEST_REAL_DURATION="$ROOT/bin/fm-duration.py" FM_TEST_RUN_LOG="$tmp/run.log" \
    bin/fm-test-run.sh --changed --base HEAD 2>&1) || rc=$?
  expect_code 0 "$rc" "plain --changed on an emulated native Windows bash: $out"
  for script in fm-daemon.test.sh fm-pi-watch-extension.test.sh; do
    [ -e "$tmp/ran.$script" ] || fail "$script was not run on the emulated Windows host: $out"
    grep -Fq "tests/$script exit=0 " <<<"$out" \
      || fail "$script did not finish green on the emulated Windows host: $out"
  done
  [ ! -s "$tmp/run.log" ] \
    || fail "the Windows host still routed scripts through the progress runner: $(cat "$tmp/run.log")"
  assert_contains "$out" "failed=0" "the emulated Windows run did not report every script green"

  rm -f "$tmp"/ran.*
  : >"$tmp/run.log"
  rc=0
  rc=0
  out=$(cd "$repo" && FM_TEST_ALLOW_LOCAL_SWEEP=1 FM_DURATION_FILE="$tmp/durations.jsonl" \
    FM_TEST_REAL_DURATION="$ROOT/bin/fm-duration.py" FM_TEST_RUN_LOG="$tmp/run.log" \
    bin/fm-test-run.sh --changed --base HEAD 2>&1) || rc=$?
  expect_code 1 "$rc" "plain --changed on a POSIX host keeps the progress runner: $out"
  assert_contains "$(cat "$tmp/run.log")" "run test.tests/fm-daemon.test.sh" \
    "a POSIX host did not send the changed script through the progress runner"
  [ ! -e "$tmp/ran.fm-daemon.test.sh" ] \
    || fail "the refusing progress runner still let a guarded script run: $out"

  rm -rf "$tmp"
  pass "plain --changed runs unguarded on native Windows bash and stays guarded on POSIX"
}

# --max-wall-ms is checked after the run, so it cannot end a run that never
# finishes. A hung script has to become a bounded failure, because an unbounded
# suite is exactly what silently outruns its caller's invocation budget.
test_per_script_timeout_bounds_a_hang() {
  local tmp repo runner hang rc began ended grandchild_pid grandchild waited
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-hang.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  hang=tests/fm-hang-fixture.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner" && cp -R "$ROOT/tests/manifests" "$repo/tests/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-duration.py" "$repo/bin/fm-duration.py"
  grandchild_pid="$tmp/grandchild.pid"
  cat >"$repo/$hang" <<'SH'
#!/usr/bin/env bash
echo "ok - fixture is about to hang"
sh -c 'trap "" TERM; echo $$ >"$1"; sleep 25' _ "$GRANDCHILD_PID" &
sleep 25
SH
  chmod +x "$runner" "$repo/$hang"

  began=$(date +%s)
  rc=0
  GRANDCHILD_PID="$grandchild_pid" FM_TEST_KEY_SLOTS=1 FM_TEST_SLOT_DIR="$tmp/slots" \
    "$runner" --per-script-timeout-secs 3 --json "$tmp/timing.json" "$hang" >"$tmp/out" 2>"$tmp/err" || rc=$?  # fixed-wait: product-timeout - the runner per-script bound under test must stop the hanging fixture
  ended=$(date +%s)

  [ "$rc" -ne 0 ] || fail "a terminated script must fail the run: $(cat "$tmp/out")"
  [ "$((ended - began))" -lt 120 ] \
    || fail "the per-script bound did not stop a 600s hang (took $((ended - began))s)"
  grep -Fq 'exceeded the per-script bound' "$tmp/out" \
    || fail "the terminated script was not named: $(cat "$tmp/out")"
  grep -Eq 'FM_TEST_END .* exit=124 ' "$tmp/out" \
    || fail "a terminated script must be recorded as exit 124: $(cat "$tmp/out")"
  # The run still completes and accounts for the script, rather than dying.
  grep -Fq 'FM_TEST_SUMMARY total=1 failed=1' "$tmp/out" \
    || fail "the bounded run did not report a complete summary: $(cat "$tmp/out")"
  python3 -c '
import json, sys
script = json.load(open(sys.argv[1]))["scripts"][0]
assert script["exit"] == 124, script
assert "cpu_ms" in script and script["cpu_ms"] is None, script
' "$tmp/timing.json" || fail "a bounded script must carry a null cpu_ms: $(cat "$tmp/timing.json")"
  [ -s "$grandchild_pid" ] || fail "the hanging fixture did not record its grandchild"
  grandchild=$(cat "$grandchild_pid")
  waited=0
  while kill -0 "$grandchild" 2>/dev/null && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  if kill -0 "$grandchild" 2>/dev/null; then
    kill -KILL "$grandchild" 2>/dev/null || true
    fail "the timed-out script left grandchild $grandchild running"
  fi

  # 0 keeps the historical unbounded behavior, so no existing caller changes.
  rc=0
  "$runner" --per-script-timeout-secs nope "$hang" >"$tmp/o2" 2>"$tmp/e2" || rc=$?
  [ "$rc" -eq 2 ] || fail "--per-script-timeout-secs with a non-number must be refused, got $rc"

  rm -rf "$tmp"
  pass "--per-script-timeout-secs turns a hung script into a bounded failure"
}

# A script killed outright (the per-script bound's KILL, an outer timeout) never
# runs its cleanup trap, so a stub it started outlives it. The runner sweeps the
# leftovers its fixture marker proves are the dead run's after each script.
test_runner_reaps_stubs_a_killed_script_left_behind() {
  local tmp repo runner leak stub_pid_file stub rc waited
  tmp=$(mktemp -d)
  repo="$tmp/repo"
  leak=tests/fm-leak-fixture.test.sh
  mkdir -p "$repo/tests"
  cp -R "$ROOT/bin" "$repo/bin"
  cp "$ROOT/tests/lib.sh" "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp "$repo/bin/fm-test-reap-orphans.sh" "$repo/bin/fm-test-reap-fixture.sh"
  cat > "$repo/bin/fm-test-reap-orphans.sh" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 0 ]; then set -- --tmpdir "${TMPDIR:?}"; fi
exec "$(dirname "${BASH_SOURCE[0]}")/fm-test-reap-fixture.sh" "$@"
SH
  chmod +x "$repo/bin/fm-test-reap-orphans.sh"
  runner="$repo/bin/fm-test-run.sh"
  stub_pid_file="$tmp/stub.pid"
  cat >"$repo/$leak" <<'SH'
#!/usr/bin/env bash
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
root=$(fm_test_tmproot fm-leak-fixture)
cat >"$root/stub.sh" <<'STUB'
#!/usr/bin/env bash
n=0
while [ ! -e "$1" ] && [ "$n" -lt $(( ${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120} * 20 )) ]; do
  sleep 0.05
  n=$((n + 1))
done
STUB
(
  bash "$root/stub.sh" "$root/release" >/dev/null 2>&1 &
  fm_test_record_process "$FM_LEAK_PIDFILE" "$!" || exit 1
) || exit 1
kill -KILL "$$"
SH
  chmod +x "$runner" "$repo/$leak"

  rc=0
  (cd "$repo" && FM_TEST_SKIP_ORPHAN_REAP=1 FM_LEAK_PIDFILE="$stub_pid_file" \
    TMPDIR="$tmp" "$runner" "$leak" >"$tmp/out" 2>"$tmp/err") || rc=$?
  [ "$rc" -ne 0 ] || fail "a script killed outright must fail the run: $(cat "$tmp/out")"
  [ -s "$stub_pid_file" ] || fail "the killed script never started its stub: $(cat "$tmp/out" "$tmp/err")"
  IFS=$'\t' read -r stub _ < "$stub_pid_file"
  waited=0
  while fm_test_process_alive "$stub_pid_file" /stub.sh && [ "$waited" -lt 100 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  if fm_test_process_alive "$stub_pid_file" /stub.sh; then
    fm_test_process_alive "$stub_pid_file" /stub.sh && kill -KILL "$FM_TEST_PROCESS_PID" 2>/dev/null || true
    fail "the runner left the killed script's stub $stub running"
  fi
  grep -Fq "reaped after $leak:" "$tmp/err" \
    || fail "the runner did not say what it reaped: $(cat "$tmp/err")"
  rm -rf "$tmp"
  pass "the runner reaps the stub a killed script left behind"
}

# A script that forks without bound must stop at its own limit instead of
# filling the user's process table for every other lane (the 2026-10-08
# fork-EAGAIN incident), so the runner starts each script under the per-tree
# process budget of bin/fm-proc-budget.sh. The fixture reports the limit it
# runs under; the runner's own limit is the comparison.
test_each_script_runs_under_a_process_budget() {
  local tmp repo fixture inherited seen expected count
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-budget.XXXXXX")
  repo="$tmp/repo"
  fixture=tests/fm-budget-fixture.test.sh
  mkdir -p "$repo/bin" "$repo/tests" "$tmp/failing-ps" "$tmp/budget-ps"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh" && cp -R "$ROOT/tests/manifests" "$repo/tests/"
  cp "$ROOT/bin/fm-proc-budget.sh" "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cat >"$repo/$fixture" <<'SH'
#!/usr/bin/env bash
echo "ok - fixture runs under limit $(ulimit -u)"
SH
  printf '#!/bin/sh\nexit 1\n' >"$tmp/failing-ps/ps"
  case "$(uname -s)" in
    Linux) count=$(set -o pipefail; ps -L -U "$(id -u)" -o lwp= | wc -l) || fail "cannot read the baseline task count" ;;
    *) count=$(set -o pipefail; ps -U "$(id -u)" -o pid= | wc -l) || fail "cannot read the baseline process count" ;;
  esac
  cat >"$tmp/budget-ps/ps" <<SH
#!/bin/sh
i=0
while [ "\$i" -lt "$count" ]; do
  echo "\$i"
  i=\$((i + 1))
done
SH
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/$fixture" "$tmp/failing-ps/ps" "$tmp/budget-ps/ps"
  inherited=$(ulimit -S -u)
  expected=$((count + 1500))
  case "$inherited" in
    ''|*[!0-9]*) ;;
    *) [ "$expected" -lt "$inherited" ] || expected=$inherited ;;
  esac

  PATH="$tmp/budget-ps:$PATH" "$repo/bin/fm-test-run.sh" "$fixture" >"$tmp/out" 2>"$tmp/err" \
    || fail "the budgeted run failed: $(cat "$tmp/out" "$tmp/err")"
  seen=$(sed -n 's/.*fixture runs under limit //p' "$tmp/out")
  case "$seen" in
    ''|*[!0-9]*) fail "the fixture did not report a numeric limit (got '$seen'): $(cat "$tmp/out")" ;;
  esac
  assert_equals "$expected" "$seen" "the script budget must be capped by its inherited limit"

  if PATH="$tmp/failing-ps:$PATH" "$repo/bin/fm-test-run.sh" "$fixture" >"$tmp/out4" 2>"$tmp/err4"; then
    fail "a runner with an unreadable process count must fail"
  fi
  assert_not_contains "$(cat "$tmp/out4" "$tmp/err4")" "fixture runs under limit" \
    "a failed budget must prevent fixture execution"
  assert_contains "$(cat "$tmp/out4" "$tmp/err4")" "cannot read the process count" \
    "a failed budget must report the wrapper's refusal"

  rm -rf "$tmp"
  pass "each script runs under a per-tree process budget"
}

# The duration regression this guard exists for: a suite whose scripts are all
# green but whose wall clock outgrew a fixed per-script bound. A healthy slow
# suite keeps working and its output keeps it alive; only silence is stopped.
# tests/fm-watch-triage.test.sh finishes in about 434s alone and about 698s
# under CI load, so the automatic --changed guard must leave progress alone
# while still stopping a genuinely hung script (upstream issue #3869).
test_changed_progress_guard_gives_slow_watcher_suites_headroom() {
  local tmp repo script rc
  tmp=$(mktemp -d)
  repo="$tmp/repo"
  script=tests/fm-watch-triage.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh" && cp -R "$ROOT/tests/manifests" "$repo/tests/"
  cp "$ROOT/bin/fm-duration.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cat >"$repo/$script" <<'SH'
#!/usr/bin/env bash
for tick in 1 2 3 4; do
  echo "tick $tick"
  sleep 1
done
echo "ok - healthy but slow watcher suite"
SH
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/$script"
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  printf '\n' >>"$repo/$script"
  rc=0
  (cd "$repo" && FM_TEST_ALLOW_LOCAL_SWEEP=1 FM_DURATION_NO_PROGRESS_SECS=5 FM_DURATION_FILE="$tmp/durations.jsonl" \
    bin/fm-test-run.sh --changed --base HEAD) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "healthy progressing changed script must pass, got $rc: $(cat "$tmp/out" "$tmp/err")"
  grep -Eq '^FM_TEST_END .+ tests/fm-watch-triage\.test\.sh exit=0 ' "$tmp/out" \
    || fail "the slow changed watcher script did not finish green: $(cat "$tmp/out")"
  rm -rf "$tmp"
  pass "the automatic --changed progress guard lets a slow suite that keeps producing output finish"
}

test_max_wall_ms_is_a_result_not_advice() {
  local tmp repo runner fast rc summary_duration budget_duration
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-budget.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  fast=tests/fm-budget-fixture.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner" && cp -R "$ROOT/tests/manifests" "$repo/tests/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cat >"$repo/$fast" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - budget fixture"
SH
  chmod +x "$runner" "$repo/$fast"

  # Comfortably inside budget: the run passes and states the budget it met.
  rc=0
  "$runner" --max-wall-ms 60000 "$fast" >"$tmp/under" 2>"$tmp/under.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "a run inside its budget must pass, got $rc: $(cat "$tmp/under.err")"
  grep -Eq '^FM_TEST_BUDGET max_wall_ms=60000 duration_ms=[0-9]+$' "$tmp/under" \
    || fail "an inside-budget run did not report the budget: $(cat "$tmp/under")"

  # Same green script, budget it cannot meet: the run must FAIL.
  rc=0
  "$runner" --max-wall-ms 500 "$fast" >"$tmp/over" 2>"$tmp/over.err" || rc=$?
  [ "$rc" -eq 1 ] || fail "an over-budget run must fail through the result path, got $rc"
  grep -Eq '^FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=[0-9]+$' "$tmp/over" \
    || fail "an over-budget run omitted its summary: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_SUMMARY_FAMILY .+$' "$tmp/over" \
    || fail "an over-budget run omitted its family summary: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_SLOWEST rank=1 .+$' "$tmp/over" \
    || fail "an over-budget run omitted its slowest result: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_BUDGET max_wall_ms=500 duration_ms=[0-9]+$' "$tmp/over" \
    || fail "an over-budget run omitted its budget result: $(cat "$tmp/over")"
  summary_duration=$(awk '/^FM_TEST_SUMMARY / { for (i=1;i<=NF;i++) if ($i ~ /^duration_ms=/) { sub(/^duration_ms=/, "", $i); print $i } }' "$tmp/over")
  budget_duration=$(awk '/^FM_TEST_BUDGET / { for (i=1;i<=NF;i++) if ($i ~ /^duration_ms=/) { sub(/^duration_ms=/, "", $i); print $i } }' "$tmp/over")
  [ "$budget_duration" = "$summary_duration" ] \
    || fail "budget verdict used a different duration than the summary: $(cat "$tmp/over")"

  # A malformed budget is refused rather than silently ignored.
  rc=0
  "$runner" --max-wall-ms 0 "$fast" >"$tmp/bad" 2>"$tmp/bad.err" || rc=$?
  [ "$rc" -eq 2 ] || fail "--max-wall-ms 0 must be refused (exit 2), got $rc"
  rc=0
  "$runner" --max-wall-ms nope "$fast" >"$tmp/bad2" 2>"$tmp/bad2.err" || rc=$?
  [ "$rc" -eq 2 ] || fail "--max-wall-ms with a non-number must be refused (exit 2), got $rc"

  rm -rf "$tmp"
  pass "--max-wall-ms fails an over-budget run and refuses a malformed budget"
}

test_herdr_ci_family_run_has_a_step_timeout() {
  # The required Herdr lane's hang tripwire is the family-run *step* bound, not
  # the 120-minute job cap. Parse the workflow as YAML so nested `with.name`
  # artifact keys cannot masquerade as the step contract.
  command -v ruby >/dev/null 2>&1 \
    || fail "ruby is required to parse .github/workflows/ci.yml as YAML"
  local json job_timeout step_timeout
  json=$(ruby -ryaml -rjson -e '
doc = YAML.load_file(ARGV[0])
job = doc.fetch("jobs").fetch("tests-herdr")
step = job.fetch("steps").find { |s|
  s.is_a?(Hash) && s["id"] == "run-real-herdr-family"
}
raise "missing family-run step" if step.nil?
raise "family-run step has no timeout-minutes" unless step.key?("timeout-minutes")
puts JSON.generate(
  "job_timeout" => job.fetch("timeout-minutes"),
  "step_timeout" => step.fetch("timeout-minutes")
)
' "$ROOT/.github/workflows/ci.yml") \
    || fail "could not parse tests-herdr timeouts from ci.yml"
  job_timeout=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["job_timeout"])' <<<"$json") \
    || fail "could not read job timeout from parsed workflow"
  step_timeout=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["step_timeout"])' <<<"$json") \
    || fail "could not read step timeout from parsed workflow"
  [ "$job_timeout" = 120 ] \
    || fail "tests-herdr job backstop must stay 120 minutes, got $job_timeout"
  [ "$step_timeout" = 60 ] \
    || fail "family-run step timeout must be 60 minutes, got $step_timeout"
  [ "$step_timeout" -lt "$job_timeout" ] \
    || fail "family-run step timeout must be below the job backstop"
  pass "Herdr CI family-run step times out at 60 min under a 120 min job backstop"
}

runner_test_cases=(
test_changed_progress_guard_keeps_delayed_gate_skip_and_calibration_hygiene
test_changed_parallel_guard_counts_low_cpu_script_output_as_progress
test_changed_runs_unguarded_on_native_windows_bash
test_per_script_timeout_bounds_a_hang
test_runner_reaps_stubs_a_killed_script_left_behind
test_each_script_runs_under_a_process_budget
test_changed_progress_guard_gives_slow_watcher_suites_headroom
test_max_wall_ms_is_a_result_not_advice
test_herdr_ci_family_run_has_a_step_timeout
)
runner_cases_run "$@"
