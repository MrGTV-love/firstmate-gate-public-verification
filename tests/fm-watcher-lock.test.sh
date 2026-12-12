#!/usr/bin/env bash
# tests/fm-watcher-lock.test.sh - watcher singleton + lock-primitive races +
# PID identity stability + watch-arm liveness + guard warnings. These are
# safety-critical process invariants (a race bug may not reproduce through an
# e2e), so they stay as focused real-process units.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
WATCH_ARM="$ROOT/bin/fm-watch-arm.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
LIB="$ROOT/bin/fm-wake-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watcher-lock-tests)

drain_and_ack() {  # <state>
  local state=$1 err sequence generation
  err="$state/.test-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

pid_gone() { ! is_live_non_zombie "$1"; }
# Wait for an owned child to exit and return its status. The outcome-progress
# guard on its output, not a deadline, bounds a child that never exits.
wait_owned_exit() {  # <owned-pid> <output-path>
  fm_test_wait_until --while-alive "$1" --progress-file "$2" -- pid_gone "$1" \
    || fail "owned pid $1 never exited: $(cat "$2" 2>/dev/null)"
  wait "$1"
}
watch_lock_published() {  # <state> <watcher-pid>
  [ "$(cat "$1/.watch.lock/pid" 2>/dev/null)" = "$2" ] && [ -s "$1/.watch.lock/pid-identity" ] && [ -e "$1/.last-watcher-beat" ]
}

test_wait_deadline_reaps_a_stopped_child() {
  # A stopped TERM-resistant child cannot finish graceful cleanup. The helper waited
  # forever after its nominal deadline. The runner's no-progress guard owns a
  # return of that hang; an interrupt still kills the stopped child's group.
  python3 - "$ROOT/tests/wake-helpers.sh" <<'PY' || fail "bounded child cleanup regression"
import os
import signal
import subprocess
import sys

script = r'''
. "$1"
bash -c 'trap "" TERM; kill -STOP "$$"; exec sleep 300' &
pid=$!
until case "$(ps -p "$pid" -o stat=)" in *T*) true ;; *) false ;; esac; do sleep 0.01; done
wait_for_exit "$pid" 2
rc=$?
[ "$rc" = 124 ] || exit 21
! kill -0 "$pid" 2>/dev/null || exit 22
'''
signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
# The parent already swept stale fixtures when it sourced the library, so the
# child must not repeat that scan.
child_env = dict(os.environ, FM_TEST_SKIP_ORPHAN_REAP="1")
p = subprocess.Popen([os.environ.get("BASH", "bash"), "-c", script, "_", sys.argv[1]],
                     start_new_session=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                     env=child_env)
try:
    out, err = p.communicate()
except BaseException:
    # The child stops itself and ignores TERM, so an interrupt here would strand
    # it for good. Its session is separate, so no terminal signal reaches it.
    os.killpg(p.pid, signal.SIGKILL)
    raise
if p.returncode or "survived TERM; sending KILL" not in err:
    raise SystemExit(f"cleanup rc={p.returncode}, stdout={out}, stderr={err}")
PY
  pass "wait deadline diagnoses and reaps a stopped test child without hanging"
}

# Preserve the real watcher's trap diagnostics when testing its termination.
# A watcher that never exits after TERM fails through wait_owned_exit's
# outcome-progress guard with its output, not through a fixed deadline.
stop_seed_watcher() {  # <owned-pid> <output-path>
  local pid=$1 out=$2
  kill -TERM "$pid" 2>/dev/null || true
  wait_owned_exit "$pid" "$out" || true
  if grep -E 'unexpected EOF|syntax error' "$out" >/dev/null; then
    cat "$out" >&2
    fail "seed watcher emitted a shell parser error during termination"
  fi
}

one_live() { [ "$( (is_live_non_zombie "$1" && echo x; is_live_non_zombie "$2" && echo x) | wc -l)" -eq 1 ]; }
test_singleton_start() {
  local dir state fakebin out1 out2 pid1 pid2
  dir=$(make_case singleton)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out1="$dir/watch-one.out"
  out2="$dir/watch-two.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out1" &
  pid1=$!
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out2" &
  pid2=$!
  fm_test_wait_until --while-alive "$pid1" --progress-file "$out1" --progress-file "$out2" -- one_live "$pid1" "$pid2" \
    || fail "expected exactly one live watcher"
  fm_test_wait_until --progress-file "$out1" --progress-file "$out2" -- grep -qh 'watcher: already running pid ' "$out1" "$out2" \
    || fail "second watcher did not report existing singleton"
  kill "$pid1" "$pid2" 2>/dev/null || true
  wait "$pid1" 2>/dev/null || true
  wait "$pid2" 2>/dev/null || true
  pass "simultaneous watcher starts leave exactly one live process"
}

lock_replaced_live() { is_live_non_zombie "$1" && [ "$(cat "$2/.watch.lock/pid" 2>/dev/null)" != "$3" ]; }
test_stale_watch_lock_reclaimed() {
  local dir state fakebin out dead_pid pid live lock_pid
  dir=$(make_case stale-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  dead_pid=999999
  while kill -0 "$dead_pid" 2>/dev/null; do
    dead_pid=$((dead_pid + 1))
  done
  mkdir "$state/.watch.lock"
  printf '%s\n' "$dead_pid" > "$state/.watch.lock/pid"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  fm_test_wait_until --while-alive "$pid" --progress-file "$state/.watch.lock/pid" -- lock_replaced_live "$pid" "$state" "$dead_pid"
  live=0
  is_live_non_zombie "$pid" && live=1
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  [ "$live" -eq 1 ] || fail "watcher did not reclaim stale lock and stay alive"
  [ "$lock_pid" != "$dead_pid" ] || fail "stale watch lock pid was not replaced"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "killed watcher stale lock is reclaimed"
}

test_live_stale_watch_lock_is_actionable() {
  local dir state fakebin out err status
  dir=$(make_case live-stale-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  err="$dir/watch.err"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  touch -t 200001010000 "$state/.last-watcher-beat"
  status=0
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2> "$err" || status=$?
  [ "$status" -ne 0 ] || fail "watcher silently no-opped behind a live stale holder"
  grep -F 'heartbeat is stale' "$err" >/dev/null || fail "watcher did not explain the stale live lock"
  pass "live watcher lock with stale heartbeat is actionable"
}

inactivity_settled() {  # <expected> <state> <watch-out>
  if [ "$1" = complete ]; then
    grep -qF "check: $2/timeout.check.sh: check-completed" "$3" || { [ -e "$2/.last-check" ] && [ ! -e "$2/check-finished" ]; }
  else [ -e "$2/.last-check" ]; fi
}
watcher_check_inactivity_case() {
  local timeout=$1 runtime=$2 setup=$3 expected=$4
  local dir state fakebin pid real_mktemp
  real_mktemp=$(command -v mktemp)
  dir=$(make_case "check-inactivity-$timeout-$setup-$expected")
  state="$dir/state"
  fakebin="$dir/fakebin"
  cat > "$state/timeout.check.sh" <<'SH'
#!/usr/bin/env bash
touch "$FM_STATE_OVERRIDE/check-started"
sleep "$FM_TEST_CHECK_RUNTIME"
touch "$FM_STATE_OVERRIDE/check-finished"
printf 'check-completed\n'
SH
  chmod 0700 "$state/timeout.check.sh"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-check-register.sh" timeout >/dev/null \
    || fail "could not register timeout check"
  if [ "$setup" -gt 0 ]; then
    cat > "$fakebin/mktemp" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  "$FM_STATE_OVERRIDE"/.fm-check-output.*)
    touch "$FM_STATE_OVERRIDE/output-setup-started"
    sleep "$FM_TEST_CHECK_SETUP"
    touch "$FM_STATE_OVERRIDE/output-setup-finished"
    ;;
esac
exec "$FM_TEST_REAL_MKTEMP" "$@"
SH
    chmod 0700 "$fakebin/mktemp"
  fi
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_CHECK_TIMEOUT="$timeout" \
    FM_TEST_CHECK_RUNTIME="$runtime" FM_TEST_CHECK_SETUP="$setup" \
    FM_TEST_REAL_MKTEMP="$real_mktemp" \
    "$WATCH" > "$dir/watch.out" 2> "$dir/watch.err" &
  pid=$!
  fm_test_wait_until --while-alive "$pid" --progress-file "$dir/watch.out" --progress-file "$state/.last-check" \
    -- inactivity_settled "$expected" "$state" "$dir/watch.out"
  stop_seed_watcher "$pid" "$dir/watch.err"
  [ -e "$state/check-started" ] || fail "timeout $timeout never launched: $(cat "$dir/watch.err")"
  [ -e "$state/.last-check" ] || fail "timeout $timeout did not finish its sweep: $(cat "$dir/watch.err")"
  if [ "$setup" -gt 0 ]; then
    [ -e "$state/output-setup-started" ] && [ -e "$state/output-setup-finished" ] \
      || fail "slow check-output setup was not exercised"
  fi
  if [ "$expected" = complete ]; then
    [ -e "$state/check-finished" ] || fail "timeout $timeout deducted launch allowance (setup $setup)"
    grep -F "check: $state/timeout.check.sh: check-completed" "$dir/watch.out" >/dev/null \
      || fail "timeout $timeout lost actual watcher output (setup $setup)"
    grep -F "check: $state/timeout.check.sh: check-completed" "$state/.wake-queue" >/dev/null \
      || fail "timeout $timeout did not queue check output"
  else
    [ ! -e "$state/check-finished" ] || fail "expired check ran beyond timeout $timeout"
    ! grep -F 'check-completed' "$dir/watch.out" >/dev/null \
      || fail "expired check produced completion output"
  fi
}

test_check_inactivity_configuration_and_launch_allowance() {
  watcher_check_inactivity_case 08 0.5 0 complete
  watcher_check_inactivity_case 010 9.2 0 complete
  watcher_check_inactivity_case 2 1 4 complete
  watcher_check_inactivity_case 2 30 0 expired
  pass 'decimal inactivity intervals preserve launch allowance and stop a silent check'
}

test_check_progress_survives_fivefold_slowdown() {
  local dir state factor pid
  for factor in 1 5; do
    dir=$(make_case "progress-$factor")
    state="$dir/state"
    cat > "$state/progress.check.sh" <<'SH'
#!/usr/bin/env bash
for ((step=0; step<10; step++)); do  # fixed-wait: pacing - a fake check that works in ten timed steps
  printf 'working %s\n' "$step" >&2
  sleep "$FM_TEST_DELAY"
done
touch "$FM_STATE_OVERRIDE/check-finished"
printf 'check-completed\n'
SH
    chmod 0700 "$state/progress.check.sh"
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-check-register.sh" progress >/dev/null || fail 'registration failed'
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
      FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_CHECK_TIMEOUT=2 \
      FM_TEST_DELAY="0.$factor" "$WATCH" > "$dir/watch.out" 2> "$dir/watch.err" &
    pid=$!
    while is_live_non_zombie "$pid"; do
      grep -F 'check-completed' "$dir/watch.out" >/dev/null && break
      [ ! -e "$state/.last-check" ] || [ -e "$state/check-finished" ] || break
      sleep 0.1
    done
    stop_seed_watcher "$pid" "$dir/watch.err"
    [ -e "$state/check-finished" ] || fail "${factor}x progressing check was killed"
    grep -F 'check-completed' "$dir/watch.out" >/dev/null || fail 'check output was lost'
    grep -F 'check-completed' "$state/.wake-queue" >/dev/null || fail 'check wake was lost'
    ! grep -F 'working ' "$dir/watch.out" >/dev/null || fail 'stderr telemetry became check news'
  done
  pass 'authenticated checks complete at 1x and 5x with stderr progress beyond the old wall bound'
}

test_check_sigkill_owner_cleans_progressing_tree() {
  local dir state pid child launcher descendant leaked=0
  dir=$(make_case check-sigkill-owner)
  state="$dir/state"
  cat > "$state/owner.check.sh" <<'SH'
#!/usr/bin/env bash
trap '' TERM
sleep 300 &
printf '%s\n' "$!" > "$FM_STATE_OVERRIDE/descendant-pid"
printf '%s\n' "$PPID" > "$FM_STATE_OVERRIDE/launcher-pid"
printf '%s\n' "$$" > "$FM_STATE_OVERRIDE/check-pid"
while :; do printf 'working\n' >&2; sleep 0.1; done
SH
  chmod 0700 "$state/owner.check.sh"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-check-register.sh" owner >/dev/null || fail 'registration failed'
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_CHECK_TIMEOUT=2 \
    "$WATCH" > "$dir/watch.out" 2> "$dir/watch.err" &
  pid=$!
  while is_live_non_zombie "$pid" && [ ! -s "$state/check-pid" ]; do sleep 0.1; done
  [ -s "$state/check-pid" ] || fail "check never started: $(cat "$dir/watch.err")"
  IFS= read -r child < "$state/check-pid"
  IFS= read -r launcher < "$state/launcher-pid"
  IFS= read -r descendant < "$state/descendant-pid"
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null || true
  # Wait for the cleanup owner, not a guessed deadline. On the old direct-exec
  # path the launcher is the now-dead watcher, exposing the leak immediately.
  while is_live_non_zombie "$launcher"; do sleep 0.1; done
  is_live_non_zombie "$child" && leaked=1
  is_live_non_zombie "$descendant" && leaked=1
  if [ "$leaked" = 1 ]; then
    kill -KILL "$child" "$descendant" 2>/dev/null || true
    fail 'SIGKILL watcher left a progressing TERM-resistant check or descendant alive'
  fi
  pass 'SIGKILL owner loss independently cleans a progressing TERM-resistant check tree'
}

test_check_absolute_limit_stops_endless_progress_as_unknown() {
  local dir state pid endless mode i
  for mode in spin spam; do
    dir=$(make_case "check-absolute-$mode")
    state="$dir/state"
    {
      printf '#!/usr/bin/env bash\n'
      # shellcheck disable=SC2016 # The generated check expands its own PID and state.
      printf 'printf "%%s\\n" "$$" > "$FM_STATE_OVERRIDE/endless-pid"\n'
      if [ "$mode" = spin ]; then
        printf 'while :; do :; done\n'
      else
        printf 'while :; do printf "retrying\\n" >&2; sleep 0.1; done\n'
      fi
    } > "$state/a-$mode.check.sh"
    printf '#!/usr/bin/env bash\nprintf "after-ran\\n"\n' > "$state/b-after.check.sh"
    chmod 0700 "$state/a-$mode.check.sh" "$state/b-after.check.sh"
    for i in "a-$mode" b-after; do
      FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-check-register.sh" "$i" >/dev/null \
        || fail "registration of $i failed"
    done
    # FM_CHECK_ABSOLUTE_SECS is fm-watch.sh's own test seam for its 6 hour check extreme.
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CHECK_ABSOLUTE_SECS=8 \
      FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_CHECK_TIMEOUT=30 \
      "$WATCH" > "$dir/watch.out" 2> "$dir/watch.err" &
    pid=$!
    fm_test_wait_until --while-alive "$pid" --progress-file "$state/.last-check" -- test -e "$state/.last-check"
    stop_seed_watcher "$pid" "$dir/watch.err"
    [ -s "$state/endless-pid" ] || fail "$mode check never started: $(cat "$dir/watch.err")"
    IFS= read -r endless < "$state/endless-pid"
    if is_live_non_zombie "$endless"; then
      kill -KILL "$endless" 2>/dev/null || true
      fail "$mode check outlived the absolute limit"
    fi
    [ -e "$state/.last-check" ] || fail "$mode check blocked the rest of the sweep: $(cat "$dir/watch.err")"
    grep -F "check a-$mode stopped after" "$state/.watch-triage.log" 2>/dev/null \
      | grep -F '(absolute limit); result unknown, retry next pass' >/dev/null \
      || fail "$mode stop did not name the check and its runtime: $(cat "$state/.watch-triage.log" 2>/dev/null)"
    grep -F "check: $state/b-after.check.sh: after-ran" "$state/.wake-queue" >/dev/null \
      || fail "the check after a stopped $mode check did not run"
    awk -F '\t' -v c="$state/a-$mode.check.sh" '$4 == c && index($5, "result unknown, retry next pass") { found = 1 }
      $4 == c && !index($5, "result unknown, retry next pass") { bad = 1 } END { exit !(found && !bad) }' \
      "$state/.wake-queue" || fail "a stopped $mode check did not wake as unknown, or produced a verdict"
  done
  pass 'a spinning or stderr-spamming check ends at the absolute limit as unknown and the sweep continues'
}

test_stopped_check_wakes_once_per_episode() {
  local dir state pid run notices
  dir=$(make_case check-stop-episode)
  state="$dir/state"
  arm_flaky() {
    # shellcheck disable=SC2016 # The generated check expands its own state.
    printf '#!/usr/bin/env bash\n[ ! -e "$FM_STATE_OVERRIDE/hang" ] || sleep 30\nexit 0\n' > "$state/a-flaky.check.sh"
    chmod 0700 "$state/a-flaky.check.sh"
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-check-register.sh" a-flaky >/dev/null \
      || fail 'registration of a-flaky failed'
  }
  arm_flaky
  for run in stop repeat complete again reregistered rearmed; do
    case "$run" in complete) rm -f "$state/hang" ;; *) : > "$state/hang" ;; esac
    case "$run" in
      reregistered) arm_flaky ;;
      rearmed)
        FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-check-unregister.sh" a-flaky >/dev/null \
          || fail 'disarming a-flaky failed'
        arm_flaky
        ;;
    esac
    rm -f "$state/.last-check"
    : > "$state/.wake-queue"
    # Each later run is the successor started after the previous run's wake.
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
      FM_WATCH_HANDLING_SUCCESSOR="$([ "$run" = stop ] && echo 0 || echo 1)" \
      FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_CHECK_TIMEOUT=1 \
      "$WATCH" > "$dir/watch-$run.out" 2> "$dir/watch-$run.err" &
    pid=$!
    fm_test_wait_until --while-alive "$pid" --progress-file "$state/.last-check" -- test -e "$state/.last-check"
    stop_seed_watcher "$pid" "$dir/watch-$run.err"
    [ -e "$state/.last-check" ] || fail "$run sweep never finished: $(cat "$dir/watch-$run.err")"
    notices=$(awk -F '\t' -v c="$state/a-flaky.check.sh" \
      '$4 == c && index($5, "check a-flaky stopped after") && index($5, "result unknown, retry next pass") { n++ } END { print n + 0 }' \
      "$state/.wake-queue")
    case "$run" in
      stop|again|rearmed) [ "$notices" = 1 ] || fail "the $run stop gave $notices unknown wakes, not one" ;;
      *) [ "$notices" = 0 ] || fail "the $run sweep gave $notices unknown wakes, not none" ;;
    esac
  done
  pass 'a stopped check wakes once per episode; a re-arm keeps it, and a completed run or a disarm starts a new one'
}

test_check_runs_without_posix_python() {
  local dir state fakebin
  dir=$(make_case check-no-posix-python)
  state="$dir/state"
  fakebin="$dir/fakebin"
  # A python3 that is no POSIX interpreter, like a native Windows one on Git Bash.
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/python3"
  chmod +x "$fakebin/python3"
  printf '#!/usr/bin/env bash\nprintf "check-ran\\n"\n' > "$state/plain-check.sh"
  # shellcheck disable=SC2016 # The child watcher shell expands its own arguments.
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      WATCHER_PID=$$
      trap "fm_active_check_stop; fm_check_output_cleanup" EXIT
      watcher_beat force
      run_check_capture plain "$STATE/plain-check.sh" || exit 21
      [ "$FM_CHECK_STATUS" = 0 ] && [ "$FM_CHECK_RESULT" = check-ran ] || exit 22
    ' _ "$WATCH" > "$dir/capture.out" 2> "$dir/capture.err" \
    || fail "a check did not run without a POSIX python3: $(cat "$dir/capture.err")"
  pass 'without a POSIX python3 a check still runs and returns its result'
}

test_check_owner_loss_terms_a_detached_child() {
  local dir fifo pid grandchild
  dir=$(make_case check-owner-term)
  fifo="$dir/owner"
  mkfifo "$fifo"
  # A child in its own session, the way fm_run_progress starts a read, under a
  # parent that stays alive in the check's group.
  cat > "$dir/grandchild.sh" <<'SH'
#!/usr/bin/env bash
trap 'printf term > "$FM_TEST_DIR/termed"; exit 0' TERM
printf '%s\n' "$$" > "$FM_TEST_DIR/grandchild.pid"
while :; do sleep 0.1; done
SH
  chmod +x "$dir/grandchild.sh"
  # shellcheck disable=SC2016 # The generated check expands its own test directory.
  printf '%s\n' '#!/usr/bin/env bash' \
    'exec python3 -c "import subprocess, sys, time; subprocess.Popen([sys.argv[1]], start_new_session=True); time.sleep(60)" "$FM_TEST_DIR/grandchild.sh"' \
    > "$dir/check.sh"
  FM_TEST_DIR="$dir" python3 "$ROOT/bin/fm-check-run.py" 3 -- bash "$dir/check.sh" 3< "$fifo" &
  pid=$!
  exec 4> "$fifo"
  fm_test_wait_until --while-alive "$pid" --progress-file "$dir/grandchild.pid" -- test -s "$dir/grandchild.pid" \
    || { exec 4>&-; wait "$pid"; fail 'the detached child never started'; }
  IFS= read -r grandchild < "$dir/grandchild.pid"
  exec 4>&-
  wait "$pid" || true
  if kill -0 "$grandchild" 2>/dev/null; then
    kill -KILL "$grandchild" 2>/dev/null || true
    fail 'owner loss left the check'"'"'s detached child running'
  fi
  [ -e "$dir/termed" ] || fail 'the detached child was killed without a TERM first'
  pass 'owner loss sends a check'"'"'s detached child TERM before any KILL'
}

test_stopped_check_tree_is_gone_when_stop_returns() {
  local dir state
  dir=$(make_case check-stop-term-ignoring)
  state="$dir/state"
  # Every member ignores TERM, so only the launcher's own TERM-then-KILL
  # cleanup ends them; the detached child is reachable only through it.
  cat > "$state/detached.sh" <<'SH'
#!/usr/bin/env bash
trap '' TERM
printf '%s\n' "$$" > "$FM_STATE_OVERRIDE/detached-pid"
exec sleep 600
SH
  chmod +x "$state/detached.sh"
  cat > "$state/stubborn-check.sh" <<'SH'
#!/usr/bin/env bash
exec python3 -c 'import os, signal, subprocess, sys, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
subprocess.Popen([sys.argv[1]], start_new_session=True)
open(sys.argv[2], "w").write("%d\n" % os.getpid())
time.sleep(600)' "$FM_STATE_OVERRIDE/detached.sh" "$FM_STATE_OVERRIDE/check-pid"
SH
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      WATCHER_PID=$$
      trap "fm_active_check_stop; fm_check_output_cleanup" EXIT
      live() {
        kill -0 "$1" 2>/dev/null || return 1
        case "$(ps -p "$1" -o stat= 2>/dev/null)" in Z*) return 1 ;; esac
      }
      watcher_beat force
      CHECK_TIMEOUT=2
      run_check_capture stubborn "$STATE/stubborn-check.sh" || exit 21
      [ "$FM_CHECK_STATUS" = 124 ] && [ -z "$FM_CHECK_RESULT" ] || exit 22
      IFS= read -r check_pid < "$STATE/check-pid" || exit 23
      IFS= read -r detached_pid < "$STATE/detached-pid" || exit 24
      ! live "$check_pid" || { kill -KILL "$check_pid" "$detached_pid" 2>/dev/null; exit 25; }
      ! live "$detached_pid" || { kill -KILL "$detached_pid" 2>/dev/null; exit 26; }
    ' _ "$WATCH" > "$dir/capture.out" 2> "$dir/capture.err" \
    || fail "a stopped check reported cleanup while its TERM-ignoring tree lived (exit $?): $(cat "$dir/capture.err")"
  pass 'a stopped check returns only after its TERM-ignoring tree, detached child included, is gone'
}

test_check_stderr_capture_keeps_a_capped_tail() {
  local dir state
  dir=$(make_case check-stderr-cap)
  state="$dir/state"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      WATCHER_PID=$$
      trap "fm_active_check_stop; fm_check_output_cleanup" EXIT
      watcher_beat force
      CHECK_STDERR_CAP_BYTES=4096
      CHECK_STDERR_TAIL_BYTES=1024
      seen_tick() { cp "$FM_CHECK_OUTPUT.stderr" "$STATE/stderr-seen" 2>/dev/null || true; }
      FM_CAPTURE_OWNER=1 FM_CAPTURE_TICK=seen_tick run_owned_capture 10 0 discard bash -c '\''head -c 100000 /dev/zero | tr "\\0" x >&2; printf "\\nTAIL-MARK\\n" >&2; sleep 3; printf check-finished'\'' || exit 21
      [ "$FM_CHECK_STATUS" = 0 ] && [ "$FM_CHECK_RESULT" = check-finished ] || exit 22
      size=$(wc -c < "$STATE/stderr-seen") || exit 23
      [ "$size" -le 4096 ] || exit 24
      grep -F TAIL-MARK "$STATE/stderr-seen" >/dev/null || exit 25
    ' _ "$WATCH" > "$dir/capture.out" 2> "$dir/capture.err" \
    || fail "private stderr capture was not capped to its tail: $(cat "$dir/capture.err")"
  pass 'private check stderr is capped and keeps its newest tail'
}

test_check_wait_has_no_per_tick_processes() {
  local dir state fakebin
  dir=$(make_case check-wait-processes)
  state="$dir/state"
  fakebin="$dir/fakebin"
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
[ "$PPID" != "$FM_TEST_WAIT_PID" ] || printf '%s\n' "$*" >> "$FM_TEST_WAIT_LAUNCHES"
exec /bin/sleep "$@"
SH
  chmod +x "$fakebin/sleep"
  cat > "$state/controller-check.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_STATE_OVERRIDE/controller-child-pid"
sleep 60
printf must-not-complete
SH
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_TEST_WAIT_LAUNCHES="$dir/poll-launches" bash -c '
      . "$1"
      WATCHER_PID=$$
      export FM_TEST_WAIT_PID=$$
      trap "fm_active_check_stop; fm_check_output_cleanup" EXIT
      watcher_beat force
      run_owned_capture 10 0 discard bash -c "sleep 4; printf check-finished; exit 7" || exit 21
      [ "$FM_CHECK_RESULT" = check-finished ] || exit 22
      [ "$FM_CHECK_STATUS" = 7 ] || exit 23
      [ ! -s "$FM_TEST_WAIT_LAUNCHES" ] || exit 24
      deadline_started=$SECONDS
      run_owned_capture 2 0 discard bash -c '\''printf "%s\\n" "$$" > "$FM_STATE_OVERRIDE/stopped-pid"; trap "" TERM; kill -STOP "$$"; printf must-not-complete'\'' || exit 25
      deadline_elapsed=$((SECONDS - deadline_started))
      [ "$deadline_elapsed" -ge 3 ] || exit 35  # fixed-wait: product-timeout - a floor proving the 2s product bound stopped the capture; slowness only lengthens it
      [ "$FM_CHECK_STATUS" = 124 ] && [ -z "$FM_CHECK_RESULT" ] || exit 26
      IFS= read -r stopped_pid < "$STATE/stopped-pid"
      ! kill -0 "$stopped_pid" 2>/dev/null || exit 27
      run_owned_capture 10 0 discard bash -c '\''sleep 60 & printf "%s\\n" "$!" > "$FM_STATE_OVERRIDE/descendant-pid"; printf leader-finished'\'' || exit 28
      [ "$FM_CHECK_STATUS" = 0 ] && [ "$FM_CHECK_RESULT" = leader-finished ] || exit 29
      IFS= read -r descendant_pid < "$STATE/descendant-pid"
      ! kill -0 "$descendant_pid" 2>/dev/null || exit 30
      [ ! -s "$FM_TEST_WAIT_LAUNCHES" ] || exit 31
      CHECK_TIMEOUT=2
      run_check_capture controller "$STATE/controller-check.sh" || exit 32
      [ "$FM_CHECK_STATUS" = 124 ] && [ -z "$FM_CHECK_RESULT" ] || exit 33
      IFS= read -r controller_child_pid < "$STATE/controller-child-pid"
      ! kill -0 "$controller_child_pid" 2>/dev/null || exit 34
    ' _ "$WATCH" > "$dir/capture.out" 2> "$dir/capture.err" \
    || fail "bounded check lost output/status or launched poll sleeps: $(cat "$dir/capture.err" "$dir/poll-launches" 2>/dev/null)"
  pass "bounded check returns output and failure status without launching per-tick sleep processes"
}

test_group_cleanup_without_perl_uses_one_sleep_per_wait() {
  local dir state fakebin nopath tool
  dir=$(make_case group-cleanup-no-perl)
  state="$dir/state"
  fakebin="$dir/fakebin"
  nopath="$dir/nopath"
  mkdir -p "$nopath"
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
[ "$PPID" != "$FM_TEST_WAIT_PID" ] || printf '%s\n' "$*" >> "$FM_TEST_WAIT_LAUNCHES"
exec /bin/sleep "$@"
SH
  chmod +x "$fakebin/sleep"
  for tool in bash cat chmod date mkdir mkfifo mktemp mv ps rm stat touch tr uname; do
    ln -s "$(command -v "$tool")" "$nopath/$tool"
  done
  cp "$fakebin/sleep" "$nopath/sleep"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_TEST_WAIT_LAUNCHES="$dir/wait-launches" \
    bash -c '
      . "$1"
      WATCHER_PID=$$
      export FM_TEST_WAIT_PID=$$
      trap "fm_active_check_stop; fm_check_output_cleanup" EXIT
      watcher_beat force
      PATH=$2
      ! command -v perl >/dev/null 2>&1 || exit 20
      run_owned_capture 10 0 discard bash -c '\''(trap "" TERM; exec /bin/sleep 60) & printf "%s\\n" "$!" > "$FM_STATE_OVERRIDE/descendant-pid"; printf leader-finished'\'' || exit 21
      [ "$FM_CHECK_STATUS" = 0 ] && [ "$FM_CHECK_RESULT" = leader-finished ] || exit 22
      IFS= read -r descendant_pid < "$STATE/descendant-pid"
      ! kill -0 "$descendant_pid" 2>/dev/null || exit 23
      IFS= read -r first_wait < "$FM_TEST_WAIT_LAUNCHES" || exit 24
      [ "$first_wait" = 0.20 ] || exit 25
      launches=0
      while IFS= read -r wait_bound; do
        launches=$((launches + 1))
        case "$wait_bound" in 0.20 | 1.00) ;; *) exit 26 ;; esac
      done < "$FM_TEST_WAIT_LAUNCHES"
      [ "$launches" -le 2 ] || exit 27
      : > "$FM_TEST_WAIT_LAUNCHES"
      run_owned_capture 2 0 discard bash -c '\''printf "%s\\n" "$$" > "$FM_STATE_OVERRIDE/stopped-pid"; trap "" TERM; kill -STOP "$$"; printf must-not-complete'\'' || exit 28
      [ "$FM_CHECK_STATUS" = 124 ] && [ -z "$FM_CHECK_RESULT" ] || exit 29
      IFS= read -r stopped_pid < "$STATE/stopped-pid"
      ! kill -0 "$stopped_pid" 2>/dev/null || exit 30
      IFS= read -r first_wait < "$FM_TEST_WAIT_LAUNCHES" || exit 31
      [ "$first_wait" = 0.20 ] || exit 32
    ' _ "$WATCH" "$nopath" > "$dir/capture.out" 2> "$dir/capture.err" \
    || fail "group cleanup without perl lost its bound or launched poll sleeps (status $?): $(cat "$dir/capture.err" "$dir/wait-launches" 2>/dev/null)"
  pass "group cleanup without perl stops a TERM-ignoring descendant with one sleep per bounded wait"
}

test_slow_check_beats_but_stopped_poll_goes_stale() {
  local dir state fakebin pid age
  dir=$(make_case slow-check-beacon)
  state="$dir/state"
  fakebin="$dir/fakebin"
  cat > "$state/slow.check.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_HOME/state/check-started"
n=0
while [ ! -e "$FM_HOME/state/check-release" ] && [ "$n" -lt $(( ${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120} * 10 )) ]; do
  sleep 0.1
  n=$((n + 1))
done
touch "$FM_HOME/state/check-finished"
SH
  chmod 0700 "$state/slow.check.sh"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-check-register.sh" slow >/dev/null \
    || fail "could not register slow check"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_GUARD_GRACE=6 FM_CHECK_TIMEOUT=120 FM_HEARTBEAT=999999 \
    "$WATCH" > "$dir/watch.out" 2> "$dir/watch.err" &
  pid=$!
  fm_test_wait_until --while-alive "$pid" --progress-file "$state/check-started" -- test -s "$state/check-started" \
    || fail "watcher never entered slow check"
  # The pass is still inside one slow step beyond grace, not merely several
  # quick cycles. Its bounded wait must keep supervision alive throughout.
  sleep 8
  [ ! -e "$state/check-finished" ] || fail "slow step finished before freshness proof"
  is_live_non_zombie "$pid" || fail "watcher exited during slow check"
  age=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_path_age "$2"' _ "$LIB" "$state/.last-watcher-beat")
  [ "$age" -lt 6 ] || fail "working slow pass has stale beacon (${age}s)"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_watcher_healthy "$2" "$3" 6 "$4"' _ \
    "$LIB" "$state" "$WATCH" "$dir" || fail "slow pass does not satisfy strict watcher health"

  # Same live check, but a poll loop that cannot advance. An independent
  # heartbeat helper would wrongly keep this stopped watcher looking healthy.
  kill -STOP "$pid"
  sleep 8
  age=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_path_age "$2"' _ "$LIB" "$state/.last-watcher-beat")
  [ "$age" -ge 6 ] || fail "stopped poll kept refreshing beacon (${age}s)"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_watcher_healthy "$2" "$3" 6 "$4"' _ \
    "$LIB" "$state" "$WATCH" "$dir" && fail "stopped poll was reported healthy"
  kill -CONT "$pid"
  touch "$state/check-release"
  fm_test_wait_until --while-alive "$pid" --progress-file "$state/check-finished" -- test -e "$state/check-finished" \
    || fail "slow check did not resume and finish"
  stop_seed_watcher "$pid" "$dir/watch.err"
  pass "slow bounded check stays fresh; stopped live poll goes stale and resumes"
}

lock_names() { [ "$(cat "$1/.watch.lock/pid" 2>/dev/null)" = "$2" ]; }
test_live_stalled_watch_lock_is_replaced_past_hard_bound() {
  # An identity-matched live holder whose beacon is old is a slow cycle and is
  # kept, until its process tree and beacon are proven to make no progress for
  # the hard bound; then it is evicted (identity-verified TERM) and the arm starts
  # in its place - the deadlock where every re-arm died against a live-but-stalled
  # watcher while nothing polled the home.
  local dir state fakebin out err status holder identity pid lock_pid
  dir=$(make_case live-stalled-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  err="$dir/watch.err"
  sleep 300 &
  holder=$!
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$holder") || fail "could not identify the fake holder"
  mkdir -p "$state/.watch.lock"
  printf '%s\n' "$holder" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  # Beacon decades old, but no progress proven for the bound: the first sample
  # proves nothing, so the holder keeps running and the contender stands down.
  touch -t 200001010000 "$state/.last-watcher-beat"
  status=0
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 FM_WATCHER_STALL_BOUND=3 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2> "$err" || status=$?
  expect_code 0 "$status" "a contender must stand down for a holder not proven stalled"
  grep -F "watcher: already running pid $holder" "$out" >/dev/null || fail "unproven stale holder was not kept as running: $(cat "$out" "$err")"
  is_live_non_zombie "$holder" || fail "unproven stale holder was signalled"
  # Same holder, still no CPU or beacon progress once the bound has passed since
  # that sample -> proven stalled, evicted and replaced.
  sleep 3
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 FM_WATCHER_STALL_BOUND=3 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2> "$err" &
  pid=$!
  fm_test_wait_until --while-alive "$pid" --progress-file "$state/.watch.lock/pid" -- lock_names "$state" "$pid"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  is_live_non_zombie "$pid" || fail "replacement watcher did not stay alive: $(cat "$err")"
  [ "$lock_pid" = "$pid" ] || fail "replacement watcher did not take the lock (holder=$lock_pid)"
  is_live_non_zombie "$holder" && fail "stalled holder survived the eviction"
  # The lock pid is written inside fm_lock_try_acquire; the replacement message
  # is echoed just after, so poll for the message rather than grep once and race
  # the acquire/echo gap.
  fm_test_wait_until --while-alive "$pid" --progress-file "$out" \
    -- grep -qE "^watcher: replaced stalled pid $holder \(no CPU or beacon progress for 3s; beacon [0-9]+s\)\$" "$out" \
    || fail "watcher did not report the replacement: $(cat "$out" "$err")"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "live watcher lock proven stalled for the hard bound is replaced; an unproven old beacon is kept"
}

test_guard_warnings() {
  # The guard's two operator-visible states, with resilient substrings instead of
  # four copy-coupled tests:
  #   (1) watcher DOWN + queued wakes: a prominent no-watcher banner leads (alarm
  #       title, in-flight count, beacon age, fix command), the queued-wakes
  #       warning follows it, and the guidance is repair-after-drain (never the
  #       old conflicting "restart NOW first").
  #   (2) a fresh watcher and an empty queue: total silence.
  local dir state err first banner_line queue_line pid identity blind
  dir=$(make_case guard)
  # The repair line the cases below assert is the CLAUDE one, so detect_own has to
  # answer claude. A marker alone no longer pins that: a structural ancestor of a
  # different harness outranks it, so the harness this suite was launched from
  # would otherwise choose the wording. Blind the ancestry walk as well; every
  # other ps query (watcher liveness below) still reaches the real ps.
  blind=$(fm_fakebin "$dir/blind")
  fm_fake_blind_ancestry "$blind"
  state="$dir/state"
  err="$dir/guard.err"

  # (1) watcher down (no beacon) + two in-flight tasks + a queued wake.
  # FM_ROOT_OVERRIDE points the worktree-tangle check at a non-git dir so it stays
  # inert here; this case is about the watcher-down banner, not the tangle guard.
  printf 'project=x\n' > "$state/task.meta"
  printf 'project=y\n' > "$state/task2.meta"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "guard heartbeat append failed"
  PATH="$blind:$PATH" CLAUDECODE=1 PI_CODING_AGENT='' GROK_AGENT='' FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  first=$(grep -v '^[[:space:]]*$' "$err" | head -1)
  case "$first" in
    '●'*) ;;
    *) fail "no-watcher banner is not the first thing the guard prints (got '$first')" ;;
  esac
  grep -F 'WATCHER DOWN - SUPERVISION IS OFF' "$err" >/dev/null || fail "guard banner missing the alarm title"
  grep -F '2 task(s) in flight' "$err" >/dev/null || fail "guard banner missing the in-flight count"
  grep -F 'last beat: never' "$err" >/dev/null || fail "guard banner missing the beacon age"
  grep -F 'guarded operation WILL still run' "$err" >/dev/null || fail "guard banner missing generic continuation wording"
  ! grep -F 'requested message WILL still be sent' "$err" >/dev/null || fail "shared guard used send-specific continuation wording"
  grep -F 'watcher supervision needs Stop-owned automatic recovery' "$err" >/dev/null || fail "guard banner missing neutral automatic-recovery guidance"
  grep -F 'queued wakes pending - drain them' "$err" >/dev/null || fail "guard did not warn about pending queue"
  grep -F 'After draining queued wakes, watcher supervision needs Stop-owned automatic recovery' "$err" >/dev/null || fail "guard did not order neutral automatic recovery after drain"
  ! grep -F 'Restart it NOW, before anything else' "$err" >/dev/null || fail "guard still gave conflicting restart-first instruction"
  ! grep -F 'as the harness-tracked background task' "$err" >/dev/null || fail "guard still printed the old universal background-task repair text"
  banner_line=$(grep -n 'WATCHER DOWN' "$err" | head -1 | cut -d: -f1)
  queue_line=$(grep -n 'queued wakes pending - drain them' "$err" | head -1 | cut -d: -f1)
  [ "$banner_line" -lt "$queue_line" ] || fail "queued-wakes warning printed before the no-watcher banner"

  dir=$(make_case guard-xmode)
  state="$dir/state"
  err="$dir/guard.err"
  mkdir -p "$dir/config"
  printf 'project=x\n' > "$state/task.meta"
  : > "$dir/config/x-mode.env"
  PATH="$blind:$PATH" CLAUDECODE=1 PI_CODING_AGENT='' GROK_AGENT='' FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  grep -F "source '$dir/config/x-mode.env' first" "$err" >/dev/null || fail "guard repair line did not source the X-mode cadence config"

  # (2) live watcher plus fresh beacon, empty queue -> silence.
  dir=$(make_case guard-fresh)
  state="$dir/state"
  err="$dir/guard.err"
  printf 'project=x\n' > "$state/task.meta"
  sleep 60 &
  pid=$!
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") || fail "could not identify fresh guard watcher"
  mkdir -p "$state/.watch.lock"
  printf '%s\n' "$pid" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  touch "$state/.last-watcher-beat"
  # Non-git FM_ROOT keeps the worktree-tangle check inert so "fresh watcher ->
  # total silence" stays a pure assertion about watcher state.
  FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=300 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ ! -s "$err" ] || fail "guard warned with a live watcher and fresh beacon: $(cat "$err")"
  pass "guard banner leads when down with pending wakes (repair-after-drain) and stays silent when live and fresh"
}

tried_at_least() { [ "$(cat "$2" "$3" 2>/dev/null | wc -l)" -ge "$1" ]; }
test_lock_single_winner_under_concurrency() {
  local dir state lockdir marker i pids pid wins
  dir=$(make_case lock-concurrency)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  marker="$dir/wins"
  : > "$marker"
  pids=
  i=1
  while [ "$i" -le 40 ]; do  # fixed-wait: pacing - launches 40 contenders, waits for nothing
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      if fm_lock_try_acquire "$2"; then
        printf "%s\n" "$$" >> "$3"
        # Stay alive until every contender has tried, so the held lock names a live
        # pid throughout; otherwise a late contender could reclaim a dead-pid lock.
        until [ -e "$5" ]; do sleep 0.05; done
      else
        printf "lost\n" >> "$4"
      fi
    ' _ "$LIB" "$lockdir" "$marker" "$dir/losses" "$dir/release" &
    pids="$pids $!"
    i=$((i + 1))
  done
  fm_test_wait_until --progress-file "$marker" --progress-file "$dir/losses" -- tried_at_least 40 "$marker" "$dir/losses"
  : > "$dir/release"
  for pid in $pids; do
    wait "$pid" 2>/dev/null || true
  done
  wins=$(awk 'NF { c++ } END { print c + 0 }' "$marker")
  [ "$wins" -eq 1 ] || fail "expected exactly one lock winner under concurrency, got $wins"
  pass "concurrent fm_lock_try_acquire yields exactly one winner"
}

test_lock_steals_dead_pid_lock() {
  local dir state lockdir dead rc newpid
  dir=$(make_case lock-dead-steal)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  rc=0
  newpid=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then cat "$2/pid"; else exit 7; fi
  ' _ "$LIB" "$lockdir") || rc=$?
  [ "$rc" -eq 0 ] || fail "acquirer failed to steal a dead-pid stale lock (rc=$rc)"
  [ "$newpid" != "$dead" ] || fail "stale dead-pid lock was not replaced (still $dead)"
  [ -n "$newpid" ] || fail "reclaimed lock has no pid recorded"
  pass "dead-pid stale lock is reclaimed by a single acquirer"
}

# Start a process that claims each given link lock, then SIGKILL it so every
# claim is left behind with a dead owner - an acquirer TERMed mid-steal.
leave_dead_link_locks() {  # <state> <lock>...
  local state=$1 holder last lock
  shift
  last=${!#}
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    shift
    for lock do fm_lock_try_create "$lock" || exit 7; done
    exec sleep 30
  ' _ "$LIB" "$@" >/dev/null 2>&1 &
  holder=$!
  fm_test_wait_until --while-alive "$holder" --progress-file "$last/pid" -- test -s "$last/pid" \
    || fail "dead link-lock owner did not publish its pid"
  kill -KILL "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  # The KILL can land while the last claim rewrites its pid, leaving it empty,
  # which reads as a fresh mid-acquire owner; a loaded shard can also reuse the
  # killed PID. Record a verified-dead PID in every claim.
  for lock do printf '%s\n' "$(dead_pid)" > "$lock/pid"; done
}

test_lock_reclaims_dead_steal_owner_without_nested_markers() {
  local dir state lockdir fakebin lnlog rc
  dir=$(make_case lock-dead-steal-owner)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  fakebin="$dir/fakebin"
  lnlog="$dir/ln.log"
  mkdir "$lockdir"
  printf '%s\n' "$(dead_pid)" > "$lockdir/pid"
  leave_dead_link_locks "$state" "$lockdir.steal"
  cat > "$fakebin/ln" <<'SH'
#!/usr/bin/env bash
last=
for arg do last=$arg; done
printf '%s\n' "$last" >> "$FM_TEST_LN_LOG"
exec /bin/ln "$@"
SH
  chmod +x "$fakebin/ln"
  : > "$lnlog"

  rc=0
  PATH="$fakebin:$PATH" FM_TEST_LN_LOG="$lnlog" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 8
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" || rc=$?
  [ "$rc" -eq 0 ] || fail "acquirer could not reclaim dead steal owner (rc=$rc)"
  ! grep -q '\.steal\.steal$' "$lnlog" \
    || fail "reclaiming a dead steal owner created a nested steal marker: $(tr '\n' ' ' < "$lnlog")"
  [ ! -e "$lockdir.steal" ] && [ ! -L "$lockdir.steal" ] \
    || fail "dead steal mutex remained linked after successful reclaim"
  pass "dead steal owner is reclaimed once without a nested steal marker"
}

test_lock_recovers_dead_nested_steal_chain() {
  local dir state lockdir rc marker
  dir=$(make_case lock-dead-nested-steal-chain)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  mkdir "$lockdir"
  printf '%s\n' "$(dead_pid)" > "$lockdir/pid"
  leave_dead_link_locks "$state" "$lockdir.steal" "$lockdir.steal.steal"

  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 8
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" || rc=$?
  [ "$rc" -eq 0 ] || fail "dead nested steal chain kept the lock unrecoverable (rc=$rc)"
  for marker in "$lockdir.steal" "$lockdir.steal.steal"; do
    [ ! -e "$marker" ] && [ ! -L "$marker" ] || fail "dead steal marker remained: $marker"
  done
  pass "dead nested steal chain from an interrupted reclaim is recovered"
}

test_lock_reclaims_self_held_steal_mutex() {
  # A TERM that lands while this process holds the steal mutex runs the EXIT
  # path, which re-acquires the same dead-owner lock. The abandoned steal hold
  # is this process's own and must not wedge that exit path.
  local dir state lockdir rc
  dir=$(make_case lock-self-held-steal)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  mkdir "$lockdir"
  printf '%s\n' "$(dead_pid)" > "$lockdir/pid"

  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_create "$2.steal" || exit 7
    fm_lock_try_acquire "$2" || exit 8
    [ "$(cat "$2/pid" 2>/dev/null)" = "${BASHPID:-$$}" ] || exit 9
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" || rc=$?
  [ "$rc" -eq 0 ] || fail "self-held steal mutex blocked reclaiming a dead-owner lock (rc=$rc)"
  [ ! -e "$lockdir.steal" ] && [ ! -L "$lockdir.steal" ] \
    || fail "self-held steal mutex remained linked after reclaim"
  pass "a steal mutex abandoned by this process does not block its own reclaim"
}

test_lock_resumes_own_interrupted_steal_reap() {
  # A TERM that lands after this process renamed a dead steal owner to its own
  # tombstone, but before it unlinked the mutex, runs the EXIT path, which
  # re-acquires the same dead-owner lock. Its own tombstone must not wedge it.
  local dir state lockdir rc
  dir=$(make_case lock-own-steal-tomb)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  mkdir "$lockdir"
  printf '%s\n' "$(dead_pid)" > "$lockdir/pid"
  leave_dead_link_locks "$state" "$lockdir.steal"

  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_current_pid me || exit 6
    owner=$(fm_lock_link_owner "$2.steal") || exit 6
    mv -- "$owner" "$owner.reaped.$me" || exit 7
    fm_lock_try_acquire "$2" || exit 8
    [ "$(cat "$2/pid" 2>/dev/null)" = "$me" ] || exit 9
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" || rc=$?
  [ "$rc" -eq 0 ] || fail "own interrupted steal reap blocked reclaiming a dead-owner lock (rc=$rc)"
  [ ! -e "$lockdir.steal" ] && [ ! -L "$lockdir.steal" ] \
    || fail "own interrupted steal reap left the steal mutex linked"
  pass "a steal reap interrupted in this process is resumed from its own tombstone"
}

test_lock_steal_reap_cannot_remove_successor() {
  # Two reapers verify the same dead steal owner. The competitor runs to
  # completion exactly when the first one is about to remove the link; at most
  # one of them may end up believing it holds the mutex.
  local dir state steal fakebin out rc
  dir=$(make_case lock-steal-reap-race)
  state="$dir/state"
  steal="$state/.contend.lock.steal"
  fakebin="$dir/fakebin"
  out="$dir/competitor"
  leave_dead_link_locks "$state" "$steal"
  cat > "$fakebin/rm" <<'SH'
#!/usr/bin/env bash
last=
for arg do last=$arg; done
if [ "$last" = "$FM_TEST_RACE_PATH" ] && mkdir "$FM_TEST_RACE_ONCE" 2>/dev/null; then
  bash -c '
    . "$1"
    if fm_lock_try_acquire_steal_mutex "$2"; then
      printf "won %s\n" "${BASHPID:-$$}" > "$3"
      exec sleep 30
    fi
    printf "lost\n" > "$3"
  ' _ "$FM_TEST_LIB" "$last" "$FM_TEST_RACE_OUT" >/dev/null 2>&1 &
  until [ -s "$FM_TEST_RACE_OUT" ]; do sleep 0.05; done
fi
exec /bin/rm "$@"
SH
  chmod +x "$fakebin/rm"

  rc=0
  PATH="$fakebin:$PATH" FM_TEST_LIB="$LIB" FM_TEST_RACE_PATH="$steal" \
    FM_TEST_RACE_ONCE="$dir/race-once" FM_TEST_RACE_OUT="$out" \
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_lock_try_acquire_steal_mutex "$2" || exit 1
      [ "$(cat "$2/pid" 2>/dev/null)" = "${BASHPID:-$$}" ] || exit 2
    ' _ "$LIB" "$steal" || rc=$?
  [ -d "$dir/race-once" ] || fail "reap race hook never fired"
  case "$(cat "$out" 2>/dev/null || true)" in
    won\ *)
      kill -KILL "$(sed 's/^won //' "$out")" 2>/dev/null || true
      [ "$rc" -ne 0 ] || fail "competing reapers both hold the steal mutex"
      ;;
    lost)
      [ "$rc" -eq 0 ] || fail "no reaper acquired the dead steal mutex (rc=$rc)"
      ;;
    *) fail "competing reaper did not report an outcome" ;;
  esac
  pass "a competing reaper cannot remove the successor's steal mutex"
}

test_lock_stale_steal_single_winner_under_concurrency() {
  local dir state lockdir dead marker gate hold i pids pid waiter winner wins
  dir=$(make_case lock-stale-concurrency)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  marker="$dir/wins"
  gate="$dir/first-winner"
  hold="$dir/winner-release"
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  : > "$marker"
  mkfifo "$gate" "$hold"
  # try_acquire is nonblocking: all one-shot candidates may lose to a transient
  # steal mutex. A waiting contender guarantees eventual acquisition, and the
  # FIFO keeps the winner alive until every other contender has finished.
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2" || exit 1
    printf "%s\n" "${BASHPID:-$$}" >> "$3"
    printf "%s\n" "${BASHPID:-$$}" > "$4"
    IFS= read -r _ < "$5"
  ' _ "$LIB" "$lockdir" "$marker" "$gate" "$hold" &
  waiter=$!
  pids=
  i=1
  while [ "$i" -le 39 ]; do
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      if fm_lock_try_acquire "$2"; then
        printf "%s\n" "${BASHPID:-$$}" >> "$3"
        printf "%s\n" "${BASHPID:-$$}" > "$4"
        IFS= read -r _ < "$5"
      fi
    ' _ "$LIB" "$lockdir" "$marker" "$gate" "$hold" &
    pids="$pids $!"
    i=$((i + 1))
  done
  # A contender exit can interrupt the FIFO open (EINTR) and bash does not
  # retry it; an empty winner would then wait on the winner below forever.
  winner=
  for ((i = 0; i < 100; i++)); do
    IFS= read -r winner 2>/dev/null < "$gate" && [ -n "$winner" ] && break
  done
  if [ -z "$winner" ]; then
    for pid in "$waiter" $pids; do kill "$pid" 2>/dev/null || true; done
    fail "no stale-lock contender reported its win"
  fi
  [ "$winner" = "$waiter" ] || { kill "$waiter" 2>/dev/null || true; wait "$waiter" 2>/dev/null || true; }
  for pid in $pids; do
    [ "$pid" = "$winner" ] || wait "$pid" 2>/dev/null || true
  done
  wins=$(awk 'NF { c++ } END { print c + 0 }' "$marker")
  printf 'release\n' > "$hold"
  wait "$winner" 2>/dev/null || true
  [ "$wins" -eq 1 ] || fail "expected exactly one stale-lock stealer, got $wins"
  pass "concurrent stale-lock steal yields exactly one winner"
}

test_lock_live_steal_mutex_is_not_reclaimed() {
  local dir state lockdir dead holder_file holder out lockpid stealpid
  dir=$(make_case lock-live-stealer)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  holder_file="$dir/holder"
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2.steal" || exit 7
    printf "%s\n" "${BASHPID:-$$}" > "$3"
    until [ -e "$4" ]; do sleep 0.05; done
    fm_lock_release "$2.steal"
  ' _ "$LIB" "$lockdir" "$holder_file" "$dir/release" &
  holder=$!
  fm_test_wait_until --while-alive "$holder" --progress-file "$holder_file" -- test -s "$holder_file" \
    || fail "live steal mutex holder did not start"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s lockpid=%s stealpid=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}" "$(cat "$2/pid" 2>/dev/null || true)" "$(cat "$2.steal/pid" 2>/dev/null || true)"
  ' _ "$LIB" "$lockdir")
  : > "$dir/release"
  wait "$holder" || fail "live steal mutex holder failed"
  case "$out" in
    *"rc=1"*) ;;
    *) fail "stale lock was stolen while a live stealer held the mutex: $out" ;;
  esac
  lockpid=${out#*lockpid=}; lockpid=${lockpid%% *}
  stealpid=${out#*stealpid=}; stealpid=${stealpid%% *}
  [ "$lockpid" = "$dead" ] || fail "primary lock changed while live steal mutex was held: $out"
  [ "$stealpid" = "$(cat "$holder_file")" ] || fail "live steal mutex owner changed: $out"
  pass "live steal mutex is not reclaimed"
}

test_lock_does_not_steal_live_lock() {
  local dir state lockdir live out lockpid
  dir=$(make_case lock-live-noop)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  sleep 300 &
  live=$!
  mkdir "$lockdir"
  printf '%s\n' "$live" > "$lockdir/pid"
  out=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}"
  ' _ "$LIB" "$lockdir")
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  case "$out" in
    *"rc=1"*) ;;
    *) fail "live-held lock was acquired instead of refused: $out" ;;
  esac
  case "$out" in
    *"held=$live"*) ;;
    *) fail "live holder pid not reported via FM_LOCK_HELD_PID: $out" ;;
  esac
  lockpid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$lockpid" = "$live" ] || fail "live holder's lock pid was clobbered (got '$lockpid')"
  pass "live-held lock is not stolen"
}

test_lock_empty_pid_uses_minimum_grace() {
  local dir state lockdir out
  dir=$(make_case lock-empty-grace)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  mkdir "$lockdir"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}"
  ' _ "$LIB" "$lockdir")
  case "$out" in
    *"rc=1"*) ;;
    *) fail "empty mid-acquire lock was stolen with zero stale threshold: $out" ;;
  esac
  [ -d "$lockdir" ] || fail "empty mid-acquire lock dir was removed during grace"
  [ ! -e "$lockdir/pid" ] || fail "empty mid-acquire lock gained a pid during grace"
  pass "empty mid-acquire lock keeps a minimum grace"
}

test_lock_late_claim_loses_after_recreate() {
  local dir state lockdir out
  dir=$(make_case lock-late-claim)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    owner1=$(fm_lock_owner_dir "$2") || exit 20
    ln -s "$owner1" "$2" || exit 21
    touch -h -t 200001010000 "$2" 2>/dev/null || sleep 2
    if ! fm_lock_try_acquire "$2"; then exit 22; fi
    before=$(cat "$2/pid" 2>/dev/null || true)
    if fm_lock_claim "$2" "$owner1"; then late=won; else late=lost; fi
    after=$(cat "$2/pid" 2>/dev/null || true)
    current_owner=$(readlink "$2" 2>/dev/null || true)
    printf "late=%s before=%s after=%s owner_changed=%s\n" "$late" "$before" "$after" "$([ "$current_owner" != "$owner1" ] && echo yes || echo no)"
  ' _ "$LIB" "$lockdir")
  case "$out" in
    *"late=lost"*) ;;
    *) fail "late original claimant succeeded after lock recreation: $out" ;;
  esac
  case "$out" in
    *"owner_changed=yes"*) ;;
    *) fail "stale owner was not replaced before late claim: $out" ;;
  esac
  before=${out#*before=}; before=${before%% *}
  after=${out#*after=}; after=${after%% *}
  [ -n "$before" ] || fail "recreated lock did not record a pid: $out"
  [ "$before" = "$after" ] || fail "late claim changed the recreated lock pid: $out"
  pass "late original claimant cannot claim a recreated lock"
}

test_lock_paused_mid_acquire_claim_fails_during_steal() {
  local dir state lockdir out pid
  dir=$(make_case lock-paused-claim-steal)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    owner=$(fm_lock_owner_dir "$2") || exit 20
    ln -s "$owner" "$2" || exit 21
    fm_lock_try_acquire "$2.steal" || exit 22
    steal_owner=${FM_LOCK_OWNER_DIR:-}
    if fm_lock_claim "$2" "$owner"; then late=won; else late=lost; fi
    if fm_lock_try_create "$2" "$steal_owner"; then stealer=won; else stealer=lost; fi
    pid=$(cat "$2/pid" 2>/dev/null || true)
    printf "late=%s stealer=%s pid=%s\n" "$late" "$stealer" "$pid"
  ' _ "$LIB" "$lockdir")
  case "$out" in
    *"late=lost"*) ;;
    *) fail "paused claimant succeeded while steal mutex was held: $out" ;;
  esac
  case "$out" in
    *"stealer=won"*) ;;
    *) fail "stealer could not claim after paused claimant backed off: $out" ;;
  esac
  pid=${out#*pid=}; pid=${pid%% *}
  [ -n "$pid" ] || fail "stealer claim did not record a pid: $out"
  pass "paused mid-acquire claimant backs off to active stealer"
}

test_watch_restart_rejects_reused_pid() {
  local dir state fakebin out live pid
  dir=$(make_case restart-reused-pid)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/restart.out"
  sleep 300 &
  live=$!
  mkdir "$state/.watch.lock"
  printf '%s\n' "$live" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "stale watcher identity" > "$state/.watch.lock/pid-identity"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" --restart > "$out" &
  pid=$!
  wait_owned_exit "$pid" "$out" || true
  grep -F 'check: rearm-resurface' "$out" >/dev/null \
    || fail "restart replaced reused-pid lock without surfacing recovery: $(cat "$out")"
  is_live_non_zombie "$live" || fail "restart killed a reused unrelated pid"
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "watch restart preserves recovery without signaling a reused pid"
}

test_watch_restart_attaches_to_healthy_peer() {
  local dir state fakebin out peer_ready peer identity armpid status
  dir=$(make_case restart-healthy-peer)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/restart.out"
  peer_ready="$dir/peer.ready"
  node -e 'const fs = require("node:fs"); process.on("SIGTERM", () => {}); fs.writeFileSync(process.argv[1], "ready\n"); setTimeout(() => {}, 300000)' "$peer_ready" &  # fixed-wait: pacing - the peer only idles until the test kills it
  peer=$!
  if ! fm_test_wait_until --while-alive "$peer" --progress-file "$peer_ready" -- test -s "$peer_ready"; then
    kill -KILL "$peer" 2>/dev/null || true
    wait "$peer" 2>/dev/null || true
    fail "TERM-resistant peer did not become ready"
  fi
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$peer") || fail "could not identify peer pid"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$peer" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  touch "$state/.last-watcher-beat"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=1 "$WATCH_ARM" --restart > "$out" &
  armpid=$!
  fm_test_wait_until --while-alive "$armpid" --progress-file "$out" -- grep -qF "watcher: attached pid=$peer" "$out" \
    || fail "restart did not attach to the verified healthy peer: $(cat "$out")"
  is_live_non_zombie "$armpid" || fail "restart arm exited instead of following the healthy peer"
  is_live_non_zombie "$peer" || fail "restart killed a TERM-resistant peer unexpectedly"
  kill -KILL "$peer" 2>/dev/null || true
  wait "$peer" 2>/dev/null || true
  wait_owned_exit "$armpid" "$out"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "restart arm did not fail after its attached peer ended without a successor (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$out" || fail "restart arm did not surface the attached cycle end"
  pass "watch restart attaches to a verified healthy peer and later surfaces a successor gap"
}

test_watcher_self_evicts_on_lock_takeover() {
  local dir state fakebin out pid lock_pid
  dir=$(make_case self-evict)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  fm_test_wait_until --while-alive "$pid" --progress-file "$state/.watch.lock/pid" --progress-file "$state/.watch.lock/pid-identity" \
    -- watch_lock_published "$state" "$pid" || fail "watcher did not finish publishing its lock ownership"
  # Simulate a second watcher taking over the singleton lock. $$ (the test
  # runner) is a live pid that is not the watcher.
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  wait_owned_exit "$pid" "$out" || fail "watcher did not self-evict after lock takeover"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  [ "$lock_pid" = "$$" ] || fail "self-evicting watcher clobbered the new holder's lock (got '$lock_pid')"
  pass "watcher self-evicts when the lock pid no longer names it"
}

test_arm_self_eviction_is_loud_without_successor() {
  local dir state fakebin armout armpid watcher_pid status
  dir=$(make_case arm-self-evict)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  # The arm's confirmation budget bounds a REAL child startup (fork, exec, lock
  # acquisition, beacon publication), so this case holds the arm to production's
  # own budget rather than a shrunken fixture one: a one-second budget turned
  # ordinary CPU contention into an honest "FAILED - no live watcher with a fresh
  # beacon" and broke this case's premise under full-suite load (issue #2844).
  # It stays at the production default rather than something roomier because the
  # same budget bounds the successor wait this case deliberately spends below.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_wait_until --while-alive "$armpid" --progress-file "$armout" -- grep -qF 'watcher: started pid=' "$armout"
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$watcher_pid" "$armout" || fail "arm did not start before self-eviction check"

  # A live but identity-mismatched replacement lock makes the owned watcher
  # self-evict normally. With no verified successor, the arm must turn that
  # otherwise clean empty close into the typed nonzero failure.
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  wait_owned_exit "$armpid" "$armout"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "self-evicted arm did not fail nonzero (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "self-evicted arm omitted the typed cycle-end failure"
  grep -q "reason=unexpected-clean-exit" "$state/.watch-cycle-exits.log" || fail "self-evicted cycle was not classified in the lifecycle ledger"
  pass "arm turns clean self-eviction without a successor into a typed failure"
}

test_arm_attaches_and_waits_for_live_fresh_watcher() {
  local dir state fakebin out armout wpid armpid status
  dir=$(make_case arm-attach)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  # A genuinely live watcher with a fresh beacon already holds the singleton.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  wpid=$!
  fm_test_wait_until --while-alive "$wpid" --progress-file "$state/.watch.lock/pid" -- watch_lock_published "$state" "$wpid" \
    || fail "seed watcher did not take the lock"
  # Arming must attach to the existing watcher, NOT start a second one, and NOT
  # exit while the seed still holds the healthy lock.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_wait_until --while-alive "$armpid" --progress-file "$armout" -- grep -qF "watcher: attached pid=$wpid" "$armout" \
    || fail "arm did not report attach to the live watcher"
  ! grep -qF 'watcher: started' "$armout" || fail "arm started a second watcher behind a healthy one"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm reported FAILED for a healthy watcher"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "arm disturbed the healthy watcher's lock"
  is_live_non_zombie "$armpid" || fail "arm exited while the seed watcher was still healthy"
  # After the seed dies without a successor, the attached arm must fail loudly.
  stop_seed_watcher "$wpid" "$out"
  wait_owned_exit "$armpid" "$armout"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "attached arm did not fail after seed died (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "attached arm did not emit the typed cycle-end failure"
  pass "arm attaches to a live fresh watcher and fails loudly when that cycle has no successor"
}

test_attached_arm_signal_is_recorded_in_cycle_ledger() {
  local dir state fakebin out armout wpid armpid status
  dir=$(make_case attached-arm-signal-ledger)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  wpid=$!
  fm_test_wait_until --while-alive "$wpid" --progress-file "$state/.watch.lock/pid" -- watch_lock_published "$state" "$wpid" \
    || fail "seed watcher did not take the lock"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_wait_until --while-alive "$armpid" --progress-file "$armout" -- grep -qF "watcher: attached pid=$wpid" "$armout" \
    || fail "arm did not report attach before signal"
  kill -TERM "$armpid" 2>/dev/null || fail "could not signal the attached arm"
  wait_owned_exit "$armpid" "$armout"
  status=$?
  [ "$status" -eq 143 ] || fail "attached arm did not exit with TERM status (got $status)"
  grep -q "arm_pid=$armpid.*watcher_pid=$wpid.*origin=attached.*exit_code=143.*signal=TERM.*reason=arm-interrupted" "$state/.watch-cycle-exits.log" \
    || fail "attached arm signal was not recorded in the lifecycle ledger"
  is_live_non_zombie "$wpid" || fail "signaling an attached arm terminated the peer watcher"
  stop_seed_watcher "$wpid" "$out"
  pass "attached arm signals record a classified lifecycle entry"
}

test_arm_term_bounds_wait_for_stalled_startup() {
  local dir state fakebin armout pidfile release armpid status
  dir=$(make_case arm-term-stalled-startup)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  pidfile="$dir/arm.pid"
  release="$dir/release"
  cat > "$fakebin/ln" <<'SH'
#!/usr/bin/env bash
last=
for arg do last=$arg; done
case "$last" in
  */.watch.lock)
    until [ -s "$FM_TEST_ARM_PID_FILE" ]; do sleep 0.02; done
    kill -TERM "$(cat "$FM_TEST_ARM_PID_FILE")" 2>/dev/null || true
    n=0
    while [ ! -e "$FM_TEST_RELEASE" ] && [ "$n" -lt $(( ${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120} * 20 )) ]; do
      sleep 0.05
      n=$((n + 1))
    done
    : > "$FM_TEST_RELEASE.unblocked"
    ;;
esac
exec /bin/ln "$@"
SH
  chmod +x "$fakebin/ln"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_TEST_ARM_PID_FILE="$pidfile" FM_TEST_RELEASE="$release" \
    FM_POLL=5 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" 2>&1 &
  armpid=$!
  printf '%s\n' "$armpid" > "$pidfile"
  # The stub blocks until release, so an arm that waited on the stalled startup
  # exits only after the stub stops blocking; a prompt arm exits while it blocks.
  status=0
  wait_owned_exit "$armpid" "$armout" || status=$?
  [ ! -e "$release.unblocked" ] || fail "arm TERM waited on a stalled startup instead of stopping it promptly"
  : > "$release"
  [ "$status" -eq 143 ] || fail "arm did not finish with TERM after a stalled startup (status $status)"
  pass "arm TERM stops a startup watcher that never becomes cleanup-ready"
}

test_arm_starts_and_self_heals() {
  # Arming with no confirmable watcher must FORK one and confirm it live + fresh
  # before reporting 'started' - whether the lock is empty (clean start) or held
  # by a dead pid with a fresh-looking leftover beacon (self-heal). It must never
  # report 'healthy' off a dead pid. One row per pre-state, one assertion block.
  local row dir state fakebin armout armpid lock_pid dead_pid
  for row in clean dead-pid; do
    dir=$(make_case "arm-$row")
    state="$dir/state"
    fakebin="$dir/fakebin"
    armout="$dir/arm.out"
    dead_pid=
    if [ "$row" = dead-pid ]; then
      dead_pid=999999
      while kill -0 "$dead_pid" 2>/dev/null; do dead_pid=$((dead_pid + 1)); done
      mkdir "$state/.watch.lock"
      printf '%s\n' "$dead_pid" > "$state/.watch.lock/pid"
      printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
      printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
      printf '%s\n' "dead watcher identity" > "$state/.watch.lock/pid-identity"
      touch "$state/.last-watcher-beat"
    fi
    PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
    armpid=$!
    if [ "$row" = dead-pid ]; then
      wait_owned_exit "$armpid" "$armout" || true
      grep -F 'check: rearm-resurface' "$armout" >/dev/null \
        || fail "arm reclaimed dead-pid lock without surfacing recovery: $(cat "$armout")"
      continue
    fi
    fm_test_wait_until --while-alive "$armpid" --progress-file "$armout" -- grep -qF 'watcher: started pid=' "$armout" \
      || fail "arm ($row) did not report a started watcher"
    ! grep -qE 'watcher: (healthy|attached)' "$armout" || fail "arm ($row) wrongly reported attached/healthy instead of starting a fresh watcher"
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    # The 'started' line prints only after the fresh watcher passed (live pid +
    # fresh beacon), so it doubles as proof the beacon was confirmed fresh.
    grep -F "watcher: started pid=$lock_pid (beacon fresh)" "$armout" >/dev/null \
      || fail "arm ($row) started line did not name the confirmed live watcher (lock '$lock_pid')"
    kill -0 "$lock_pid" 2>/dev/null || fail "arm ($row) confirmed-started watcher is not actually alive"
    kill "$armpid" "$lock_pid" 2>/dev/null || true
    wait "$armpid" 2>/dev/null || true
  done
  pass "arm starts cleanly and resurfaces recovery after a dead-pid lock"
}

test_arm_hup_cleans_child_and_temp_output() {
  local dir state fakebin armout armpid lock_pid status
  dir=$(make_case arm-hup-cleanup)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_wait_until --while-alive "$armpid" --progress-file "$armout" -- grep -qF 'watcher: started pid=' "$armout" \
    || fail "arm did not start before HUP cleanup check"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  kill -HUP "$armpid" 2>/dev/null || fail "could not send HUP to arm"
  wait_owned_exit "$armpid" "$armout"
  status=$?
  [ "$status" -eq 129 ] || fail "arm did not exit with HUP status (got $status)"
  fm_test_wait_until --while-alive "$lock_pid" -- pid_gone "$lock_pid" || fail "HUP cleanup left watcher child running"
  ! ls "$state"/.watch-arm-output.* >/dev/null 2>&1 || fail "HUP cleanup left temp output behind"
  pass "arm cleans child watcher and temp output on HUP"
}

test_arm_propagates_immediate_wake_before_confirmation() {
  local dir state fakebin armout drain_out check_file rc
  dir=$(make_case arm-immediate-wake)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  drain_out="$dir/drain.out"
  check_file="$state/task.check.sh"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'merged: https://example.test/pr/7\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register immediate-wake custom check"
  rc=0
  # This case asserts wake propagation, not the confirmation deadline, and its
  # child must also run the registered check before exiting: measured at 1.9-2.3s
  # idle but 9.1-13.1s at 3x CPU oversubscription, against an 11s production
  # budget. An explicit budget takes the deadline out of the assertion and costs
  # nothing on a passing run, because the arm returns as soon as the child
  # settles (issue #2844).
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=0 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=60 "$WATCH_ARM" > "$armout" || rc=$?
  [ "$rc" -eq 0 ] || fail "arm returned non-zero for an immediate wake (status $rc): $(cat "$armout")"
  grep -F "check: $check_file: merged: https://example.test/pr/7" "$armout" >/dev/null || fail "arm did not propagate the immediate check wake"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm printed FAILED after a valid immediate wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after immediate arm wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F "$check_file" | grep -F 'merged: https://example.test/pr/7' >/dev/null || fail "immediate check wake was not queued"
  pass "arm propagates an immediate watcher wake before confirmation"
}

test_arm_waits_for_peer_beacon_after_child_stands_down() {
  local dir state fakebin armout peer identity armpid status
  dir=$(make_case arm-peer-startup-race)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  sleep 300 &
  peer=$!
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$peer") || fail "could not identify peer pid"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$peer" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  # Same budget contract as the self-eviction case: the owned child's real
  # startup and stand-down happen inside the arm's confirmation window, so the
  # window stays production-sized (issue #2844).
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_ATTACH_POLL=0.1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  # Synchronize on the owned child declining the live peer lock before making
  # the peer healthy. Sleeping for the same budget the arm spends made this
  # regression fixture race the confirmation deadline under full-suite load,
  # rather than testing the intended successor-handshake boundary.
  # shellcheck disable=SC2016 # The probe expands its own arguments when it runs.
  fm_test_wait_until --while-alive "$armpid" -- bash -c 'grep -qF "$1" "$2"/.watch-arm-output.*' _ "watcher: already running pid $peer" "$state" \
    || fail "arm child did not stand down behind the peer watcher"
  touch "$state/.last-watcher-beat"
  fm_test_wait_until --while-alive "$armpid" --progress-file "$armout" -- grep -qF "watcher: attached pid=$peer" "$armout" \
    || fail "arm did not wait for and attach to the peer watcher: $(cat "$armout")"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm falsely reported FAILED during peer startup race"
  is_live_non_zombie "$armpid" || fail "arm exited while the peer was still healthy"
  # After the peer dies without a successor, the attached arm must fail loudly.
  kill "$peer" 2>/dev/null || true
  wait "$peer" 2>/dev/null || true
  wait_owned_exit "$armpid" "$armout"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "attached arm did not fail after peer died (status $status): $(cat "$armout")"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "peer-attached arm did not emit the typed cycle-end failure"
  pass "arm attaches to a peer watcher after child stands down and surfaces a missing successor"
}

test_arm_fails_loud_when_no_fresh_watcher_confirmable() {
  local dir state fakebin armout live armpid status
  dir=$(make_case arm-failed-stale)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  sleep 300 &
  live=$!
  # A live process holds the lock but is NOT a confirmable watcher (no identity),
  # and the beacon is stale. The fresh child cannot steal a LIVE lock, so no
  # watcher can ever be confirmed - the honest answer is FAILED, not healthy.
  mkdir "$state/.watch.lock"
  printf '%s\n' "$live" > "$state/.watch.lock/pid"
  touch -t 200001010000 "$state/.last-watcher-beat"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=3 "$WATCH_ARM" > "$armout" &
  armpid=$!
  wait_owned_exit "$armpid" "$armout"
  status=$?
  [ "$status" -ne 124 ] || fail "arm never returned for an unconfirmable watcher"
  [ "$status" -ne 0 ] || fail "arm exited zero when no fresh watcher could be confirmed"
  grep -F 'watcher: FAILED' "$armout" >/dev/null || fail "arm did not print a typed FAILED line"
  ! grep -qE 'watcher: (healthy|attached)' "$armout" || fail "arm reported attached/healthy off a stale beacon"
  ! grep -qF 'watcher: started' "$armout" || fail "arm falsely reported started"
  is_live_non_zombie "$live" || fail "arm killed the unrelated live lock holder"
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "arm reports FAILED and exits non-zero when no fresh watcher can be confirmed"
}

test_cycle_exit_ledger_links_successor_and_stays_bounded() {
  local dir state fakebin armout check_file first_arm successor_arm successor_pid size iteration
  dir=$(make_case cycle-ledger)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/first-arm.out"
  check_file="$state/task.check.sh"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'done: synthetic cycle\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register cycle-ledger check"

  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=0 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  first_arm=$!
  wait "$first_arm" || fail "first ledger cycle did not surface its actionable wake"
  grep -q "arm_pid=$first_arm.*reason=actionable-check.*successor=none" "$state/.watch-cycle-exits.log" \
    || fail "first ledger record omitted its actionable classification"
  drain_and_ack "$state" || fail "first ledger wake handling acknowledgement failed"

  rm -f "$check_file" "$state/task.check-trust"
  armout="$dir/successor-arm.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WATCH_PREDECESSOR_ARM_PID="$first_arm" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  successor_arm=$!
  fm_test_wait_until --while-alive "$successor_arm" --progress-file "$armout" -- grep -qF 'watcher: started pid=' "$armout"
  successor_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$successor_pid" "$armout" || fail "successor ledger cycle did not start"
  grep -q "arm_pid=$first_arm.*successor=started:$successor_pid" "$state/.watch-cycle-exits.log" \
    || fail "predecessor ledger record was not linked to its verified successor"
  kill -HUP "$successor_arm" 2>/dev/null || true
  wait "$successor_arm" 2>/dev/null || true
  # The forced interruption is a watcher-down interval. Consume the prior
  # delivered wake before beginning independent ledger cycles, just as the
  # recovery handling turn does, so this fixture does not intentionally carry a
  # durable wake into the next arm.
  drain_and_ack "$state" || fail "recovery drain after forced arm interruption failed"

  # Produce enough short cycles to cross a deliberately small cap. The cap is
  # applied by the arm layer itself and keeps only complete ledger records.
  iteration=0
  while [ "$iteration" -lt 6 ]; do  # fixed-wait: pacing - six ledger cycles, each awaited by outcome
    armout="$dir/bounded-$iteration.out"
    PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WATCH_CYCLE_LOG_MAX_BYTES=1400 FM_WATCH_CYCLE_LOG_KEEP_LINES=2 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
    successor_arm=$!
    fm_test_wait_until --while-alive "$successor_arm" --progress-file "$armout" -- grep -qF 'watcher: started pid=' "$armout" \
      || fail "bounded ledger cycle $iteration did not start"
    kill -HUP "$successor_arm" 2>/dev/null || true
    wait "$successor_arm" 2>/dev/null || true
    drain_and_ack "$state" \
      || fail "recovery drain after bounded ledger cycle $iteration failed"
    iteration=$((iteration + 1))
  done
  size=$(wc -c < "$state/.watch-cycle-exits.log" | tr -d '[:space:]')
  [ "$size" -le 1400 ] || fail "cycle ledger exceeded its configured cap ($size bytes)"
  ! grep -v '^arm_pid=.*watcher_pid=.*started_at=.*ended_at=.*exit_code=.*signal=.*reason=.*beacon_age=.*lock_before=.*lock_after=.*successor=' "$state/.watch-cycle-exits.log" | grep . >/dev/null \
    || fail "bounded lifecycle ledger contains a partial or malformed record"
  pass "cycle-exit ledger links a verified successor and remains size-capped"
}

test_stopped_watcher_is_live_but_stale_then_exit_is_classified() {
  local dir state fakebin armout armpid watcher_pid status real_touch
  dir=$(make_case stopped-watcher)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  real_touch=$(command -v touch)
  # SIGSTOP of the watcher alone cannot stop an already-forked touch child.
  # Stop from that child after its write, before the parent can fork another,
  # so no in-flight beacon write can undo the test's subsequent backdate.
  cat > "$fakebin/touch" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 1 ] && [ "$1" = "$FM_STATE_OVERRIDE/.last-watcher-beat" ]; then
  IFS= read -r holder < "$FM_STATE_OVERRIDE/.watch.lock/pid" || exit 1
  if [ "$PPID" = "$holder" ] && [ ! -e "$FM_STATE_OVERRIDE/beacon-writer-stopped" ]; then
    "$FM_TEST_REAL_TOUCH" "$@" || exit "$?"
    kill -STOP "$PPID" || exit 1
    printf '%s\n' "$PPID" > "$FM_STATE_OVERRIDE/beacon-writer-stopped"
    exit 0
  fi
fi
exec "$FM_TEST_REAL_TOUCH" "$@"
SH
  chmod +x "$fakebin/touch"
  PATH="$fakebin:$PATH" FM_TEST_REAL_TOUCH="$real_touch" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  armpid=$!
  # shellcheck disable=SC2016 # The probe expands its own arguments when it runs.
  fm_test_wait_until --while-alive "$armpid" --progress-file "$armout" --progress-file "$state/beacon-writer-stopped" \
    -- bash -c 'grep -qF "watcher: started pid=" "$1" && [ -s "$2" ]' _ "$armout" "$state/beacon-writer-stopped"
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$watcher_pid" "$armout" || fail "load counterfactual watcher did not start"
  [ "$(cat "$state/beacon-writer-stopped" 2>/dev/null || true)" = "$watcher_pid" ] \
    || fail "watcher was not stopped after its beacon write completed"

  kill -STOP "$watcher_pid" 2>/dev/null || fail "could not SIGSTOP watcher"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_watcher_healthy "$2" "$3" 300 "$4"' _ "$LIB" "$state" "$WATCH" "$dir" \
    || fail "stopped watcher with a fresh beacon was not classified healthy"
  touch -t 200001010000 "$state/.last-watcher-beat"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_alive "$2"' _ "$LIB" "$watcher_pid" \
    || fail "SIGSTOP watcher was not classified as a live pid"
  if FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_watcher_healthy "$2" "$3" 300 "$4"' _ "$LIB" "$state" "$WATCH" "$dir"; then
    fail "SIGSTOP watcher with a stale beacon was classified healthy"
  fi

  kill -CONT "$watcher_pid" 2>/dev/null || true
  kill -TERM "$watcher_pid" 2>/dev/null || true
  wait_owned_exit "$armpid" "$armout"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "terminated stopped-watcher cycle did not surface nonzero (status $status)"
  grep -Eq 'reason=(nonzero-exit|signal-exit)' "$state/.watch-cycle-exits.log" \
    || fail "terminated watcher exit was not classified in the lifecycle ledger"
  pass "SIGSTOP distinguishes live PID from stale beacon and termination records the exit class"
}

test_pid_identity_is_locale_invariant() {
  # The portable fallback records its process identity under one locale, then
  # arm/guard/turn-end re-read it under the machine's ambient locale. ps's lstart
  # date format follows LC_TIME, so an unpinned read on a non-C locale (e.g. ko_KR)
  # would reject a genuinely live watcher. The fallback pins LC_ALL=C inside
  # fm_pid_identity, so its output must be byte-identical regardless of the caller's
  # exported LC_ALL/LC_TIME. This stays deterministic on CI even where an alternate
  # locale like ko_KR.UTF-8 is not installed (the equality then holds trivially).
  local live no_proc fakebin locale_log baseline via_lc_all via_lc_time
  local real_first real_second observed
  sleep 300 &
  live=$!
  no_proc="$TMP_ROOT/no-proc"
  fakebin="$TMP_ROOT/locale-ps"
  locale_log="$TMP_ROOT/locale-ps.observed"
  mkdir -p "$fakebin"
  : > "$locale_log"
  # The stub renders lstart through date under whatever locale it inherits, so its
  # output really does change when the caller's locale leaks through. Dropping the
  # LC_ALL=C pin in fm_pid_identity therefore breaks the equality assertions below
  # on any host with a second locale installed, and the recorded LC_ALL below keeps
  # the pin asserted even where ko_KR.UTF-8 is missing and date falls back to C.
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${LC_ALL-<unset>}" >> "$FAKE_PS_LOCALE_LOG"
stamp=$(date -d @1784094040 '+%a %b %e %H:%M:%S %Y' 2>/dev/null) \
  || stamp=$(date -r 1784094040 '+%a %b %e %H:%M:%S %Y' 2>/dev/null) \
  || stamp='Mon Jul 28 20:00:00 2026'
printf '%s sleep 300\n' "$stamp"
SH
  chmod +x "$fakebin/ps"
  baseline=$(PATH="$fakebin:$PATH" FAKE_PS_LOCALE_LOG="$locale_log" FM_PROC_ROOT_OVERRIDE="$no_proc" LC_ALL=C bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  via_lc_all=$(PATH="$fakebin:$PATH" FAKE_PS_LOCALE_LOG="$locale_log" FM_PROC_ROOT_OVERRIDE="$no_proc" LC_ALL=ko_KR.UTF-8 bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  via_lc_time=$(PATH="$fakebin:$PATH" FAKE_PS_LOCALE_LOG="$locale_log" FM_PROC_ROOT_OVERRIDE="$no_proc" LC_TIME=ko_KR.UTF-8 bash -c 'unset LC_ALL; . "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  # Keep the real ps fallback exercised wherever it supports the portable -o fields.
  real_first=
  real_second=
  if LC_ALL=C ps -p "$live" -o lstart= -o command= >/dev/null 2>&1; then
    real_first=$(FM_PROC_ROOT_OVERRIDE="$no_proc" LC_ALL=C bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
    real_second=$(FM_PROC_ROOT_OVERRIDE="$no_proc" LC_TIME=ko_KR.UTF-8 bash -c 'unset LC_ALL; . "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  fi
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  [ -n "$baseline" ] || fail "fm_pid_identity produced no baseline identity under LC_ALL=C"
  [ "$via_lc_all" = "$baseline" ] || fail "fm_pid_identity varied with exported LC_ALL (got '$via_lc_all', want '$baseline')"
  [ "$via_lc_time" = "$baseline" ] || fail "fm_pid_identity varied with exported LC_TIME (got '$via_lc_time', want '$baseline')"
  while read -r observed; do
    [ "$observed" = C ] || fail "fm_pid_identity invoked ps without pinning LC_ALL=C (saw '$observed')"
  done < "$locale_log"
  if [ -n "$real_first" ]; then
    [ "$real_second" = "$real_first" ] \
      || fail "real ps fallback varied with exported LC_TIME (got '$real_second', want '$real_first')"
    pass "fm_pid_identity real ps fallback is locale-invariant"
  else
    pass "real ps fallback locale check skipped where ps -o lstart= is unsupported"
  fi
  pass "fm_pid_identity is locale-invariant across LC_ALL/LC_TIME"
}

test_pid_identity_is_terminal_width_invariant() {
  # The portable fallback records its identity from a wide shell (the arm or
  # watcher process) but re-reads it inside a narrow-COLUMNS hook, where ps cuts
  # the command column to the ambient width unless the fallback pins COLUMNS wide.
  # A truncated command then never equals the recorded one and every fleet command
  # is denied (issue #799). A long sleep argument makes the cut visible on GNU and
  # BSD ps alike, so both readings must be byte-identical and carry the whole command.
  local live no_proc narrow wide
  local long_arg=300.0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000
  no_proc="$TMP_ROOT/no-width-proc"
  if ! LC_ALL=C ps -p "$$" -o lstart= -o command= >/dev/null 2>&1; then
    pass "terminal-width check skipped where ps -o lstart= is unsupported"
    return
  fi
  sleep "$long_arg" &
  live=$!
  narrow=$(COLUMNS=20 FM_PROC_ROOT_OVERRIDE="$no_proc" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  wide=$(COLUMNS=1000 FM_PROC_ROOT_OVERRIDE="$no_proc" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  [ -n "$wide" ] || fail "fm_pid_identity produced no identity under a wide COLUMNS"
  case "$wide" in
    *"sleep $long_arg"*) ;;
    *) fail "fm_pid_identity dropped the full command under a wide COLUMNS (got '$wide')" ;;
  esac
  [ "$narrow" = "$wide" ] || fail "fm_pid_identity varied with COLUMNS (narrow '$narrow', wide '$wide')"
  pass "fm_pid_identity ps fallback is terminal-width-invariant"
}

write_fake_proc_identity() {
  local proc_root=$1 pid=$2 starttime=$3
  mkdir -p "$proc_root/$pid"
  printf '%s\n' "$pid (watcher ) with spaces) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 $starttime 20 21 22" > "$proc_root/$pid/stat"
  printf 'bash\0/path with spaces/fm-watch.sh\0--flag\0' > "$proc_root/$pid/cmdline"
}

test_proc_pid_identity_ignores_wall_clock_and_detects_pid_reuse() {
  local dir state proc_root pid identity_key before after_time_jump after_pid_reuse
  dir=$(make_case proc-pid-identity)
  state="$dir/state"
  proc_root="$dir/proc"
  pid=4242
  identity_key=proc-starttime
  [ "$(uname)" != Linux ] || identity_key=linux-starttime
  mkdir -p "$proc_root"
  printf 'btime 1784094040\n' > "$proc_root/stat"
  write_fake_proc_identity "$proc_root" "$pid" 987654

  before=$(FM_PROC_ROOT_OVERRIDE="$proc_root" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") \
    || fail "could not read initial fake Linux process identity"
  printf 'btime 1784094016\n' > "$proc_root/stat"
  after_time_jump=$(FM_PROC_ROOT_OVERRIDE="$proc_root" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") \
    || fail "could not re-read fake Linux process identity after btime change"

  [ "$after_time_jump" = "$before" ] \
    || fail "/proc process identity changed with btime (before '$before', after '$after_time_jump')"
  [ "$before" = "$identity_key=987654 cmdline-hex=62617368002f706174682077697468207370616365732f666d2d77617463682e7368002d2d666c616700" ] \
    || fail "/proc process identity did not combine parsed starttime field 22 with the full cmdline ('$before')"
  pass "/proc process identity ignores simulated btime changes"

  write_fake_proc_identity "$proc_root" "$pid" 987655
  after_pid_reuse=$(FM_PROC_ROOT_OVERRIDE="$proc_root" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") \
    || fail "could not read reused fake /proc pid identity"
  [ "$after_pid_reuse" != "$before" ] || fail "/proc process identity missed changed starttime for reused pid"
  pass "/proc process identity detects pid reuse"
}

test_stale_watch_reclaim_publishes_before_clear() {
  local dir state lockdir rc token
  dir=$(make_case stale-watch-publish-before-clear)
  state="$dir/state"
  lockdir="$state/.watch.lock"
  mkdir -p "$lockdir"
  printf '99999999\n' > "$lockdir/pid"

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_remove_path() {
      if [ "$1" = "$STATE/.watch.lock" ]; then
        kill -KILL "${BASHPID:-$$}"
      fi
      return 1
    }
    fm_lock_try_acquire "$2"
  ' _ "$LIB" "$lockdir" >/dev/null 2>&1
  rc=$?
  [ "$rc" -ne 0 ] || fail "interrupted stale watcher reclaim unexpectedly completed"
  [ -e "$lockdir" ] || [ -L "$lockdir" ] \
    || fail "stale watcher lock cleared before recovery publication boundary"
  token=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_read "$2" || exit 1
    printf "%s\n" "$FM_RECOVERY_MARKER_TOKEN"
  ' _ "$LIB" "$state/.watcher-down") \
    || fail "stale watcher reclaim interruption left no durable recovery evidence"
  case "$token" in
    pending:downtime:*) ;;
    *) fail "stale watcher reclaim published invalid recovery evidence: $token" ;;
  esac

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 1
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" \
    || fail "successor could not reclaim watcher lock after interrupted clear"
  pass "stale watcher reclaim publishes durable recovery evidence before clear"
}

test_msys_pid_identity_uses_proc() {
  local live identity
  case "$(uname)" in
    MSYS*|MINGW*|CYGWIN*) ;;
    *)
      pass "MSYS /proc process identity regression skipped on non-Windows host"
      return
      ;;
  esac
  sleep 300 &
  live=$!
  identity=$(bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  case "$identity" in
    proc-starttime=*" cmdline-hex="*) ;;
    *) fail "MSYS process identity did not use compatible /proc fields ('$identity')" ;;
  esac
  pass "MSYS process identity uses compatible /proc fields"
}

test_lock_alarm_crosses_threshold_during_capture() {
  local dir
  dir=$(make_case lock-alarm-during-capture)
  mkdir -p "$dir/config"
  : > "$dir/config/fleet-ledger"
  fm_test_tree_leash python3 - "$ROOT" "$dir" <<'PY' || fail "capture contention starved a crossing-threshold lock alarm"
import json, os, pathlib, select, signal, subprocess, sys, time
root, home = map(pathlib.Path, sys.argv[1:])
state = home / "state"
lock = state / ".fleet-ledger.lock"
lib = root / "bin/fm-wake-lib.sh"
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_CONFIG_OVERRIDE=str(home / "config"), FM_POLL="1",
           FM_CHECK_INTERVAL="999999", FM_HEARTBEAT="999999",
           PATH=str(home / "fakebin") + os.pathsep + os.environ["PATH"])
holder = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; trap \'fm_lock_release "$2"\' EXIT; echo ready; IFS= read -r _', "_", str(lib), str(lock)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
watcher = None
out, err = home / "watch.out", home / "watch.err"
try:
    assert holder.stdout.readline().strip() == "ready"
    status = state / "task.status"
    status.write_text("working: capture pending through contention\n")
    # Suppress only the unrelated status wake, not the ledger's pending offset.
    subprocess.run(["bash", "-c", '. "$1"; fm_wake_status_mark_current "$2" "$3"', "_", str(lib), str(state), str(status)], env=env, check=True)
    with out.open("w") as stdout, err.open("w") as stderr:
        watcher = subprocess.Popen(["bash", str(root / "bin/fm-watch.sh")], env=env, stdout=stdout, stderr=stderr, start_new_session=True)
    beats = set()
    while True:
        # Before the fix, the real capture registers a waiting acquisition.
        # After the fix, refusal leaves the observer advancing through polls.
        waiting = False
        for receipt in state.glob(".lock-monitor.wait.*"):
            try: fields = receipt.read_text().splitlines()
            except FileNotFoundError: continue
            waiting |= len(fields) >= 2 and fields[1] == str(lock)
        beat = state / ".last-watcher-beat"
        if beat.exists(): beats.add(beat.stat().st_mtime_ns)
        if waiting or len(beats) >= 4: break
        assert watcher.poll() is None, out.read_text() + err.read_text()
        time.sleep(.1)
    assert not (state / ".task.fleet-ledger-offset").exists(), "busy capture consumed pending status"
    assert not (state / "fleet-ledger.jsonl").exists(), "busy capture wrote without the lock"
    assert "check: long-held lock:" not in out.read_text(), "fresh owner alarmed before crossing"
    old = time.time() - 301
    os.utime(lock / "pid", (old, old))
    while True:
        reason = out.read_text()
        if "check: long-held lock:" in reason and str(lock) in reason: break
        assert watcher.poll() is None, reason + err.read_text()
        time.sleep(.1)
    assert f"owner={holder.pid}" in reason, reason
    assert holder.poll() is None and (lock / "pid").read_text().strip() == str(holder.pid), "alarm changed the live owner"
    deferred = subprocess.run(["bash", str(root / "bin/fm-fleet-ledger.sh"), "capture", "--try-lock"], env=env, capture_output=True, text=True)
    assert deferred.returncode == 75 and not deferred.stdout and not deferred.stderr, deferred
    assert watcher.wait() == 0
    holder.stdin.write("release\n"); holder.stdin.flush()
    assert holder.wait() == 0
    subprocess.run(["bash", str(root / "bin/fm-fleet-ledger.sh"), "capture", "--try-lock"], env=env, check=True)
    rows = [json.loads(line) for line in (state / "fleet-ledger.jsonl").read_text().splitlines()]
    assert [(r["event"], r["task"], r["state"], r["text"]) for r in rows] == [("task.status", "task", "working", " capture pending through contention")], rows
finally:
    if holder.poll() is None:
        try: holder.stdin.write("release\n"); holder.stdin.flush()
        except BrokenPipeError: pass
        holder.wait()
    if watcher is not None and watcher.poll() is None:
        os.killpg(watcher.pid, signal.SIGTERM)
        try: watcher.wait(timeout=30)  # fixed-wait: pacing - cleanup escalation only; expiry sends KILL and never decides pass/fail
        except subprocess.TimeoutExpired:
            os.killpg(watcher.pid, signal.SIGKILL)
            watcher.wait()
PY
  pass "a fresh contended ledger owner can cross the alarm threshold without blocking observation or losing pending capture"
}

test_watcher_skips_own_singleton_locks() {
  local dir
  dir=$(make_case lock-alarm-singletons)
  fm_test_tree_leash python3 - "$ROOT" "$dir" <<'PY' || fail "watcher alarmed on a healthy singleton lock"
import os, pathlib, signal, subprocess, sys, time
root, home = map(pathlib.Path, sys.argv[1:])
state = home / "state"
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_CONFIG_OVERRIDE=str(home / "config"), FM_POLL="1",
           FM_CHECK_INTERVAL="999999", FM_HEARTBEAT="999999",
           PATH=str(home / "fakebin") + os.pathsep + os.environ["PATH"])
out, err = home / "watch.out", home / "watch.err"
daemon = subprocess.Popen(["sleep", "300"])
watcher = None
def beats(count):
    seen = set()
    while True:
        beat = state / ".last-watcher-beat"
        if beat.exists(): seen.add(beat.stat().st_mtime_ns)
        if len(seen) >= count: return
        assert watcher.poll() is None, out.read_text() + err.read_text()
        time.sleep(.1)
try:
    singleton = state / ".supervise-daemon.lock"; singleton.mkdir()
    (singleton / "pid").write_text(f"{daemon.pid}\n")
    with out.open("w") as stdout, err.open("w") as stderr:
        watcher = subprocess.Popen(["bash", str(root / "bin/fm-watch.sh")], env=env, stdout=stdout, stderr=stderr, start_new_session=True)
    beats(2)
    old = time.time() - 301
    os.utime(state / ".watch.lock" / "pid", (old, old))
    os.utime(singleton / "pid", (old, old))
    beats(4)
    assert "long-held" not in out.read_text(), out.read_text()
    # A control lock past the same limit still alarms on that very watcher.
    control = state / ".fleet-ledger.lock"; control.mkdir()
    (control / "pid").write_text(f"{daemon.pid}\n")
    os.utime(control / "pid", (old, old))
    assert watcher.wait() == 0, err.read_text()
    reason = out.read_text()
    assert f"lock={control}" in reason or f"lock={control.resolve()}" in reason, reason
    queued = (state / ".wake-queue").read_text()
    assert "long-held" in queued and ".watch.lock" not in queued and ".supervise-daemon.lock" not in queued, queued
finally:
    if watcher is not None and watcher.poll() is None:
        os.killpg(watcher.pid, signal.SIGTERM)
        try: watcher.wait(timeout=30)  # fixed-wait: pacing - cleanup escalation only; expiry sends KILL and never decides pass/fail
        except subprocess.TimeoutExpired:
            os.killpg(watcher.pid, signal.SIGKILL)
            watcher.wait()
    daemon.kill(); daemon.wait()
PY
  pass "a watcher past the alarm limit stays silent about its own and the daemon's singleton locks"
}

test_lock_alarm_while_queue_append_waits() {
  local dir
  dir=$(make_case lock-alarm-queue-wait)
  fm_test_tree_leash python3 - "$ROOT" "$dir" <<'PY' || fail "a blocked queue append starved the long-held lock alarm"
import os, pathlib, select, signal, subprocess, sys, time
root, home = map(pathlib.Path, sys.argv[1:])
state = home / "state"
lock = state / ".wake-queue.lock"
lib = root / "bin/fm-wake-lib.sh"
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_CONFIG_OVERRIDE=str(home / "config"), FM_POLL="1",
           FM_CHECK_INTERVAL="999999", FM_HEARTBEAT="1", FM_HEARTBEAT_MAX="1",
           PATH=str(home / "fakebin") + os.pathsep + os.environ["PATH"])
out, err = home / "watch.out", home / "watch.err"
watcher = holder = None
try:
    with out.open("w") as stdout, err.open("w") as stderr:
        watcher = subprocess.Popen(["bash", str(root / "bin/fm-watch.sh")], env=env, stdout=stdout, stderr=stderr, start_new_session=True)
    seen = set()
    while True:
        beat = state / ".last-watcher-beat"
        if beat.exists(): seen.add(beat.stat().st_mtime_ns)
        if len(seen) >= 2: break
        assert watcher.poll() is None, out.read_text() + err.read_text()
        time.sleep(.1)
    holder = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; trap \'fm_lock_release "$2"\' EXIT; echo ready; IFS= read -r _', "_", str(lib), str(lock)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    assert holder.stdout.readline().strip() == "ready"
    # Away mode makes the next heartbeat append to the held queue.
    (state / ".afk").write_text("away\n")
    while True:
        waiting = False
        for receipt in state.glob(".lock-monitor.wait.*"):
            try: fields = receipt.read_text().splitlines()
            except FileNotFoundError: continue
            waiting |= len(fields) >= 2 and fields[0] == str(watcher.pid) and fields[1] == str(state.resolve() / lock.name)
        if waiting: break
        assert watcher.poll() is None, out.read_text() + err.read_text()
        time.sleep(.1)
    assert "long-held" not in out.read_text(), "fresh queue owner alarmed"
    old = time.time() - 301
    os.utime(lock / "pid", (old, old))
    assert watcher.wait() == 0, err.read_text()
    reason = out.read_text()
    assert "check: long-held lock:" in reason and f"owner={holder.pid}" in reason and "queue=unavailable" in reason, reason
    assert holder.poll() is None and (lock / "pid").read_text().strip() == str(holder.pid), "alarm changed the live queue owner"
    queue = state / ".wake-queue"
    assert not queue.exists() or "heartbeat" not in queue.read_text(), "append bypassed the held lock"
finally:
    if holder is not None and holder.poll() is None:
        try: holder.stdin.write("release\n"); holder.stdin.flush()
        except BrokenPipeError: pass
        holder.wait()
    if watcher is not None and watcher.poll() is None:
        os.killpg(watcher.pid, signal.SIGTERM)
        try: watcher.wait(timeout=30)  # fixed-wait: pacing - cleanup escalation only; expiry sends KILL and never decides pass/fail
        except subprocess.TimeoutExpired:
            os.killpg(watcher.pid, signal.SIGKILL)
            watcher.wait()
PY
  pass "a watcher blocked on a live queue owner still raises the long-held alarm without taking the lock"
}

test_alarm_spills_consumed_append_for_next_watcher() {
  local dir
  dir=$(make_case lock-alarm-spill)
  fm_test_tree_leash python3 - "$ROOT" "$dir" <<'PY' || fail "an alarm exit lost a consumed source's wake"
import os, pathlib, select, signal, subprocess, sys, time
root, home = map(pathlib.Path, sys.argv[1:])
state = home / "state"
lock = state / ".wake-queue.lock"
lib = root / "bin/fm-wake-lib.sh"
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_CONFIG_OVERRIDE=str(home / "config"), FM_POLL="1",
           FM_CHECK_INTERVAL="999999", FM_HEARTBEAT="999999",
           PATH=str(home / "fakebin") + os.pathsep + os.environ["PATH"])
holder = watcher = None
try:
    holder = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; trap \'fm_lock_release "$2"\' EXIT; echo ready; IFS= read -r _', "_", str(lib), str(lock)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    assert holder.stdout.readline().strip() == "ready"
    old = time.time() - 301
    os.utime(lock / "pid", (old, old))
    # The x-poll shape: the source records its event as offered before the
    # watcher appends the wake, so a lost append can never be re-offered.
    source = '. "$1"; FM_LOCK_WAIT_TICK=watch_lock_wait_tick; : > "$STATE/offered"; fm_wake_append check x-mention-1 "check: x mention 1" || exit 1; wake "check: x mention 1"'
    first = subprocess.run(["bash", "-c", source, "_", str(root / "bin/fm-watch.sh")], env=env, capture_output=True, text=True)
    assert first.returncode == 0, first
    assert "check: long-held lock:" in first.stdout and "x mention 1" not in first.stdout, first
    assert (state / "offered").exists()
    spills = sorted(state.glob(".wake-spill.[0-9]*"))
    assert len(spills) == 1 and spills[0].read_text().splitlines() == ["check", "x-mention-1", "check: x mention 1"], spills
    queue = state / ".wake-queue"
    assert not queue.exists() or "x-mention-1" not in queue.read_text(), "append bypassed the held lock"
    holder.stdin.write("release\n"); holder.stdin.flush()
    assert holder.wait() == 0
    with (home / "watch.out").open("w") as stdout, (home / "watch.err").open("w") as stderr:
        watcher = subprocess.Popen(["bash", str(root / "bin/fm-watch.sh")], env=env, stdout=stdout, stderr=stderr, start_new_session=True)
    assert watcher.wait() == 0, (home / "watch.err").read_text()
    assert (home / "watch.out").read_text().strip(), "next watcher did not wake Main"
    assert not list(state.glob(".wake-spill.[0-9]*")), "replayed spill was retained"
    subprocess.run(["bash", "-c", '. "$1"; fm_wake_append check newer "check: newer"', "_", str(lib)], env=env, check=True)
    keys = [line.split("\t")[3] for line in queue.read_text().splitlines()]
    assert keys == ["x-mention-1", "newer"], keys
finally:
    if holder is not None and holder.poll() is None:
        try: holder.stdin.write("release\n"); holder.stdin.flush()
        except BrokenPipeError: pass
        holder.wait()
    if watcher is not None and watcher.poll() is None:
        os.killpg(watcher.pid, signal.SIGTERM)
        watcher.wait()
PY
  pass "an alarm exit spills a consumed source's pending wake and the next watcher queues it first"
}

test_alarm_after_queue_frees_appends_before_after_output() {
  local dir
  dir=$(make_case lock-alarm-freed-queue)
  fm_test_tree_leash python3 - "$ROOT" "$dir" <<'PY' || fail "an alarm wake ran after-output work before the pending append landed"
import os, pathlib, select, subprocess, sys, time
root, home = map(pathlib.Path, sys.argv[1:])
state = home / "state"
lock = state / ".wake-queue.lock"
release = home / "release"
lib = root / "bin/fm-wake-lib.sh"
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_CONFIG_OVERRIDE=str(home / "config"), FM_POLL="1",
           PATH=str(home / "fakebin") + os.pathsep + os.environ["PATH"])
fixture = state / ".fleet-ledger.lock"; fixture.mkdir()
(fixture / "pid").write_text(f"{os.getpid()}\n")
old = time.time() - 301
os.utime(fixture / "pid", (old, old))
holder = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; echo ready; until [ -e "$3" ]; do sleep 0.05; done; fm_lock_release "$2"; IFS= read -r _', "_", str(lib), str(lock), str(release)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
try:
    assert holder.stdout.readline().strip() == "ready"
    # The queue lock frees while the alarm check runs, so the alarm is queued
    # and its ordinary wake reaches the after-output step-commit callback.
    source = """
. "$1"
release=$2
eval "$(declare -f fm_lock_monitor_check | sed '1s/fm_lock_monitor_check/observed_fm_lock_monitor_check/')"
fm_lock_monitor_check() {
  : > "$release"
  while [ -e "$STATE/.wake-queue.lock" ] || [ -L "$STATE/.wake-queue.lock" ]; do sleep 0.05; done
  observed_fm_lock_monitor_check "$@"
}
step_commit_probe() {
  if grep -F x-mention-2 "$STATE/.wake-queue" >/dev/null 2>&1; then echo landed; else echo missing; fi > "$STATE/step-commit"
}
FM_WAKE_AFTER_OUTPUT_ACTION=step_commit_probe
FM_LOCK_WAIT_TICK=watch_lock_wait_tick
fm_wake_append check x-mention-2 "check: x mention 2" || exit 1
wake "check: x mention 2"
"""
    run = subprocess.run(["bash", "-c", source, "_", str(root / "bin/fm-watch.sh"), str(release)], env=env, capture_output=True, text=True)
    assert run.returncode == 0, run
    assert "check: long-held lock:" in run.stdout and fixture.name in run.stdout, run
    assert (state / "step-commit").read_text().strip() == "landed", "step commit ran without the pending append"
    keys = [line.split("\t")[3] for line in (state / ".wake-queue").read_text().splitlines()]
    assert keys.count("x-mention-2") == 1, keys
    assert not list(state.glob(".wake-spill.[0-9]*")), "a landed append was also spilled"
finally:
    release.touch()
    if holder.poll() is None:
        holder.stdin.write("done\n"); holder.stdin.flush()
        holder.wait()
PY
  pass "a queue lock freed during the alarm check lands the pending append before after-output work"
}

test_wake_spill_replay_waits_for_held_queue() {
  fm_test_tree_leash python3 - "$LIB" <<'PY' || fail "spill replay under a held queue lock lost or reordered rows"
import os, pathlib, select, subprocess, sys, tempfile, time
lib = sys.argv[1]
with tempfile.TemporaryDirectory(prefix="fm-wake-spill-") as d:
    state = pathlib.Path(d)
    lock = state / ".wake-queue.lock"
    env = dict(os.environ, FM_HOME=d, FM_STATE_OVERRIDE=d)
    holder = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; trap \'fm_lock_release "$2"\' EXIT; echo ready; IFS= read -r _', "_", lib, str(lock)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    replay = None
    try:
        assert holder.stdout.readline().strip() == "ready"
        settle = '. "$1"; FM_WAKE_PENDING_KIND=check FM_WAKE_PENDING_KEY=$2 FM_WAKE_PENDING_PAYLOAD="check: $2"; fm_wake_pending_settle'
        for key in ("spilled-1", "spilled-2"):
            subprocess.run(["bash", "-c", settle, "_", lib, key], env=env, check=True)
        spills = sorted(state.glob(".wake-spill.[0-9]*"))
        assert [p.read_text().splitlines()[1] for p in spills] == ["spilled-1", "spilled-2"], spills
        replay = subprocess.Popen(["bash", "-c", '. "$1"; fm_wake_spill_replay', "_", lib], env=env)
        time.sleep(1.5)
        assert replay.poll() is None, "replay gave up behind a live holder"
        assert sorted(state.glob(".wake-spill.[0-9]*")) == spills, "replay removed spill files without the lock"
        queue = state / ".wake-queue"
        assert not queue.exists() or not queue.read_text(), "replay appended without the lock"
        holder.stdin.write("release\n"); holder.stdin.flush()
        assert holder.wait() == 0
        assert replay.wait() == 0
        subprocess.run(["bash", "-c", '. "$1"; fm_wake_append check newer "check: newer"', "_", lib], env=env, check=True)
        keys = [line.split("\t")[3] for line in queue.read_text().splitlines()]
        assert keys == ["spilled-1", "spilled-2", "newer"], keys
        assert not list(state.glob(".wake-spill.[0-9]*")), "replayed spill files remained"
    finally:
        if holder.poll() is None:
            holder.stdin.write("release\n"); holder.stdin.flush()
            holder.wait()
        if replay is not None and replay.poll() is None:
            replay.terminate(); replay.wait()
PY
  pass "spilled rows wait for a held queue lock, then replay in order ahead of newer rows"
}

test_alarm_freed_queue_keeps_producer_order() {
  local dir
  dir=$(make_case lock-alarm-freed-order)
  fm_test_tree_leash python3 - "$ROOT" "$dir" <<'PY' || fail "an alarm row overtook the pending append it interrupted"
import os, pathlib, select, subprocess, sys, time
root, home = map(pathlib.Path, sys.argv[1:])
state = home / "state"
lock = state / ".wake-queue.lock"
release = home / "release"
lib = root / "bin/fm-wake-lib.sh"
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_CONFIG_OVERRIDE=str(home / "config"), FM_POLL="1",
           PATH=str(home / "fakebin") + os.pathsep + os.environ["PATH"])
fixture = state / ".fleet-ledger.lock"; fixture.mkdir()
(fixture / "pid").write_text(f"{os.getpid()}\n")
old = time.time() - 301
os.utime(fixture / "pid", (old, old))
holder = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; echo ready; until [ -e "$3" ]; do sleep 0.05; done; fm_lock_release "$2"; IFS= read -r _', "_", str(lib), str(lock), str(release)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
try:
    assert holder.stdout.readline().strip() == "ready"
    source = """
. "$1"
release=$2
eval "$(declare -f fm_lock_monitor_check | sed '1s/fm_lock_monitor_check/observed_fm_lock_monitor_check/')"
fm_lock_monitor_check() {
  : > "$release"
  while [ -e "$STATE/.wake-queue.lock" ] || [ -L "$STATE/.wake-queue.lock" ]; do sleep 0.05; done
  observed_fm_lock_monitor_check "$@"
}
FM_LOCK_WAIT_TICK=watch_lock_wait_tick
fm_wake_append check x-mention-4 "check: x mention 4" || exit 1
wake "check: x mention 4"
"""
    run = subprocess.run(["bash", "-c", source, "_", str(root / "bin/fm-watch.sh"), str(release)], env=env, capture_output=True, text=True)
    assert run.returncode == 0 and "check: long-held lock:" in run.stdout, run
    drained = subprocess.run([str(root / "bin/fm-wake-drain.sh")], env=env, capture_output=True, text=True)
    rows = [line for line in drained.stdout.splitlines() if "\tx-mention-4\t" in line or "\tlong-held-lock-" in line]
    assert len(rows) == 2 and "\tx-mention-4\t" in rows[0], (rows, drained.stdout)
finally:
    release.touch()
    if holder.poll() is None:
        holder.stdin.write("done\n"); holder.stdin.flush()
        holder.wait()
PY
  pass "the drain presents a pending append ahead of the alarm that interrupted its wait"
}

test_alarm_observation_failure_keeps_waiting_append() {
  local dir
  dir=$(make_case lock-alarm-observation-failure)
  fm_test_tree_leash python3 - "$ROOT" "$dir" <<'PY' || fail "an observation failure inside a queue wait lost the pending append"
import os, pathlib, select, subprocess, sys, time
root, home = map(pathlib.Path, sys.argv[1:])
state = home / "state"
lock = state / ".wake-queue.lock"
lib = root / "bin/fm-wake-lib.sh"
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_CONFIG_OVERRIDE=str(home / "config"), FM_POLL="1",
           PATH=str(home / "fakebin") + os.pathsep + os.environ["PATH"])
# A file where the diagnostic index directory belongs makes every check fail.
(state / ".lock-monitor").write_text("not a directory\n")
release = home / "release"
holder = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; echo ready; until [ -e "$3" ]; do sleep 0.05; done; fm_lock_release "$2"', "_", str(lib), str(lock), str(release)], env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
try:
    assert holder.stdout.readline().strip() == "ready"
    source = '. "$1"; FM_LOCK_WAIT_TICK=watch_lock_wait_tick; : > "$STATE/offered"; fm_wake_append check x-mention-3 "check: x mention 3" || exit 1; wake "check: x mention 3"'
    out, err = home / "source.out", home / "source.err"
    with out.open("w") as stdout, err.open("w") as stderr:
        source_run = subprocess.Popen(["bash", "-c", source, "_", str(root / "bin/fm-watch.sh")], env=env, stdout=stdout, stderr=stderr, text=True)
    # Release only after the injected observation failure ran inside the wait.
    while True:
        if "long-held lock observation failed" in err.read_text(): break
        assert source_run.poll() is None, err.read_text()
        time.sleep(.1)
    release.touch()
    source_run.wait()
    run = subprocess.CompletedProcess(source_run.args, source_run.returncode, out.read_text(), err.read_text())
    assert run.returncode == 0 and "check: x mention 3" in run.stdout, run
    assert "long-held lock observation failed" in run.stderr, run
    keys = [line.split("\t")[3] for line in (state / ".wake-queue").read_text().splitlines()]
    assert keys == ["x-mention-3"], keys
finally:
    release.touch()
    holder.wait()
PY
  pass "a failed lock observation inside a queue wait keeps waiting and lands the pending append"
}

test_startup_queue_wait_alarm_releases_with_downtime() {
  local dir
  dir=$(make_case lock-alarm-startup-wait)
  fm_test_tree_leash python3 - "$ROOT" "$dir" <<'PY' || fail "a delivered startup alarm left the watcher lock without downtime"
import os, pathlib, select, signal, subprocess, sys, time
root, home = map(pathlib.Path, sys.argv[1:])
state = home / "state"
lock = state / ".wake-queue.lock"
lib = root / "bin/fm-wake-lib.sh"
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_CONFIG_OVERRIDE=str(home / "config"), FM_POLL="1",
           FM_CHECK_INTERVAL="999999", FM_HEARTBEAT="999999",
           PATH=str(home / "fakebin") + os.pathsep + os.environ["PATH"])
holder = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; trap \'fm_lock_release "$2"\' EXIT; echo ready; IFS= read -r _', "_", str(lib), str(lock)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
watcher = None
try:
    assert holder.stdout.readline().strip() == "ready"
    with (home / "watch.out").open("w") as stdout, (home / "watch.err").open("w") as stderr:
        watcher = subprocess.Popen(["bash", str(root / "bin/fm-watch.sh")], env=env, stdout=stdout, stderr=stderr, start_new_session=True)
    # Startup recovery waits on the fresh queue owner before the poll loop.
    while True:
        waiting = False
        for receipt in state.glob(".lock-monitor.wait.*"):
            try: fields = receipt.read_text().splitlines()
            except FileNotFoundError: continue
            waiting |= len(fields) >= 2 and fields[0] == str(watcher.pid) and fields[1] == str(state.resolve() / lock.name)
        if waiting: break
        assert watcher.poll() is None, (home / "watch.out").read_text() + (home / "watch.err").read_text()
        time.sleep(.1)
    assert not (state / ".last-watcher-beat").exists(), "watcher reached its poll loop before the startup wait"
    assert not (state / ".watcher-down").exists(), "downtime existed before the alarm"
    old = time.time() - 301
    os.utime(lock / "pid", (old, old))
    assert watcher.wait() == 0, (home / "watch.err").read_text()
    assert "check: long-held lock:" in (home / "watch.out").read_text()
    assert not (state / ".watch.lock").exists() and not (state / ".watch.lock").is_symlink(), "delivered startup alarm retained the watcher lock"
    assert (state / ".watcher-down").exists(), "delivered startup alarm did not publish downtime"
    assert holder.poll() is None and (lock / "pid").read_text().strip() == str(holder.pid), "alarm changed the live queue owner"
finally:
    if holder.poll() is None:
        try: holder.stdin.write("release\n"); holder.stdin.flush()
        except BrokenPipeError: pass
        holder.wait()
    if watcher is not None and watcher.poll() is None:
        os.killpg(watcher.pid, signal.SIGTERM)
        watcher.wait()
PY
  pass "an alarm delivered during a startup queue wait publishes downtime and releases the watcher lock"
}

test_lock_alarm_project_and_control_limits() {
  fm_test_tree_leash python3 - "$LIB" <<'PY' || fail "project or control lock alarm limits failed"
import os, pathlib, signal, subprocess, sys, tempfile, time
lib = sys.argv[1]
dead = subprocess.Popen(["true"]); dead.wait()
zombie = subprocess.Popen(["sleep", "300"]); zombie.send_signal(signal.SIGKILL)
while True:
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(zombie.pid)], capture_output=True, text=True).stdout.strip()
    if state.startswith("Z"): break
    time.sleep(.05)
exec(open(pathlib.Path(lib).resolve().parents[1] / "tests" / "lock-waiter-fixture.py").read())
cases = [
    (".treehouse-project-abc.lock", os.getpid(), 2246, False),
    (".treehouse-project-abc.lock", os.getpid(), 301, False),
    (".fm-lease-command-task-1.lock", os.getpid(), 301, False),
    (".fm-lease-command-task-1.lock", zombie.pid, 5, True),
    (".treehouse-project-abc.lock", dead.pid, 5, True),
    (".treehouse-project-abc.lock", zombie.pid, 5, True),
    (".control-task-1.lock", os.getpid(), 5, False),
    (".control-task-1.lock", os.getpid(), 1347601, False),
    (".control-task-1.lock", dead.pid, 5, True),
    (".control-task-1.lock", zombie.pid, 5, True),
]
try:
    for name, pid, age, alarms in cases:
        with tempfile.TemporaryDirectory(prefix="fm-lock-limits-") as d:
            lock = pathlib.Path(d, name); lock.mkdir()
            (lock / "pid").write_text(f"{pid}\n")
            old = time.time() - age
            os.utime(lock / "pid", (old, old))
            env = dict(os.environ, FM_HOME=d, FM_STATE_OVERRIDE=d)
            with (blocked_waiter(lock, lib, env) if alarms else contextlib.nullcontext()):
                subprocess.run(["bash", "-c", '. "$1"; fm_lock_monitor_check && fm_lock_monitor_check', "_", lib], env=env, check=True)
            queue = pathlib.Path(d, ".wake-queue")
            rows = queue.read_text().splitlines() if queue.exists() else []
            assert len(rows) == (1 if alarms else 0), (name, pid, age, rows)
            if alarms:
                assert f"owner={pid}" in rows[0], rows
                assert pid != zombie.pid or "state=Z" in rows[0], rows
            assert (lock / "pid").read_text().strip() == str(pid), "alarm changed the owner"
finally:
    zombie.wait()
PY
  pass "only measured locks alarm on age; other locks alarm on a dead or zombie owner blocking a live waiter"
}

test_pid_alive_reads_proc_state_without_ps() {
  local dir
  dir=$(make_case pid-alive-proc)
  mkdir -p "$dir/proc/$$"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_PROC_ROOT_OVERRIDE="$dir/proc" bash -c '
    . "$1"
    stat=$2/proc/$3/stat calls=$2/ps-calls
    ps() { printf x >> "$calls"; return 1; }
    printf "%s (odd) name) Z 1 2 3\n" "$3" > "$stat"
    fm_pid_alive "$3" && exit 10
    printf "%s (odd) name) S 1 2 3\n" "$3" > "$stat"
    fm_pid_alive "$3" || exit 11
    [ ! -e "$calls" ] || exit 12
    rm -f "$stat"
    fm_pid_alive "$3" || exit 13
    [ -s "$calls" ] || exit 14
  ' _ "$LIB" "$dir" "$$" || fail "fm_pid_alive did not classify /proc state without ps (rc=$?)"
  pass "a readable /proc stat classifies zombies without ps; without it the ps fallback keeps a live verdict"
}

test_pid_alive_reads_multiline_proc_comm() {
  local dir
  dir=$(make_case pid-alive-multiline-proc)
  mkdir -p "$dir/proc/$$"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_PROC_ROOT_OVERRIDE="$dir/proc" bash -c '
    . "$1"
    stat=$2/proc/$3/stat calls=$2/ps-calls
    ps() { printf x >> "$calls"; return 1; }
    printf "%s (worker) S 1\nname) Z 1 2 3\n" "$3" > "$stat"
    fm_pid_alive "$3" && exit 10
    printf "%s (worker) Z 1\nname) S 1 2 3\n" "$3" > "$stat"
    fm_pid_alive "$3" || exit 11
    printf "%s (worker)\nname) Z 1 2 3" "$3" > "$stat"
    fm_pid_alive "$3" && exit 12
    : > "$stat"
    fm_pid_alive "$3" || exit 13
    printf "%s (unterminated\nname" "$3" > "$stat"
    fm_pid_alive "$3" || exit 14
    [ ! -e "$calls" ] || exit 15
  ' _ "$LIB" "$dir" "$$" || fail "fm_pid_alive misclassified a multiline /proc comm (rc=$?)"
  pass "multiline /proc comm uses the state after the last closing parenthesis and keeps unreadable state alive"
}

test_dead_owner_alarm_names_its_trigger() {
  fm_test_tree_leash python3 - "$LIB" <<'PY' || fail "dead-owner alarm did not name its proven verdict"
import os, pathlib, signal, subprocess, sys, tempfile, time
lib = sys.argv[1]
reaped = subprocess.Popen(["true"]); reaped.wait()
zombie = subprocess.Popen(["sleep", "300"]); zombie.send_signal(signal.SIGKILL)
while True:
    if subprocess.run(["ps", "-o", "stat=", "-p", str(zombie.pid)], capture_output=True, text=True).stdout.strip().startswith("Z"): break
    time.sleep(.05)
check = '. "$1"; fm_lock_monitor_check'
unreadable_ps = '. "$1"; fixture_owner_pid=$2; ps() { case " $* " in *" $fixture_owner_pid "*) return 1 ;; esac; command ps "$@"; }; fm_lock_monitor_check'
exec(open(pathlib.Path(lib).resolve().parents[1] / "tests" / "lock-waiter-fixture.py").read())
def observe(name, pid, age, code, waiter=False):
    with tempfile.TemporaryDirectory(prefix="fm-dead-owner-") as d:
        lock = pathlib.Path(d, name); lock.mkdir()
        (lock / "pid").write_text(f"{pid}\n")
        old = time.time() - age
        os.utime(lock / "pid", (old, old))
        env = dict(os.environ, FM_HOME=d, FM_STATE_OVERRIDE=d, FM_PROC_ROOT_OVERRIDE=os.path.join(d, "missing-proc"))
        with (blocked_waiter(lock, lib, env) if waiter else contextlib.nullcontext()):
            for _ in range(2 if waiter else 1):
                subprocess.run(["bash", "-c", code, "_", lib, str(pid)], env=env, check=True)
        queue = pathlib.Path(d, ".wake-queue")
        return queue.read_text().splitlines() if queue.exists() else []
try:
    rows = observe(".control-task-3.lock", reaped.pid, 5, check, waiter=True)
    assert len(rows) == 1 and f"owner={reaped.pid} state=dead " in rows[0] and rows[0].endswith(" trigger=dead-owner"), rows
    rows = observe(".control-task-3.lock", zombie.pid, 5, check, waiter=True)
    assert len(rows) == 1 and " state=Z" in rows[0] and rows[0].endswith(" trigger=dead-owner"), rows
    # Unreadable ps keeps a live owner alive: no dead-owner verdict at all.
    assert observe(".control-task-3.lock", os.getpid(), 5, unreadable_ps, waiter=True) == [], "unreadable ps reported a live owner dead"
    # A measured lock past its age limit keeps its age text; ps failure stays unknown.
    rows = observe(".fleet-ledger.lock", os.getpid(), 301, unreadable_ps)
    assert len(rows) == 1 and " state=unknown " in rows[0] and "trigger=" not in rows[0], rows
finally:
    zombie.wait()
PY
  pass "dead-owner alarms say trigger=dead-owner and state=dead or Z; unreadable ps never claims death"
}

test_dead_owner_alarm_requires_blocked_waiter() {
  fm_test_tree_leash python3 - "$LIB" <<'PY' || fail "dead-owner alarm did not follow its blocked-waiter rule"
import os, pathlib, signal, subprocess, sys, tempfile, time
lib = sys.argv[1]
dead = subprocess.Popen(["true"]); dead.wait()
zombie = subprocess.Popen(["sleep", "300"]); zombie.send_signal(signal.SIGKILL)
while True:
    if subprocess.run(["ps", "-o", "stat=", "-p", str(zombie.pid)], capture_output=True, text=True).stdout.strip().startswith("Z"): break
    time.sleep(.05)
exec(open(pathlib.Path(lib).resolve().parents[1] / "tests" / "lock-waiter-fixture.py").read())
try:
    for pid, waiter in ((dead.pid, False), (zombie.pid, True)):
        with tempfile.TemporaryDirectory(prefix="fm-dead-owner-waiter-") as d:
            lock = pathlib.Path(d, ".secondmate-liveness-sm1.lock"); lock.mkdir()
            (lock / "pid").write_text(f"{pid}\n")
            env = dict(os.environ, FM_HOME=d, FM_STATE_OVERRIDE=d)
            with (blocked_waiter(lock, lib, env) if waiter else contextlib.nullcontext()):
                subprocess.run(["bash", "-c", '. "$1"; fm_lock_monitor_check; fm_lock_monitor_check', "_", lib], env=env, check=True)
                assert (lock / "pid").read_text().strip() == str(pid), "the observer reclaimed the lock"
            queue = pathlib.Path(d, ".wake-queue")
            rows = queue.read_text().splitlines() if queue.exists() else []
            if waiter:
                assert len(rows) == 1 and " state=Z" in rows[0] and " waiters=1 " in rows[0] and rows[0].endswith(" trigger=dead-owner"), rows
            else:
                assert rows == [], f"an abandoned lock with no waiter woke Main: {rows}"
finally:
    zombie.wait()
PY
  pass "a dead owner with no waiter stays silent; a zombie owner blocking a live waiter alarms"
}

test_dead_owner_alarm_needs_two_checks() {
  fm_test_tree_leash python3 - "$LIB" <<'PY' || fail "dead-owner alarm did not require two consecutive blocked checks"
import os, pathlib, select, signal, subprocess, sys, tempfile, time
lib = sys.argv[1]
exec(open(pathlib.Path(lib).resolve().parents[1] / "tests" / "lock-waiter-fixture.py").read())
check = ["bash", "-c", '. "$1"; fm_lock_monitor_check', "_", lib]
def rows(d):
    queue = pathlib.Path(d, ".wake-queue")
    return queue.read_text().splitlines() if queue.exists() else []
def held(lock, env):
    holder = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; echo ready; exec sleep 300', "_", lib, str(lock)], env=env, stdout=subprocess.PIPE, text=True)
    assert holder.stdout.readline().strip() == "ready", "holder did not acquire"
    return holder
# (a) The owner dies while a waiter is blocked, then the waiter reclaims
# before the next check: one blocked observation never wakes Main.
with tempfile.TemporaryDirectory(prefix="fm-two-checks-") as d:
    env = dict(os.environ, FM_HOME=d, FM_STATE_OVERRIDE=d)
    lock = pathlib.Path(d, ".control-task-a.lock")
    owner = held(lock, env)
    steal = held(pathlib.Path(str(lock) + ".steal"), env)
    waiter = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; echo got; exec sleep 300', "_", lib, str(lock)], env=env, stdout=subprocess.PIPE, text=True)
    try:
        while True:
            if any(r.read_text().splitlines()[:1] == [str(waiter.pid)] for r in pathlib.Path(d).glob(".lock-monitor.wait.*") if r.exists()): break
            time.sleep(.05)
        owner.kill(); owner.wait()
        subprocess.run(check, env=env, check=True)
        assert rows(d) == [], "the first blocked observation woke Main"
        steal.kill(); steal.wait()
        assert waiter.stdout.readline().strip() == "got", "waiter did not reclaim"
        subprocess.run(check, env=env, check=True)
        subprocess.run(check, env=env, check=True)
        assert rows(d) == [], f"a reclaimed lock woke Main: {rows(d)}"
    finally:
        for p in (owner, steal, waiter):
            if p.poll() is None: p.kill(); p.wait()
# (b) A zombie owner keeps blocking a live waiter: silent on the first check,
# one wake on the second, nothing more for the same episode.
zombie = subprocess.Popen(["sleep", "300"]); zombie.send_signal(signal.SIGKILL)
while True:
    if subprocess.run(["ps", "-o", "stat=", "-p", str(zombie.pid)], capture_output=True, text=True).stdout.strip().startswith("Z"): break
    time.sleep(.05)
dead = subprocess.Popen(["true"]); dead.wait()
try:
    with tempfile.TemporaryDirectory(prefix="fm-two-checks-") as d:
        env = dict(os.environ, FM_HOME=d, FM_STATE_OVERRIDE=d)
        lock = pathlib.Path(d, ".control-task-b.lock"); lock.mkdir()
        (lock / "pid").write_text(f"{zombie.pid}\n")
        with blocked_waiter(lock, lib, env):
            subprocess.run(check, env=env, check=True)
            assert rows(d) == [], "the first blocked observation woke Main"
            subprocess.run(check, env=env, check=True)
            assert len(rows(d)) == 1 and " state=Z" in rows(d)[0] and rows(d)[0].endswith(" trigger=dead-owner"), rows(d)
            subprocess.run(check, env=env, check=True)
            assert len(rows(d)) == 1, "the same episode woke Main twice"
    # (c) An owner record that changes after the waiter count is revalidated
    # before publication, so a replaced owner never publishes the old verdict.
    with tempfile.TemporaryDirectory(prefix="fm-two-checks-") as d:
        env = dict(os.environ, FM_HOME=d, FM_STATE_OVERRIDE=d)
        lock = pathlib.Path(d, ".control-task-c.lock"); lock.mkdir()
        (lock / "pid").write_text(f"{dead.pid}\n")
        replaced = """. "$1"; fixture_lock=$2 fixture_waiter=$3 fixture_live=$4
eval "$(declare -f fm_pid_alive | sed '1s/fm_pid_alive/observed_fm_pid_alive/')"
fm_lock_monitor_check
fm_pid_alive() { [ "$1" != "$fixture_waiter" ] || printf '%s\\n' "$fixture_live" > "$fixture_lock/pid"; observed_fm_pid_alive "$1"; }
fm_lock_monitor_check"""
        with blocked_waiter(lock, lib, env) as waiter:
            subprocess.run(["bash", "-c", replaced, "_", lib, str(lock), str(waiter.pid), str(os.getpid())], env=env, check=True)
        assert rows(d) == [], f"a replaced owner published the old dead verdict: {rows(d)}"
    # (d) An in-place handoff from dead owner A to live owner B keeps the pid
    # file's inode and mtime. The dead verdict for A must not admit B, so B,
    # dying later, still needs two dead observations of its own.
    with tempfile.TemporaryDirectory(prefix="fm-two-checks-") as d:
        env = dict(os.environ, FM_HOME=d, FM_STATE_OVERRIDE=d)
        lock = pathlib.Path(d, ".control-task-d.lock"); lock.mkdir()
        (lock / "pid").write_text(f"{dead.pid}\n")
        successor = subprocess.Popen(["sleep", "300"])
        handoff = """. "$1"; fixture_lock=$2 fixture_old=$3 fixture_new=$4 fixture_ref=$5
eval "$(declare -f fm_pid_alive | sed '1s/fm_pid_alive/observed_fm_pid_alive/')"
fm_pid_alive() {
  if [ "$1" = "$fixture_old" ]; then
    touch -r "$fixture_lock/pid" "$fixture_ref"
    printf '%s\\n' "$fixture_new" > "$fixture_lock/pid"
    touch -r "$fixture_ref" "$fixture_lock/pid"
    return 1
  fi
  observed_fm_pid_alive "$1"
}
fm_lock_monitor_check"""
        try:
            with blocked_waiter(lock, lib, env):
                inode = (lock / "pid").stat().st_ino
                subprocess.run(["bash", "-c", handoff, "_", lib, str(lock), str(dead.pid), str(successor.pid), os.path.join(d, "mtime-ref")], env=env, check=True)
                assert (lock / "pid").read_text().strip() == str(successor.pid) and (lock / "pid").stat().st_ino == inode, "handoff was not in place"
                successor.kill(); successor.wait()
                subprocess.run(check, env=env, check=True)
                assert rows(d) == [], f"one dead observation of the successor woke Main: {rows(d)}"
                subprocess.run(check, env=env, check=True)
                assert len(rows(d)) == 1 and f"owner={successor.pid} " in rows(d)[0], rows(d)
        finally:
            if successor.poll() is None: successor.kill(); successor.wait()
finally:
    zombie.wait()
PY
  pass "a dead owner alarms only after two consecutive blocked checks, revalidated before publication"
}

test_alarm_runs_during_watcher_down_waits() {
  local dir
  dir=$(make_case lock-alarm-watcher-down-wait)
  fm_test_tree_leash python3 - "$ROOT" "$dir" <<'PY' || fail "a stuck recovery-marker holder starved the long-held lock alarm"
import os, pathlib, select, signal, subprocess, sys, time
root, home = map(pathlib.Path, sys.argv[1:])
state = home / "state"
marker = state / ".watcher-down.lock"
queue_lock = state / ".wake-queue.lock"
lib = root / "bin/fm-wake-lib.sh"
watch = root / "bin/fm-watch.sh"
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_CONFIG_OVERRIDE=str(home / "config"), FM_POLL="1",
           FM_CHECK_INTERVAL="999999", FM_HEARTBEAT="999999",
           PATH=str(home / "fakebin") + os.pathsep + os.environ["PATH"])
def hold(lock):
    holder = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; echo ready; exec sleep 300', "_", str(lib), str(lock)], env=env, stdout=subprocess.PIPE, text=True)
    assert holder.stdout.readline().strip() == "ready", "holder did not acquire"
    return holder
def blocked_on(pid, lock):
    target = str(state.resolve() / lock.name)
    while True:
        for receipt in state.glob(".lock-monitor.wait.*"):
            try: fields = receipt.read_text().splitlines()
            except FileNotFoundError: continue
            if len(fields) >= 2 and fields[0] == str(pid) and fields[1] == target: return
        time.sleep(.1)
def age(lock):
    old = time.time() - 301
    os.utime(lock / "pid", (old, old))
def owner(lock):
    return (lock / "pid").read_text().strip()
def keys():
    queue = state / ".wake-queue"
    return [line.split("\t")[3] for line in queue.read_text().splitlines()] if queue.exists() else []
def release(*procs):
    for p in procs:
        if p is not None and p.poll() is None:
            p.kill(); p.wait()
# Startup: reopen-announced holds the queue lock and waits on the marker lock.
holder = hold(marker); watcher = None
try:
    with (home / "watch.out").open("w") as out, (home / "watch.err").open("w") as err:
        watcher = subprocess.Popen(["bash", str(watch)], env=env, stdout=out, stderr=err, start_new_session=True)
    blocked_on(watcher.pid, marker)
    assert owner(queue_lock) == str(watcher.pid), "startup did not hold the queue lock while waiting"
    age(marker)
    assert watcher.wait() == 0, (home / "watch.err").read_text()
    reason = (home / "watch.out").read_text()
    assert "check: long-held lock:" in reason and ".watcher-down.lock" in reason and f"owner={holder.pid} " in reason and "queue=unavailable" in reason, reason
    assert holder.poll() is None and owner(marker) == str(holder.pid), "the alarm changed the marker owner"
    assert owner(queue_lock) == str(watcher.pid), "the alarm reclaimed the queue lock it held"
finally:
    release(holder)
    if watcher is not None and watcher.poll() is None:
        os.killpg(watcher.pid, signal.SIGTERM); watcher.wait()
subprocess.run(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" && fm_lock_release "$2"', "_", str(lib), str(queue_lock)], env=env, check=True)
for f in state.glob(".lock-monitor.hold.*"): f.unlink()
# Append: the watcher's own append holds the queue lock and waits on the
# marker lock with its row in flight; the alarm spills that row, keeps it out
# of the queue, and the next append queues it first, exactly once.
holder = hold(marker)
try:
    age(marker)
    source = '. "$1"; printf "%s\\n" "$$" > "$STATE/appender.pid"; FM_LOCK_WAIT_TICK=watch_lock_wait_tick; : > "$STATE/offered"; fm_wake_append check x-mention-5 "check: x mention 5" || exit 1; wake "check: x mention 5"'
    run = subprocess.run(["bash", "-c", source, "_", str(watch)], env=env, capture_output=True, text=True)
    assert run.returncode == 0 and ".watcher-down.lock" in run.stdout and "x mention 5" not in run.stdout, run
    spills = sorted(state.glob(".wake-spill.[0-9]*"))
    assert [p.read_text().splitlines()[1] for p in spills] == ["x-mention-5"], spills
    assert "x-mention-5" not in keys(), "the in-flight row bypassed the marker lock"
    assert owner(queue_lock) == (state / "appender.pid").read_text().strip(), "the alarm reclaimed the queue lock the append held"
    assert holder.poll() is None and owner(marker) == str(holder.pid), "the alarm changed the marker owner"
finally:
    release(holder)
subprocess.run(["bash", "-c", '. "$1"; fm_wake_append check newer "check: newer"', "_", str(lib)], env=env, check=True)
assert keys().count("x-mention-5") == 1 and keys().index("x-mention-5") < keys().index("newer"), keys()
assert not list(state.glob(".wake-spill.[0-9]*")), "replayed spill was retained"
PY
  pass "every watcher lock wait runs the alarm: a stuck recovery-marker holder alarms at startup and mid-append without losing the row"
}

test_exit_cleanup_wait_never_delivers_second_wake() {
  local dir
  dir=$(make_case lock-alarm-exit-cleanup)
  fm_test_tree_leash python3 - "$ROOT" "$dir" <<'PY' || fail "an exit-cleanup lock wait delivered a second wake"
import os, pathlib, select, signal, subprocess, sys, time
root, home = map(pathlib.Path, sys.argv[1:])
state = home / "state"
marker = state / ".watcher-down.lock"
lib = root / "bin/fm-wake-lib.sh"
env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
           FM_CONFIG_OVERRIDE=str(home / "config"), FM_POLL="1",
           FM_CHECK_INTERVAL="999999", FM_HEARTBEAT="1", FM_HEARTBEAT_MAX="1",
           FM_WATCHER_CLEANUP_LOCK_BOUND="5",
           PATH=str(home / "fakebin") + os.pathsep + os.environ["PATH"])
def hold(lock):
    holder = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; echo ready; IFS= read -r _; fm_lock_release "$2"', "_", str(lib), str(lock)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    assert holder.stdout.readline().strip() == "ready", f"{lock.name} holder did not acquire"
    return holder
def release(holder):
    if holder is not None and holder.poll() is None:
        try: holder.stdin.write("release\n"); holder.stdin.flush()
        except BrokenPipeError: pass
        holder.wait()
# After its output, wake retries the delivery lock for 0.4s; holding it keeps
# the delivered watcher there long enough to stop it before EXIT cleanup.
delivery = hold(state / ".watch-deliveries.lock")
aged = state / ".fleet-ledger.lock"; aged.mkdir()
(aged / "pid").write_text(f"{os.getpid()}\n")
(state / ".afk").write_text("away\n")
watcher = subprocess.Popen(["bash", str(root / "bin/fm-watch.sh")], env=env, stdout=subprocess.PIPE, stderr=open(home / "watch.err", "w"), start_new_session=True)
marker_holder = None
try:
    first = watcher.stdout.readline().decode().strip()
    os.killpg(watcher.pid, signal.SIGSTOP)
    assert first == "heartbeat", first
    assert (state / ".watch.lock").exists() or (state / ".watch.lock").is_symlink(), "cleanup ran before the watcher was stopped"
    marker_holder = hold(marker)
    old = time.time() - 301
    os.utime(aged / "pid", (old, old))
    os.killpg(watcher.pid, signal.SIGCONT)
    target = str(state.resolve() / marker.name)
    while True:
        if any(p.read_text().splitlines()[:2] == [str(watcher.pid), target] for p in state.glob(".lock-monitor.wait.*") if p.exists()): break
        assert watcher.poll() is None, (home / "watch.err").read_text()
        time.sleep(.05)
    # Past the 1s poll tick and inside the 5s cleanup bound.
    time.sleep(2.5)
    release(marker_holder)
    assert watcher.wait() == 0, (home / "watch.err").read_text()
    rest = watcher.stdout.read().decode().splitlines()
    assert rest == [], f"exit cleanup delivered another reason: {rest}"
    assert not (state / ".watch.lock").exists() and not (state / ".watch.lock").is_symlink(), "cleanup did not release the watcher lock"
    assert (state / ".watcher-down").exists(), "cleanup did not publish downtime"
finally:
    release(marker_holder); release(delivery)
    if watcher.poll() is None:
        os.killpg(watcher.pid, signal.SIGCONT)
        os.killpg(watcher.pid, signal.SIGTERM); watcher.wait()
PY
  pass "exit cleanup's bounded recovery-marker wait never delivers a second wake"
}

test_long_held_lock_alarm() {
  fm_test_tree_leash python3 - "$LIB" <<'PY' || fail "long-held lock alarm behavior failed"
import os, pathlib, shutil, signal, subprocess, sys, tempfile, time
with tempfile.TemporaryDirectory(prefix="fm-lock-alarm-") as d:
    lib = sys.argv[1]
    state = pathlib.Path(d, "state"); state.mkdir()
    lock = state / ".fleet-ledger.lock"; lock.mkdir()
    (lock / "pid").write_text(str(os.getpid()) + "\n")
    env = dict(os.environ, FM_HOME=d, FM_STATE_OVERRIDE=str(state))
    check = ["bash", "-c", '. "$1"; fm_lock_monitor_check', "_", lib]
    subprocess.run(check, env=env, check=True)
    queue = state / ".wake-queue"
    assert not queue.exists(), "fresh lock raised an alarm"
    # A watcher can adopt the published lock before the holder publishes its
    # own receipt. Both references describe one ownership episode, not two.
    subprocess.run(["bash", "-c", '. "$1"; fm_lock_monitor_register "$2" "$2"', "_", lib, str(lock)], env=env, check=True)
    old = time.time() - 301
    os.utime(lock / "pid", (old, old))
    waiters = [subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2"; fm_lock_release "$2"', "_", lib, str(lock)], env=env) for _ in range(2)]
    try:
        while True:
            receipts = list(state.glob(".lock-monitor.wait.*"))
            if len(receipts) == 2 and all(len(p.read_text().splitlines()) == 3 for p in receipts): break
            time.sleep(.05)
        subprocess.run(check, env=env, check=True)
        subprocess.run(check, env=env, check=True)
        rows = queue.read_text().splitlines()
        assert len(rows) == 1, rows
        reason = rows[0].split("\t", 4)[4]
        for field in [f"lock={lock}", f"owner={os.getpid()}", "state=", f"parent={os.getppid()}", "parent_command=", "age=", "waiters=2"]:
            assert field in reason, (field, reason)
        assert all(p.poll() is None for p in waiters), "alarm stopped a waiter"
        assert (lock / "pid").read_text().strip() == str(os.getpid()), "alarm reclaimed the owner"
    finally:
        for p in waiters: p.terminate()
        for p in waiters: p.wait()
    shutil.rmtree(lock)
    subprocess.run(check, env=env, check=True)  # absence retires the episode
    lock.mkdir(); (lock / "pid").write_text(str(os.getpid()) + "\n")
    os.utime(lock / "pid", (old, old))
    subprocess.run(check, env=env, check=True)
    assert len(queue.read_text().splitlines()) == 2, "new episode was suppressed"
    # The check must not wait on, or reclaim, the lock it is reporting, even
    # when that lock protects the usual wake queue itself.
    queue_lock = state / ".wake-queue.lock"; queue_lock.mkdir()
    (queue_lock / "pid").write_text(str(os.getpid()) + "\n")
    os.utime(queue_lock / "pid", (old, old))
    emergency = ["bash", "-c", '. "$1"; fm_lock_monitor_check; printf "%s\\n" "$FM_LOCK_MONITOR_REASON"; fm_lock_monitor_delivered 0', "_", lib]
    first = subprocess.check_output(emergency, env=env, text=True)
    assert f"lock={queue_lock}" in first and "queue=unavailable receipt=" in first, first
    assert not subprocess.check_output(emergency, env=env, text=True).strip(), "emitted emergency repeated"
    dead = subprocess.Popen(["true"]); dead.wait()
    (queue_lock / "pid").write_text(str(dead.pid) + "\n")
    os.utime(queue_lock / "pid", (old, old))
    output = subprocess.check_output(emergency, env=env, text=True)
    assert f"owner={dead.pid} state=dead " in output, output
    assert (queue_lock / "pid").read_text().strip() == str(dead.pid), "alarm reclaimed a dead owner"
    assert len(queue.read_text().splitlines()) == 2, "emergency bypass altered the blocked queue"
PY
  pass "fresh locks stay silent; aged locks report facts once without waiting on or reclaiming a blocked queue"
}

test_lock_alarm_discovers_foreign_owners() {
  fm_test_tree_leash python3 - "$LIB" <<'PY' || fail "foreign-owner alarm discovery failed"
import os, pathlib, select, subprocess, sys, tempfile, time
lib = sys.argv[1]
for scenario in ("foreign-index", "external-waiter"):
    with tempfile.TemporaryDirectory(prefix="fm-lock-discovery-") as d:
        base = pathlib.Path(d)
        a, b = base / "a", base / "b"
        a.mkdir(); b.mkdir()
        lock = (b if scenario == "foreign-index" else base) / ".fleet-ledger.lock"
        env_a = dict(os.environ, FM_HOME=str(a), FM_STATE_OVERRIDE=str(a))
        env_b = dict(os.environ, FM_HOME=str(b), FM_STATE_OVERRIDE=str(b))
        owner = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; trap \'fm_lock_release "$2"\' EXIT; echo ready; IFS= read -r _', "owner-a", lib, str(lock)], env=env_a, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        waiter = None
        try:
            assert owner.stdout.readline().strip() == "ready"
            if scenario == "external-waiter":
                waiter = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; trap \'fm_lock_release "$2"\' EXIT', "waiter-b", lib, str(lock)], env=env_b)
                while True:
                    if list(b.glob(".lock-monitor.wait.*")): break
                    time.sleep(.05)
            check = '. "$1"; fm_lock_monitor_check; printf "%s\\n" "$FM_LOCK_MONITOR_REASON"'
            fresh = subprocess.run(["bash", "-c", check, "observer-b", lib], env=env_b, text=True, capture_output=True, check=True)
            assert not fresh.stdout.strip() and not (b / ".wake-queue").exists(), fresh
            foreign_index = {p.name: p.read_bytes() for p in a.glob(".lock-monitor*") if p.is_file()}
            owner_record = (lock / "monitor-record").read_bytes()
            old = time.time() - 301
            os.utime(lock / "pid", (old, old))
            observed = subprocess.run(["bash", "-c", check + '; fm_lock_monitor_check; printf "%s\\n" "$FM_LOCK_MONITOR_REASON"', "observer-b", lib], env=env_b, text=True, capture_output=True, check=True)
            lines = observed.stdout.splitlines()
            assert len(lines) == 2 and lines[1] == "", observed
            reason = lines[0]
            assert "check: long-held lock:" in reason and str(lock) in reason and f"owner={owner.pid}" in reason, reason
            assert f"waiters={1 if waiter else 0}" in reason, reason
            assert len((b / ".wake-queue").read_text().splitlines()) == 1, "duplicate episode wake"
            assert owner.poll() is None and (lock / "pid").read_text().strip() == str(owner.pid), "observer changed ownership"
            assert (lock / "monitor-record").read_bytes() == owner_record, "observer rewrote foreign owner metadata"
            assert {p.name: p.read_bytes() for p in a.glob(".lock-monitor*") if p.is_file()} == foreign_index, "observer changed the foreign index"
            assert waiter is None or waiter.poll() is None, "observer acquired a live held lock"
        finally:
            if owner.poll() is None:
                owner.stdin.write("release\n"); owner.stdin.flush()
                owner.wait()
            if waiter is not None: waiter.wait()
PY
  pass "local observation covers foreign-indexed state locks and never-owned external locks without touching the foreign index"
}

test_lock_monitor_prunes_finished_waiters() {
  fm_test_tree_leash python3 - "$LIB" <<'PY' || fail "finished waiter diagnostic cleanup failed"
import os, pathlib, select, subprocess, sys, tempfile
lib = sys.argv[1]
with tempfile.TemporaryDirectory(prefix="fm-finished-waiter-") as d:
    state = pathlib.Path(d)
    lock = state / ".held.lock"
    env = dict(os.environ, FM_HOME=d, FM_STATE_OVERRIDE=d)
    owner = subprocess.Popen(["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; trap \'fm_lock_release "$2"\' EXIT; echo ready; IFS= read -r _', "receipt-owner", lib, str(lock)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        assert owner.stdout.readline().strip() == "ready"
        refused = subprocess.run(["bash", "-c", '. "$1"; fm_lock_acquire_wait_bounded "$2" 1', "refused-waiter", lib, str(lock)], env=env)
        assert refused.returncode == 124, refused
        checked = subprocess.run(["bash", "-c", '. "$1"; fm_lock_monitor_check; printf "%s\\n" "$FM_LOCK_MONITOR_REASON"', "observer", lib], env=env, text=True, capture_output=True, check=True)
        assert not checked.stdout.strip(), checked
        leftovers = list(state.glob(".lock-monitor.wait.*"))
        assert not leftovers, f"finished waiters retained: {leftovers}"
        assert owner.poll() is None and (lock / "pid").read_text().strip() == str(owner.pid)
        owner.stdin.write("release\n"); owner.stdin.flush()
        assert owner.wait() == 0
    finally:
        if owner.poll() is None:
            owner.stdin.write("release\n"); owner.stdin.flush()
            owner.wait()
PY
  pass "a timed-out waiter is pruned without alarming on or changing the fresh live owner"
}

test_lock_receipts_retire_with_release() {
  fm_test_tree_leash python3 - "$LIB" <<'PY' || fail "lock receipt retirement failed"
import os, pathlib, subprocess, sys, tempfile
with tempfile.TemporaryDirectory(prefix="fm-lock-receipts-") as d:
    lib = sys.argv[1]
    env = dict(os.environ, FM_HOME=d, FM_STATE_OVERRIDE=d)
    held = '. "$1"; fm_lock_acquire_wait "$2" || exit 1; cat "$2/monitor-record"'
    lock = d + "/.fixture.lock"
    receipt = pathlib.Path(subprocess.check_output(["bash", "-c", held, "_", lib, lock], env=env, text=True).strip())
    assert receipt.read_text().splitlines()[0] == str(pathlib.Path(d).resolve() / ".fixture.lock"), receipt.read_text()
    subprocess.run(["bash", "-c", '. "$1"; fm_lock_try_acquire "$2" && fm_lock_release "$2"; [ ! -e "$2" ]', "_", lib, lock], env=env, check=True)
    assert not list(pathlib.Path(d).glob(".lock-monitor.hold.*")), "released receipt leaked"
    # Away-contract acquisition has function-local STATE; its EXIT release
    # happens after that scope ends. The receipt must still retire.
    scoped = '''
set -u
unset STATE
take() {
  local STATE=$2
  . "$1"
  fm_lock_acquire_wait "$STATE/.scoped.lock"
}
take "$1" "$2" || exit 1
[ -z "${STATE+x}" ] || exit 2
trap 'fm_lock_release "$2/.after-scope.lock"; fm_lock_release "$2/.scoped.lock"' EXIT
fm_lock_acquire_wait "$2/.after-scope.lock" || exit 3
'''
    holder = subprocess.Popen(["bash", "-c", scoped, "scoped-holder", lib, d], env=env)
    assert holder.wait() == 0, "receipt bookkeeping depended on expired STATE scope"
    assert not pathlib.Path(d, ".scoped.lock").is_symlink()
    assert not list(pathlib.Path(d).glob(".scoped.lock.owner.*")), "scoped owner metadata leaked"
    assert not list(pathlib.Path(d).glob(".lock-monitor.hold.*")), "scoped diagnostic receipt leaked"
PY
  pass "released locks retire their diagnostic receipts across scoped owners without hold telemetry"
}

test_zombie_owner_is_reclaimed() {
  # Keep the parent alive without waitpid until the second process finishes.
  # This proves SIGKILL bypasses EXIT cleanup and kill -0 still sees the zombie;
  # it does not identify the source of the historical incident's signal.
  fm_test_tree_leash python3 - "$LIB" <<'PY' || fail "zombie lock owner was not reclaimed"
import os, pathlib, signal, subprocess, sys, tempfile, time
with tempfile.TemporaryDirectory(prefix="fm-zombie-lock-") as d:
    lib = sys.argv[1]
    lock, ready = d + "/.fleet-ledger.lock", d + "/ready"
    env = dict(os.environ, FM_STATE_OVERRIDE=d, FM_HOME=d)
    pid = os.fork()
    if pid == 0:
        os.execvpe("bash", ["bash", "-c", '. "$1"; fm_lock_acquire_wait "$2" || exit 1; trap \'fm_lock_release "$2"\' EXIT; : > "$3"; while :; do read -r -t 1 _ || :; done', "_", lib, lock, ready], env)  # fixed-wait: pacing - the holder idles until the test SIGKILLs it
    try:
        while True:
            if pathlib.Path(ready).exists(): break
            time.sleep(.05)
        os.kill(pid, signal.SIGKILL)
        while True:
            state = subprocess.check_output(["ps", "-o", "stat=", "-p", str(pid)], text=True).strip()
            if state.startswith("Z"): break
            time.sleep(.05)
        os.kill(pid, 0)
        assert pathlib.Path(lock, "pid").read_text().strip() == str(pid)
        code = '. "$1"; until fm_lock_try_acquire "$2"; do sleep .1; done; [ "$FM_LOCK_RECOVERED_PID" = "$3" ] || exit 2; fm_lock_release "$2"'
        subprocess.run(["bash", "-c", code, "_", lib, lock, str(pid)], env=env, check=True)
        # The parent still has not reaped it, so success cannot be due to exit.
        assert subprocess.check_output(["ps", "-o", "stat=", "-p", str(pid)], text=True).strip().startswith("Z")
    finally:
        try: os.kill(pid, signal.SIGKILL)
        except ProcessLookupError: pass
        os.waitpid(pid, 0)
PY
  pass "an unreaped SIGKILLed owner is reclaimed without killing its parent"
}

test_unreadable_ps_never_reclaims_live_owner() {
  local dir
  dir=$(make_case lock-unreadable-ps)
  mkdir "$dir/state/.fixture.lock"
  printf '%s\n' "$$" > "$dir/state/.fixture.lock/pid"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_PROC_ROOT_OVERRIDE="$dir/missing-proc" bash -c '
    . "$1"
    for mode in failure empty; do
      ps() { if [ "$mode" = failure ]; then printf "Z\\n"; return 1; fi; return 0; }
      fm_pid_alive "$3" || exit 10
      if fm_lock_try_acquire "$2"; then exit 11; fi
      [ "$(cat "$2/pid")" = "$3" ] || exit 12
    done
  ' _ "$LIB" "$dir/state/.fixture.lock" "$$" || fail "unreadable ps displaced a live owner"
  pass "failed and empty ps results retain live lock ownership"
}

test_lock_wait_breadcrumb() {
  local dir other
  dir=$(make_case lock-wait-breadcrumb)
  sleep 300 & other=$!
  mkdir "$dir/state/.fixture.lock"
  printf '%s\n' "$$" > "$dir/state/.fixture.lock/pid"
  # shellcheck disable=SC2094 # Intentionally inspect stderr already emitted by this still-waiting process.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" bash -c '
    . "$1"
    ticks=0 lock=$2 other=$3 err=$4
    sleep() {
      ticks=$((ticks + 1))
      # Advance the shell clock, not the production threshold. Each attempt
      # still exercises the real lock refusal against a different live PID.
      case "$ticks" in
        3) [ ! -s "$err" ] || exit 21 ;;
        4) [ "$(wc -l < "$err")" -eq 1 ] || exit 22 ;;
        5) [ "$(wc -l < "$err")" -eq 1 ] || exit 23; printf "%s\\n" "$other" > "$lock/pid" ;;
        6) [ "$(wc -l < "$err")" -eq 2 ] || exit 24 ;;
        7) [ "$(wc -l < "$err")" -eq 2 ] || exit 25; rm -rf "$lock" ;;
      esac
      SECONDS=$((SECONDS + 20))
    }
    fm_lock_acquire_wait "$lock" || exit 26
    [ "$ticks" -eq 7 ] || exit 27
    fm_lock_release "$lock"
  ' _ "$LIB" "$dir/state/.fixture.lock" "$other" "$dir/wait.err" 2> "$dir/wait.err"
  local rc=$?
  kill "$other" 2>/dev/null || true; wait "$other" 2>/dev/null || true
  [ "$rc" -eq 0 ] || fail "wait breadcrumb timing/repetition failed (rc=$rc): $(cat "$dir/wait.err")"
  grep -F "lock=$dir/state/.fixture.lock owner=$$ state=" "$dir/wait.err" >/dev/null || fail "first owner missing"
  grep -F "owner=$other state=" "$dir/wait.err" >/dev/null || fail "successor owner missing"
  grep -E 'since=[0-9]+' "$dir/wait.err" >/dev/null || fail "wait start missing"
  pass "waiter warns after 60s once per owner and continues to acquire"
}

fm_test_only

test_lock_alarm_crosses_threshold_during_capture
test_watcher_skips_own_singleton_locks
test_lock_alarm_while_queue_append_waits
test_alarm_spills_consumed_append_for_next_watcher
test_alarm_after_queue_frees_appends_before_after_output
test_wake_spill_replay_waits_for_held_queue
test_alarm_freed_queue_keeps_producer_order
test_alarm_observation_failure_keeps_waiting_append
test_alarm_runs_during_watcher_down_waits
test_exit_cleanup_wait_never_delivers_second_wake
test_startup_queue_wait_alarm_releases_with_downtime
test_lock_alarm_project_and_control_limits
test_pid_alive_reads_proc_state_without_ps
test_pid_alive_reads_multiline_proc_comm
test_dead_owner_alarm_names_its_trigger
test_dead_owner_alarm_requires_blocked_waiter
test_dead_owner_alarm_needs_two_checks
test_long_held_lock_alarm
test_lock_alarm_discovers_foreign_owners
test_lock_monitor_prunes_finished_waiters
test_lock_receipts_retire_with_release
test_zombie_owner_is_reclaimed
test_unreadable_ps_never_reclaims_live_owner
test_lock_wait_breadcrumb
test_wait_deadline_reaps_a_stopped_child
test_singleton_start
test_pid_identity_is_locale_invariant
test_pid_identity_is_terminal_width_invariant
test_proc_pid_identity_ignores_wall_clock_and_detects_pid_reuse
test_msys_pid_identity_uses_proc
test_stale_watch_lock_reclaimed
test_stale_watch_reclaim_publishes_before_clear
test_live_stale_watch_lock_is_actionable
test_check_wait_has_no_per_tick_processes
test_group_cleanup_without_perl_uses_one_sleep_per_wait
test_slow_check_beats_but_stopped_poll_goes_stale
test_check_inactivity_configuration_and_launch_allowance
test_check_progress_survives_fivefold_slowdown
test_check_sigkill_owner_cleans_progressing_tree
test_check_absolute_limit_stops_endless_progress_as_unknown
test_stopped_check_wakes_once_per_episode
test_check_runs_without_posix_python
test_check_owner_loss_terms_a_detached_child
test_stopped_check_tree_is_gone_when_stop_returns
test_check_stderr_capture_keeps_a_capped_tail
test_live_stalled_watch_lock_is_replaced_past_hard_bound
test_guard_warnings
test_lock_single_winner_under_concurrency
test_lock_steals_dead_pid_lock
test_lock_stale_steal_single_winner_under_concurrency
test_lock_reclaims_dead_steal_owner_without_nested_markers
test_lock_recovers_dead_nested_steal_chain
test_lock_steal_reap_cannot_remove_successor
test_lock_reclaims_self_held_steal_mutex
test_lock_resumes_own_interrupted_steal_reap
test_lock_live_steal_mutex_is_not_reclaimed
test_lock_does_not_steal_live_lock
test_lock_empty_pid_uses_minimum_grace
test_lock_late_claim_loses_after_recreate
test_lock_paused_mid_acquire_claim_fails_during_steal
test_watch_restart_rejects_reused_pid
test_watch_restart_attaches_to_healthy_peer
test_watcher_self_evicts_on_lock_takeover
test_arm_self_eviction_is_loud_without_successor
test_arm_attaches_and_waits_for_live_fresh_watcher
test_attached_arm_signal_is_recorded_in_cycle_ledger
test_arm_starts_and_self_heals
test_arm_hup_cleans_child_and_temp_output
test_arm_term_bounds_wait_for_stalled_startup
test_arm_propagates_immediate_wake_before_confirmation
test_arm_waits_for_peer_beacon_after_child_stands_down
test_arm_fails_loud_when_no_fresh_watcher_confirmable
test_cycle_exit_ledger_links_successor_and_stays_bounded
test_stopped_watcher_is_live_but_stale_then_exit_is_classified
