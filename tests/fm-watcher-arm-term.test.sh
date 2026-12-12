#!/usr/bin/env bash
# tests/fm-watcher-arm-term.test.sh - a requested stop of bin/fm-watch-arm.sh
# while its watcher child is mid stale-lock reclaim.
#
# Invariant: a TERM sent to the arm stops it promptly (exit 143) even while its
# child holds a stale singleton's steal mutex, and whatever that interrupted
# claim leaves behind never needs manual cleanup: the next arm in the same home
# reclaims it and surfaces the downtime as ordinary recovery, and the arm after
# that confirms a healthy watcher that owns the lock, with no steal record left
# from the dead attempt. The closest legitimate behavior that must keep working
# is an ordinary fresh start in that same home.
# Authority: the repository owner's decision that a requested stop is honored
# at once (docs/watcher-continuity.md "Grace, beacon, and stop signals"), and
# the dead-owner reclaim that publishes the downtime marker before clearing a
# stale singleton (fm_lock_try_acquire in bin/fm-wake-lib.sh, pinned by
# tests/fm-watcher-lock.test.sh test_lock_reclaims_dead_steal_owner_without_nested_markers
# and test_lock_recovers_dead_nested_steal_chain).
# Boundary: the public arm entry point, its exit status and printed lines, the
# state directory's lock records, and the wake-drain acknowledgement.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH_ARM="$ROOT/bin/fm-watch-arm.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"

# The prompt-stop bound: shorter than the arm's default 10s confirmation window,
# so a stop that waited out that window cannot pass, and far above the time a
# forwarded TERM takes to land.
PROMPT_POLLS=80

TMP_ROOT=$(fm_test_tmproot fm-watcher-arm-term-tests)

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

wait_for_line() {  # <file> <fixed-string>, while the arm lives
  fm_test_wait_until --while-alive "$ARM_PID" --progress-file "$1" -- grep -qF "$2" "$1"
}

# One arm launch in the case's home; extra env assignments come first.
launch_arm() {  # <out-file> [VAR=value ...]
  local out=$1
  shift
  env "$@" FM_HOME="$CASE_DIR" FM_STATE_OVERRIDE="$CASE_STATE" FM_POLL=5 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$out" 2>&1 &
  ARM_PID=$!
}

test_arm_term_mid_steal_stops_promptly_and_next_arms_recover() {
  local window label timeout_env fakebin release pidfile status steal_owner lock_pid
  for window in default 1; do
    label="window=$window"
    timeout_env=FM_ARM_CONFIRM_TIMEOUT=
    [ "$window" = default ] || timeout_env="FM_ARM_CONFIRM_TIMEOUT=$window"
    CASE_DIR=$(make_case "arm-term-mid-steal-$window")
    CASE_STATE="$CASE_DIR/state"
    fakebin="$CASE_DIR/fakebin"
    release="$CASE_DIR/release"
    pidfile="$CASE_DIR/arm.pid"
    mkdir "$CASE_STATE/.watch.lock"
    dead_pid > "$CASE_STATE/.watch.lock/pid"
    # The child's stale-lock reclaim publishes the steal mutex through ln.
    # Publish it for real, stop the arm, then hold the child inside that claim
    # until released, so the stop must land mid-steal and cannot wait it out.
    cat > "$fakebin/ln" <<'SH'
#!/usr/bin/env bash
last=
for arg do last=$arg; done
case "$last" in
  *.watch.lock.steal)
    /bin/ln "$@"
    status=$?
    until [ -s "$FM_TEST_ARM_PID_FILE" ]; do sleep 0.05; done
    kill -TERM "$(cat "$FM_TEST_ARM_PID_FILE")" 2>/dev/null || true
    n=0
    while [ ! -e "$FM_TEST_RELEASE" ] && [ "$n" -lt 1200 ]; do  # fixed-wait: pacing - leak cap on the held claim; the test releases it
      sleep 0.05
      n=$((n + 1))
    done
    exit "$status"
    ;;
esac
exec /bin/ln "$@"
SH
    chmod +x "$fakebin/ln"
    launch_arm "$CASE_DIR/arm-stopped.out" PATH="$fakebin:$PATH" "$timeout_env" \
      FM_TEST_ARM_PID_FILE="$pidfile" FM_TEST_RELEASE="$release"
    printf '%s\n' "$ARM_PID" > "$pidfile"
    status=0
    wait_for_exit "$ARM_PID" "$PROMPT_POLLS" || status=$?  # fixed-wait: product-timeout - the stop must beat the arm's own confirmation window
    if [ "$status" -ne 143 ]; then
      : > "$release"
      fail "$label: arm stopped mid-steal did not exit promptly with TERM (status $status): $(cat "$CASE_DIR/arm-stopped.out")"
    fi
    # Whatever the interrupted claim left is the next arm's to reclaim.
    steal_owner=
    if [ -L "$CASE_STATE/.watch.lock.steal" ]; then
      steal_owner=$(readlink "$CASE_STATE/.watch.lock.steal")
    fi
    : > "$release"
    rm -f "$fakebin/ln"

    launch_arm "$CASE_DIR/arm-recover.out" PATH="$fakebin:$PATH" "$timeout_env"
    status=0
    await_exit "$ARM_PID" "$CASE_DIR/arm-recover.out" || status=$?
    [ "$status" -eq 0 ] \
      || fail "$label: arm after the interrupted claim failed (status $status): $(cat "$CASE_DIR/arm-recover.out")"
    grep -qF 'check: rearm-resurface' "$CASE_DIR/arm-recover.out" \
      || fail "$label: reclaim of the interrupted claim did not surface recovery: $(cat "$CASE_DIR/arm-recover.out")"
    drain_and_ack "$CASE_STATE" || fail "$label: the surfaced recovery could not be drained and acknowledged"
    if [ -e "$CASE_STATE/.watch.lock.steal" ] || [ -L "$CASE_STATE/.watch.lock.steal" ]; then
      fail "$label: the interrupted claim's steal mutex survived the next claim"
    fi
    if [ -n "$steal_owner" ] && { [ -e "$steal_owner" ] || [ -L "$steal_owner" ]; }; then
      fail "$label: the interrupted claim's steal owner $steal_owner survived the next claim"
    fi

    launch_arm "$CASE_DIR/arm-start.out" PATH="$fakebin:$PATH" "$timeout_env"
    wait_for_line "$CASE_DIR/arm-start.out" 'watcher: started pid=' \
      || fail "$label: a fresh arm did not confirm a healthy watcher: $(cat "$CASE_DIR/arm-start.out")"
    lock_pid=$(cat "$CASE_STATE/.watch.lock/pid" 2>/dev/null || true)
    grep -qF "watcher: started pid=$lock_pid " "$CASE_DIR/arm-start.out" \
      || fail "$label: the singleton does not belong to the confirmed watcher (lock pid '$lock_pid')"
    is_live_non_zombie "$lock_pid" || fail "$label: the confirmed watcher is not alive"
    kill -HUP "$ARM_PID" 2>/dev/null || true
    status=0
    await_exit "$ARM_PID" || status=$?
    [ "$status" -eq 129 ] || fail "$label: the healthy arm did not stop cleanly on HUP (status $status)"
    if [ -e "$CASE_STATE/.watch.lock" ] || [ -L "$CASE_STATE/.watch.lock" ]; then
      fail "$label: the stopped healthy watcher left its singleton behind"
    fi
    drain_and_ack "$CASE_STATE" || fail "$label: the healthy watcher's stop could not be drained and acknowledged"
  done
  pass "arm TERM mid-steal stops promptly and the next arms recover with no leftover steal records"
}

test_arm_term_mid_steal_stops_promptly_and_next_arms_recover
