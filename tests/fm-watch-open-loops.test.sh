#!/usr/bin/env bash
# Watcher integration for the open-work ledger: the detached helper runs from the poll loop,
# a newly overdue row wakes firstmate with a durable row, an unchanged set stays quiet, a ledger
# the helper stopped publishing is its own wake.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
OPEN_LOOPS="$ROOT/bin/fm-open-loops.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-open-loops-tests)

# The shared poll-count seam: each completed watcher poll is recorded, so a test can wait
# for whole cycles instead of guessing durations.
unset _FM_TEST_POLL_OWNER _FM_TEST_POLL_COUNT
sleep() {
  local completed deadline
  if [ "${FUNCNAME[1]:-}" = fm_lock_acquire_wait ] \
    && [ "${FUNCNAME[2]:-}" = fm_wake_append ] \
    && [ "${BASHPID:-$$}" = "${WATCHER_PID:-}" ]; then
    : > "$FM_STATE_OVERRIDE/.test-wake-append-wait-$WATCHER_PID"
  fi
  if [ "${FUNCNAME[1]:-}" = event_wait_or_sleep ] \
    && [ "$BASH_SUBSHELL" -eq 0 ] \
    && [ "${BASHPID:-$$}" = "${WATCHER_PID:-}" ]; then
    if [ "${_FM_TEST_POLL_OWNER:-}" != "$WATCHER_PID" ]; then
      _FM_TEST_POLL_OWNER=$WATCHER_PID
      _FM_TEST_POLL_COUNT=0
    fi
    _FM_TEST_POLL_COUNT=$((_FM_TEST_POLL_COUNT + 1))
    completed="$FM_STATE_OVERRIDE/.test-poll-completed-$WATCHER_PID"
    if ! printf '%s\n' "$_FM_TEST_POLL_COUNT" > "$completed.tmp" \
      || ! mv -f "$completed.tmp" "$completed"; then
      exit 1
    fi
    deadline=$((SECONDS + FM_TEST_STUB_MAX_BLOCK_SECONDS))
    while [ -e "$FM_STATE_OVERRIDE/.test-poll-hold" ]; do
      [ "$SECONDS" -lt "$deadline" ] || exit 1  # fixed-wait: pacing - the poll-hold stub's leak cap (FM_TEST_STUB_MAX_BLOCK_SECONDS); the test releases the hold
      command sleep 0.1
    done
  fi
  command sleep "$@"
}
export -f sleep

watch_wait_diagnostics() {
  local pid=${1:-} status output
  if [ -n "$pid" ]; then
    if is_live_non_zombie "$pid"; then
      ps -p "$pid" -o pid= -o ppid= -o stat= -o command= >&2 2>/dev/null || true
    else
      wait "$pid"
      status=$?
      printf 'watcher fixture: owned child %s exited with status %s\n' "$pid" "$status" >&2
    fi
  fi
  if [ -n "${WATCH_TEST_OUT:-}" ]; then
    for output in "$WATCH_TEST_OUT" "$WATCH_TEST_OUT.err"; do
      [ -f "$output" ] || continue
      printf 'watcher fixture output: %s\n' "$output" >&2
      cat "$output" >&2
    done
  fi
}

wait_watch_exit() {
  local status
  # Wait for the owned watcher to exit, not just to print its wake, however long a
  # loaded host makes that take; a watcher that keeps running is the guard's to stop.
  await_exit "$1"
  status=$?
  if [ "$status" -ne 0 ]; then
    printf 'watcher fixture: owned child %s wait returned status %s\n' "$1" "$status" >&2
    watch_wait_diagnostics
  fi
  return "$status"
}


polls_reached() {  # <completed-file> <count>
  local now
  now=$(cat "$1" 2>/dev/null) || return 1
  case "$now" in ''|*[!0-9]*) return 1 ;; esac
  [ "$now" -ge "$2" ]
}

# Wait for two further completed polls of a live watcher (its own unit of work), then
# require it still alive: an exit in between is the wake the caller says must not happen.
wait_poll_cycle() {  # <state> <pid>
  local pid=$2 completed="$1/.test-poll-completed-$2" first
  first=$(cat "$completed" 2>/dev/null || true)
  case "$first" in
    ''|*[!0-9]*) first=0 ;;
  esac
  if fm_test_wait_until --while-alive "$pid" --progress-file "$completed" -- polls_reached "$completed" "$((first + 2))" \
    && is_live_non_zombie "$pid"; then
    return 0
  fi
  printf 'watcher fixture: pid %s did not complete two further polls alive\n' "$pid" >&2
  watch_wait_diagnostics "$pid"
  return 1
}

wait_for_file() {  # <path> [owned-pid]
  local path=$1 pid=${2:-} alive=()
  [ -z "$pid" ] || alive=(--while-alive "$pid")
  fm_test_wait_until ${alive[@]+"${alive[@]}"} --progress-file "$path" -- test -e "$path" && return 0
  printf 'watcher fixture: did not observe %s\n' "$path" >&2
  watch_wait_diagnostics "$pid"
  return 1
}


# Portable mtime in epoch seconds. Platform-detected, never the `stat -f || stat -c`
# fallback (which writes a partial filesystem dump on Linux; see fm-watch.sh).
file_mtime() {
  if [ "$(uname)" = Darwin ]; then stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}

# Set <file>'s mtime to exactly <epoch> seconds, for aging a busy-turn marker by
# a precise amount (touch -t takes a local-time stamp, not an epoch, on both
# platforms, so convert via BSD `date -r` or GNU `date -d @`).
set_mtime() {  # <epoch> <file>
  local epoch=$1 f=$2 stamp
  if stamp=$(date -r "$epoch" +%Y%m%d%H%M.%S 2>/dev/null); then
    touch -t "$stamp" "$f"
  else
    stamp=$(date -d "@$epoch" +%Y%m%d%H%M.%S)
    touch -t "$stamp" "$f"
  fi
}


# The watcher is the only poll loop here, so its wait is the only sleep to shorten.
reap() {
  local rc
  kill "$1" 2>/dev/null || true
  wait_watch_exit "$1"
  rc=$?
  [ "$rc" -ne 124 ] || fail "watcher pid $1 did not exit within the fixture wait budget after TERM"
}

ack_stopped_cycle() {  # <state>
  local state=$1 err sequence generation id
  err="$state/.test-cycle-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  # These isolated watcher fixtures defer newly presented work rather than inventing delivery proof.
  if ! FM_STATE_OVERRIDE="$state" "$OPEN_LOOPS" --check-actions >/dev/null; then
    local recheck
    recheck=$(python3 -c 'import datetime as d; print((d.datetime.now(d.timezone.utc)+d.timedelta(hours=1)).isoformat())')
    for id in $(FM_STATE_OVERRIDE="$state" "$OPEN_LOOPS" --check-actions | sed -n 's/^  "\([^"]*\)",.*/\1/p'); do
      FM_STATE_OVERRIDE="$state" "$OPEN_LOOPS" action "$id" deferred --evidence 'isolated watcher fixture awaits its next cycle' \
        --recheck "$recheck" >/dev/null || return 1
    done
  fi
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

# Start a watcher with every other cadence switched off, so only the ledger path can fire.
watch_ledger() {  # <state> <fakebin> <out> [extra env...]
  local state=$1 fakebin=$2 out=$3
  shift 3
  # age_of reports missing files as 999999: unrelated cadence work must stay
  # disabled even before its publication or cadence marker exists.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=99999999 FM_HEARTBEAT=99999999 FM_HOME_SUMMARY_INTERVAL=99999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 env "$@" "$WATCH" > "$out" 2> "$out.err" &
  WATCH_TEST_OUT=$out
}

publish_ledger() {  # <state> <overdue-id>...
  local state=$1 rows='' id
  shift
  for id in "$@"; do
    rows="${rows:+$rows,}{\"id\":\"$id\",\"category\":\"missing_worker\",\"subject\":\"$id\",\"owner\":\"firstmate\",\"next_action\":\"recover\",\"age_seconds\":9999,\"limit_seconds\":600,\"overdue\":true}"
  done
  printf '{"schema":"fm-open-loops.v1","generated_epoch":%s,"home":"%s","complete":true,"rows":[%s]}\n' \
    "$(date +%s)" "${FM_HOME:-${FM_ROOT_OVERRIDE:-$ROOT}}" "$rows" > "$state/open-loops.json"
}

# A stand-in reconciler: records that it ran and publishes one overdue row, like the real helper.
install_helper() {  # <fakebin>
  cat > "$1/fake-open-loops" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --heartbeat ] || exit 2
: >> "$FM_STATE_OVERRIDE/.helper-ran"
printf '{"schema":"fm-open-loops.v1","generated_epoch":%s,"home":"%s","complete":false,"rows":[{"id":"degraded","category":"coverage","subject":"ledger degraded","owner":"firstmate","next_action":"restore","age_seconds":null,"limit_seconds":0,"overdue":true}]}\n' "$(date +%s)" "${FM_HOME:-${FM_ROOT_OVERRIDE:-/}}" > "$FM_STATE_OVERRIDE/open-loops.json"
SH
  chmod +x "$1/fake-open-loops"
}

assert_ledger_queue_reason() {  # <state> <out> <key> [expected-overdue-count for ordinary wake]
  local state=$1 out=$2 key=$3 expected_count=${4:-} payload reason
  payload=$(awk -F '\t' -v key="$key" '$3 == "check" && $4 == key { print $5 }' "$state/.wake-queue")
  reason=$(cat "$out")
  case "$reason" in
    "check: $key ("*) ;;
    *) fail "ledger wake did not use its canonical check reason: $reason" ;;
  esac
  [ "$payload" = "$reason" ] || fail "queued ledger reason differs from watcher output: $payload / $reason"
  if [ -n "$expected_count" ]; then
    [ "$payload" = "check: open-loop-ledger ($expected_count overdue assigned obligations; read state/open-loops.json)" ] \
      || fail "unexpected overdue count in queued ledger reason: $payload"
  fi
}

test_overdue_row_wakes_with_a_durable_row() {
  local dir state fakebin out pid
  dir=$(make_case ledger-wake); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  publish_ledger "$state" lost-launcher
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999
  pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "watcher did not exit for an overdue ledger row"; }
  grep -q 'check: open-loop-ledger (1 overdue' "$out" || fail "wake reason missing the overdue count: $(cat "$out")"
  assert_ledger_queue_reason "$state" "$out" open-loop-ledger
  [ -s "$state/.open-loops-surfaced" ] || fail "surfacing marker was not recorded"
  pass "an overdue ledger row wakes firstmate and leaves a durable queue row"
}

test_unchanged_overdue_set_stays_quiet_then_new_row_wakes() {
  local dir state fakebin out pid
  dir=$(make_case ledger-quiet); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  publish_ledger "$state" lost-launcher
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999
  pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "first overdue ledger did not wake"; }
  ack_stopped_cycle "$state" || fail "could not acknowledge the first wake"
  # The same set, republished, is already known: absorbed without an exit or a queue row.
  publish_ledger "$state" lost-launcher
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999
  pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "an unchanged overdue set woke again"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "an unchanged overdue set was queued again"; }
  # A newly overdue row changes the set, so it wakes at once.
  publish_ledger "$state" lost-launcher forgotten-guard
  wait_watch_exit "$pid" || { reap "$pid"; fail "a newly overdue row did not wake"; }
  grep -q '2 overdue' "$state/.wake-queue" || fail "new overdue row was not queued: $(cat "$state/.wake-queue")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the new row wake"
  jq '.rows[0].evidence = "worker resumed with a new status"' "$state/open-loops.json" > "$state/changed-ledger"
  mv "$state/changed-ledger" "$state/open-loops.json"
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999
  pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "changed evidence with the same row ids did not wake"; }
  assert_ledger_queue_reason "$state" "$out" open-loop-ledger
  pass "unchanged evidence stays quiet; new rows and changed evidence wake immediately"
}

test_resurface_wake_is_periodic_and_separate_from_changes() {
  local dir state fakebin out pid resurfaced before
  dir=$(make_case ledger-resurface-split); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  resurfaced="$state/.open-loops-resurfaced"
  publish_ledger "$state" lost-launcher
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999 FM_OPEN_LOOPS_RESURFACE=3600
  pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "first overdue ledger did not wake"; }
  assert_ledger_queue_reason "$state" "$out" open-loop-ledger
  [ -e "$resurfaced" ] || fail "the first surfaced row did not start the resurface period"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first wake"
  set_mtime "$(( $(date +%s) - 1800 ))" "$resurfaced"
  before=$(file_mtime "$resurfaced")
  publish_ledger "$state" lost-launcher forgotten-guard
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999 FM_OPEN_LOOPS_RESURFACE=3600
  pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "a new row did not wake"; }
  assert_ledger_queue_reason "$state" "$out" open-loop-ledger
  ! grep -q 'open-loop-ledger-resurface' "$state/.wake-queue" || fail "a single new row queued the periodic list"
  [ "$(file_mtime "$resurfaced")" = "$before" ] || fail "a change wake restamped the resurface cooldown"
  ack_stopped_cycle "$state" || fail "could not acknowledge the change wake"
  set_mtime "$(( $(date +%s) - 3700 ))" "$resurfaced"
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999 FM_OPEN_LOOPS_RESURFACE=3600
  pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "the resurface interval passed without the periodic wake"; }
  assert_ledger_queue_reason "$state" "$out" open-loop-ledger-resurface
  ack_stopped_cycle "$state" || fail "could not acknowledge the resurface wake"
  # Changes in the due cycle must not starve the periodic list.
  set_mtime "$(( $(date +%s) - 3700 ))" "$resurfaced"
  publish_ledger "$state" lost-launcher forgotten-guard resumed-worker
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999 FM_OPEN_LOOPS_RESURFACE=3600
  pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "changed rows suppressed a due periodic wake"; }
  assert_ledger_queue_reason "$state" "$out" open-loop-ledger-resurface
  grep -q "$(printf '\tcheck\topen-loop-ledger\t')" "$state/.wake-queue" \
    || fail "a due periodic wake suppressed the changed-row wake"
  ack_stopped_cycle "$state" || fail "could not acknowledge simultaneous change and periodic wakes"
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999 FM_OPEN_LOOPS_RESURFACE=3600
  pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "the periodic list repeated within its interval"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "the periodic list was queued twice in one interval"; }
  reap "$pid"
  pass "row changes wake without the periodic list; the resurface wake carries it once per interval"
}

test_ledger_without_overdue_rows_is_silent() {
  local dir state fakebin out pid
  dir=$(make_case ledger-clean); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  publish_ledger "$state"
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999
  pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "watcher exited for a ledger with no overdue rows"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "a clean ledger queued a wake"; }
  reap "$pid"
  pass "a ledger with no overdue rows is silent"
}

test_detached_helper_runs_and_a_blind_ledger_wakes() {
  local dir state fakebin out pid
  dir=$(make_case ledger-helper); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  install_helper "$fakebin"
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=1 FM_OPEN_LOOPS_BIN="$fakebin/fake-open-loops"
  pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "a degraded ledger published by the helper did not wake"; }
  [ -e "$state/.helper-ran" ] || fail "the watcher never ran the detached reconciler"
  grep -q 'open-loop-ledger' "$state/.wake-queue" || fail "degraded ledger wake was not durably queued"
  pass "the watcher runs the reconciler detached and a partly blind ledger still wakes"
}

test_missing_ledger_collects_with_large_interval_and_then_throttles() {
  local dir state fakebin out pid
  dir=$(make_case ledger-large-interval); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  install_helper "$fakebin"
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=1209600 \
    FM_OPEN_LOOPS_BIN="$fakebin/fake-open-loops"
  pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "a missing ledger was not collected with a large interval"; }
  [ -e "$state/.helper-ran" ] || fail "the initial collector did not run"
  [ -e "$state/.open-loops-started" ] || fail "initial collection did not record its start"
  assert_ledger_queue_reason "$state" "$out" open-loop-ledger
  ack_stopped_cycle "$state" || fail "could not acknowledge the initial large-interval collection"
  rm -f "$state/.helper-ran"
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=1209600 \
    FM_OPEN_LOOPS_BIN="$fakebin/fake-open-loops"
  pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "a fresh large-interval ledger did not stay quiet"; }
  [ ! -e "$state/.helper-ran" ] || { reap "$pid"; fail "a fresh ledger was collected before its interval"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "the acknowledged ledger woke again"; }
  reap "$pid"
  pass "a missing ledger collects with a large interval and its fresh publication stays throttled"
}

test_unpublished_ledger_is_its_own_wake() {
  local dir state fakebin out pid
  dir=$(make_case ledger-stale); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  publish_ledger "$state"
  set_mtime "$(( $(date +%s) - 600 ))" "$state/open-loops.json"
  # The helper path fails without publishing, so the old ledger stays old.
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/failing-open-loops"
  chmod +x "$fakebin/failing-open-loops"
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=10 FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops"
  pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "a ledger nobody refreshes did not wake"; }
  grep -q 'check: open-loop-ledger-stale' "$out" || fail "stale wake reason missing: $(cat "$out")"
  assert_ledger_queue_reason "$state" "$out" open-loop-ledger-stale
  pass "a ledger the reconciler stopped publishing is its own wake"
}

test_failed_publication_retries_the_same_ledger() {
  local kind failure dir state fakebin out pid rc marker failed_path key count before
  for kind in overdue stale missing; do
    for failure in queue sequence recovery; do
      dir=$(make_case "ledger-retry-$kind-$failure")
      state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
      publish_ledger "$state"
      printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/failing-open-loops"
      chmod +x "$fakebin/failing-open-loops"
      : > "$state/.test-poll-hold"
      watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=60 \
        FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops"
      pid=$!
      wait_for_file "$state/.test-poll-completed-$pid" "$pid" \
        || { reap "$pid"; fail "$kind/$failure watcher did not arm"; }
      case "$failure" in
        queue) failed_path="$state/.wake-queue" ;;
        sequence) failed_path="$state/.wake-queue.seq" ;;
        recovery) failed_path="$state/.watcher-down" ;;
      esac
      mkdir "$failed_path" || fail "could not block $failure publication"
      if [ "$kind" = overdue ]; then
        marker="$state/.open-loops-surfaced"; key=open-loop-ledger
        publish_ledger "$state" lost-launcher forgotten-guard
      else
        marker="$state/.open-loops-stale-surfaced"; key=open-loop-ledger-stale
        if [ "$kind" = missing ]; then
          rm -f "$state/open-loops.json"
          : > "$state/.open-loops-started"
          set_mtime "$(( $(date +%s) - 600 ))" "$state/.open-loops-started"
        else
          set_mtime "$(( $(date +%s) - 600 ))" "$state/open-loops.json"
        fi
      fi
      rm -f "$state/.test-poll-hold"
      wait_watch_exit "$pid"
      rc=$?
      [ "$rc" -ne 124 ] || { reap "$pid"; fail "$kind/$failure did not refuse the failed publication"; }
      [ "$rc" -ne 0 ] || fail "$kind/$failure reported success without publishing"
      [ ! -e "$marker" ] || fail "$kind/$failure suppressed a wake that was never published"
      if [ "$failure" != queue ]; then
        [ ! -s "$state/.wake-queue" ] || fail "$kind/$failure queued an unexpected wake"
      fi
      rmdir "$failed_path" || fail "could not repair $failure publication"
      watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=60 \
        FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops"
      pid=$!
      wait_watch_exit "$pid" \
        || { reap "$pid"; fail "$kind/$failure retry lost the identical ledger notification"; }
      count=$(awk -F '\t' -v key="$key" '$3 == "check" && $4 == key { n++ } END { print n+0 }' "$state/.wake-queue")
      [ "$count" -eq 1 ] || fail "$kind/$failure retry published $count ledger notifications"
      assert_ledger_queue_reason "$state" "$out" "$key"
      if [ "$kind" = overdue ]; then
        grep -q '2 overdue assigned obligations' "$state/.wake-queue" \
          || fail "$kind/$failure retry changed the overdue set"
      fi
      [ -e "$marker" ] || fail "$kind/$failure successful retry did not record its cooldown"
      before=$(file_mtime "$marker")
      ack_stopped_cycle "$state" || fail "$kind/$failure retry could not be acknowledged"
      watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=60 \
        FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops"
      pid=$!
      wait_poll_cycle "$state" "$pid" \
        || { reap "$pid"; fail "$kind/$failure successful publication did not retain its cooldown"; }
      [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "$kind/$failure cooldown queued another wake"; }
      [ "$(file_mtime "$marker")" = "$before" ] \
        || { reap "$pid"; fail "$kind/$failure cooldown advanced without a new notification"; }
      reap "$pid"
    done
  done
  pass "queue, sequence, and recovery publication failures retry identical overdue and stale ledgers without losing cooldown"
}

test_blocked_publication_does_not_commit_cooldown() {
  local kind dir state fakebin out pid marker key
  for kind in overdue stale; do
    dir=$(make_case "ledger-lock-$kind")
    state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
    publish_ledger "$state"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/failing-open-loops"
    chmod +x "$fakebin/failing-open-loops"
    : > "$state/.test-poll-hold"
    watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=60 \
      FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops"
    pid=$!
    wait_for_file "$state/.test-poll-completed-$pid" "$pid" \
      || { reap "$pid"; fail "$kind lock fixture did not arm"; }
    mkdir "$state/.wake-queue.lock" || fail "could not block the wake queue lock"
    printf '%s\n' "$$" > "$state/.wake-queue.lock/pid"
    if [ "$kind" = overdue ]; then
      marker="$state/.open-loops-surfaced"; key=open-loop-ledger
      publish_ledger "$state" lost-launcher
    else
      marker="$state/.open-loops-stale-surfaced"; key=open-loop-ledger-stale
      set_mtime "$(( $(date +%s) - 600 ))" "$state/open-loops.json"
    fi
    rm -f "$state/.test-poll-hold"
    wait_for_file "$state/.test-wake-append-wait-$pid" "$pid" \
      || { reap "$pid"; fail "$kind publication did not wait for its queue lock"; }
    [ ! -e "$marker" ] || { reap "$pid"; fail "$kind committed cooldown while publication was blocked"; }
    [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "$kind bypassed the queue lock"; }
    rm -f "$state/.wake-queue.lock/pid"
    rmdir "$state/.wake-queue.lock"
    wait_watch_exit "$pid" \
      || { reap "$pid"; fail "$kind notification was lost after its queue lock was repaired"; }
    assert_ledger_queue_reason "$state" "$out" "$key"
    [ -e "$marker" ] || fail "$kind lock repair did not commit cooldown after publication"
  done
  pass "overdue and stale publication wait for their queue lock before committing cooldown"
}

test_retained_collector_survives_watcher_restart_without_overlap() {
  local dir state fakebin out pid scanner scans retained
  dir=$(make_case ledger-retained-collector)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  mkdir -p "$dir/collector-bin" "$dir/data" "$dir/config" "$dir/projects" "$dir/nm"
  cp "$ROOT/bin/fm-open-loops.sh" "$ROOT/bin/fm_open_loops.py" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-gh-rest.sh" "$dir/collector-bin/"
  cat > "$dir/collector-bin/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --home-input ] || exit 2
printf '%s\n' "$PPID" >> "$FM_HOME/.collector-pids"
: > "$FM_HOME/.collector-started"
deadline=$((SECONDS + FM_TEST_STUB_MAX_BLOCK_SECONDS))
while [ ! -e "$FM_HOME/.collector-release" ]; do
  [ -d "$FM_HOME" ] && [ "$SECONDS" -lt "$deadline" ] || exit 1  # fixed-wait: pacing - the held collector stub's leak cap (FM_TEST_STUB_MAX_BLOCK_SECONDS); the test releases it
  sleep 0.1
done
printf '%s\n' '{"schema":"fm-fleet-home-input.v1","tasks":[],"backlog":{"present":true,"records":[{"id":"retained-obligation","structured":true,"state":"in_flight","requires_child_metadata":true,"since":"2000-01-01T00:00:00Z"}]}}'
SH
  chmod +x "$dir/collector-bin/fm-fleet-snapshot.sh"
  publish_ledger "$state" lost-launcher
  set_mtime "$(( $(date +%s) - 90 ))" "$state/open-loops.json"
  watch_ledger "$state" "$fakebin" "$out" FM_HOME="$dir" NM_HOME="$dir/nm" \
    FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_PROJECTS_OVERRIDE="$dir/projects" FM_OPEN_LOOPS_INTERVAL=60 \
    FM_OPEN_LOOPS_BIN="$dir/collector-bin/fm-open-loops.sh"
  pid=$!
  wait_watch_exit "$pid" \
    || { : > "$dir/.collector-release"; reap "$pid"; fail "the first watcher did not wake during its detached scan"; }
  wait_for_file "$dir/.collector-started" \
    || { : > "$dir/.collector-release"; fail "the detached real collector never reached its source"; }
  scanner=$(cat "$dir/.collector-pids")
  ack_stopped_cycle "$state" \
    || { : > "$dir/.collector-release"; fail "the first detached-scan wake could not be acknowledged"; }
  watch_ledger "$state" "$fakebin" "$out" FM_HOME="$dir" NM_HOME="$dir/nm" \
    FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_PROJECTS_OVERRIDE="$dir/projects" FM_OPEN_LOOPS_INTERVAL=60 \
    FM_OPEN_LOOPS_BIN="$dir/collector-bin/fm-open-loops.sh"
  pid=$!
  wait_poll_cycle "$state" "$pid" \
    || { : > "$dir/.collector-release"; reap "$pid"; fail "the restarted watcher blocked or woke before the retained scan completed"; }
  scans=$(wc -l < "$dir/.collector-pids" | tr -d '[:space:]')
  retained=0
  kill -0 "$scanner" 2>/dev/null && retained=1
  : > "$dir/.collector-release"
  # Collection and delivery have separate milestones, just as the synchronous real
  # collector fixtures below do. Do not charge collection to the watcher-exit wait,
  # or mistake an old ledger or a degraded coverage row for the retained publication.
  fm_test_wait_until --progress-file "$state/open-loops.json" -- jq -e '.complete == true and any(.rows[]; .subject == "retained-obligation" and .category == "missing_worker" and .overdue)' \
    "$state/open-loops.json" \
    || { watch_wait_diagnostics "$pid"; reap "$pid"; fail "the retained scan did not publish its actual owned obligation"; }
  wait_watch_exit "$pid" \
    || { reap "$pid"; fail "the retained scan did not publish and wake the restarted watcher"; }
  [ "$retained" -eq 1 ] || fail "the original scan did not survive its watcher's actionable exit"
  [ "$scans" -eq 1 ] || fail "watcher restart overlapped $scans collectors before publication"
  [ "$(wc -l < "$dir/.collector-pids" | tr -d '[:space:]')" -eq 1 ] \
    || fail "a queued collector scanned after the retained publication"
  jq -e '.complete == true and any(.rows[]; .subject == "retained-obligation" and .category == "missing_worker" and .overdue)' \
    "$state/open-loops.json" >/dev/null || fail "the retained scan did not publish its actual owned obligation"
  grep -q 'open-loop-ledger' "$state/.wake-queue" || fail "the retained scan publication was not surfaced durably"
  pass "a retained collector survives watcher exit, rejects overlapping restart scans, and publishes without starvation"
}

install_failing_helper() {
  # shellcheck disable=SC2016 # The generated helper expands this variable at runtime.
  printf '#!/usr/bin/env bash\n: > "$FM_STATE_OVERRIDE/.helper-ran"\nexit 1\n' > "$1/failing-open-loops"
  chmod +x "$1/failing-open-loops"
}

install_test_clock() {
  local real_date
  real_date=$(command -v date)
  cat > "$1/date" <<SH
#!/usr/bin/env bash
if [ "\$#" -eq 1 ] && [ "\${1:-}" = +%s ] && [ -n "\${FM_TEST_DATE_NOW:-}" ]; then
  printf '%s\n' "\$FM_TEST_DATE_NOW"
else
  exec "$real_date" "\$@"
fi
SH
  chmod +x "$1/date"
  cat > "$1/clock-env.sh" <<'SH'
if [ -n "${FM_TEST_PREVIOUS_BASH_ENV:-}" ] \
  && [ "$FM_TEST_PREVIOUS_BASH_ENV" != "${BASH_ENV:-}" ]; then
  . "$FM_TEST_PREVIOUS_BASH_ENV"
fi
if [ "${BASH_VERSINFO[0]}" -gt 4 ] \
  || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then
  printf() {
    if [ -n "${FM_TEST_DATE_NOW:-}" ] && [ "${1:-}" = -v ] \
      && [ "${3:-}" = '%(%s)T' ] && [ "${4:-}" = -1 ]; then
      builtin printf -v "$2" '%s' "$FM_TEST_DATE_NOW"
    else
      builtin printf "$@"
    fi
  }
fi
SH
}

test_decimal_interval_and_zero_defaults() (
  local value dir state fakebin out pid now
  for value in 08 09 0100 0 00 000 invalid; do
    dir=$(make_case "ledger-interval-$value")
    state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
    now=$(date +%s)
    install_test_clock "$fakebin"
    install_failing_helper "$fakebin"
    publish_ledger "$state"
    set_mtime "$now" "$state/open-loops.json"
    case "$value" in
      08|09) set_mtime "$((now - 600))" "$state/open-loops.json" ;;
      0100) set_mtime "$((now - 250))" "$state/open-loops.json" ;;
      *) set_mtime "$((now - 100))" "$state/open-loops.json" ;;
    esac
    watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL="$value" \
      FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops" FM_TEST_DATE_NOW="$now" \
      FM_CHECK_INTERVAL=99999999 FM_HEARTBEAT=99999999 FM_HOME_SUMMARY_INTERVAL=99999999 \
      BASH_ENV="$fakebin/clock-env.sh" FM_TEST_PREVIOUS_BASH_ENV="${BASH_ENV:-}"
    pid=$!
    case "$value" in
      08|09)
        wait_watch_exit "$pid" || { reap "$pid"; fail "decimal interval $value did not surface stale publication"; }
        grep -q 'open-loop-ledger-stale' "$state/.wake-queue" || fail "interval $value did not queue a durable stale wake"
        ;;
      *)
        wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "interval $value woke before its decimal stale threshold"; }
        [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "interval $value queued an early stale wake"; }
        if [ "$value" = 0100 ]; then
          [ -e "$state/.helper-ran" ] || { reap "$pid"; fail "decimal interval 0100 did not refresh after 250 seconds"; }
        else
          [ ! -e "$state/.helper-ran" ] || { reap "$pid"; fail "interval $value did not use the 600-second default"; }
        fi
        reap "$pid"
        ;;
    esac
  done
  pass "leading-zero intervals use decimal refresh/stale thresholds and all zero spellings fall back"
)

test_decimal_resurface_and_zero_defaults() (
  local kind value dir state fakebin out pid marker interval age now
  for kind in overdue stale; do
    for value in 0100 0 00 000 invalid; do
      dir=$(make_case "ledger-resurface-$kind-$value")
      state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
      now=$(date +%s)
      install_test_clock "$fakebin"
      install_failing_helper "$fakebin"
      interval=999999
      if [ "$kind" = overdue ]; then
        publish_ledger "$state" unchanged-obligation
        set_mtime "$now" "$state/open-loops.json"
        marker="$state/.open-loops-resurfaced"
      else
        publish_ledger "$state"
        set_mtime "$((now - 600))" "$state/open-loops.json"
        marker="$state/.open-loops-stale-surfaced"
        interval=10
      fi
      watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL="$interval" \
        FM_OPEN_LOOPS_RESURFACE="$value" FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops" \
        FM_TEST_DATE_NOW="$now" FM_CHECK_INTERVAL=99999999 FM_HEARTBEAT=99999999 \
        FM_HOME_SUMMARY_INTERVAL=99999999 BASH_ENV="$fakebin/clock-env.sh" \
        FM_TEST_PREVIOUS_BASH_ENV="${BASH_ENV:-}"
      pid=$!
      wait_watch_exit "$pid" || { reap "$pid"; fail "$kind initial wake failed for resurface $value"; }
      ack_stopped_cycle "$state" || fail "could not acknowledge $kind resurface fixture"
      age=100
      [ "$value" != 0100 ] || age=85
      set_mtime "$((now - age))" "$marker"
      watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL="$interval" \
        FM_OPEN_LOOPS_RESURFACE="$value" FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops" \
        FM_TEST_DATE_NOW="$now" FM_CHECK_INTERVAL=99999999 FM_HEARTBEAT=99999999 \
        FM_HOME_SUMMARY_INTERVAL=99999999 BASH_ENV="$fakebin/clock-env.sh" \
        FM_TEST_PREVIOUS_BASH_ENV="${BASH_ENV:-}"
      pid=$!
      wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$kind resurface $value did not preserve its decimal/default cooldown"; }
      [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "$kind resurface $value queued prematurely"; }
      if [ "$value" = 0100 ]; then
        set_mtime "$((now - 120))" "$marker"
        wait_watch_exit "$pid" || { reap "$pid"; fail "$kind decimal resurface did not expire after 100 seconds"; }
        grep -q 'open-loop-ledger' "$state/.wake-queue" || fail "$kind decimal resurface expiry was not durable"
      else
        reap "$pid"
      fi
    done
  done
  pass "both stale and overdue cooldowns use decimal resurface seconds and all zero spellings fall back"
)

test_real_publication_rearms_stale_incidents_without_resetting_overdue() {
  local second dir state fakebin out pid digest surfaced
  for second in aged missing; do
    dir=$(make_case "ledger-recovery-$second")
    state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
    mkdir -p "$dir/collector-bin" "$dir/data" "$dir/config" "$dir/projects" "$dir/nm"
    cp "$ROOT/bin/fm-open-loops.sh" "$ROOT/bin/fm_open_loops.py" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-gh-rest.sh" "$dir/collector-bin/"
    cat > "$dir/collector-bin/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --home-input ] || exit 2
printf '%s\n' '{"schema":"fm-fleet-home-input.v1","tasks":[],"backlog":{"present":true,"records":[{"id":"recovery-obligation","structured":true,"state":"in_flight","requires_child_metadata":true,"since":"2000-01-01T00:00:00Z"}]}}'
SH
    chmod +x "$dir/collector-bin/fm-fleet-snapshot.sh"
    install_failing_helper "$fakebin"
    FM_HOME="$dir" NM_HOME="$dir/nm" FM_STATE_OVERRIDE="$state" \
      FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      FM_PROJECTS_OVERRIDE="$dir/projects" "$dir/collector-bin/fm-open-loops.sh" --heartbeat \
      || fail "real collector could not publish initial recovery fixture"
    watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999
    pid=$!
    wait_watch_exit "$pid" || { reap "$pid"; fail "initial real overdue publication did not wake"; }
    ack_stopped_cycle "$state" || fail "could not acknowledge initial overdue recovery fixture"
    digest=$(cat "$state/.open-loops-surfaced")
    surfaced=$(file_mtime "$state/.open-loops-surfaced")
    set_mtime "$(( $(date +%s) - 600 ))" "$state/open-loops.json"
    watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=10 \
      FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops"
    pid=$!
    wait_watch_exit "$pid" || { reap "$pid"; fail "first stale incident did not wake"; }
    [ -e "$state/.open-loops-stale-surfaced" ] || fail "first incident did not commit stale cooldown"
    ack_stopped_cycle "$state" || fail "could not acknowledge first stale incident"
    FM_HOME="$dir" NM_HOME="$dir/nm" FM_STATE_OVERRIDE="$state" \
      FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      FM_PROJECTS_OVERRIDE="$dir/projects" "$dir/collector-bin/fm-open-loops.sh" --heartbeat \
      || fail "real collector could not publish recovery while watcher was stopped"
    jq -e '.complete == true and any(.rows[]; .subject == "recovery-obligation" and .overdue)' \
      "$state/open-loops.json" >/dev/null || fail "recovery did not publish the actual obligation"
    [ ! -e "$state/.open-loops-stale-surfaced" ] || fail "successful real publication did not rearm stale suppression"
    [ "$(cat "$state/.open-loops-surfaced")" = "$digest" ] \
      && [ "$(file_mtime "$state/.open-loops-surfaced")" = "$surfaced" ] \
      || fail "recovery publication reset unchanged overdue cooldown"
    watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999
    pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "fresh recovery re-alerted unchanged overdue rows"; }
    [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "fresh recovery queued unchanged overdue rows"; }
    reap "$pid"
    if [ "$second" = aged ]; then
      set_mtime "$(( $(date +%s) - 600 ))" "$state/open-loops.json"
    else
      rm "$state/open-loops.json"
      : > "$state/.open-loops-started"
      set_mtime "$(( $(date +%s) - 600 ))" "$state/.open-loops-started"
    fi
    watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=10 \
      FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops"
    pid=$!
    wait_watch_exit "$pid" || { reap "$pid"; fail "$second second stale incident was suppressed by the first cooldown"; }
    grep -q 'check: open-loop-ledger-stale' "$out" || fail "$second second incident was not an actionable stale exit"
    grep -q 'open-loop-ledger-stale' "$state/.wake-queue" || fail "$second second stale incident was not durable"
    [ -e "$state/.open-loops-stale-surfaced" ] || fail "$second second incident did not commit its own cooldown"
  done
  pass "real publication between stopped watchers rearms aged/missing stale incidents without resetting overdue cooldown"
}

test_fresh_observation_rearms_recovery_during_blocked_stale_append() {
  local kind dir state fakebin out pid digest surfaced cooldown count
  for kind in aged missing; do
    dir=$(make_case "ledger-blocked-recovery-$kind")
    state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
    mkdir -p "$dir/collector-bin" "$dir/data" "$dir/config" "$dir/projects" "$dir/nm"
    cp "$ROOT/bin/fm-open-loops.sh" "$ROOT/bin/fm_open_loops.py" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-gh-rest.sh" "$dir/collector-bin/"
    cat > "$dir/collector-bin/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --home-input ] || exit 2
printf '%s\n' '{"schema":"fm-fleet-home-input.v1","tasks":[],"backlog":{"present":true,"records":[{"id":"blocked-recovery-obligation","structured":true,"state":"in_flight","requires_child_metadata":true,"since":"2000-01-01T00:00:00Z"}]}}'
SH
    chmod +x "$dir/collector-bin/fm-fleet-snapshot.sh"
    install_failing_helper "$fakebin"
    FM_HOME="$dir" NM_HOME="$dir/nm" FM_STATE_OVERRIDE="$state" \
      FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      FM_PROJECTS_OVERRIDE="$dir/projects" "$dir/collector-bin/fm-open-loops.sh" --heartbeat \
      || fail "$kind real collector could not publish the blocked-recovery fixture"
    watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999 \
      FM_OPEN_LOOPS_RESURFACE=21600
    pid=$!
    wait_watch_exit "$pid" \
      || { reap "$pid"; fail "$kind initial overdue publication did not wake"; }
    ack_stopped_cycle "$state" || fail "$kind initial overdue wake could not be acknowledged"
    digest=$(cat "$state/.open-loops-surfaced")
    surfaced=$(file_mtime "$state/.open-loops-surfaced")
    : > "$state/.test-poll-hold"
    watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=60 \
      FM_OPEN_LOOPS_RESURFACE=21600 FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops"
    pid=$!
    wait_for_file "$state/.test-poll-completed-$pid" "$pid" \
      || { reap "$pid"; fail "$kind blocked-recovery watcher did not arm"; }
    mkdir "$state/.wake-queue.lock" || fail "$kind could not block the wake queue"
    printf '%s\n' "$$" > "$state/.wake-queue.lock/pid"
    if [ "$kind" = aged ]; then
      set_mtime "$(( $(date +%s) - 600 ))" "$state/open-loops.json"
    else
      rm "$state/open-loops.json"
      : > "$state/.open-loops-started"
      set_mtime "$(( $(date +%s) - 600 ))" "$state/.open-loops-started"
    fi
    rm -f "$state/.test-poll-hold"
    wait_for_file "$state/.test-wake-append-wait-$pid" "$pid" \
      || { reap "$pid"; fail "$kind stale notification did not block in queue append"; }
    [ ! -e "$state/.open-loops-stale-surfaced" ] \
      || { reap "$pid"; fail "$kind blocked append committed stale suppression"; }
    [ ! -s "$state/.wake-queue" ] \
      || { reap "$pid"; fail "$kind blocked append bypassed the queue lock"; }
    FM_HOME="$dir" NM_HOME="$dir/nm" FM_STATE_OVERRIDE="$state" \
      FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      FM_PROJECTS_OVERRIDE="$dir/projects" "$dir/collector-bin/fm-open-loops.sh" --heartbeat \
      || { reap "$pid"; fail "$kind real collector could not recover during blocked append"; }
    jq -e '.complete == true and any(.rows[]; .subject == "blocked-recovery-obligation" and .overdue)' \
      "$state/open-loops.json" >/dev/null \
      || { reap "$pid"; fail "$kind concurrent recovery did not publish the real obligation"; }
    [ ! -e "$state/.open-loops-stale-surfaced" ] \
      || { reap "$pid"; fail "$kind recovery publication retained stale suppression"; }
    rm -f "$state/.wake-queue.lock/pid"
    rmdir "$state/.wake-queue.lock"
    wait_watch_exit "$pid" \
      || { reap "$pid"; fail "$kind historical stale wake was lost after queue release"; }
    count=$(awk -F '\t' '$3 == "check" && $4 == "open-loop-ledger-stale" { n++ } END { print n+0 }' "$state/.wake-queue")
    [ "$count" -eq 1 ] || fail "$kind historical stale notification was not queued exactly once"
    assert_ledger_queue_reason "$state" "$out" open-loop-ledger-stale
    [ -e "$state/.open-loops-stale-surfaced" ] \
      || fail "$kind fixture did not recreate stale suppression after recovery"
    cooldown=$(file_mtime "$state/.open-loops-stale-surfaced")
    ack_stopped_cycle "$state" || fail "$kind historical stale wake could not be acknowledged"
    watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=60 \
      FM_OPEN_LOOPS_RESURFACE=21600 FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops"
    pid=$!
    wait_poll_cycle "$state" "$pid" \
      || { reap "$pid"; fail "$kind fresh observation re-alerted unchanged overdue rows"; }
    [ ! -e "$state/.open-loops-stale-surfaced" ] \
      || { reap "$pid"; fail "$kind fresh observation retained the recreated stale cooldown"; }
    [ ! -s "$state/.wake-queue" ] \
      || { reap "$pid"; fail "$kind fresh observation queued unchanged overdue rows"; }
    [ "$(cat "$state/.open-loops-surfaced")" = "$digest" ] \
      && [ "$(file_mtime "$state/.open-loops-surfaced")" = "$surfaced" ] \
      || { reap "$pid"; fail "$kind recovery reset unchanged overdue suppression"; }
    # fixed-wait: product-timeout - the stored stamp must stay inside the product's 6 h stale cooldown, not a wait
    [ "$(( $(date +%s) - cooldown ))" -lt 21600 ] \
      || { reap "$pid"; fail "$kind regression exceeded the original stale cooldown"; }
    if [ "$kind" = aged ]; then
      set_mtime "$(( $(date +%s) - 600 ))" "$state/open-loops.json"
    else
      rm "$state/open-loops.json"
      : > "$state/.open-loops-started"
      set_mtime "$(( $(date +%s) - 600 ))" "$state/.open-loops-started"
    fi
    wait_watch_exit "$pid" \
      || { reap "$pid"; fail "$kind distinct outage was suppressed after fresh observation"; }
    count=$(awk -F '\t' '$3 == "check" && $4 == "open-loop-ledger-stale" { n++ } END { print n+0 }' "$state/.wake-queue")
    [ "$count" -eq 1 ] || fail "$kind distinct outage did not queue exactly one stale notification"
    assert_ledger_queue_reason "$state" "$out" open-loop-ledger-stale
    [ -e "$state/.open-loops-stale-surfaced" ] \
      || fail "$kind distinct outage did not commit its own stale cooldown"
    [ "$(cat "$state/.open-loops-surfaced")" = "$digest" ] \
      && [ "$(file_mtime "$state/.open-loops-surfaced")" = "$surfaced" ] \
      || fail "$kind distinct outage changed unchanged-overdue suppression"
  done
  pass "fresh observation rearms aged/missing outages after real recovery races a blocked stale append"
}

test_corrupt_fresh_ledger_preserves_cooldowns_until_valid_degraded_recovery() {
  local filter number=0 dir state fakebin out pid digest surfaced stale_mtime sample valid_out
  # shellcheck source=bin/fm-open-loops-validate-lib.sh
  . "$ROOT/bin/fm-open-loops-validate-lib.sh"
  dir=$(make_case "ledger-corrupt-schema-matrix")
  state="$dir/state"
  publish_ledger "$state" unchanged-obligation
  cp "$state/open-loops.json" "$dir/valid-ledger.json"
  valid_out=$(fm_open_loops_extract_overdue_ids "$dir/valid-ledger.json") \
    || fail "valid control ledger was rejected by fm_open_loops_extract_overdue_ids"
  [ -n "$valid_out" ] || fail "valid control ledger produced no overdue row identity"

  # Exercise all 16 schema-corruption variants directly against the canonical
  # production validator instead of multiplying them by 16 live watcher daemons.
  for filter in empty malformed multiple 'del(.schema)' '.schema = "other.v1"' \
    '.generated_epoch = null' 'del(.home)' '.home = ""' '.complete = null' \
    '.rows = {}' '.rows[0].id = null' '.rows[0].overdue = "true"' \
    '.rows[0].current_identity = null' '.rows[0].current_identity = 7' \
    '.rows[0].current_identity = ""' '.rows[0].current_identity = "gggggggggggggggggggggggg"'; do
    number=$((number + 1))
    sample="$dir/corrupt-$number.json"
    case "$filter" in
      empty) : > "$sample" ;;
      malformed) printf '{\n' > "$sample" ;;
      multiple) cat "$dir/valid-ledger.json" "$dir/valid-ledger.json" > "$sample" ;;
      *) jq "$filter" "$dir/valid-ledger.json" > "$sample" ;;
    esac
    if fm_open_loops_extract_overdue_ids "$sample" >/dev/null; then
      fail "$filter corrupt ledger was accepted by fm_open_loops_extract_overdue_ids"
    fi
  done

  # Drive one end-to-end live watcher daemon cycle through corrupt -> aged
  # corrupt -> valid degraded recovery to prove cooldown preservation.
  dir=$(make_case "ledger-corrupt-recovery-live")
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  install_failing_helper "$fakebin"
  publish_ledger "$state" unchanged-obligation
  cp "$state/open-loops.json" "$dir/valid-ledger.json"
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=999999
  pid=$!
  wait_watch_exit "$pid" \
    || { reap "$pid"; fail "malformed initial overdue ledger did not wake"; }
  ack_stopped_cycle "$state" || fail "malformed initial overdue wake could not be acknowledged"
  digest=$(cat "$state/.open-loops-surfaced")
  surfaced=$(file_mtime "$state/.open-loops-surfaced")
  printf 'continuous outage\n' > "$state/.open-loops-stale-surfaced"
  stale_mtime=$(file_mtime "$state/.open-loops-stale-surfaced")
  printf '{\n' > "$state/open-loops.json"
  watch_ledger "$state" "$fakebin" "$out" FM_OPEN_LOOPS_INTERVAL=60 \
    FM_OPEN_LOOPS_RESURFACE=21600 FM_OPEN_LOOPS_BIN="$fakebin/failing-open-loops"
  pid=$!
  wait_poll_cycle "$state" "$pid" \
    || { reap "$pid"; fail "malformed fresh corrupt ledger woke unexpectedly"; }
  [ "$(cat "$state/.open-loops-stale-surfaced" 2>/dev/null)" = 'continuous outage' ] \
    && [ "$(file_mtime "$state/.open-loops-stale-surfaced")" = "$stale_mtime" ] \
    || { reap "$pid"; fail "malformed fresh corrupt ledger falsely ended its outage cooldown"; }
  [ "$(cat "$state/.open-loops-surfaced")" = "$digest" ] \
    && [ "$(file_mtime "$state/.open-loops-surfaced")" = "$surfaced" ] \
    || { reap "$pid"; fail "malformed fresh corrupt ledger changed overdue suppression"; }
  set_mtime "$(( $(date +%s) - 600 ))" "$state/open-loops.json"
  wait_poll_cycle "$state" "$pid" \
    || { reap "$pid"; fail "malformed continuous corrupt outage lost its cooldown"; }
  [ "$(file_mtime "$state/.open-loops-stale-surfaced")" = "$stale_mtime" ] \
    || { reap "$pid"; fail "malformed continuous outage advanced stale suppression"; }
  [ ! -s "$state/.wake-queue" ] \
    || { reap "$pid"; fail "malformed continuous corrupt outage queued another wake"; }
  jq '.complete = false' "$dir/valid-ledger.json" > "$state/open-loops.json"
  wait_poll_cycle "$state" "$pid" \
    || { reap "$pid"; fail "malformed valid degraded recovery re-alerted unchanged overdue rows"; }
  [ ! -e "$state/.open-loops-stale-surfaced" ] \
    || { reap "$pid"; fail "malformed valid degraded publication did not end stale suppression"; }
  [ "$(cat "$state/.open-loops-surfaced")" = "$digest" ] \
    && [ "$(file_mtime "$state/.open-loops-surfaced")" = "$surfaced" ] \
    || { reap "$pid"; fail "malformed valid degraded recovery changed overdue suppression"; }
  [ ! -s "$state/.wake-queue" ] \
    || { reap "$pid"; fail "malformed valid degraded recovery queued unchanged overdue rows"; }
  reap "$pid"
  pass "fresh corrupt ledgers preserve continuous-outage and overdue cooldowns while valid degraded reports rearm stale incidents"
}

# Real collector projections are prepared outside the watched state so raw
# status delivery cannot rescue this dedicated ledger notification test.
prepare_canonical_ledgers() {  # <fixture-dir> <regular|degraded> [timed|availability]
  python3 - "$ROOT" "$1" "$2" "${3:-recurrence}" <<'PY'
import datetime as dt
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
root, fixture = map(Path, sys.argv[1:3])
degraded = sys.argv[3] == 'degraded'
scenario = sys.argv[4]
code, home, ledgers = fixture/'collector-code', fixture/'collector-home', fixture/'ledgers'
shutil.copytree(root/'bin', code/'bin', ignore=lambda _p, _n: {'fm-fleet-snapshot.sh'})
for part in ('state','data','config','projects','user','tmp'):
    (home/part).mkdir(parents=True)
ledgers.mkdir()
snapshot=code/'bin/fm-fleet-snapshot.sh'
snapshot.write_text('#!/usr/bin/env python3\nimport json,os\nfrom pathlib import Path\np=Path(os.environ["FM_HOME"])/"snapshot.json"\nprint(p.read_text() if p.exists() else json.dumps(dict(schema="fm-fleet-home-input.v1",tasks=[],backlog=dict(present=True,records=[]))))\n')
snapshot.chmod(0o755)
for tool in ('ssh','gh','gh-axi','claude','codex','dsh','omp'):
    blocked=fixture/'fakebin'/tool
    blocked.write_text('#!/usr/bin/env python3\nimport os,sys\nwith open(os.environ["FORBIDDEN_CALLS"],"a") as f:f.write(sys.argv[0]+"\\n")\nsys.exit(97)\n')
    blocked.chmod(0o755)
meta=home/'state/worker.meta'
text='kind=ship\nspawn_gen=synthetic-recurrence\n'
if degraded:
    target=home/'metadata-target';target.write_text(text);meta.symlink_to(target)
else:
    meta.write_text(text)
now=int(time.time())
stamp=dt.datetime.fromtimestamp(now-7200,dt.timezone.utc).isoformat()
opening=f'needs-decision [at={stamp}] [key=engine]: exact unchanged decision text\n'
status=home/'state/worker.status';status.write_text(opening)
env=dict(PATH=str(fixture/'fakebin')+':'+os.environ['PATH'],HOME=str(home/'user'),TMPDIR=str(home/'tmp'),
         FM_HOME=str(home),NM_HOME=str(home/'nm'),FM_OPEN_LOOPS_NOW=str(now),FM_DURATION_FILE='off',
         PYTHONDONTWRITEBYTECODE='1',FORBIDDEN_CALLS=str(fixture/'forbidden-calls'))
cli=code/'bin/fm-open-loops.sh'
def call(*args):
    p=subprocess.run([str(cli),*args],env=env,text=True,capture_output=True)
    assert p.returncode==0,(args,p.returncode,p.stdout,p.stderr)
    return p.stdout
def heartbeat(name):
    body=call('--heartbeat','--json');report=json.loads(body)
    assert report['complete'] is not degraded,report
    row=next(r for r in report['rows'] if r['subject']=='worker:engine')
    assert row['overdue'] and (row.get('source') is None)==degraded,row
    (ledgers/(name+'.json')).write_text(body)
    return row
first=heartbeat('first')
assert first['id'] in call('--present-overdue')
failed=subprocess.run([str(cli),'action',first['id'],'steered','--evidence','999.msg'],env=env,text=True,capture_output=True)
assert failed.returncode==1,(failed.stdout,failed.stderr)
assert heartbeat('failed-delivery')['current_identity'] == first['current_identity']
missing=subprocess.run([str(cli),'--check-actions'],env=env,text=True,capture_output=True)
assert missing.returncode==1 and first['id'] in missing.stdout
inbox=home/'state/worker.inbox';inbox.mkdir()
at=dt.datetime.fromtimestamp(now,dt.timezone.utc).isoformat()
(inbox/'001.msg').write_text('schema=fm-task-inbox.v1\nat='+at+'\n--\nanswer predecessor\n')
call('action',first['id'],'steered','--evidence','001.msg')
with status.open('a') as f:f.write('working: unrelated progress\n')
heartbeat('unrelated')
with status.open('a') as f:f.write(f'resolved [at={stamp}] [key=engine]: predecessor answered\n'+opening)
new=heartbeat('reopened')
assert first['id']==new['id'] and first['id'] in call('--present-overdue')
with status.open('a') as f:f.write('working: unrelated progress after the new opening\n')
heartbeat('reopened-unrelated')
with status.open('a') as f:f.write(f'needs-decision [at={stamp}] [key=other]: distinct question\n')
heartbeat('new-question')
for name in ('first','reopened','new-question'):
    report=json.loads((ledgers/(name+'.json')).read_text())
    for row in report['rows']:row.pop('current_identity',None)
    (ledgers/('legacy-'+name+'.json')).write_text(json.dumps(report))
if scenario == 'recurrence':
    sys.exit(0)
# The same producer also owns a due-result transition with no new question opening.
call('--present-overdue')
(inbox/'002.msg').write_text('schema=fm-task-inbox.v1\nat='+at+'\n--\napply the current decision\n')
call('action',new['id'],'steered','--evidence','002.msg')
heartbeat('steer-current')
env['FM_OPEN_LOOPS_NOW']=str(now+1799)
heartbeat('steer-before')
env['FM_OPEN_LOOPS_NOW']=str(now+1800)
due=heartbeat('steer-due')
assert new['id'] in call('--present-overdue')
assert due['current_identity'] != new['current_identity']
with status.open('a') as f:f.write('working: unrelated progress after the result deadline\n')
heartbeat('steer-due-unrelated')
env['FM_OPEN_LOOPS_NOW']=str(now+2000)
(inbox/'003.msg').write_text('schema=fm-task-inbox.v1\nat='+dt.datetime.fromtimestamp(now+2000,dt.timezone.utc).isoformat()+'\n--\napply the still-open decision\n')
call('action',new['id'],'steered','--evidence','003.msg')
assert heartbeat('steer-renewed')['current_identity'] == due['current_identity']
env['FM_OPEN_LOOPS_NOW']=str(now+3799)
heartbeat('steer-renewed-before')
env['FM_OPEN_LOOPS_NOW']=str(now+3800)
assert heartbeat('steer-renewed-due')['current_identity'] != due['current_identity']
with status.open('a') as f:f.write('working: unrelated progress after the second deadline\n')
heartbeat('steer-renewed-unrelated')
with status.open('a') as f:f.write(f'needs-decision [at={stamp}] [key=after-result]: distinct later question\n')
heartbeat('steer-next-question')
if scenario == 'availability':
    # Bind an actual shared snapshot observation, with missing-worker age still below its deadline.
    task=dict(id='worker',kind='ship',spawn_gen='synthetic-recurrence',project='',branch='',backend='fixture',
              current_state=dict(state='blocked',source='fixture'),endpoint=dict(exists=True,agent_alive='alive'),
              pr=dict(url=None),paths=dict(worktree=dict(path=None)),hints={})
    def consumer(alive, offset):
        env['FM_OPEN_LOOPS_NOW']=str(now+offset)
        task['endpoint']=dict(exists=alive,agent_alive='alive' if alive else 'dead')
        task['current_state']=dict(state='blocked' if alive else 'unknown',source='fixture',
                                   detail='' if alive else 'backend target gone: fixture')
        (home/'snapshot.json').write_text(json.dumps(dict(schema='fm-fleet-home-input.v1',tasks=[task],backlog=dict(present=True,records=[]))))
        os.utime(status,(now+offset,now+offset))
    consumer(True,10000);heartbeat('available-before-recording');call('--present-overdue')
    (inbox/'004.msg').write_text('at='+dt.datetime.fromtimestamp(now+10000,dt.timezone.utc).isoformat()+'\n--\napply the original decision\n')
    call('action',new['id'],'steered','--evidence','004.msg');heartbeat('available-current')
    consumer(False,10001);first_negative=heartbeat('unavailable-due')
    assert first_negative['consumer']['available'] is False
    assert not next(r for r in json.loads((ledgers/'unavailable-due.json').read_text())['rows'] if r['category']=='missing_worker')['overdue']
    consumer(True,10002);heartbeat('available-recovery');call('--present-overdue')
    (inbox/'005.msg').write_text('at='+dt.datetime.fromtimestamp(now+10002,dt.timezone.utc).isoformat()+'\n--\nreconcile and apply the same decision\n')
    call('action',new['id'],'steered','--evidence','005.msg')
    assert heartbeat('available-renewed')['current_identity'] == first_negative['current_identity']
    consumer(False,10003)
    assert heartbeat('unavailable-again')['current_identity'] != first_negative['current_identity']
    heartbeat('unavailable-unchanged')
PY
}

publish_recorded_ledger() {  # <recorded-json> <fixture-state>
  case "$2" in "$TMP_ROOT"/*/state) ;; *) fail "ledger target is not fixture state" ;; esac
  cp "$1" "$2/open-loops.next.json" && mv -f "$2/open-loops.next.json" "$2/open-loops.json"
}

# Keep normal terminal polling and both ledger cooldowns. Existing fake-tmux
# eligibility is unchanged; no periodic/stale/raw-status rescue is due.
watch_canonical_ledger() {
  local state=$1 fakebin=$2 out=$3 home=$4
  watch_ledger "$state" "$fakebin" "$out" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" \
    FM_POLL=15 FM_OPEN_LOOPS_INTERVAL=600 FM_OPEN_LOOPS_RESURFACE=21600 \
    FM_TYPESAFE_HEALTH_BIN=/usr/bin/true FM_MEMORY_GUARD_BIN=/usr/bin/true \
    FM_TEST_HARNESS=codex FM_FAKE_TMUX_WINDOWS='' FM_FAKE_TMUX_WINDOW='' \
    FORBIDDEN_CALLS="${home%/collector-home}/forbidden-calls"
}

copy_delivered_cooldowns() {
  cp "$1/.open-loops-surfaced" "$2/.open-loops-surfaced"
  cp -p "$1/.open-loops-resurfaced" "$2/.open-loops-resurfaced"
}

test_canonical_reopening_notifies_without_an_absence_observation() {
  local kind dir state fakebin out pid first cycle settled marker marker_time periodic
  for kind in regular degraded; do
    dir=$(make_case "canonical-recurrence-$kind")
    prepare_canonical_ledgers "$dir" "$kind" || fail "$kind canonical ledger preparation failed"
    first=$(make_case "canonical-first-$kind")
    publish_recorded_ledger "$dir/ledgers/first.json" "$first/state"
    watch_canonical_ledger "$first/state" "$dir/fakebin" "$first/watch.out" "$dir/collector-home"; pid=$!
    wait_watch_exit "$pid" || { reap "$pid"; fail "$kind predecessor did not notify"; }
    assert_ledger_queue_reason "$first/state" "$first/watch.out" open-loop-ledger
    cycle=$(make_case "canonical-cycle-$kind");state="$cycle/state";out="$cycle/watch.out";fakebin="$dir/fakebin"
    copy_delivered_cooldowns "$first/state" "$state"
    marker=$(cat "$state/.open-loops-surfaced");periodic=$(file_mtime "$state/.open-loops-resurfaced")
    publish_recorded_ledger "$dir/ledgers/first.json" "$state"
    watch_canonical_ledger "$state" "$fakebin" "$out" "$dir/collector-home";pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$kind unchanged episode woke"; }
    [ ! -s "$state/.wake-queue" ] && [ "$(cat "$state/.open-loops-surfaced")" = "$marker" ] \
      || { reap "$pid"; fail "$kind unchanged episode lost suppression"; }
    publish_recorded_ledger "$dir/ledgers/unrelated.json" "$state"
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$kind unrelated append woke"; }
    [ ! -s "$state/.wake-queue" ] && [ "$(cat "$state/.open-loops-surfaced")" = "$marker" ] \
      || { reap "$pid"; fail "$kind unrelated append changed notification identity"; }
    # Resolution and identical reopening both precede this one publication.
    publish_recorded_ledger "$dir/ledgers/reopened.json" "$state"
    wait_watch_exit "$pid" || { reap "$pid"; fail "$kind new opening inherited predecessor notification"; }
    assert_ledger_queue_reason "$state" "$out" open-loop-ledger
    [ "$(cat "$state/.open-loops-surfaced")" != "$marker" ] || fail "$kind recurrence did not advance its dedicated marker"
    [ "$(file_mtime "$state/.open-loops-resurfaced")" = "$periodic" ] || fail "$kind recurrence used periodic rescue"
    # Continue from that successful modern delivery's markers, without an absent
    # publication or rescue boundary, and prove the new opening now stays quiet.
    settled=$(make_case "canonical-settled-$kind");state="$settled/state";out="$settled/watch.out"
    copy_delivered_cooldowns "$cycle/state" "$state"
    marker=$(cat "$state/.open-loops-surfaced");marker_time=$(file_mtime "$state/.open-loops-surfaced")
    publish_recorded_ledger "$dir/ledgers/reopened.json" "$state"
    watch_canonical_ledger "$state" "$fakebin" "$out" "$dir/collector-home";pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$kind new opening reread did not settle"; }
    [ ! -s "$state/.wake-queue" ] && [ ! -s "$out" ] \
      && [ "$(cat "$state/.open-loops-surfaced")" = "$marker" ] \
      && [ "$(file_mtime "$state/.open-loops-surfaced")" = "$marker_time" ] \
      && [ "$(file_mtime "$state/.open-loops-resurfaced")" = "$periodic" ] \
      || { reap "$pid"; fail "$kind unchanged new opening queued or committed another notification"; }
    publish_recorded_ledger "$dir/ledgers/reopened-unrelated.json" "$state"
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$kind new opening unrelated append woke"; }
    [ ! -s "$state/.wake-queue" ] && [ ! -s "$out" ] \
      && [ "$(cat "$state/.open-loops-surfaced")" = "$marker" ] \
      && [ "$(file_mtime "$state/.open-loops-surfaced")" = "$marker_time" ] \
      && [ "$(file_mtime "$state/.open-loops-resurfaced")" = "$periodic" ] \
      || { reap "$pid"; fail "$kind unrelated append replayed the modern notification"; }
    publish_recorded_ledger "$dir/ledgers/new-question.json" "$state"
    wait_watch_exit "$pid" || { reap "$pid"; fail "$kind settled consumer lost genuine new-question eligibility"; }
    assert_ledger_queue_reason "$state" "$out" open-loop-ledger
    [ ! -s "$dir/forbidden-calls" ] || fail "$kind fixture called an external backend"
    python3 - "$dir/ledgers" <<'PY' || fail "$kind publication did not identify the current row independently of old handling history"
import json,sys
from pathlib import Path
p=Path(sys.argv[1])
def report(name):return json.loads((p/(name+'.json')).read_text())
def row(name):return next(r for r in report(name)['rows'] if r['subject']=='worker:engine')
a,b,c=map(row,('first','unrelated','reopened'))
assert isinstance(a.get('current_identity'),str) and a['current_identity']==b['current_identity']!=c['current_identity']
assert c['current_identity']!=report('reopened')['handling']['episodes'][c['id']]['digest']
assert c['current_identity']==row('reopened-unrelated')['current_identity']
PY
  done
  pass "canonical recurrence wakes and then settles across unchanged/unrelated observations, including real sourceNone"
}

test_legacy_projection_migrates_once_then_current_identity_settles() {
  local dir first cycle settled state out pid marker periodic
  dir=$(make_case canonical-legacy)
  prepare_canonical_ledgers "$dir" regular || fail "legacy canonical projection preparation failed"
  first=$(make_case canonical-legacy-first)
  publish_recorded_ledger "$dir/ledgers/legacy-first.json" "$first/state"
  watch_canonical_ledger "$first/state" "$dir/fakebin" "$first/watch.out" "$dir/collector-home";pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "legacy initial projection did not notify"; }
  assert_ledger_queue_reason "$first/state" "$first/watch.out" open-loop-ledger
  cycle=$(make_case canonical-legacy-cycle);state="$cycle/state";out="$cycle/watch.out"
  copy_delivered_cooldowns "$first/state" "$state"
  marker=$(cat "$state/.open-loops-surfaced");periodic=$(file_mtime "$state/.open-loops-resurfaced")
  # The six legacy fields match although the real current source/opening differs.
  publish_recorded_ledger "$dir/ledgers/legacy-reopened.json" "$state"
  watch_canonical_ledger "$state" "$dir/fakebin" "$out" "$dir/collector-home";pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "legacy consumer rehashed mutable source"; }
  [ ! -s "$state/.wake-queue" ] && [ "$(cat "$state/.open-loops-surfaced")" = "$marker" ] \
    || { reap "$pid"; fail "absent-token fallback changed its exact six-field identity"; }
  publish_recorded_ledger "$dir/ledgers/reopened.json" "$state"
  wait_watch_exit "$pid" || { reap "$pid"; fail "upgrading the legacy marker did not notify"; }
  assert_ledger_queue_reason "$state" "$out" open-loop-ledger
  [ "$(cat "$state/.open-loops-surfaced")" != "$marker" ] || fail "migration did not advance its marker"
  [ "$(file_mtime "$state/.open-loops-resurfaced")" = "$periodic" ] || fail "migration used a periodic rescue"
  settled=$(make_case canonical-upgraded-cycle);state="$settled/state";out="$settled/watch.out"
  copy_delivered_cooldowns "$cycle/state" "$state"
  marker=$(cat "$state/.open-loops-surfaced")
  publish_recorded_ledger "$dir/ledgers/reopened.json" "$state"
  watch_canonical_ledger "$state" "$dir/fakebin" "$out" "$dir/collector-home";pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "upgraded unchanged opening did not settle"; }
  [ ! -s "$state/.wake-queue" ] && [ "$(cat "$state/.open-loops-surfaced")" = "$marker" ] \
    || { reap "$pid"; fail "migration caused repeated unchanged notifications"; }
  publish_recorded_ledger "$dir/ledgers/new-question.json" "$state"
  wait_watch_exit "$pid" || { reap "$pid"; fail "quiet upgraded consumer lost new-question eligibility"; }
  assert_ledger_queue_reason "$state" "$out" open-loop-ledger
  [ ! -s "$dir/forbidden-calls" ] || fail "legacy fixture called an external backend"
  pass "absent identity preserves exact legacy projection; one migration wake settles before a genuine new question"
}

test_result_followup_notifies_once_then_settles() {
  local kind dir first cycle settled state out pid marker periodic coverage
  for kind in regular degraded; do
    # Degraded provenance also contributes the producer's separate coverage obligation.
    coverage=0; [ "$kind" != degraded ] || coverage=1
    dir=$(make_case "result-followup-$kind")
    prepare_canonical_ledgers "$dir" "$kind" timed || fail "$kind result ledger preparation failed"
    first=$(make_case "failed-delivery-$kind")
    publish_recorded_ledger "$dir/ledgers/failed-delivery.json" "$first/state"
    watch_canonical_ledger "$first/state" "$dir/fakebin" "$first/watch.out" "$dir/collector-home"; pid=$!
    wait_watch_exit "$pid" || { reap "$pid"; fail "$kind failed delivery lost the original actionable notification"; }
    assert_ledger_queue_reason "$first/state" "$first/watch.out" open-loop-ledger "$((1 + coverage))"
    first=$(make_case "result-first-$kind")
    publish_recorded_ledger "$dir/ledgers/steer-current.json" "$first/state"
    watch_canonical_ledger "$first/state" "$dir/fakebin" "$first/watch.out" "$dir/collector-home"; pid=$!
    wait_watch_exit "$pid" || { reap "$pid"; fail "$kind initial result fixture did not notify"; }
    cycle=$(make_case "result-cycle-$kind");state="$cycle/state";out="$cycle/watch.out"
    copy_delivered_cooldowns "$first/state" "$state"
    marker=$(cat "$state/.open-loops-surfaced");periodic=$(file_mtime "$state/.open-loops-resurfaced")
    publish_recorded_ledger "$dir/ledgers/steer-before.json" "$state"
    watch_canonical_ledger "$state" "$dir/fakebin" "$out" "$dir/collector-home";pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$kind current delivery woke early"; }
    [ ! -s "$state/.wake-queue" ] && [ "$(cat "$state/.open-loops-surfaced")" = "$marker" ] \
      || { reap "$pid"; fail "$kind result wait did not stay quiet before its deadline"; }
    publish_recorded_ledger "$dir/ledgers/steer-due.json" "$state"
    wait_watch_exit "$pid" || { reap "$pid"; fail "$kind due result follow-up did not notify"; }
    assert_ledger_queue_reason "$state" "$out" open-loop-ledger "$((2 + coverage))"
    [ "$(file_mtime "$state/.open-loops-resurfaced")" = "$periodic" ] \
      || fail "$kind result follow-up relied on periodic rescue"
    settled=$(make_case "result-settled-$kind");state="$settled/state";out="$settled/watch.out"
    copy_delivered_cooldowns "$cycle/state" "$state"
    marker=$(cat "$state/.open-loops-surfaced")
    publish_recorded_ledger "$dir/ledgers/steer-due.json" "$state"
    watch_canonical_ledger "$state" "$dir/fakebin" "$out" "$dir/collector-home";pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$kind due result replayed a notification"; }
    publish_recorded_ledger "$dir/ledgers/steer-due-unrelated.json" "$state"
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$kind unrelated progress replayed result follow-up"; }
    [ ! -s "$state/.wake-queue" ] && [ ! -s "$out" ] \
      && [ "$(cat "$state/.open-loops-surfaced")" = "$marker" ] \
      || { reap "$pid"; fail "$kind due result did not settle"; }
    publish_recorded_ledger "$dir/ledgers/steer-renewed.json" "$state"
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$kind renewal itself replayed its notification"; }
    publish_recorded_ledger "$dir/ledgers/steer-renewed-before.json" "$state"
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$kind renewed delivery woke before its own deadline"; }
    [ ! -s "$state/.wake-queue" ] && [ "$(cat "$state/.open-loops-surfaced")" = "$marker" ] \
      || { reap "$pid"; fail "$kind current renewal did not stay quiet"; }
    publish_recorded_ledger "$dir/ledgers/steer-renewed-due.json" "$state"
    wait_watch_exit "$pid" || { reap "$pid"; fail "$kind second result deadline did not notify"; }
    assert_ledger_queue_reason "$state" "$out" open-loop-ledger "$((2 + coverage))"
    cycle="$state"
    settled=$(make_case "result-second-settled-$kind");state="$settled/state";out="$settled/watch.out"
    copy_delivered_cooldowns "$cycle" "$state"
    publish_recorded_ledger "$dir/ledgers/steer-renewed-unrelated.json" "$state"
    watch_canonical_ledger "$state" "$dir/fakebin" "$out" "$dir/collector-home";pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$kind second due result did not settle"; }
    [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "$kind second result replayed"; }
    publish_recorded_ledger "$dir/ledgers/steer-next-question.json" "$state"
    wait_watch_exit "$pid" || { reap "$pid"; fail "$kind settled result lost distinct-question notification"; }
    assert_ledger_queue_reason "$state" "$out" open-loop-ledger
    [ ! -s "$dir/forbidden-calls" ] || fail "$kind result fixture called an external backend"
  done
  pass "a due result follow-up notifies through the existing watcher, settles, and preserves new-question delivery"
}

test_unavailable_result_notifies_again_after_recovery() {
  local dir first cycle state out pid previous marker periodic stage current due
  dir=$(make_case consumer-result-followup)
  prepare_canonical_ledgers "$dir" regular availability || fail "consumer result ledger preparation failed"
  first=$(make_case consumer-result-baseline)
  publish_recorded_ledger "$dir/ledgers/available-current.json" "$first/state"
  watch_canonical_ledger "$first/state" "$dir/fakebin" "$first/watch.out" "$dir/collector-home";pid=$!
  wait_watch_exit "$pid" || { reap "$pid"; fail "consumer result initial notification failed"; }
  previous="$first/state"
  for stage in first second; do
    if [ "$stage" = first ]; then current=available-current;due=unavailable-due
    else current=available-renewed;due=unavailable-again;fi
    cycle=$(make_case "consumer-result-$stage");state="$cycle/state";out="$cycle/watch.out"
    copy_delivered_cooldowns "$previous" "$state"
    marker=$(cat "$state/.open-loops-surfaced");periodic=$(file_mtime "$state/.open-loops-resurfaced")
    publish_recorded_ledger "$dir/ledgers/$current.json" "$state"
    watch_canonical_ledger "$state" "$dir/fakebin" "$out" "$dir/collector-home";pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$stage current consumer result did not stay quiet"; }
    [ ! -s "$state/.wake-queue" ] && [ "$(cat "$state/.open-loops-surfaced")" = "$marker" ] \
      || { reap "$pid"; fail "$stage recovery/new delivery itself replayed the result wake"; }
    publish_recorded_ledger "$dir/ledgers/$due.json" "$state"
    wait_watch_exit "$pid" || { reap "$pid"; fail "$stage authoritative unavailability did not notify"; }
    assert_ledger_queue_reason "$state" "$out" open-loop-ledger 3
    [ "$(file_mtime "$state/.open-loops-resurfaced")" = "$periodic" ] \
      || fail "$stage consumer result depended on periodic rescue"
    previous="$state"
  done
  cycle=$(make_case consumer-result-settled);state="$cycle/state";out="$cycle/watch.out"
  copy_delivered_cooldowns "$previous" "$state"
  publish_recorded_ledger "$dir/ledgers/unavailable-unchanged.json" "$state"
  watch_canonical_ledger "$state" "$dir/fakebin" "$out" "$dir/collector-home";pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "unchanged unavailable result did not settle"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "unchanged unavailable result replayed"; }
  reap "$pid"
  [ ! -s "$dir/forbidden-calls" ] || fail "consumer result fixture called an external backend"
  pass "same-generation unavailability notifies before its separate age deadline and can notify again after recovery"
}

tests=(
  test_unavailable_result_notifies_again_after_recovery
  test_result_followup_notifies_once_then_settles
  test_canonical_reopening_notifies_without_an_absence_observation
  test_legacy_projection_migrates_once_then_current_identity_settles
  test_overdue_row_wakes_with_a_durable_row
  test_unchanged_overdue_set_stays_quiet_then_new_row_wakes
  test_resurface_wake_is_periodic_and_separate_from_changes
  test_ledger_without_overdue_rows_is_silent
  test_detached_helper_runs_and_a_blind_ledger_wakes
  test_missing_ledger_collects_with_large_interval_and_then_throttles
  test_unpublished_ledger_is_its_own_wake
  test_failed_publication_retries_the_same_ledger
  test_blocked_publication_does_not_commit_cooldown
  test_retained_collector_survives_watcher_restart_without_overlap
  test_decimal_interval_and_zero_defaults
  test_decimal_resurface_and_zero_defaults
  test_real_publication_rearms_stale_incidents_without_resetting_overdue
  test_fresh_observation_rearms_recovery_during_blocked_stale_append
  test_corrupt_fresh_ledger_preserves_cooldowns_until_valid_degraded_recovery
)
fm_test_run_cases "${tests[@]}" -- "$@"
