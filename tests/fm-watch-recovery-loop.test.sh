#!/usr/bin/env bash
# Pin the Pi/OpenCode recovery-loop fix: one announcement per generation, and a
# handling successor that keeps supervising instead of going blind.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-recovery-loop)
export NODE_NO_WARNINGS=1
count_watch_polls
export -f sleep

install_pi_watch_extension_fixture() {
  local repo=$1
  mkdir -p \
    "$repo/.pi/extensions/lib" \
    "$repo/node_modules/@earendil-works/pi-coding-agent" \
    "$repo/node_modules/@earendil-works/pi-tui" \
    "$repo/node_modules/typebox" \
    "$repo/bin"
  cp "$ROOT/.pi/extensions/fm-primary-pi-watch.ts" "$repo/.pi/extensions/fm-primary-pi-watch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$repo/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-native-contract.ts" "$repo/.pi/extensions/lib/fm-native-contract.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$repo/.pi/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.pi/extensions/lib/fm-calm-visibility.ts" "$repo/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/.pi/extensions/lib/fm-watch-lifecycle.ts" "$repo/.pi/extensions/lib/fm-watch-lifecycle.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  chmod +x "$repo/bin/fm-operational-input.sh"
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/package.json" <<'JSON'
{"name":"@earendil-works/pi-coding-agent","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/index.js" <<'JS'
export function getMarkdownTheme() { return {}; }
export class UserMessageComponent {
  render() { return []; }
  invalidate() {}
}
JS
  cat > "$repo/node_modules/@earendil-works/pi-tui/package.json" <<'JSON'
{"name":"@earendil-works/pi-tui","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-tui/index.js" <<'JS'
export class Box {
  addChild() {}
  clear() {}
  setBgFn() {}
}
export class Container {}
export class Text {}
JS
  cat > "$repo/node_modules/typebox/package.json" <<'JSON'
{"name":"typebox","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/typebox/index.js" <<'JS'
export const Type = {
  Object(properties) {
    return { type: "object", properties, additionalProperties: false };
  },
};
JS
}

# T1: a lost --handling-delivered handshake must not re-announce forever.
# The real Pi extension drives the real arm/watcher, with only the handshake
# RPC forced to fail. After the first recovery follow-up, confirm the handling
# successor enters its poll loop promptly and completes multiple full poll
# cycles without emitting a second rearm-resurface or churning its watcher pid.
test_unacknowledged_recovery_is_announced_once_per_generation() {
  local repo home plugin fakebin out status lock_pid messages
  repo="$TMP_ROOT/t1-root"
  home="$TMP_ROOT/t1-home"
  fakebin="$TMP_ROOT/t1-fakebin"
  mkdir -p "$repo/bin" "$home/state" "$home/config" "$fakebin"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/fm-primary-pi-watch.ts"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$repo/bin/fm-watch-arm.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --handling-delivered ]; then
  exit 1
fi
export FM_ROOT_OVERRIDE="$ROOT"
export PATH="$fakebin:\$PATH"
exec "$ROOT/bin/fm-watch-arm.sh" "\$@"
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  : > "$home/state/seed.meta"
  printf 'pending:downtime:seed.1.aaa\n' > "$home/state/.watcher-down"
  chmod 600 "$home/state/.watcher-down"
  printf '%s\t1\tcheck\tseed\tcheck: seed recovery\n' "$(date +%s)" > "$home/state/.wake-queue"
  out=$(
    PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" \
      FM_STATE_OVERRIDE="$home/state" PATH="$fakebin:$PATH" \
      FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const prompts = [];
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async (message) => {
    prompts.push(String(message));
  },
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (!tool) throw new Error("Pi watch tool was not registered");
await tool.execute("tool-call-t1", {}, undefined, undefined, {});
let initialLockPid = "";
let settledPolls = 0;
let baselinePolls = -1;
for (;;) {
  const rearm = prompts.filter((message) => message.includes("check: rearm-resurface"));
  if (rearm.length > 1) {
    throw new Error(`unbounded recovery loop: ${rearm.length} rearm-resurface follow-ups`);
  }
  if (rearm.length === 1) {
    const currentPid = existsSync(`${process.env.FM_HOME}/state/.watch.lock/pid`)
      ? readFileSync(`${process.env.FM_HOME}/state/.watch.lock/pid`, "utf8").trim()
      : "";
    if (/^[0-9]+$/.test(currentPid)) {
      if (!initialLockPid) initialLockPid = currentPid;
      if (currentPid !== initialLockPid) {
        throw new Error(`successor watcher churned from ${initialLockPid} to ${currentPid}`);
      }
      const pollFile = `${process.env.FM_HOME}/state/.test-poll-completed-${currentPid}`;
      settledPolls = existsSync(pollFile) ? Number(readFileSync(pollFile, "utf8").trim()) || 0 : 0;
      if (baselinePolls < 0) baselinePolls = settledPolls;
      if (settledPolls >= baselinePolls + 3) break;
    }
  }
  await new Promise((resolve) => setTimeout(resolve, 100));
}
if (baselinePolls < 0 || settledPolls < baselinePolls + 3) {
  throw new Error(`handling successor did not complete 3 poll cycles after the follow-up (baseline=${baselinePolls}, completed=${settledPolls}, pid=${initialLockPid || "none"})`);
}
const rearm = prompts.filter((message) => message.includes("check: rearm-resurface"));
if (rearm.length !== 1) {
  throw new Error(`expected exactly one recovery follow-up, got ${rearm.length}: ${prompts.join(" || ")}`);
}
const lockPid = existsSync(`${process.env.FM_HOME}/state/.watch.lock/pid`)
  ? readFileSync(`${process.env.FM_HOME}/state/.watch.lock/pid`, "utf8").trim()
  : "";
if (!/^[0-9]+$/.test(lockPid)) throw new Error("successor watcher lock pid missing");
try {
  process.kill(Number(lockPid), 0);
} catch {
  throw new Error(`successor watcher ${lockPid} is not alive`);
}
const marker = readFileSync(`${process.env.FM_HOME}/state/.watcher-down`, "utf8").trim();
if (!marker.startsWith("announced:") && !marker.startsWith("pending:")) {
  throw new Error(`successor did not keep a live recovery episode: ${marker}`);
}
console.log(`T1_MESSAGES=${rearm.length}`);
console.log(`T1_LOCK_PID=${lockPid}`);
console.log(`T1_MARKER=${marker}`);
process.exit(0);
EOF
  )
  status=$?
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '%s\n' "$out"
  fi
  lock_pid=$(sed -n 's/^T1_LOCK_PID=//p' <<<"$out" | tail -1)
  messages=$(sed -n 's/^T1_MESSAGES=//p' <<<"$out" | tail -1)
  if [ -n "$lock_pid" ]; then
    kill -TERM "$lock_pid" 2>/dev/null || true
  fi
  expect_code 0 "$status" "an unacknowledged recovery must be announced at most once per generation: $out"
  [ "$messages" = 1 ] || fail "T1 did not report a single recovery follow-up: $out"
  pass "unacknowledged recovery is announced at most once per generation and the successor stays alive"
}

# T2: a handling successor must enter its poll loop and surface a real crew
# event within a bounded startup-and-poll budget instead of sitting in a
# pre-loop wait that refreshes the liveness beacon and then exits with a
# synthetic rearm-resurface.
test_handling_successor_does_not_go_blind() {
  local dir home state fakebin child event_start out
  dir=$(make_case recovery-gap-successor)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"
  : > "$state/crew.meta"
  printf 'pending:downtime:gap.1.aaa\n' > "$state/.watcher-down"
  chmod 600 "$state/.watcher-down"
  out="$dir/watch.out"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    FM_WATCH_HANDLING_SUCCESSOR=1 "$WATCH" > "$out" 2>&1 &
  child=$!
  fm_test_wait_until --while-alive "$child" --progress-file "$state/.watch.lock/pid" \
    -- bash -c '[ "$(cat "$1" 2>/dev/null)" = "$2" ]' _ "$state/.watch.lock/pid" "$child" || true
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not take the watcher lock"; }
  sleep 0.4
  printf 'done: crew finished its task\n' >> "$state/crew.status"
  event_start=$(date +%s)
  fm_test_wait_until --while-alive "$child" --progress-file "$out" -- grep -q '^signal:' "$out" || true
  if ! grep -q '^signal:' "$out" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    fail "handling successor did not surface the crew event before it exited or went quiet (waited $(( $(date +%s) - event_start ))s): $(cat "$out")"
  fi
  grep -F 'crew.status' "$out" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not name the crew status file: $(cat "$out")"; }
  grep "$(printf '\tsignal\tcrew.status\t')" "$state/.wake-queue" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not enqueue a durable row for the crew event"; }
  ! grep -F 'check: rearm-resurface' "$out" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor emitted synthetic recovery instead of supervising: $(cat "$out")"; }
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T2_WATCH_OUTPUT=%s\n' "$(tr '\n' ' ' < "$out")"
    printf 'T2_QUEUE_ROW=%s\n' "$(grep "$(printf '\tsignal\tcrew.status\t')" "$state/.wake-queue" | tail -1)"
  fi
  kill -TERM "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  pass "a resurfacing handling successor stays alive and supervises instead of going blind"
}

# T3: a watcher that resumes at the recovery step must present the queued
# result it can still present instead of announcing recovery for it. Every
# durable append publishes a recovery marker, so the recovery step used to win
# with the generic `check: rearm-resurface` and drop the row's own reason - the
# shape CI reported for this file's memory alarm, where the detached probe's
# append landed after the pass had already presented its rows. Resuming at the
# recovery step makes that ordering the only variable, so the case never depends
# on where a detached producer's append happened to land.
test_recovery_step_presents_a_queued_result_first() {
  local dir home state fakebin out child rc=0
  dir=$(make_case recovery-queued-result)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  mkdir -p "$home/data"
  # Keep the memory probe off this case: the recovery step presents memory rows
  # too, and a real probe's own row would compete with the fixture result.
  printf '9999999999\n' > "$state/.memory-health-next"
  append_wake "$state" check procevent:demo:1 'check: process-event result captured: procevent:demo:1 fixture' \
    || fail "could not queue the fixture result"
  printf 'pending:downtime:queued-result.fixture\n' > "$state/.watcher-down"
  # Resume the prelude at the recovery step, as a watcher that died after the
  # step that presents queued process-event results would.
  printf '8\n' > "$state/.prelude-progress"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_HOME_SUMMARY_INTERVAL=999999 FM_OPEN_LOOPS_INTERVAL=999999 \
    FM_SECONDMATE_LIVENESS_SECS=999999 FM_IDLE_REAP_INTERVAL=0 \
    FM_TYPESAFE_HEALTH_INTERVAL=0 \
    "$WATCH" > "$out" 2>&1 &
  child=$!
  fm_test_wait_until --while-alive "$child" --cycles 5 "$(watch_polls_file "$state" "$child")" \
    -- grep -q 'procevent:demo:1' "$out" \
    || { kill -TERM "$child" 2>/dev/null || true; fail "a resumed watcher announced recovery instead of presenting its queued result: $(cat "$out")"; }
  wait "$child" || rc=$?
  [ "$rc" -eq 0 ] || fail "the resumed watcher stopped with an error"
  ! grep -F 'check: rearm-resurface' "$out" >/dev/null \
    || fail "the resumed watcher announced generic recovery for a result it could present: $(cat "$out")"
  grep "$(printf '\tcheck\tprocevent:demo:1\t')" "$state/.wake-queue" >/dev/null \
    || fail "the presented result did not stay durable in the queue"
  pass "a watcher resuming at the recovery step presents its queued result by name"
}

# T4/T5: no append may commit between a queue look and the wake output it leads
# to. A `cat` shim starts a competing append while the watcher reads the queued
# memory row's surfaced marker. An `rm` shim then holds the watcher at its next
# queue-lock release until that append commits, and records whether the wake had
# been printed by then. An already-surfaced row leaves nothing claimable, so the
# second read (the recovery step, after the poll loop) ends in the generic
# announcement; an unsurfaced row is claimed and named on the first read.
assert_wake_excludes_concurrent_append() {  # <case> <surfaced|unsurfaced> <wake-prefix>
  local name=$1 row=$2 expected=$3
  local dir home state fakebin out child rc=0 real_cat real_rm
  dir=$(make_case "$name")
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  mkdir -p "$home/data"
  printf '9999999999\n' > "$state/.memory-health-next"
  append_wake "$state" check memory-health:early 'check: memory-health fixture early' \
    || fail "could not queue the fixture row"
  if [ "$row" = surfaced ]; then
    cut -f2 "$state/.wake-queue" > "$state/.seen-memory-health"
  else
    : > "$dir/loop.read"
  fi
  printf 'pending:downtime:concurrent-append.fixture\n' > "$state/.watcher-down"
  printf '8\n' > "$state/.prelude-progress"
  real_cat=$(command -v cat)
  real_rm=$(command -v rm)
  cat > "$fakebin/cat" <<SH
#!/usr/bin/env bash
if [ "\$*" = "$state/.seen-memory-health" ] && [ ! -e "$dir/loop.read" ]; then
  : > "$dir/loop.read"
elif [ "\$*" = "$state/.seen-memory-health" ] && [ ! -e "$dir/appender.started" ]; then
  : > "$dir/appender.started"
  (
    FM_STATE_OVERRIDE="$state" bash -c '. "\$1" && fm_wake_append check memory-health:late "check: memory-health fixture late"' \\
      _ "$ROOT/bin/fm-wake-lib.sh" && : > "$dir/appender.done"
  ) </dev/null >/dev/null 2>&1 &
fi
exec "$real_cat" "\$@"
SH
  cat > "$fakebin/rm" <<SH
#!/usr/bin/env bash
if [ "\$*" = "-f $state/.wake-queue.lock" ] && [ -e "$dir/appender.started" ] \\
  && mkdir "$dir/released" 2>/dev/null; then
  "$real_rm" "\$@"
  for _ in \$(seq 100); do
    [ ! -e "$dir/appender.done" ] || break
    sleep 0.1
  done
  grep -q "^$expected" "$out" || : > "$dir/appender.early"
  exit 0
fi
exec "$real_rm" "\$@"
SH
  chmod +x "$fakebin/cat" "$fakebin/rm"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_HOME_SUMMARY_INTERVAL=999999 FM_OPEN_LOOPS_INTERVAL=999999 \
    FM_SECONDMATE_LIVENESS_SECS=999999 FM_IDLE_REAP_INTERVAL=0 \
    FM_TYPESAFE_HEALTH_INTERVAL=0 \
    "$WATCH" > "$out" 2>&1 &
  child=$!
  fm_test_wait_until --while-alive "$child" --cycles 5 "$(watch_polls_file "$state" "$child")" \
    -- grep -q "^$expected" "$out" \
    || { kill -TERM "$child" 2>/dev/null || true; fail "the watcher did not print '$expected': $(cat "$out")"; }
  wait "$child" || rc=$?
  [ "$rc" -eq 0 ] || fail "the waking watcher stopped with an error"
  [ -d "$dir/released" ] || fail "the watcher never released the queue lock after its look"
  [ ! -e "$dir/appender.early" ] \
    || fail "an append committed between the queue look and its '$expected' output"
  fm_test_wait_until --progress-file "$dir/appender.done" -- test -e "$dir/appender.done" \
    || fail "the competing append did not commit after the wake"
}

test_recovery_announcement_excludes_a_concurrent_append() {
  assert_wake_excludes_concurrent_append recovery-concurrent-append surfaced \
    'check: rearm-resurface'
  pass "the recovery announcement excludes a concurrent append"
}

test_memory_wake_excludes_a_concurrent_append() {
  assert_wake_excludes_concurrent_append memory-concurrent-append unsurfaced \
    'check: memory-health fixture early'
  pass "a named memory wake excludes a concurrent append"
}

# T6: with nothing queued there is nothing to present, so the recovery wake is
# the watcher's whole output, stderr included.
test_recovery_step_without_a_queue_announces_quietly() {
  local dir home state fakebin out child rc=0
  dir=$(make_case recovery-no-queue)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  mkdir -p "$home/data"
  printf '9999999999\n' > "$state/.memory-health-next"
  printf 'pending:downtime:no-queue.fixture\n' > "$state/.watcher-down"
  printf '8\n' > "$state/.prelude-progress"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_HOME_SUMMARY_INTERVAL=999999 FM_OPEN_LOOPS_INTERVAL=999999 \
    FM_SECONDMATE_LIVENESS_SECS=999999 FM_IDLE_REAP_INTERVAL=0 \
    FM_TYPESAFE_HEALTH_INTERVAL=0 \
    "$WATCH" > "$out" 2>&1 &
  child=$!
  await_exit "$child" || fail "the watcher did not announce recovery: $(cat "$out")"
  wait "$child" || rc=$?
  [ "$rc" -eq 0 ] || fail "the announcing watcher stopped with an error"
  [ "$(cat "$out")" = 'check: rearm-resurface' ] \
    || fail "an absent queue added output to the recovery wake: $(cat "$out")"
  pass "a recovery announcement with no queue adds no error output"
}

# T7/T8: a queued process-event result and a queued memory alarm share one wake.
# For the recovery step, a `cat` shim reports the memory row as already surfaced
# to the poll loop's read, so the recovery step is the first to find it new.
assert_one_wake_names_both_kinds() {  # <case> <poll-loop|recovery>
  local name=$1 seam=$2
  local dir home state fakebin out child rc=0 real_cat memory_seq
  dir=$(make_case "$name")
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  mkdir -p "$home/data"
  printf '9999999999\n' > "$state/.memory-health-next"
  append_wake "$state" check procevent:demo:1 'check: process-event result captured: procevent:demo:1 fixture' \
    || fail "could not queue the fixture result"
  append_wake "$state" check memory-health:early 'check: memory-health fixture early' \
    || fail "could not queue the fixture alarm"
  memory_seq=$(awk -F '\t' '$4 == "memory-health:early" { print $2 }' "$state/.wake-queue")
  printf 'pending:downtime:mixed-queue.fixture\n' > "$state/.watcher-down"
  printf '8\n' > "$state/.prelude-progress"
  if [ "$seam" = recovery ]; then
    real_cat=$(command -v cat)
    cat > "$fakebin/cat" <<SH
#!/usr/bin/env bash
if [ "\$*" = "$state/.seen-memory-health" ] && mkdir "$dir/loop.read" 2>/dev/null; then
  printf '%s\n' "$memory_seq"
  exit 0
fi
exec "$real_cat" "\$@"
SH
    chmod +x "$fakebin/cat"
  fi
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_HOME_SUMMARY_INTERVAL=999999 FM_OPEN_LOOPS_INTERVAL=999999 \
    FM_SECONDMATE_LIVENESS_SECS=999999 FM_IDLE_REAP_INTERVAL=0 \
    FM_TYPESAFE_HEALTH_INTERVAL=0 \
    "$WATCH" > "$out" 2>&1 &
  child=$!
  await_exit "$child" || fail "the watcher did not wake for the mixed queue: $(cat "$out")"
  wait "$child" || rc=$?
  [ "$rc" -eq 0 ] || fail "the watcher waking for a mixed queue stopped with an error"
  if ! { [ "$(wc -l < "$out" | tr -d ' ')" = 1 ] \
    && grep -F 'procevent:demo:1' "$out" >/dev/null \
    && grep -F 'check: memory-health fixture early' "$out" >/dev/null; }; then
    fail "one wake did not name both the result and the alarm: $(cat "$out")"
  fi
  [ "$(cat "$state/.seen-memory-health")" = "$memory_seq" ] \
    || fail "the named alarm was not recorded as surfaced"
  compgen -G "$state/.seen-procevent-*" >/dev/null \
    || fail "the named result was not recorded as surfaced"
}

test_poll_loop_wake_names_result_and_alarm() {
  assert_one_wake_names_both_kinds mixed-queue-poll-loop poll-loop
  pass "a poll-loop wake names a queued result and alarm together"
}

test_recovery_wake_names_result_and_alarm() {
  assert_one_wake_names_both_kinds mixed-queue-recovery recovery
  pass "a recovery-step wake names a queued result and alarm together"
}

# T9: a recovery presentation that is drained and acknowledged after its output
# but before the watcher's cleanup stays retired. An `rm` shim runs that drain at
# the watcher's first queue-lock release after the wake line is printed. A `live`
# case queues the row only once the watcher, armed with nothing to recover, is
# already polling.
assert_named_recovery_ack_stays_retired() {  # <case> <queue-key> <prelude-step|live>
  local name=$1 key=$2 step=$3
  local dir home state fakebin out child rc=0 real_rm
  dir=$(make_case "$name")
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  mkdir -p "$home/data"
  printf '9999999999\n' > "$state/.memory-health-next"
  if [ "$step" != live ]; then
    append_wake "$state" check "$key" "check: $key fixture" || fail "could not queue the fixture row"
    printf 'pending:downtime:named-ack.fixture\n' > "$state/.watcher-down"
    printf '%s\n' "$step" > "$state/.prelude-progress"
  fi
  real_rm=$(command -v rm)
  cat > "$fakebin/rm" <<SH
#!/usr/bin/env bash
if [ "\$*" = "-f $state/.wake-queue.lock" ] && grep -q '^check: ' "$out" \\
  && mkdir "$dir/drained" 2>/dev/null; then
  "$real_rm" "\$@"
  export FM_HOME="$home" FM_STATE_OVERRIDE="$state"
  "$ROOT/bin/fm-wake-drain.sh" > "$dir/drain.out" 2> "$dir/drain.err" || exit 0
  ack=\$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9]*\) --recovery-generation \([A-Za-z0-9._-]*\)\$/\1 \2/p' "$dir/drain.err")
  "$ROOT/bin/fm-wake-drain.sh" --ack-through "\${ack% *}" --recovery-generation "\${ack#* }" \\
    >> "$dir/drain.out" 2>> "$dir/drain.err" && : > "$dir/acked"
  exit 0
fi
exec "$real_rm" "\$@"
SH
  chmod +x "$fakebin/rm"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_HOME_SUMMARY_INTERVAL=999999 FM_OPEN_LOOPS_INTERVAL=999999 \
    FM_SECONDMATE_LIVENESS_SECS=999999 FM_IDLE_REAP_INTERVAL=0 \
    FM_TYPESAFE_HEALTH_INTERVAL=0 \
    "$WATCH" > "$out" 2>&1 &
  child=$!
  if [ "$step" = live ]; then
    fm_test_wait_until --while-alive "$child" --cycles 5 "$(watch_polls_file "$state" "$child")" \
      -- test -s "$(watch_polls_file "$state" "$child")" \
      || { kill -TERM "$child" 2>/dev/null || true; fail "the watcher never reached its poll loop: $(cat "$out")"; }
    [ ! -s "$out" ] || fail "the watcher woke before anything was queued: $(cat "$out")"
    append_wake "$state" check "$key" "check: $key fixture" || fail "could not queue the live row"
  fi
  await_exit "$child" || fail "the watcher did not present the queued row: $(cat "$out")"
  wait "$child" || rc=$?
  [ "$rc" -eq 0 ] || fail "the presenting watcher stopped with an error: $(cat "$out")"
  grep -F "$key" "$out" >/dev/null || fail "the wake did not name the queued row: $(cat "$out")"
  [ -e "$dir/acked" ] || fail "the wake was not acknowledged before cleanup: $(cat "$dir/drain.err" 2>/dev/null)"
  case "$(cat "$state/.watcher-down")" in
    acked:*) ;;
    *) fail "cleanup replaced the acknowledged recovery episode: $(cat "$state/.watcher-down")" ;;
  esac
}

test_poll_loop_memory_presentation_keeps_its_acknowledgement() {
  assert_named_recovery_ack_stays_retired ack-poll-loop memory-health:early 8
  pass "an acknowledged poll-loop memory presentation stays retired"
}

test_procevent_step_presentation_keeps_its_acknowledgement() {
  assert_named_recovery_ack_stays_retired ack-procevent-step procevent:demo:1 7
  pass "an acknowledged process-event presentation stays retired"
}

test_recovery_step_presentation_keeps_its_acknowledgement() {
  assert_named_recovery_ack_stays_retired ack-recovery-step procevent:demo:1 8
  pass "an acknowledged recovery-step presentation stays retired"
}

test_live_memory_presentation_keeps_its_acknowledgement() {
  assert_named_recovery_ack_stays_retired ack-live-memory memory-health:early live
  pass "an acknowledged memory presentation queued after arming stays retired"
}

test_live_procevent_presentation_keeps_its_acknowledgement() {
  assert_named_recovery_ack_stays_retired ack-live-procevent procevent:demo:1 live
  pass "an acknowledged process-event presentation queued after arming stays retired"
}

# T10: a live append's named presentation announces the generation that append
# opened, so a foreground checkpoint armed before any acknowledgement adds no generic wake.
assert_live_presentation_is_announced_once() {  # <case> <queue-key>
  local name=$1 key=$2
  local dir home state fakebin child rc=0 polls
  dir=$(make_case "$name")
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"
  printf '9999999999\n' > "$state/.memory-health-next"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_HOME_SUMMARY_INTERVAL=999999 FM_OPEN_LOOPS_INTERVAL=999999 \
    FM_SECONDMATE_LIVENESS_SECS=999999 FM_IDLE_REAP_INTERVAL=0 \
    FM_TYPESAFE_HEALTH_INTERVAL=0 \
    "$WATCH" > "$dir/first.out" 2>&1 &
  child=$!
  polls=$(watch_polls_file "$state" "$child")
  fm_test_wait_until --while-alive "$child" --cycles 5 "$polls" -- test -s "$polls" \
    || { kill -TERM "$child" 2>/dev/null || true; fail "the watcher never reached its poll loop: $(cat "$dir/first.out")"; }
  append_wake "$state" check "$key" "check: $key fixture" || fail "could not queue the live row"
  await_exit "$child" || fail "the watcher did not present the live row: $(cat "$dir/first.out")"
  wait "$child" || rc=$?
  [ "$rc" -eq 0 ] || fail "the presenting watcher stopped with an error: $(cat "$dir/first.out")"
  grep -F "$key" "$dir/first.out" >/dev/null || fail "the wake did not name the live row: $(cat "$dir/first.out")"
  case "$(cat "$state/.watcher-down")" in
    announced:*) ;;
    *) fail "the delivered generation was left unannounced: $(cat "$state/.watcher-down")" ;;
  esac
  rc=0
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_HOME_SUMMARY_INTERVAL=999999 FM_OPEN_LOOPS_INTERVAL=999999 \
    FM_SECONDMATE_LIVENESS_SECS=999999 FM_IDLE_REAP_INTERVAL=0 \
    FM_TYPESAFE_HEALTH_INTERVAL=0 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 8 > "$dir/second.out" 2>&1 || rc=$?
  [ "$rc" -eq 124 ] \
    || fail "the checkpoint announced an already-presented row again (status $rc): $(cat "$dir/second.out")"
  ! grep -F 'check: rearm-resurface' "$dir/second.out" >/dev/null \
    || fail "the checkpoint announced an already-presented row again: $(cat "$dir/second.out")"
}

test_live_memory_presentation_is_announced_once() {
  assert_live_presentation_is_announced_once once-live-memory memory-health:early
  pass "a live memory presentation is not announced again as recovery"
}

test_live_procevent_presentation_is_announced_once() {
  assert_live_presentation_is_announced_once once-live-procevent procevent:demo:1
  pass "a live process-event presentation is not announced again as recovery"
}

# T11: a status change that lands after the pre-lock signal scan is classified
# only once the wake-queue lock is free. A `cat` shim writes it during the locked
# queue look; an `awk` shim records the lock state when the signal scan picks it up.
test_late_status_is_classified_outside_the_queue_lock() {
  local dir home state fakebin out child rc=0 real_cat real_awk
  dir=$(make_case late-status-unlocked)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  mkdir -p "$home/data"
  printf '9999999999\n' > "$state/.memory-health-next"
  append_wake "$state" check memory-health:early 'check: memory-health fixture early' \
    || fail "could not queue the fixture row"
  printf 'pending:downtime:late-status.fixture\n' > "$state/.watcher-down"
  printf '8\n' > "$state/.prelude-progress"
  real_cat=$(command -v cat)
  real_awk=$(command -v awk)
  cat > "$fakebin/cat" <<SH
#!/usr/bin/env bash
if [ "\$*" = "$state/.seen-memory-health" ] && mkdir "$dir/injected" 2>/dev/null; then
  printf 'done: late fixture\n' > "$state/a.status"
fi
exec "$real_cat" "\$@"
SH
  cat > "$fakebin/awk" <<SH
#!/usr/bin/env bash
case "\$*" in
  *'if (!(\$3 in row))'*)
    if [ -d "$dir/injected" ]; then
      if [ -L "$state/.wake-queue.lock" ] || [ -e "$state/.wake-queue.lock" ]; then
        : > "$dir/scan.locked"
      else
        : > "$dir/scan.unlocked"
      fi
    fi
    ;;
esac
exec "$real_awk" "\$@"
SH
  chmod +x "$fakebin/cat" "$fakebin/awk"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_HOME_SUMMARY_INTERVAL=999999 FM_OPEN_LOOPS_INTERVAL=999999 \
    FM_SECONDMATE_LIVENESS_SECS=999999 FM_IDLE_REAP_INTERVAL=0 \
    FM_TYPESAFE_HEALTH_INTERVAL=0 \
    "$WATCH" > "$out" 2>&1 &
  child=$!
  await_exit "$child" || fail "the watcher did not present the queued alarm: $(cat "$out")"
  wait "$child" || rc=$?
  [ "$rc" -eq 0 ] || fail "the presenting watcher stopped with an error: $(cat "$out")"
  [ "$(cat "$out")" = 'check: memory-health fixture early' ] \
    || fail "the late status changed the presented wake: $(cat "$out")"
  [ ! -e "$dir/scan.locked" ] || fail "the late status was scanned while the queue lock was held"
  [ -e "$dir/scan.unlocked" ] || fail "the late status was never scanned"
  grep "$(printf '\tsignal\ta.status\t')" "$state/.wake-queue" >/dev/null \
    || fail "the late status was not queued"
  case "$(cat "$state/.watcher-down")" in
    pending:*) ;;
    *) fail "the status queued after the presentation was not left to announce: $(cat "$state/.watcher-down")" ;;
  esac
  pass "a status arriving during a presentation is classified outside the queue lock"
}

test_handling_successor_does_not_go_blind
test_unacknowledged_recovery_is_announced_once_per_generation
test_recovery_step_presents_a_queued_result_first
test_recovery_step_without_a_queue_announces_quietly
test_recovery_announcement_excludes_a_concurrent_append
test_memory_wake_excludes_a_concurrent_append
test_poll_loop_wake_names_result_and_alarm
test_recovery_wake_names_result_and_alarm
test_poll_loop_memory_presentation_keeps_its_acknowledgement
test_procevent_step_presentation_keeps_its_acknowledgement
test_recovery_step_presentation_keeps_its_acknowledgement
test_live_memory_presentation_keeps_its_acknowledgement
test_live_procevent_presentation_keeps_its_acknowledgement
test_live_memory_presentation_is_announced_once
test_live_procevent_presentation_is_announced_once
test_late_status_is_classified_outside_the_queue_lock
