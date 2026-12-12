#!/usr/bin/env bash
# Behaviour tests for the one supervision verdict and the one grace.
#
# bin/fm-supervision-liveness-lib.sh owns the verdict as a table of owners, and
# fm_poll_derived_grace in bin/fm-wake-lib.sh owns the grace every reader
# defaults to. These cases drive the real entry points that read them: the pull
# warning (bin/fm-guard.sh), the turn-end guard, inbox readiness
# (bin/fm-inbox.sh ready), the watchdog check, the arm and the watcher's own
# pre-claim check.
#
# Two alarms loosen here: a long-poll home's live watcher and the away daemon
# between one-shot cycles. Each loosened case is paired with the same state
# minus its owner, so no case can pass by silencing the alarm altogether.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-supervision-liveness)
WATCH="$ROOT/bin/fm-watch.sh"

# A home that needs supervision (one task), with the git root the turn-end
# guard inspects and a fake tmux for the watcher and the arm.
make_home() {  # <name>; prints the case directory
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/state" "$dir/home/config" "$dir/home/data" "$dir/root/bin" "$dir/fakebin"
  git init -q "$dir/root"
  : > "$dir/root/AGENTS.md"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/fakebin/tmux"
  chmod +x "$dir/fakebin/tmux"
  fm_write_meta "$dir/home/state/task.meta" "window=firstmate:fm-task" "kind=ship"
  : > "$dir/home/state/.last-watcher-beat"
  printf '%s\n' "$dir"
}

# A live process to stand in for an owner. Set as a global: a command
# substitution would make it a child of a subshell this shell cannot reap.
OWNER_PID=
start_owner() {
  sleep 600 &
  OWNER_PID=$!
}

stop_owner() {
  kill "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}

record_watcher() {  # <dir> <pid>: the pid holds the home's watcher lock under its identity
  local dir=$1 lock="$1/home/state/.watch.lock"
  mkdir -p "$lock"
  printf '%s\n' "$2" > "$lock/pid"
  printf '%s\n' "$dir/home" > "$lock/fm-home"
  printf '%s\n' "$WATCH" > "$lock/watcher-path"
  fm_test_pid_identity "$2" > "$lock/pid-identity" || fail "could not identify watcher $2"
}

record_away_daemon() {  # <dir> <pid>: away mode on, the pid holds the daemon lock
  local lock="$1/home/state/.supervise-daemon.lock"
  : > "$1/home/state/.afk"
  mkdir -p "$lock"
  printf '%s\n' "$2" > "$lock/pid"
  fm_test_pid_identity "$2" > "$lock/pid-identity" || fail "could not identify daemon $2"
}

age_beacon() {  # <dir> <seconds>
  fm_touch_epoch "$(( $(date +%s) - $2 ))" "$1/home/state/.last-watcher-beat"
}

# Every runner clears the home overrides and the grace and poll knobs the host
# may carry, then applies the case's own assignments ([env...]).
CLEAN_ENV=(env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE
  -u FM_GUARD_GRACE -u FM_WATCHER_STALE_GRACE -u FM_POLL -u FM_SUPERVISION_MODEL)

warning() {  # <dir> [env...]; prints the pull warning's output
  local dir=$1
  shift
  "${CLEAN_ENV[@]}" FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" FM_SUPERVISION_MODEL=persistent \
    "$@" bash "$ROOT/bin/fm-guard.sh" 2>&1
}

turnend_status() {  # <dir> [env...]; prints the turn-end guard's exit status
  local dir=$1 status=0
  shift
  printf '{"stop_hook_active":false}' | "${CLEAN_ENV[@]}" FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
    FM_SUPERVISION_MODEL=persistent "$@" bash "$ROOT/bin/fm-turnend-guard.sh" >/dev/null 2>&1 || status=$?
  printf '%s\n' "$status"
}

consumer_state() (  # <dir> [env...]; prints inbox readiness wake_consumer state:reason
  set -o pipefail
  dir=$1
  shift
  "${CLEAN_ENV[@]}" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_DATA_OVERRIDE="$dir/home/data" \
    FM_CONFIG_OVERRIDE="$dir/home/config" FM_SUPERVISION_MODEL=persistent "$@" "$ROOT/bin/fm-inbox.sh" ready \
    | python3 -c 'import json,sys; c=json.load(sys.stdin)["wake_consumer"]; print("%s:%s" % (c["state"], c["reason"]))'
)

# The watchdog needs a live harness-shaped session in state/.lock. The lock is
# written only for this call, because the turn-end guard treats a foreign live
# session as the home's owner.
watchdog_verdict() {  # <dir> <session-pid> [env...]; prints "<exit status> <watchdog verdict>"
  local dir=$1 session=$2 out line status=0
  shift 2
  printf '%s\n' "$session" > "$dir/home/state/.lock"
  out=$("${CLEAN_ENV[@]}" FM_HOME="$dir/home" FM_WATCHDOG_ARM=true FM_WATCHDOG_VERIFY_SECS=1 \
    FM_WATCHDOG_STEP_SECS=20 FM_WEDGE_ALARM_EXEC=true FM_WEDGE_ALARM_CHANNEL='command:true' \
    FM_SUPERVISION_MODEL=persistent "$@" "$ROOT/bin/fm-watchdog-check.sh" 2>&1) || status=$?
  rm -f "$dir/home/state/.lock" "$dir/home/state/.watchdog-episode"
  line=$(grep -m 1 '^watchdog: ' <<<"$out") || line="watchdog: no verdict line: $out"
  printf '%s %s\n' "$status" "${line%% - *}"
}

SESSION_PID=
start_session() {
  bash -c 'exec -a claude /bin/sleep 600' >/dev/null 2>&1 &
  SESSION_PID=$!
}

assert_supervised() {  # <dir> <label> [env...]
  local dir=$1 label=$2 out
  shift 2
  out=$(warning "$dir" "$@")
  [ -z "$out" ] || fail "$label: the pull warning rejected live supervision: $out"
  assert_equals 0 "$(turnend_status "$dir" "$@")" "$label: the turn-end guard must let the turn end"
}

assert_alarms() {  # <dir> <label> <inbox state:reason> [env...]
  local dir=$1 label=$2 expected=$3 out
  shift 3
  assert_contains "$(warning "$dir" "$@")" "WATCHER DOWN - SUPERVISION IS OFF" "$label: the pull warning must fire"
  assert_equals 2 "$(turnend_status "$dir" "$@")" "$label: the turn-end guard must block"
  out=$(consumer_state "$dir" "$@") || fail "$label: inbox readiness failed"
  assert_equals "$expected" "$out" "$label: inbox readiness must report the lapse"
}

# kunchenguid/firstmate#8374: in away mode the daemon owns supervision and the
# watcher is its restarting one-shot child, so between cycles no watcher holds
# the lock with nothing wrong. Every consumer must read that as supervised, not
# only the two guards.
test_away_daemon_owns_supervision_for_every_consumer() {
  local dir daemon
  dir=$(make_home away-daemon)
  start_owner
  daemon=$OWNER_PID
  start_session
  record_away_daemon "$dir" "$daemon"
  assert_supervised "$dir" "away daemon between cycles"
  assert_equals "healthy:supervised" "$(consumer_state "$dir")" \
    "inbox readiness must accept the away daemon between watcher cycles"
  assert_equals "0 watchdog: healthy" "$(watchdog_verdict "$dir" "$SESSION_PID")" \
    "the watchdog must accept the away daemon between watcher cycles"
  age_beacon "$dir" 330
  assert_equals "0 watchdog: healthy" "$(watchdog_verdict "$dir" "$SESSION_PID" FM_POLL=300)" \
    "the watchdog must not recover a live away daemon inside the long-poll grace"
  stop_owner "$daemon"
  stop_owner "$SESSION_PID"
  pass "the away daemon between watcher cycles is supervision for the guards, inbox readiness and the watchdog"
}

# The same away-mode state with the owner really gone stays loud everywhere.
test_away_daemon_alarm_fires_when_the_daemon_is_gone() {
  local dir daemon scenario poll consumer
  start_session
  for scenario in dead-daemon stale-beacon future-beacon away-off past-grace; do
    dir=$(make_home "away-$scenario")
    start_owner
    daemon=$OWNER_PID
    record_away_daemon "$dir" "$daemon"
    poll=15
    consumer=unknown:no-watcher
    case "$scenario" in
      dead-daemon) stop_owner "$daemon" ;;
      stale-beacon) age_beacon "$dir" 4000; consumer=down:stale-beacon ;;
      future-beacon) age_beacon "$dir" -600; consumer=down:stale-beacon ;;
      away-off) rm -f "$dir/home/state/.afk" ;;
      past-grace) age_beacon "$dir" 365; poll=300; consumer=down:stale-beacon ;;
    esac
    assert_alarms "$dir" "$scenario" "$consumer" FM_POLL="$poll"
    assert_equals "1 watchdog: stale-watcher" "$(watchdog_verdict "$dir" "$SESSION_PID" FM_POLL="$poll")" \
      "$scenario: the watchdog must report the lapse"
    stop_owner "$daemon"
  done
  stop_owner "$SESSION_PID"
  pass "away mode still alarms for a dead daemon, a stale or future-dated beacon, away mode off and a beacon past the poll grace"
}

# A long-poll home's healthy watcher can age its beacon past 300s within one
# poll. With FM_POLL=300 the grace is 360s, and every reader must agree that a
# live holder at 330s is running. (FM_POLL=240 derives exactly the 300s floor,
# so it cannot separate the derived grace from a flat one; it is a negative
# case below.)
test_long_poll_holder_is_running_for_every_reader() {
  local dir holder arm_out arm_pid
  dir=$(make_home long-poll)
  start_owner
  holder=$OWNER_PID
  record_watcher "$dir" "$holder"
  age_beacon "$dir" 330
  assert_supervised "$dir" "long-poll holder" FM_POLL=300
  assert_equals "healthy:supervised" "$(consumer_state "$dir" FM_POLL=300)" \
    "inbox readiness must accept a long-poll holder inside its grace"
  assert_contains "$("${CLEAN_ENV[@]}" PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_POLL=300 \
    "$WATCH" 2>&1)" "watcher: already running pid $holder" \
    "the watcher's pre-claim check must report the long-poll holder running"
  # Only the fresh pre-claim path reports a holder that fails the lock's identity
  # proof as running; the stale path refuses it.
  printf '%s\n' "$dir/other-watcher" > "$dir/home/state/.watch.lock/watcher-path"
  assert_contains "$("${CLEAN_ENV[@]}" PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_POLL=300 \
    "$WATCH" 2>&1)" "watcher: already running pid $holder" \
    "the watcher's pre-claim check must read a 330s beacon as fresh with FM_POLL=300"
  printf '%s\n' "$WATCH" > "$dir/home/state/.watch.lock/watcher-path"
  arm_out="$dir/arm.out"
  "${CLEAN_ENV[@]}" PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_POLL=300 FM_ARM_ATTACH_POLL=0.1 \
    "$ROOT/bin/fm-watch-arm.sh" > "$arm_out" 2>&1 &
  arm_pid=$!
  fm_test_wait_until --while-alive "$arm_pid" --progress-file "$arm_out" -- grep -q '^watcher: ' "$arm_out" || true
  stop_owner "$arm_pid"
  assert_contains "$(cat "$arm_out")" "watcher: attached pid=$holder (beacon " \
    "the arm must attach to the long-poll holder as verified healthy, as the watcher reports it running"
  stop_owner "$holder"
  pass "with FM_POLL=300 the guards, inbox readiness, the arm and the watcher agree a holder at 330s is running"
}

# Loosening the grace must not hide a gone owner or a beacon past the wider grace.
test_long_poll_alarm_fires_when_the_owner_is_gone() {
  local dir holder scenario consumer
  for scenario in dead-holder:330:300 past-grace:400:300 floor:330:240; do
    consumer=down:stale-beacon
    dir=$(make_home "long-poll-${scenario%%:*}")
    start_owner
    holder=$OWNER_PID
    record_watcher "$dir" "$holder"
    if [ "${scenario%%:*}" = dead-holder ]; then
      stop_owner "$holder"
      consumer=unknown:no-watcher
    fi
    scenario=${scenario#*:}
    age_beacon "$dir" "${scenario%%:*}"
    assert_alarms "$dir" "holder at ${scenario%%:*}s with FM_POLL=${scenario#*:}" "$consumer" FM_POLL="${scenario#*:}"
    stop_owner "$holder"
  done
  pass "a long-poll home still alarms for a dead holder, a beacon past its grace, and FM_POLL=240 at 330s"
}

# A new supervisor is one row in the owner table plus its proof.
test_a_new_owner_is_one_table_row() {
  local dir out
  dir=$(make_home table-row)
  age_beacon "$dir" 4000
  # shellcheck disable=SC2016 # The inner bash expands the script, not this shell.
  out=$("${CLEAN_ENV[@]}" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-supervision-lib.sh"
    . "$1/bin/fm-supervision-liveness-lib.sh"
    fm_supervision_liveness "$2"
    printf "%s %s\n" "$FM_SUP_LIVE" "$FM_SUP_REASON"
    proof_relay_bridge() { return 0; }
    FM_SUP_OWNERS+=(relay-bridge:boundary:proof_relay_bridge)
    fm_supervision_liveness "$2"
    printf "%s %s\n" "$FM_SUP_LIVE" "$FM_SUP_REASON"' _ "$ROOT" "$dir/home/state" 2>&1)
  assert_equals "off stale-beacon
live relay-bridge" "$out" "one appended owner row must make the verdict live with that owner"
  pass "a new owner is one table row"
}

fm_test_only
fm_test_run_cases \
  test_away_daemon_owns_supervision_for_every_consumer \
  test_away_daemon_alarm_fires_when_the_daemon_is_gone \
  test_long_poll_holder_is_running_for_every_reader \
  test_long_poll_alarm_fires_when_the_owner_is_gone \
  test_a_new_owner_is_one_table_row \
  -- "$@"
