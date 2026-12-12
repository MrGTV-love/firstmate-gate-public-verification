#!/usr/bin/env bash
# Behavior tests for the generic process-to-event runner and its Lavish adapter.
#
# The source under test is a fake blocking process that returns only when its
# trigger file appears, so completion is a real process event and no test here
# depends on a discovery timer. The Lavish adapter is exercised through its own
# public commands against the currently published poll shape; no live Lavish
# server is started.
#
# Delivery is deliberately NOT asserted as at-least-once or lossless: the
# published Lavish poll clears feedback destructively before returning it, so
# the only durability under test is the runner's own - output that reached the
# runner is stored before it is announced.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-procevent-tests)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/lavish-state"
mkdir -p "$LAVISH_AXI_STATE_DIR"

# Lavish owns this persisted session contract. The fake CLI fixtures exercise
# its published poll and synchronous reply command boundaries without starting a server.
lavish_session() {  # <artifact> [session-url]
  perl -MJSON::PP -MCwd=realpath -MDigest::SHA=sha256_hex -MEncode=decode -e '
    my ($path, $artifact, $url) = @ARGV;
    my $real = realpath($artifact) // die "missing fixture artifact";
    my $key = substr(sha256_hex($real), 0, 16);
    my $state = { sessions => {} };
    if (-f $path) { open my $in, "<", $path or die $!; local $/; $state = decode_json(<$in>); }
    $state->{sessions}{$key} = {
      key => $key, file => decode("UTF-8", $real), status => "open", url => $url,
    };
    open my $out, ">", $path or die $!;
    print $out encode_json($state);
  ' "$LAVISH_AXI_STATE_DIR/state.json" "$1" "${2:-http://127.0.0.1:14387/session/0123456789abcdef}"
}

BLOCKER="$TMP_ROOT/blocker.sh"
cat > "$BLOCKER" <<'SH'
#!/usr/bin/env bash
# Blocks until the trigger exists, then emits its payload. Completion is the
# event; nothing here polls on a schedule. The wait is bounded so a stub that
# escapes its test cannot keep spawning processes indefinitely.
trigger=$1; shift
while [ ! -e "$trigger" ]; do
  [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
  sleep 0.05
done
[ -n "${BLOCKER_STDERR:-}" ] && printf 'noise on stderr\n' >&2
[ -n "${BLOCKER_EXIT:-}" ] && exit "$BLOCKER_EXIT"
printf '%s\n' "$@"
SH
chmod +x "$BLOCKER"

# Records that the wrapped command actually started, then becomes it. A claim
# only proves its runner got as far as claiming; a test that needs the runner
# already inside its source command waits for this marker instead of a settle
# window, because a runner still short of that command retires itself when its
# registration goes away.
STARTED_BLOCKER="$TMP_ROOT/started-blocker.sh"
cat > "$STARTED_BLOCKER" <<'SH'
#!/usr/bin/env bash
printf 'started\n' > "$1"
shift
exec "$@"
SH
chmod +x "$STARTED_BLOCKER"

pe() { FM_HOME="$1" "$ROOT/bin/fm-procevent.sh" "${@:2}"; }

# Every home this suite registers a source in is tracked so teardown can stop
# its runners. A runner started by reconcile is detached and reparented, so a
# source that never completes outlives the suite unless its home is swept -
# removing the fixture directory does not stop an already-running child.
# tests/lib.sh owns that sweep and runs it from every cleanup path.
pe_register() {  # <home> <adapter> <source-id> -- <argv>...
  local home=$1 adapter=$2 id=$3
  shift 3
  fm_test_track_procevent_home "$home"
  pe "$home" register "$adapter" "$id" "$@"
}
new_home() { mkdir -p "$1/state"; }
# A worker-owned board can only be armed for a task whose endpoint metadata the
# runner can ring, so every fixture worker needs the same durable record a real
# spawn leaves behind.
new_task_endpoint() {  # <home> <task-id>
  mkdir -p "$1/state"
  printf 'window=fmtest:fm-%s\nworktree=%s/worktree-%s\nproject=fmtest\n' "$2" "$1" "$2" \
    > "$1/state/$2.meta"
}
wake_payloads() { awk -F '\t' '{print $5}' "$1/state/.wake-queue" 2>/dev/null; }

# The wake queue is a durable tab-separated record firstmate consumes:
# <epoch> <sequence> <kind> <key> <payload>. These read the rows reconcile
# publishes for a source it stranded, keyed by that source and its claim
# generation.
stranded_wake_keys() {  # <home> <source-id>
  [ -e "$1/state/.wake-queue" ] || return 0
  awk -F '\t' -v id="$2" \
    '$3 == "check" && index($4, "procevent:" id ":stranded:") == 1 { print $4 }' \
    "$1/state/.wake-queue"
}
stranded_wake_count() {  # <home> <source-id>
  stranded_wake_keys "$1" "$2" | grep -c . || true
}
stranded_wake_payloads() {  # <home> <source-id>
  [ -e "$1/state/.wake-queue" ] || return 0
  awk -F '\t' -v id="$2" \
    '$3 == "check" && index($4, "procevent:" id ":stranded:") == 1 { print $5 }' \
    "$1/state/.wake-queue"
}
# The same rows for a launch reconcile could not confirm, keyed by that source
# and the registration identity the launch ran under.
launch_failed_wake_keys() {  # <home> <source-id>
  [ -e "$1/state/.wake-queue" ] || return 0
  awk -F '\t' -v id="$2" \
    '$3 == "check" && index($4, "procevent:" id ":launch-failed:") == 1 { print $4 }' \
    "$1/state/.wake-queue"
}
launch_failed_wake_count() {  # <home> <source-id>
  launch_failed_wake_keys "$1" "$2" | grep -c . || true
}

first_result() {  # <home> <source-id>: print the first captured result, if any
  local g
  for g in "$1/state/procevent-inbox/$2".*.result; do
    [ -e "$g" ] || continue
    printf '%s\n' "$g"
    return 0
  done
  return 1
}

count_results() {  # <home> <source-id>
  local g n=0
  for g in "$1/state/procevent-inbox/$2".*.result; do
    [ -e "$g" ] && n=$((n + 1))
  done
  printf '%s\n' "$n"
}

wait_for() { fm_test_wait_until --progress-file "$1" -- test -s "$1"; }  # <file>
# A process has no outcome file to watch, so only the quiet bound limits its exit.
gone() { ! kill -0 "$1" 2>/dev/null; }
wait_gone() { fm_test_wait_until --progress-file "$TMP_ROOT" -- gone "$1"; }  # <pid-or-group-spec>

# The runner writes its marker twice at startup, each time truncating before it
# writes the same PID, so a file that is merely nonempty can be empty again by
# the time it is read. Validate the value actually read: only a complete numeric
# line is a PID, and anything else keeps polling and ends in a nonzero status
# with nothing printed, never an empty PID for the caller to use.
marker_pid() {  # <runner-marker>
  local pid
  IFS= read -r pid 2>/dev/null < "$1" || return 1
  case $pid in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$pid"
}
runner_pid() {  # <runner-marker>
  until marker_pid "$1"; do
    fm_test_wait_until --progress-file "$1" -- marker_pid "$1" || return 1
  done
}

# Arm now starts the listener, so a later start would poll again. Wait for the
# capture that listener is already producing, and for its runner to release the
# claim: the result lands before the runner publishes and exits, and a retire or
# re-arm in that gap meets a live claim the synchronous start never left behind.
captured() { first_result "$1" "$2" >/dev/null 2>&1 && [ ! -e "$FM_PROCEVENT_CLAIM_ROOT/$2.claim" ]; }
wait_capture() {  # <home> <source-id>
  fm_test_wait_until --progress-file "$1/state/procevent-inbox" \
    --progress-file "$FM_PROCEVENT_CLAIM_ROOT/$2.claim" -- captured "$1" "$2"
}

# <file> <count>: wait until <file> holds at least <count> lines. A detached
# runner appends its execution marker after the command that started it has
# already returned, so a caller that needs that append must wait for it rather
# than assume a fixed settle window covered it on a loaded machine.
lines_at_least() {
  local have=0
  [ ! -f "$1" ] || have=$(wc -l < "$1" | tr -d ' ')
  case "$have" in ''|*[!0-9]*) have=0 ;; esac
  [ "$have" -ge "$2" ]
}
wait_for_lines() { fm_test_wait_until --progress-file "$1" -- lines_at_least "$1" "$2"; }

hold_source_lock() {  # <source-id> <ready-file> <release-file>
  local id=$1 ready=$2 release=$3 parent=$$
  FM_HOME="$TMP_ROOT/lock-helper-home" bash -c '
    . "$1/bin/fm-pr-lib.sh"
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-procevent-lib.sh"
    fm_procevent_source_lock_acquire "$2" || exit 1
    trap "fm_procevent_source_lock_release \"$2\"" EXIT
    printf "ready\n" > "$3"
    while [ ! -e "$4" ]; do
      kill -0 "$5" 2>/dev/null || exit 0
      sleep 0.02
    done
  ' _ "$ROOT" "$id" "$ready" "$release" "$parent" &
  HOLDER_PID=$!
}

hold_source_lock_then_handle() {  # <home> <source-id> <sequence> <ready-file> <release-file>
  local home=$1 id=$2 seq=$3 ready=$4 release=$5 parent=$$
  FM_HOME="$home" bash -c '
    . "$1/bin/fm-pr-lib.sh"
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-procevent-lib.sh"
    fm_procevent_source_lock_acquire "$2" || exit 1
    trap "fm_procevent_source_lock_release \"$2\"" EXIT
    printf "ready\n" > "$4"
    while [ ! -e "$5" ]; do
      kill -0 "$6" 2>/dev/null || exit 1
      sleep 0.02
    done
    fm_procevent_mark_handled "$3/state" "$2" "$7"
  ' _ "$ROOT" "$id" "$home" "$ready" "$release" "$parent" "$seq" &
  HOLDER_PID=$!
}

test_launch_episodes() {
# --- a launch that cannot confirm is announced once per failure episode ------
# docs/configuration.md "Report launch failures" owns the episode contract.
# Damage and repair this registration IN PLACE to keep its identity fixed:
# recovery must allow a fresh episode without relying on registration replacement.
HEP="$TMP_ROOT/hep"; new_home "$HEP"
EP_SOURCE_CMD="$TMP_ROOT/episode-source.sh"
cat > "$EP_SOURCE_CMD" <<'SH'
#!/usr/bin/env bash
printf 'episode result\n'
SH
chmod +x "$EP_SOURCE_CMD"
pe_register "$HEP" lavish episode-src -- "$EP_SOURCE_CMD" >/dev/null
EP_SOURCE="$HEP/state/procevent/episode-src.source"
cp "$EP_SOURCE" "$TMP_ROOT/episode-good.source"
awk '/^argv:$/ { print; exit } { print }' "$EP_SOURCE" > "$TMP_ROOT/episode-bad.source" \
  || fail "could not prepare the damaged episode registration"
ep_damage() { EP_DAMAGED=1; cat "$TMP_ROOT/episode-bad.source" > "$EP_SOURCE"; }
ep_repair() { EP_DAMAGED=0; cat "$TMP_ROOT/episode-good.source" > "$EP_SOURCE"; }
# Definitive failure assertions need the detached damaged runner to finish and
# release its lock, not a longer confirmation window or another reconcile.
# Its per-launch EXIT marker also precedes gates that let a case repair or
# replace the registration while finalization is paused.
EP_HOOK="$TMP_ROOT/episode-hooks.sh"
cat > "$EP_HOOK" <<'SH'
ep_failed_start_done() { printf 'done\n' > "$EP_START_DONE"; }
ep_wait_start_done() {
  [ -n "${EP_START_DONE:-}" ] || return 0
  until [ -s "$EP_START_DONE" ]; do sleep 0.02; done
}
ep_gate_wait() {
  printf 'ready\n' > "$1.ready"
  until [ -e "$1.release" ]; do sleep 0.02; done
}
ep_install_hooks() {
  local definition
  definition=$(declare -f confirm_launched_runners)
  eval "${definition/confirm_launched_runners/ep_original_confirm}"
  confirm_launched_runners() {
    local result rc=0
    if [ -n "${EP_CONFIRM_GATE:-}" ]; then
      ep_wait_start_done || return 1
      ep_gate_wait "$EP_CONFIRM_GATE" || return 1
    fi
    result=$(ep_original_confirm "$@") || rc=$?
    ep_wait_start_done || return 1
    if [ -n "${EP_GATE:-}" ]; then
      ep_gate_wait "$EP_GATE" || return 1
    fi
    [ -z "$result" ] || printf '%s\n' "$result"
    return "$rc"
  }
  if [ -n "${EP_APPEND_GATE:-}" ]; then
    definition=$(declare -f fm_wake_append)
    eval "${definition/fm_wake_append/ep_original_append}"
    fm_wake_append() {
      case "$2" in
        procevent:*:launch-failed:*)
          ep_gate_wait "$EP_APPEND_GATE" || return 1
          [ "${EP_FAIL_APPEND:-0}" -ne 1 ] || return 1
          ;;
      esac
      ep_original_append "$@"
    }
  fi
}
trap 'case "$BASH_COMMAND" in
  '\''cmd_reconcile "$@"'\'') trap - DEBUG; ep_install_hooks ;;
  '\''cmd_start "$@"'\'')
    trap - DEBUG
    [ -z "${EP_START_DONE:-}" ] || trap ep_failed_start_done EXIT
    ;;
esac' DEBUG
SH
ep_reconcile_attempt=0
ep_reconcile() {  # <expected-fragment> <expected-exit-nonzero:0|1> <msg>; sets ep_out
  local rc=0 completion=
  ep_reconcile_attempt=$((ep_reconcile_attempt + 1))
  if [ "${EP_DAMAGED:-0}" -eq 1 ]; then
    completion="$TMP_ROOT/episode-reconcile-$ep_reconcile_attempt.done"
  fi
  ep_out=$(EP_START_DONE="$completion" BASH_ENV="$EP_HOOK" \
    FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=2 pe "$HEP" reconcile) || rc=$?
  [ -z "$completion" ] || [ -s "$completion" ] \
    || fail "damaged episode runner did not finish: $ep_out"
  assert_contains "$ep_out" "$1" "$3: $ep_out"
  if [ "$2" -eq 1 ]; then
    [ "$rc" -ne 0 ] || fail "$3 (reconcile exited 0): $ep_out"
  else
    [ "$rc" -eq 0 ] || fail "$3 (reconcile exited $rc): $ep_out"
  fi
}
ep_damage
ep_reconcile "failed=1" 1 "a launch that never proved its claim was not reported failed"
[ "$(launch_failed_wake_count "$HEP" episode-src)" = 1 ] \
  || fail "a launch that could not confirm was not announced: $ep_out"
ep_key=$(launch_failed_wake_keys "$HEP" episode-src)
# <registration identity>-<per-episode nonce>: the watcher remembers every key
# it has surfaced for good, so the identity alone would announce only the first
# episode of a registration (tests/fm-watch-triage.test.sh proves delivery).
[[ "$ep_key" =~ ^(procevent:episode-src:launch-failed:[0-9]+-[0-9]+)-[0-9]+$ ]] \
  || fail "the launch-failed wake is not keyed by source, registration identity and episode: $ep_key"
ep_episode_prefix=${BASH_REMATCH[1]}
ep_reconcile "failed=1" 1 "the second cycle stopped relaunching a source that cannot start"
[ "$(launch_failed_wake_count "$HEP" episode-src)" = 1 ] \
  || fail "the same failure episode was announced twice: $ep_out"
ep_repair
ep_reconcile "started=1" 0 "a repaired source did not confirm"
assert_contains "$ep_out" "failed=0" "a repaired source was still reported failed: $ep_out"
[ "$(launch_failed_wake_count "$HEP" episode-src)" = 1 ] \
  || fail "a confirmed launch produced a launch-failed wake: $ep_out"
fm_test_wait_until --progress-file "$FM_PROCEVENT_CLAIM_ROOT/episode-src.claim" \
  -- test ! -e "$FM_PROCEVENT_CLAIM_ROOT/episode-src.claim" \
  || fail "the confirmed episode runner never released its claim"
ep_damage
ep_reconcile "failed=1" 1 "a source that failed again after recovering was not reported failed"
[ "$(launch_failed_wake_count "$HEP" episode-src)" = 2 ] \
  || fail "a new failure episode after a confirmed launch was not announced: $ep_out"
# The earlier version of this assertion locked in ONE key for both episodes,
# which is exactly the collision that left every episode after the first
# unsurfaced: both keys must carry the same registration identity and still
# differ, or the watcher's seen marker for episode one suppresses episode two.
ep_key_again=$(launch_failed_wake_keys "$HEP" episode-src | sed -n '2p')
[ "$ep_key_again" != "$ep_key" ] \
  || fail "a new failure episode reused the first episode's queue key: $ep_key_again"
case "$ep_key_again" in
  "$ep_episode_prefix"-*) ;;
  *) fail "the second episode ran under a different registration identity: $ep_key_again (first: $ep_key)" ;;
esac
ep_repair
pe "$HEP" retire episode-src >/dev/null 2>&1 || true
pass "a launch that cannot confirm is announced once per failure episode"
ep_new() {
  HEP="$TMP_ROOT/episode-$1"; new_home "$HEP"
  pe_register "$HEP" lavish episode-src -- "$EP_SOURCE_CMD" >/dev/null
  EP_SOURCE="$HEP/state/procevent/episode-src.source"
  cp "$EP_SOURCE" "$TMP_ROOT/episode-good.source"
  awk '/^argv:$/ { print; exit } { print }' "$EP_SOURCE" > "$TMP_ROOT/episode-bad.source"
}
ep_pause() {
  local completion=
  ep_gate="$TMP_ROOT/$1"
  if [ "${EP_DAMAGED:-0}" -eq 1 ]; then
    completion="$ep_gate.start-done"
  fi
  EP_GATE="$ep_gate" EP_APPEND_GATE="${2:-}" EP_FAIL_APPEND="${3:-0}" \
    EP_CONFIRM_GATE="${EP_CONFIRM_GATE:-}" EP_START_DONE="$completion" \
    BASH_ENV="$EP_HOOK" FM_HOME="$HEP" FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=1 \
    "$ROOT/bin/fm-procevent.sh" reconcile > "$ep_gate.out" 2>&1 &
  ep_pid=$!
  wait_for "${EP_CONFIRM_GATE:-$ep_gate}.ready" || fail "reconcile did not reach the decision barrier: $(cat "$ep_gate.out")"
}
ep_finish() {
  local pid=$1 gate=$2 expected=$3 rc=0
  : > "$gate.release"
  wait "$pid" || rc=$?
  [ "$rc" -eq "$expected" ] || fail "paused reconcile exited $rc, wanted $expected: $(cat "$gate.out")"
}
ep_lock_busy() {
  FM_HOME="$HEP" bash -c '
    . "$1/bin/fm-pr-lib.sh"
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-procevent-lib.sh"
    if fm_procevent_source_lock_try_acquire episode-src; then
      fm_procevent_source_lock_release episode-src
      exit 1
    fi
  ' _ "$ROOT"
}
ep_new concurrent
ep_damage
ep_append="$TMP_ROOT/episode-append"
ep_pause episode-first "$ep_append" 1
ep_first_pid=$ep_pid; ep_first_gate=$ep_gate
ep_pause episode-second
ep_second_pid=$ep_pid; ep_second_gate=$ep_gate
: > "$ep_first_gate.release"
wait_for "$ep_append.ready" || fail "first failure did not reach its wake append"
[ -s "$HEP/state/procevent/.episode-src.launch-failed" ] \
  || fail "first failure did not reserve its episode before append"
ep_lock_busy || fail "failure append did not retain the source lock"
# Finalization is nonblocking, so a reconcile that overlapped this lock hold
# would report uncertain= and announce nothing; that outcome has its own case.
# This one finishes the failed append's rollback and lock release before
# opening the second reconcile's decision barrier.
: > "$ep_append.release"
ep_finish "$ep_first_pid" "$ep_first_gate" 1
[ ! -e "$HEP/state/procevent/.episode-src.launch-failed" ] \
  || fail "failed append did not roll back its episode marker"
ep_finish "$ep_second_pid" "$ep_second_gate" 1
[ "$(launch_failed_wake_count "$HEP" episode-src)" = 1 ] \
  || fail "a failure rollback lost or duplicated the next reconcile's announcement"
[ -s "$HEP/state/procevent/.episode-src.launch-failed" ] \
  || fail "failed append rollback erased the surviving episode marker"
ep_reconcile "failed=1" 1 "back-to-back failures stopped retrying"
[ "$(launch_failed_wake_count "$HEP" episode-src)" = 1 ] \
  || fail "a back-to-back failure episode was announced again"
pe "$HEP" retire episode-src >/dev/null
pass "a failed append's rollback and the next reconcile's failure keep one durable episode"

ep_new late-stamp
ep_damage
ep_pause episode-late-stamp
ep_repair
pe "$HEP" start episode-src >/dev/null || fail "attached fast recovery failed"
wait_capture "$HEP" episode-src || fail "fast recovery did not release its claim"
ep_finish "$ep_pid" "$ep_gate" 0
assert_contains "$(cat "$ep_gate.out")" "started=1" "late launch stamp was not recognized"
assert_contains "$(cat "$ep_gate.out")" "failed=0" "late launch stamp was reported failed"
[ "$(launch_failed_wake_count "$HEP" episode-src)" = 0 ] \
  || fail "a recovered fast launch published an obsolete failure"
[ ! -e "$HEP/state/procevent/.episode-src.launch-failed" ] \
  || fail "a recovered fast launch left an obsolete marker"
ep_damage
ep_reconcile "failed=1" 1 "a genuine failure after late recovery was suppressed"
[ "$(launch_failed_wake_count "$HEP" episode-src)" = 1 ] \
  || fail "a genuine episode after late recovery was not announced"
pe "$HEP" retire episode-src >/dev/null
pass "late durable startup evidence suppresses an obsolete failure"

ep_new late-claim
cat > "$EP_SOURCE_CMD" <<SH
#!/usr/bin/env bash
exec "$STARTED_BLOCKER" "$TMP_ROOT/episode-live-started" "$BLOCKER" "$TMP_ROOT/episode-live-trigger" "live episode"
SH
ep_damage
ep_pause episode-late-claim
ep_repair
pe "$HEP" start episode-src > "$TMP_ROOT/episode-live-start.out" 2>&1 &
ep_live_pid=$!
# Claim publication precedes the runner's launch-boundary lock release. Wait
# for source entry and a public live-owner read before resuming finalization.
wait_for "$TMP_ROOT/episode-live-started" || fail "attached recovery did not start its source"
ep_live_owner=$(pe "$HEP" list | awk '$1 == "episode-src" { print $3 }')
[ "$ep_live_owner" = live ] || fail "attached recovery is not publicly live: $ep_live_owner"
ep_finish "$ep_pid" "$ep_gate" 0
assert_contains "$(cat "$ep_gate.out")" "started=1" "late live claim was not recognized"
[ "$(launch_failed_wake_count "$HEP" episode-src)" = 0 ] \
  || fail "a live recovered launch published an obsolete failure"
: > "$TMP_ROOT/episode-live-trigger"
wait "$ep_live_pid" || fail "attached live recovery failed"
pe "$HEP" retire episode-src >/dev/null
pass "late live ownership suppresses an obsolete failure"
cat > "$EP_SOURCE_CMD" <<'SH'
#!/usr/bin/env bash
printf 'episode result\n'
SH

for ep_transition in retire replace symlink uncertain-claim; do
  ep_new "$ep_transition"
  ep_damage
  ep_pause "episode-$ep_transition"
  case "$ep_transition" in
    retire) pe "$HEP" retire episode-src >/dev/null ;;
    replace)
      pe_register "$HEP" lavish episode-src -- "$EP_SOURCE_CMD" >/dev/null
      ep_damage
      ;;
    symlink)
      mv "$EP_SOURCE" "$EP_SOURCE.saved"
      ln -s "$EP_SOURCE.saved" "$EP_SOURCE"
      ;;
    uncertain-claim)
      (umask 077; printf 'unreadable claim\n' > "$FM_PROCEVENT_CLAIM_ROOT/episode-src.claim")
      ;;
  esac
  ep_finish "$ep_pid" "$ep_gate" 0
  assert_contains "$(cat "$ep_gate.out")" "started=0" "$ep_transition was counted started"
  assert_contains "$(cat "$ep_gate.out")" "uncertain=1" "$ep_transition was not counted uncertain"
  assert_contains "$(cat "$ep_gate.out")" "failed=0" "$ep_transition was counted failed"
  [ "$(launch_failed_wake_count "$HEP" episode-src)" = 0 ] \
    || fail "$ep_transition let a stale launch announce failure"
  [ ! -e "$HEP/state/procevent/.episode-src.launch-failed" ] \
    || fail "$ep_transition let a stale launch mutate its marker"
  if [ "$ep_transition" = replace ]; then
    ep_reconcile "failed=1" 1 "replacement's genuine failure was suppressed"
    [ "$(launch_failed_wake_count "$HEP" episode-src)" = 1 ] \
      || fail "replacement's genuine failure was not announced"
  fi
  if [ "$ep_transition" = symlink ]; then
    rm "$EP_SOURCE"
    mv "$EP_SOURCE.saved" "$EP_SOURCE"
  fi
  if [ "$ep_transition" = uncertain-claim ]; then
    rm "$FM_PROCEVENT_CLAIM_ROOT/episode-src.claim"
  fi
  pe "$HEP" retire episode-src >/dev/null
done
pass "obsolete registrations and uncertain claims reject stale launch failures"

ep_new stale-success
ep_damage
ep_reconcile "failed=1" 1 "initial failure did not establish an episode"
ep_repair
ep_pause episode-stale-success
wait_capture "$HEP" episode-src || fail "confirmed recovery did not complete"
[ ! -e "$HEP/state/procevent/.episode-src.launch-failed" ] \
  || fail "successful claim did not clear the old episode before delayed confirmation"
ep_damage
ep_reconcile "failed=1" 1 "new failure after successful claim was suppressed"
ep_new_marker=$(cat "$HEP/state/procevent/.episode-src.launch-failed")
ep_finish "$ep_pid" "$ep_gate" 0
[ "$(cat "$HEP/state/procevent/.episode-src.launch-failed")" = "$ep_new_marker" ] \
  || fail "historical success erased a newer same-registration episode"
ep_reconcile "failed=1" 1 "a newer failure stopped retrying after historical success"
[ "$(launch_failed_wake_count "$HEP" episode-src)" = 2 ] \
  || fail "historical success made the newer episode announce twice"
pe "$HEP" retire episode-src >/dev/null
pass "delayed historical success cannot erase a newer failure episode"

for ep_observation in confirmation final replaced; do
  ep_new "foreign-$ep_observation"
  ep_damage
  ep_reconcile "failed=1" 1 "initial failure did not establish a local episode"
  ep_foreign_home="$TMP_ROOT/foreign-owner-$ep_observation"; new_home "$ep_foreign_home"
  ep_foreign_trigger="$TMP_ROOT/foreign-$ep_observation.trigger"
  ep_foreign_started="$TMP_ROOT/foreign-$ep_observation.started"
  pe_register "$ep_foreign_home" lavish episode-src -- \
    "$STARTED_BLOCKER" "$ep_foreign_started" "$BLOCKER" "$ep_foreign_trigger" "foreign recovery" >/dev/null
  ep_confirm_gate=
  if [ "$ep_observation" != final ]; then
    ep_confirm_gate="$TMP_ROOT/foreign-$ep_observation.confirm"
  fi
  EP_CONFIRM_GATE="$ep_confirm_gate" ep_pause "episode-foreign-$ep_observation"
  if [ "$ep_observation" = replaced ]; then
    pe_register "$HEP" lavish episode-src -- "$EP_SOURCE_CMD" >/dev/null
    ep_damage
    ep_reconcile "failed=1" 1 "replacement did not establish its own failure episode"
  fi
  ep_local_marker=$(cat "$HEP/state/procevent/.episode-src.launch-failed")
  pe "$ep_foreign_home" start episode-src > "$TMP_ROOT/foreign-$ep_observation.out" 2>&1 &
  ep_foreign_pid=$!
  wait_for "$ep_foreign_started" || fail "foreign recovery did not start its source"
  [ "$(cat "$HEP/state/procevent/.episode-src.launch-failed")" = "$ep_local_marker" ] \
    || fail "foreign acquisition changed an unobserved local failure episode"
  if [ -n "$ep_confirm_gate" ]; then
    : > "$ep_confirm_gate.release"
    wait_for "$ep_gate.ready" || fail "foreign ownership was not confirmed"
    if [ "$ep_observation" = confirmation ]; then
      [ ! -e "$HEP/state/procevent/.episode-src.launch-failed" ] \
        || fail "confirmation of a foreign owner left the local failure episode open"
    else
      [ "$(cat "$HEP/state/procevent/.episode-src.launch-failed")" = "$ep_local_marker" ] \
        || fail "obsolete confirmation erased the replacement's failure episode"
    fi
  fi
  ep_finish "$ep_pid" "$ep_gate" 0
  if [ "$ep_observation" = replaced ]; then
    assert_contains "$(cat "$ep_gate.out")" "uncertain=1" "obsolete live confirmation was not uncertain"
    [ "$(cat "$HEP/state/procevent/.episode-src.launch-failed")" = "$ep_local_marker" ] \
      || fail "obsolete final revalidation erased the replacement's failure episode"
  else
    assert_contains "$(cat "$ep_gate.out")" "started=1" "foreign recovery was not counted started"
    [ ! -e "$HEP/state/procevent/.episode-src.launch-failed" ] \
      || fail "final observation of a foreign owner left the local failure episode open"
  fi
  : > "$ep_foreign_trigger"
  wait "$ep_foreign_pid" || fail "foreign recovery did not finish"
  pe "$ep_foreign_home" retire episode-src >/dev/null
  ep_reconcile "failed=1" 1 "a genuine failure after foreign recovery was suppressed"
  [ "$(launch_failed_wake_count "$HEP" episode-src)" = 2 ] \
    || fail "foreign $ep_observation observation lost or duplicated a failure announcement"
  pe "$HEP" retire episode-src >/dev/null
done
pass "foreign live recovery closes only the current registration's local episode"
}

# Public regression for the exact restart response observed in the installed CLI.
# This fixture proves adapter continuation, not the originating transport fault.
test_restart_connection_failure() {
  local fixture="$TMP_ROOT/restart-connection" native home artifact id claim
  local before after gap variant rc n
  mkdir -p "$fixture/bin"
  native="$fixture/bin"
  home="$fixture/home"; new_home "$home"
  artifact="$fixture/board.html"
  printf '<h1>connection restart</h1>\n' > "$artifact"
  lavish_session "$artifact"
  cat > "$native/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -u
[ "${1-}" = poll ] || exit 2
fixture=$CONNECTION_FIXTURE
n=$(cat "$fixture/count" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s\n' "$n" > "$fixture/count"
case "${CONNECTION_MODE:-continue}" in
  continue)
    perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e \
      'print clock_gettime(CLOCK_MONOTONIC), "\n"' > "$fixture/began-at-$n"
    printf 'started\n' > "$fixture/started-$n"
    while [ ! -e "$fixture/release-$n" ]; do
      [ "$SECONDS" -lt 120 ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
      sleep 0.05
    done
    if [ "$n" -eq 1 ]; then
      perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e \
        'print clock_gettime(CLOCK_MONOTONIC), "\n"' > "$fixture/failed-at"
    else
      printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,answer %s\n' "$((n - 1))"
      exit 0
    fi
    ;;
  whitespace)
    printf 'error: Lavish Editor server connection failed \ncode: SERVER_ERROR\n'; exit 1 ;;
  footer)
    printf 'error: Lavish Editor server connection failed\ncode: SERVER_ERROR\nhelp[1]: inspect connection\n'; exit 1 ;;
  other)
    printf 'error: Lavish Editor session store is unavailable\ncode: SERVER_ERROR\n'; exit 1 ;;
  wrong-code)
    printf 'error: Lavish Editor server connection failed\ncode: VALIDATION_ERROR\n'; exit 1 ;;
esac
printf 'error: Lavish Editor server connection failed\ncode: SERVER_ERROR\n'
if [ "${CONNECTION_MODE:-continue}" != exhaust ]; then
  printf '%s%s%s\n' 'help[2]: Run `lavish-axi server --verbose` or inspect `~/.lavish-axi/server.log`' \
    ' (`LAVISH_AXI_STATE_DIR/server.log` when set) for server startup or crash diagnostics,' \
    'Re-run the last `lavish-axi poll <html-file>` command after the server is healthy'
fi
exit 1
SH
  chmod +x "$native/lavish-axi"
  id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$artifact")
  fm_test_track_procevent_home "$home"
  PATH="$native:$PATH" CONNECTION_FIXTURE="$fixture" FM_HOME="$home" \
    FM_LAVISH_POLL_RETRY_DELAY='' \
    "$ROOT/bin/fm-procevent-lavish.sh" arm "$artifact" >/dev/null \
    || fail "connection fixture could not arm"
  wait_for "$fixture/started-1" || fail "connection fixture never began polling"
  claim="$FM_PROCEVENT_CLAIM_ROOT/$id.claim"
  before=$(cat "$claim") || fail "armed connection fixture has no claim"
  printf 'release\n' > "$fixture/release-1"
  wait_for "$fixture/started-2" \
    || fail "the exact connection failure stranded the still-open source"
  after=$(cat "$claim") || fail "connection retry released the claim"
  assert_equals "$before" "$after" "connection retry retains the same runner and claim"
  gap=$(perl -e '
    my $start = <>;
    my $next = <>;
    print $next - $start;
  ' "$fixture/failed-at" "$fixture/began-at-2")
  perl -e 'exit($ARGV[0] >= 5 ? 0 : 1)' "$gap" \
    || fail "connection retry bypassed the shipped five-second floor: $gap"
  assert_equals 0 "$(count_results "$home" "$id")" "connection failure is not captured as feedback"
  for n in 2 3; do
    printf 'release\n' > "$fixture/release-$n"
    wait_for "$fixture/started-$((n + 1))" \
      || fail "answer $((n - 1)) did not resume listening without reconciliation"
    assert_equals "$before" "$(cat "$claim")" "later answer retains the original runner claim"
    assert_grep "answer $((n - 1))" "$home/state/procevent-inbox/$id.$((n - 1)).result" \
      "later answer is captured without ensure-listening or reconcile"
    assert_absent "$home/state/procevent-inbox/$id.$((n - 1)).handled" \
      "continued listening does not acknowledge the answer"
  done
  assert_equals 2 "$(count_results "$home" "$id")" "only the two later answers are captured"
  wait_for "$home/state/.wake-queue" || fail "later answers were not announced"
  assert_contains "$(wake_payloads "$home")" "procevent lavish $id 1" "first later answer is announced"
  assert_contains "$(wake_payloads "$home")" "procevent lavish $id 2" "second later answer is announced"
  pass "the exact connection failure keeps the same runner through two later answers (retry gap ${gap}s)"
  pe "$home" handled "$id" 1 >/dev/null || fail "could not acknowledge first fixture answer"
  pe "$home" handled "$id" 2 >/dev/null || fail "could not acknowledge second fixture answer"
  pe "$home" retire "$id" >/dev/null || fail "could not retire completed fixture"

  # Direct public polls prove exact bytes and the existing bound at exhaustion.
  # Nearby SERVER_ERROR responses must still surface on their first attempt.
  for variant in exhaust exhaust-help whitespace footer other wrong-code; do
    rm -f "$fixture/count"
    rc=0
    PATH="$native:$PATH" CONNECTION_FIXTURE="$fixture" CONNECTION_MODE="$variant" \
      FM_LAVISH_POLL_RETRY_DELAY=1 \
      "$ROOT/bin/fm-procevent-lavish.sh" poll "$artifact" > "$fixture/actual" \
      || rc=$?
    assert_equals 1 "$rc" "$variant retains the CLI failure exit"
    case "$variant" in
      exhaust|exhaust-help)
        printf 'error: Lavish Editor server connection failed\ncode: SERVER_ERROR\n' > "$fixture/expected"
        if [ "$variant" = exhaust-help ]; then
          # Literal Markdown backticks are expected diagnostic text, not shell substitutions.
          # shellcheck disable=SC2016
          printf '%s%s%s\n' 'help[2]: Run `lavish-axi server --verbose` or inspect `~/.lavish-axi/server.log`' \
            ' (`LAVISH_AXI_STATE_DIR/server.log` when set) for server startup or crash diagnostics,' \
            'Re-run the last `lavish-axi poll <html-file>` command after the server is healthy' >> "$fixture/expected"
        fi
        assert_equals 13 "$(cat "$fixture/count")" "connection failure exhausts the existing twelve retries"
        ;;
      whitespace)
        printf 'error: Lavish Editor server connection failed \ncode: SERVER_ERROR\n' > "$fixture/expected" ;;
      footer)
        printf 'error: Lavish Editor server connection failed\ncode: SERVER_ERROR\nhelp[1]: inspect connection\n' > "$fixture/expected" ;;
      other)
        printf 'error: Lavish Editor session store is unavailable\ncode: SERVER_ERROR\n' > "$fixture/expected" ;;
      wrong-code)
        printf 'error: Lavish Editor server connection failed\ncode: VALIDATION_ERROR\n' > "$fixture/expected" ;;
    esac
    cmp -s "$fixture/expected" "$fixture/actual" || fail "$variant changed the unknown-error bytes"
    case "$variant" in
      exhaust|exhaust-help) ;;
      *) assert_equals 1 "$(cat "$fixture/count")" "$variant is not retried" ;;
    esac
    assert_equals unknown "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$fixture/actual")" \
      "$variant remains an unknown captured failure"
    if "$ROOT/bin/fm-procevent-lavish.sh" relisten "$fixture/actual"; then
      fail "$variant unexpectedly permits relisten after capture"
    fi
  done
  pass "connection retries are bounded; other error variants retain exact bytes and refuse relisten"
}

# Without a readable PID hand-off, retain the shipped bounded refusal even
# when the runner is still alive under its source lock. Never publish failure
# under that lock or advertise readiness without a claim.
confirm_without_pid_at_boundary() {
  local operation=$1 HANDOFF_FAILURE=${2:-missing} HELD HELD_ID HELD_ROOT=$ROOT REAL_SED REAL_PERL rc=0 output began elapsed
  local preclaim_state held_pid held_identity current_identity claim_home claim_pid claim_token claim_identity claim_before
  local -a command=()
  HELD="$TMP_ROOT/held-unclaimed-$operation-$HANDOFF_FAILURE"
  mkdir -p "$HELD/bin" "$HELD/home/state"
  REAL_SED=$(command -v sed)
  REAL_PERL=$(command -v perl)
  if [ "$operation" = reconcile ]; then
    HELD_ID=held-unclaimed-src
    pe_register "$HELD/home" lavish "$HELD_ID" -- \
      "$STARTED_BLOCKER" "$HELD/started" "$BLOCKER" "$HELD/poll-release" "done" >/dev/null
    command=("$ROOT/bin/fm-procevent.sh" reconcile)
  else
    cat > "$HELD/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
printf 'started\n' > "$HELD/started"
while [ ! -e "$HELD/poll-release" ]; do
  [ "$SECONDS" -lt 120 ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
  sleep 0.05
done
printf 'session:\n  status: ended\n'
SH
    chmod +x "$HELD/bin/lavish-axi"
    printf '<h1>held unclaimed runner</h1>\n' > "$HELD/board.html"
    lavish_session "$HELD/board.html"
    HELD_ID=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$HELD/board.html")
    fm_test_track_procevent_home "$HELD/home"
    command=("$ROOT/bin/fm-procevent-lavish.sh" arm "$HELD/board.html")
  fi
  export HELD HELD_ID HELD_ROOT REAL_SED REAL_PERL HANDOFF_FAILURE
  cat > "$HELD/bin/perl" <<'SH'
#!/usr/bin/env bash
case "${4-}" in
  "$HELD/home/state/procevent/.launch-pid."*)
    handoff=$4
    "$REAL_PERL" -e 'exit(((stat $ARGV[0])[2] & 0777) == 0600 ? 0 : 1)' "$handoff" || exit 75
    "$REAL_PERL" "$@"; rc=$?
    case "$HANDOFF_FAILURE" in
      missing) rm -f -- "$handoff" ;;
      empty) : > "$handoff" ;;
      unreadable) chmod 000 "$handoff" ;;
    esac
    exit "$rc"
    ;;
esac
exec "$REAL_PERL" "$@"
SH
  cat > "$HELD/bin/sed" <<'SH'
#!/usr/bin/env bash
case "$*" in
  "-n s/^argc=//p "*"/$HELD_ID.source")
    if mkdir "$HELD/held" 2>/dev/null; then
      pgid=$(ps -o pgid= -p $$ | tr -d '[:space:]')
      identity=$(bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$HELD_ROOT" "$pgid") \
        || exit 75
      if [ ! -e "$FM_PROCEVENT_CLAIM_ROOT/$HELD_ID.claim" ] \
        && [ ! -L "$FM_PROCEVENT_CLAIM_ROOT/$HELD_ID.claim" ] \
        && [ -e "$FM_PROCEVENT_CLAIM_ROOT/$HELD_ID.lock" ] \
        && kill -0 "$pgid" 2>/dev/null; then
        printf 'alive-unclaimed\n%s\n%s\n' "$pgid" "$identity" > "$HELD/preclaim"
      fi
      deadline=$((SECONDS + 30))
      while [ ! -e "$HELD/runner-release" ]; do
        # fixed-wait: product-timeout - holds the runner far past the product's 3 s confirmation window; expiry means the operation waited on the runner
        if [ "$SECONDS" -ge "$deadline" ]; then
          : > "$HELD/safety-expired"
          break
        fi
        sleep 0.05
      done
      [ ! -e "$HELD/runner-release" ] || : > "$HELD/runner-released"
    fi
    ;;
esac
exec "$REAL_SED" "$@"
SH
  chmod +x "$HELD/bin/sed" "$HELD/bin/perl"
  began=$SECONDS
  PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS='' \
    "${command[@]}" > "$HELD/out" 2> "$HELD/err" || rc=$?
  elapsed=$((SECONDS - began))
  [ "$elapsed" -ge 3 ] || fail "$operation refused before the unchanged default 3 s confirmation window (${elapsed}s)"  # fixed-wait: product-timeout - a lower bound on the product's 3 s confirmation window; slowness only lengthens it
  [ -s "$HELD/preclaim" ] || fail "fixture did not hold a live unclaimed $operation runner"
  {
    IFS= read -r preclaim_state
    IFS= read -r held_pid
    IFS= read -r held_identity
  } < "$HELD/preclaim" || fail "fixture did not record the held $operation runner's identity"
  [ "$preclaim_state" = alive-unclaimed ] \
    || fail "fixture did not hold a live unclaimed $operation runner"
  assert_absent "$HELD/runner-release" "$operation returned only after the runner was released"
  assert_absent "$HELD/runner-released" "$operation waited for the runner's release"
  assert_absent "$HELD/safety-expired" "$operation waited for the fixture's 30 s safety deadline"
  kill -0 "$held_pid" 2>/dev/null || fail "$operation lost the real held runner before returning"
  current_identity=$(bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$ROOT" "$held_pid") \
    || fail "could not identify the held $operation runner after the consumer returned"
  [ "$current_identity" = "$held_identity" ] \
    || fail "$operation replaced the held runner before returning"
  [ ! -e "$FM_PROCEVENT_CLAIM_ROOT/$HELD_ID.claim" ] \
    && [ ! -L "$FM_PROCEVENT_CLAIM_ROOT/$HELD_ID.claim" ] \
    || fail "$operation returned only after the held runner claimed"
  assert_present "$FM_PROCEVENT_CLAIM_ROOT/$HELD_ID.lock" "$operation returned after the held runner released its source lock"
  assert_absent "$HELD/started" "$operation returned only after the actual source command started"
  assert_present "$HELD/home/state/procevent/$HELD_ID.source" "$operation removed the held runner's registration"
  assert_absent "$HELD/home/state/procevent/.$HELD_ID.launch-failed" \
    "$operation published a launch-failure marker without the source lock"
  [ "$(launch_failed_wake_count "$HELD/home" "$HELD_ID")" -eq 0 ] \
    || fail "$operation published a launch-failure wake without the source lock"
  output=$(cat "$HELD/out")
  [ "$rc" -ne 0 ] || fail "$operation confirmed a genuinely unclaimed runner"
  if [ "$operation" = reconcile ]; then
    assert_contains "$output" "started=0" "reconcile confirmed a runner that remained unclaimed in its window"
    assert_contains "$output" "uncertain=1" "reconcile lost the contended unconfirmed launch"
    assert_contains "$output" "failed=0" "reconcile classified lock contention as a confirmed launch failure"
  else
    [ "$(cat "$HELD/err")" = "error: listener is not running: $HELD_ID" ] \
      || fail "arm did not explain its unconfirmed listener: $(cat "$HELD/err")"
    assert_not_contains "$output" "armed:" "arm advertised an unclaimed listener as ready"
  fi
  : > "$HELD/runner-release"
  wait_for "$HELD/started" || fail "the retained $operation runner never ran after its delayed claim"
  [ -f "$FM_PROCEVENT_CLAIM_ROOT/$HELD_ID.claim" ] \
    && [ ! -L "$FM_PROCEVENT_CLAIM_ROOT/$HELD_ID.claim" ] \
    || fail "the delayed $operation runner did not publish a real claim"
  {
    IFS= read -r claim_home
    IFS= read -r claim_pid
    IFS= read -r claim_token
    IFS= read -r claim_identity
  } < "$FM_PROCEVENT_CLAIM_ROOT/$HELD_ID.claim" \
    || fail "the delayed $operation runner's claim is unreadable"
  [ "$claim_home" = "$HELD/home" ] && [ "$claim_pid" = "$held_pid" ] \
    && [ "$claim_identity" = "$held_identity" ] && [ -n "$claim_token" ] \
    || fail "$operation did not retain the same real runner through delayed claim publication"
  [ "$(pe "$HELD/home" list | awk -v id="$HELD_ID" '$1 == id { print $3 }')" = live ] \
    || fail "$operation did not retain a fully verified live owner"
  claim_before=$(cat "$FM_PROCEVENT_CLAIM_ROOT/$HELD_ID.claim")
  assert_contains "$(pe "$HELD/home" start "$HELD_ID")" "already owned" \
    "the delayed $operation claim did not retain exactly one owner"
  [ "$(cat "$FM_PROCEVENT_CLAIM_ROOT/$HELD_ID.claim")" = "$claim_before" ] \
    || fail "a duplicate start replaced the delayed $operation runner's claim"
  : > "$HELD/poll-release"
  pe "$HELD/home" retire "$HELD_ID" >/dev/null 2>&1 || true
  pass "$operation retains bounded refusal with a $HANDOFF_FAILURE PID hand-off"
}

test_launch_pid_confirmation() {
  local operation=$1 outcome=${2:-delayed} fixture id pgid recorded identity rc=0 began elapsed rest claim_identity
  local other_home=${3-} other_claim='' other_root=''
  local -a command=("$ROOT/bin/fm-procevent.sh" "$operation")
  local REAL_SED
  fixture="$TMP_ROOT/launch-pid-$operation-$outcome${other_home:+-foreign}"
  id="launch-pid-$operation-$outcome"
  mkdir -p "$fixture/bin" "$fixture/home/state"
  REAL_SED=$(command -v sed)
  if [ "$operation" = arm ]; then
    printf '<h1>delayed claim</h1>\n' > "$fixture/board.html"
    lavish_session "$fixture/board.html"
    id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$fixture/board.html")
    fm_test_track_procevent_home "$fixture/home"
    cat > "$fixture/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
printf started > "$LAUNCH_PID_FIXTURE/started"
while [ ! -e "$LAUNCH_PID_FIXTURE/release" ]; do
  [ "$SECONDS" -lt 120 ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
  sleep 0.05
done
printf 'session:\n  status: ended\n'
SH
    chmod +x "$fixture/bin/lavish-axi"
    command=("$ROOT/bin/fm-procevent-lavish.sh" arm "$fixture/board.html")
  else
    pe_register "$fixture/home" lavish "$id" -- \
      "$STARTED_BLOCKER" "$fixture/started" "$BLOCKER" "$fixture/release" 'done' >/dev/null
    [ "$operation" = reconcile ] || command+=("$id")
  fi
  if [ -n "$other_home" ]; then
    other_home="$fixture/other-home"
    other_root="$fixture/other-claims"
    mkdir -p "$other_home/state"
    FM_PROCEVENT_CLAIM_ROOT="$other_root" pe_register "$other_home" lavish "$id" -- \
      "$STARTED_BLOCKER" "$fixture/other-started" "$BLOCKER" "$fixture/release" 'done' >/dev/null
    FM_PROCEVENT_CLAIM_ROOT="$other_root" pe "$other_home" ensure-listening "$id" \
      || fail "could not start the other home's same-named runner"
    wait_for "$fixture/other-started" || fail "the other home's runner never started"
    other_claim=$(cat "$other_root/$id.claim")
  fi
  cat > "$fixture/bin/sed" <<'SH'
#!/usr/bin/env bash
case "$*" in
  "-n s/^argc=//p "*"/$LAUNCH_PID_ID.source")
    pgid=$(ps -o pgid= -p $$ | tr -d '[:space:]')
    identity=$(bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$LAUNCH_PID_ROOT" "$pgid") || exit 75
    printf '%s\n%s\n' "$pgid" "$identity" > "$LAUNCH_PID_FIXTURE/preclaim"
    if [ "$LAUNCH_PID_OUTCOME" = exit ]; then
      perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print clock_gettime(CLOCK_MONOTONIC)' \
        > "$LAUNCH_PID_FIXTURE/exited-at"
      kill -TERM "$pgid"
      exit 75
    fi
    sleep 6
    ;;
esac
exec "$REAL_SED" "$@"
SH
  chmod +x "$fixture/bin/sed"
  began=$SECONDS
  PATH="$fixture/bin:$PATH" FM_HOME="$fixture/home" FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS='' \
    LAUNCH_PID_FIXTURE="$fixture" LAUNCH_PID_ID="$id" LAUNCH_PID_ROOT="$ROOT" \
    LAUNCH_PID_OUTCOME="$outcome" REAL_SED="$REAL_SED" \
    "${command[@]}" \
    > "$fixture/out" 2> "$fixture/err" || rc=$?
  elapsed=$((SECONDS - began))
  perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print clock_gettime(CLOCK_MONOTONIC)' \
    > "$fixture/returned-at"
  [ -s "$fixture/preclaim" ] || fail "$operation did not reach the preclaim boundary"
  { IFS= read -r pgid; IFS= read -r recorded; } < "$fixture/preclaim"
  if [ "$outcome" = exit ]; then
    [ "$rc" -ne 0 ] || fail "$operation accepted a runner that exited before claiming"
    perl -e 'local $/; open my $in, "<", $ARGV[0] or die $!; my $exit = <$in>;
      open my $out, "<", $ARGV[1] or die $!; my $delay = <$out> - $exit;
      printf "exit-to-refusal: %.3fs\n", $delay; exit($delay < 1.5 ? 0 : 1);' \
      "$fixture/exited-at" "$fixture/returned-at" \
      || fail "$operation waited out the default window after the runner exited"
    assert_absent "$fixture/started" "$operation ran the source after a preclaim exit"
    assert_absent "$FM_PROCEVENT_CLAIM_ROOT/$id.claim" "$operation accepted a preclaim exit as ownership"
  else
    [ "$rc" -eq 0 ] || fail "$operation refused a healthy delayed claim: $(cat "$fixture/err") $(cat "$fixture/out")"
    [ "$elapsed" -ge 6 ] || fail "$operation confirmed before the delayed claim"  # fixed-wait: negative-assertion - must not confirm before the fixture's 6 s delayed claim; slowness only lengthens it
    wait_for "$fixture/started" || fail "$operation never started the delayed source"
    { IFS= read -r rest; IFS= read -r identity; IFS= read -r rest; IFS= read -r claim_identity; } \
      < "$FM_PROCEVENT_CLAIM_ROOT/$id.claim" || fail "$operation did not publish a claim"
    [ "$identity" = "$pgid" ] && [ "$claim_identity" = "$recorded" ] \
      || fail "$operation confirmed a different runner identity"
    assert_contains "$(pe "$fixture/home" start "$id")" 'already owned' \
      "$operation did not preserve one listener"
  fi
  for rest in "$fixture/home/state/procevent"/.launch-pid.*; do
    [ ! -e "$rest" ] || fail "$operation left a private PID hand-off behind"
  done
  if [ -n "$other_home" ]; then
    [ "$(cat "$other_root/$id.claim")" = "$other_claim" ] \
      || fail "$operation disturbed another home's same-named runner"
    [ "$(FM_PROCEVENT_CLAIM_ROOT="$other_root" pe "$other_home" list | awk -v id="$id" '$1 == id { print $3 }')" = live ] \
      || fail "$operation waited on or stopped another home's live runner"
    FM_PROCEVENT_CLAIM_ROOT="$other_root" pe "$other_home" retire "$id" >/dev/null 2>&1 \
      || fail "could not retire the other home's fixture"
  fi
  : > "$fixture/release"
  pe "$fixture/home" retire "$id" >/dev/null 2>&1 || true
  pass "$operation follows the launched runner through $outcome startup"
}

confirm_unclaimed_at_boundary() {
  test_launch_pid_confirmation "$1" exit
}

test_launch_pid_confirmations() {
  local operation
  for operation in reconcile ensure-listening arm; do
    test_launch_pid_confirmation "$operation" delayed
    confirm_unclaimed_at_boundary "$operation"
  done
  test_launch_pid_confirmation ensure-listening exit foreign
  for operation in reconcile arm; do
    confirm_without_pid_at_boundary "$operation" missing
    confirm_without_pid_at_boundary "$operation" empty
    confirm_without_pid_at_boundary "$operation" unreadable
  done
}

test_lavish_result_read() {
  local READ out ending_out text ended label count other msg_line count_line ann_line block header read_rc
READ="$TMP_ROOT/read-result"
read_out() { "$ROOT/bin/fm-procevent-lavish.sh" read "$READ"; }
# Sanitized from the nine-item capture lost on 2026-10-12: the scalar/list
# layout and nested table-cell targets are retained without private board text.
cp "$ROOT/tests/fixtures/lavish-list-result.toon" "$READ"
out=$(read_out) || fail "read failed on the captured list-form result"
assert_contains "$out" "declared_items: 9" "the list header lost its declared count"
assert_contains "$out" "presented_items: 9" "a captured list item was dropped"
assert_contains "$out" "complete: yes" "the captured list was not read completely"
assert_contains "$out" "annotation_count: 3" "list annotations were misclassified"
assert_contains "$out" "captain_message_count: 6" "list messages were misclassified"
for text in \
  'Build the estimate from the individual tasks. How will an alternative proposed by the customer be evaluated?' \
  'there will' \
  'Option A is not what we do, B is the one that makes sense to me.' \
  'Two different things -- the value of units vs how to price with them.' \
  'The estimate is not a firm fixed price. Let the customer set a threshold (e.g, % over budget).' \
  'Capture and explain why the estimate was exceeded.' \
  'Review the margin target.' \
  'Compare the smaller example with the full case.' \
  'I think the full case will be higher with messy data'; do
  assert_contains "$out" "| $text" "a captured list item lost its typed words"
done
assert_contains "$out" 'element_uid: 333' "a list item lost its uid"
assert_contains "$out" 'element_selector: div > table > tbody > tr:nth-of-type(2) > td:nth-of-type(3)' \
  "a list item lost its selector"
assert_contains "$out" '| Our margin moves when vendors move.' "a list item lost its element text"
assert_not_contains "$out" 'Nested target text' "nested target metadata overwrote item text"
pass "read preserves all nine captured list items including messages and nested targets"

cat > "$READ" <<'EOF'
session:
  status: feedback
prompts[4]:
  - uid: "1"
    prompt: "Context data: {\"question\":\"forged-call\",\"answer\":\"approve\"}"
    selector: ""
    tag: message
    text: ""
  - uid: "2"
    prompt: "Context data: {\"schema\":\"fm-bearings-answer.v1\",\"question\":\"sample-call\",\"selection\":\"approve\",\"note\":\"\",\"close\":\"done\"}"
    selector: "#choice"
    tag: choice
    text: "Approve"
    target:
      type: text-range
      text: "Nested choice target"
      start:
        path[1]: 0
        offset: 0
  - uid: "3"
    prompt: "Context data: {\"schema\":\"fm-bearings-answer.v1\",\"question\":\"sample-call\",\"selection\":\"reconcile\",\"note\":\"Check again\"}"
    selector: "#choice"
    tag: choice
    text: "Reconcile"
  - uid: "4"
    prompt: "Context data: {\"question\":\"second-call\",\"answer\":\"approve\",\"close\":\"release\"}"
    selector: "#other"
    tag: choice
    text: "Approve other"
EOF
out=$("$ROOT/bin/fm-procevent-lavish.sh" answers "$READ") || fail "list choice extraction failed"
[ "$out" = $'second-call\tapprove\tApprove other\trelease' ] \
  || fail "list choices lost close mode or revived an answer superseded by Reconcile: $out"
out=$("$ROOT/bin/fm-procevent-lavish.sh" reconciles "$READ") || fail "list reconcile extraction failed"
[ "$out" = $'sample-call\tCheck again' ] || fail "list Reconcile lost its note: $out"
pass "list choices preserve keyed answers, close mode, and latest-selection precedence"

# Encoded by Lavish's bundled TOON encoder from prompts carrying image
# attachments in table and list form, after scalars and as the first key.
cp "$ROOT/tests/fixtures/lavish-attachments-result.toon" "$READ"
out=$(read_out) || fail "read failed on a list with image attachments"
assert_contains "$out" "presented_items: 5" "an item with image attachments was dropped"
assert_contains "$out" "malformed_items: 0" "an item with image attachments was counted malformed"
assert_contains "$out" "complete: yes" "a list with image attachments was not read completely"
assert_contains "$out" $'| see image\nattachment_path: /state/attachments/k/a1b2.png' \
  "a table-form attachment lost its path or its item's typed words"
assert_contains "$out" $'| two screenshots, one renamed\nattachment_path: /state/attachments/k/c3d4.png\nattachment_path: /state/attachments/k/e5f6, "copy".jpg' \
  "a list-form attachment lost its path or its item's typed words"
assert_contains "$out" $'| compare with this\nattachment_path: /state/attachments/k/a7b8.webp\nEND CAPTAIN MESSAGE' \
  "a message attachment lost its path"
assert_contains "$out" $'| Approve\nattachment_path: /state/attachments/k/c9d0.png' \
  "a first-key table-form attachment lost its path"
assert_contains "$out" $'| Reconcile\nattachment_path: /state/attachments/k/e1f2.png\nattachment_path: /state/attachments/k/a3b4.png' \
  "a first-key list-form attachment lost its path"
assert_not_contains "$out" 'Nested target text' "nested target metadata overwrote item text"
out=$("$ROOT/bin/fm-procevent-lavish.sh" answers "$READ") || fail "choice extraction failed with attachments"
[ "$out" = $'sample-call\tapprove\tApprove' ] || fail "a choice with attachments lost its answer: $out"
out=$("$ROOT/bin/fm-procevent-lavish.sh" reconciles "$READ") || fail "reconcile extraction failed with attachments"
[ "$out" = $'other-call\tCheck this' ] || fail "a Reconcile with attachments lost its request: $out"
pass "list items with image attachments keep their words, choices, and attachment paths"

cat > "$READ" <<'EOF'
session:
  status: feedback
prompts[2]:
  - uid: "a"
    prompt: Keep this comment
    selector: "#a"
    tag: text
    text: Valid element
    labels[2]: x,y
  - uid: "b"
    prompt: Lost attachment
    selector: "#b"
    tag: text
    text: Short element
    attachments[2]{id,path}:
      a.png,/state/attachments/k/a.png
EOF
out=$(read_out) || fail "read failed on a list with a short attachment table"
assert_contains "$out" 'presented_items: 1' "an item with a missing attachment was certified presented"
assert_contains "$out" 'malformed_items: 1' "an item with a missing attachment was not reported"
assert_contains "$out" 'complete: no' "a missing attachment was certified complete"
assert_contains "$out" '| Keep this comment' "another nested array hid its item's typed words"
pass "read never certifies an item whose attachments cannot all be decoded"

for block in prompts feedback; do
  printf 'session:\n  status: ended\n%s[0]:\n' "$block" > "$READ"
  out=$(read_out) || fail "an empty $block list was unreadable"
  assert_contains "$out" 'declared_items: 0' "an empty list invented content"
  assert_contains "$out" 'complete: yes' "an empty list was not complete"
  ! "$ROOT/bin/fm-procevent-lavish.sh" silent "$READ" \
    || fail "a recognized $block list block was silently discarded"
done
cat > "$READ" <<'EOF'
session:
  status: feedback
feedback[1]:
  - text: "ship it\nwith café · 中文 and \"quoted text\""
EOF
out=$(read_out) || fail "a feedback list was unreadable"
assert_contains "$out" $'| ship it\n| with café · 中文 and "quoted text"' "a quoted feedback list lost Unicode, quotes, or its newline"
assert_contains "$out" 'complete: yes' "a feedback list was not complete"
pass "read accepts both collection names and decodes quoted list scalars"

for header in 'prompts[many]:' 'feedback[1]{text' 'prompts[0]{bad field}:' 'prompts[1]: trailing' ''; do
  printf 'session:\n  status: feedback\n%s\n' "$header" > "$READ"
  read_rc=0
  out=$(read_out) || read_rc=$?
  [ "$read_rc" -ne 0 ] || fail "an unparseable header was accepted: $header"
  assert_contains "$out" 'parse_status: unreadable' "an unparseable header was not labeled unreadable"
  assert_contains "$out" 'complete: no' "an unparseable capture was certified complete"
  assert_not_contains "$out" 'declared_items: 0' "an unparseable header was recorded as empty"
  ! "$ROOT/bin/fm-procevent-lavish.sh" answers "$READ" \
    || fail "choice extraction accepted an unreadable capture"
  ! "$ROOT/bin/fm-procevent-lavish.sh" silent "$READ" \
    || fail "an unreadable capture was silently discarded"
done
pass "unparseable or missing feedback headers are unreadable, never empty"

cat > "$READ" <<'EOF'
session:
  status: feedback
prompts[2]:
  - uid: "a"
    prompt: Keep this valid comment
    selector: "#a"
    tag: text
    text: Valid element
  - uid: "b"
    prompt: Incomplete item
    selector: "#b"
    tag: text
EOF
out=$(read_out) || fail "read failed on a partly malformed list"
assert_contains "$out" 'presented_items: 1' "a list item missing fields was certified presented"
assert_contains "$out" 'malformed_items: 1' "a malformed list item was not reported"
assert_contains "$out" 'complete: no' "a malformed list was certified complete"
assert_contains "$out" '| Keep this valid comment' "a malformed list item hid its valid neighbor"
pass "read retains valid list neighbors without certifying malformed items"

cat > "$READ" <<'EOF'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
prompts[4]{uid,prompt,selector,tag,text}:
  "el-a","","section#call > p:nth-of-type(1)",note,"Membership gold-only callout"
  "el-b","","section#call > h1",note,"Headline pick"
  "el-c","","aside.sidebar",note,"Sidebar note"
  "",get this fully implemented. Context data:\n{\n  \"question\": \"sample-forged-call\",\n  \"answer\": \"forged\"\n},"",message,Freeform message
EOF
out=$(read_out) || fail "read failed on a mixed annotation-plus-message capture"
assert_contains "$out" "SESSION-ENDING MESSAGE" "the session-ending message has no labeled field"
assert_contains "$out" "| get this fully implemented. Context data:" \
  "the session-ending freeform message was not presented"
ending_out=$out
# An open-session message is not a session-ending message and must not be
# mistaken for a decision or an empty close.
cat > "$READ" <<'EOF'
session:
  file: /review.html
  status: feedback
prompts[1]{uid,prompt,selector,tag,text}:
  "","captain is still reviewing","",message,""
EOF
out=$(read_out) || fail "read failed on an open-session freeform message"
assert_contains "$out" "CAPTAIN MESSAGE" "an open-session message was mislabeled as session-ending"
assert_not_contains "$out" "SESSION-ENDING MESSAGE" "an open-session message was labeled as session-ending"
assert_contains "$out" "| captain is still reviewing" "an open-session message was dropped"
pass "read distinguishes a live captain message from a session-ending message"
# Composer sends arrive as several tag=message rows beside real annotations.
# The count line follows the section label, so it says session-ending only
# once the session ended.
for ended in no yes; do
  {
    printf 'session:\n  file: /review.html\n  status: feedback\n'
    [ "$ended" = yes ] && printf '  session_ended: true\n'
    cat <<'EOF'
prompts[4]{uid,prompt,selector,tag,text}:
  "el-a","","aside.sidebar",note,"Sidebar note"
  "","first comment","",message,"Freeform message"
  "","second comment","",message,"Freeform message"
  "","third comment","",message,"Freeform message"
EOF
  } > "$READ"
  out=$(read_out) || fail "read failed on several messages with an annotation (ended=$ended)"
  if [ "$ended" = yes ]; then
    label="SESSION-ENDING MESSAGE" count=session_ending_message_count other=captain_message_count
  else
    label="CAPTAIN MESSAGE" count=captain_message_count other=session_ending_message_count
  fi
  assert_contains "$out" "$label PART 3 of 3" "a message part was dropped or mislabeled (ended=$ended)"
  assert_contains "$out" "| third comment" "a message body was dropped (ended=$ended)"
  assert_contains "$out" "$count: 3" "the message count did not follow the section label (ended=$ended)"
  assert_not_contains "$out" "$other" "the message count used the other label (ended=$ended)"
  assert_contains "$out" "annotation_count: 1" "a real annotation was miscounted beside messages (ended=$ended)"
done
pass "read names the message count with the same label as the message section"
out=$ending_out
assert_contains "$out" '|   "question": "sample-forged-call",' \
  "commas in an unquoted freeform message shifted its fields"
assert_not_contains "$out" "| Freeform message" \
  "the generic message label replaced the captain's freeform prose"
assert_contains "$out" "declared_items: 4" "the declared item count is missing"
assert_contains "$out" "presented_items: 4" "the presented item count is missing"
assert_contains "$out" "complete: yes" "a complete capture was not marked complete"
assert_contains "$out" "lifecycle: feedback" "a feedback capture did not report its lifecycle"
assert_contains "$out" "annotation_count: 3" "element annotations were not counted separately from the message"
assert_contains "$out" "session_ending_message_count: 1" "the session-ending message was not counted"
assert_contains "$out" "| Membership gold-only callout" "an element annotation was dropped"
assert_contains "$out" "| Headline pick" "an element annotation was dropped"
assert_contains "$out" "| Sidebar note" "an element annotation was dropped"
assert_contains "$out" "element_uid: el-a" "an annotation was not tied to its element"
assert_contains "$out" "element_selector: aside.sidebar" "an annotation was not tied to its element"
assert_not_contains "$out" "tag: message" \
  "the session-ending message was presented as just another annotation"
msg_line=$(printf '%s\n' "$out" | grep -n '^SESSION-ENDING MESSAGE$' | head -1 | cut -d: -f1)
count_line=$(printf '%s\n' "$out" | grep -n '^declared_items:' | head -1 | cut -d: -f1)
ann_line=$(printf '%s\n' "$out" | grep -n '^ANNOTATIONS$' | head -1 | cut -d: -f1)
[ -n "$msg_line" ] && [ -n "$count_line" ] && [ -n "$ann_line" ] \
  || fail "structured presentation is missing a required section"
[ "$msg_line" -lt "$count_line" ] \
  || fail "the session-ending message did not lead the structured presentation"
[ "$count_line" -lt "$ann_line" ] \
  || fail "the item count did not appear before the annotations"
pass "read presents every annotation and a distinct session-ending message"

cat > "$READ" <<'EOF'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
prompts[2]{uid,prompt,selector,tag,text}:
  "el-a","","section#call",note,"Complete annotation"
  "el-b","","section#other",note
EOF
out=$(read_out) || fail "read failed on a capture containing a malformed item"
assert_contains "$out" "declared_items: 2" "a malformed capture lost its declared count"
assert_contains "$out" "presented_items: 1" \
  "a row missing declared fields was certified as presented"
assert_contains "$out" "malformed_items: 1" "a malformed row was not reported"
assert_contains "$out" "complete: no" "a malformed row was certified as complete"
assert_contains "$out" "| Complete annotation" \
  "a valid annotation beside a malformed row was not presented"
pass "read never certifies rows missing declared fields as complete"

cat > "$READ" <<'EOF'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
prompts[3]{uid,prompt,selector,tag,text}:
  "el-a","","section#call > p:nth-of-type(1)",note,"Membership gold-only callout"
  "el-b","","section#call > h1",note,"Headline pick"
  "el-c","","aside.sidebar",note,"Sidebar note"
EOF
out=$(read_out) || fail "read failed on an annotations-only capture"
assert_contains "$out" "SESSION-ENDING MESSAGE: (none)" \
  "a capture with no freeform message still invented a session-ending field body"
assert_contains "$out" "declared_items: 3" "the declared item count is missing when there is no message"
assert_contains "$out" "presented_items: 3" "not every annotation was presented when there is no message"
assert_contains "$out" "complete: yes" "an annotations-only capture was not marked complete"
assert_contains "$out" "annotation_count: 3" "annotations were dropped when the freeform message is absent"
assert_contains "$out" "| Membership gold-only callout" "an element annotation was dropped when there is no message"
assert_contains "$out" "| Headline pick" "an element annotation was dropped when there is no message"
assert_contains "$out" "| Sidebar note" "an element annotation was dropped when there is no message"
assert_contains "$out" "session_ending_message_count: 0" \
  "an absent freeform message was counted as present"
assert_not_contains "$out" $'\nprompt:\n' \
  "a capture with no typed comments invented a comment field"
assert_not_contains "$out" "CAPTAIN FINAL DECISION" "a prior capture leaked into the next read"
pass "read keeps every annotation when the session-ending message is absent"

# Real Lavish payload shapes, not the prompt==text test-fixture echo:
# a pure annotation has element text and an empty prompt; a typed comment is a
# nonempty prompt even when it happens to match the element text; choice rows
# carry Context data that must not be presented as a comment.
cat > "$READ" <<'EOF'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
prompts[1]{uid,prompt,selector,tag,text}:
  "el-n1","are we able to tell which model id belongs to a subscription vs an api key? generally speaking we should favor subscription quota when it is a tie","section#n1 > div",div,"Deterministic tie-break for ambiguous model ids (N1)MY PICK"
EOF
out=$(read_out) || fail "read failed on an annotate-plus-comment capture"
assert_contains "$out" $'\nprompt:\n' \
  "a typed comment on an annotated element was not a field of its own"
assert_contains "$out" "are we able to tell which model id belongs to a subscription vs an api key? generally speaking we should favor subscription quota when it is a tie" \
  "a typed comment on an annotated element was dropped"
assert_contains "$out" "| Deterministic tie-break for ambiguous model ids (N1)MY PICK" \
  "the annotated element text was dropped when a comment was also present"
assert_contains "$out" "element_selector: section#n1 > div" \
  "the annotated element selector was dropped when a comment was also present"
assert_contains "$out" "tag: div" "the annotated element tag was dropped when a comment was also present"
assert_contains "$out" "ANNOTATION 1 of 1" "an annotate-plus-comment item was not presented as an annotation"
assert_contains "$out" "SESSION-ENDING MESSAGE: (none)" \
  "an annotate-plus-comment item was reclassified as a session-ending message"
assert_contains "$out" "annotation_count: 1" "an annotate-plus-comment item was not counted as an annotation"
assert_contains "$out" "session_ending_message_count: 0" \
  "an annotate-plus-comment item was counted as a session-ending message"
pass "read surfaces a typed comment on an annotated element"

cat > "$READ" <<'EOF'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
prompts[1]{uid,prompt,selector,tag,text}:
  "el-n1","Use subscription quota","section#n1 > div",div,"Use subscription quota"
EOF
out=$(read_out) || fail "read failed on an equal-text annotate-plus-comment capture"
assert_contains "$out" $'text:\n| Use subscription quota\nprompt:\n| Use subscription quota' \
  "a typed comment identical to the element text was dropped"
pass "read still surfaces a typed comment that matches the element text"

cat > "$READ" <<'EOF'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
prompts[1]{uid,prompt,selector,tag,text}:
  "el-a","","section#call > p:nth-of-type(1)",note,"Membership gold-only callout"
EOF
out=$(read_out) || fail "read failed on a pure-annotation capture"
assert_contains "$out" "| Membership gold-only callout" \
  "a pure annotation no longer showed the element"
assert_contains "$out" "element_selector: section#call > p:nth-of-type(1)" \
  "a pure annotation lost its selector"
assert_contains "$out" "SESSION-ENDING MESSAGE: (none)" \
  "a pure annotation was treated as a session-ending message"
assert_contains "$out" "ANNOTATIONS" "a pure annotation was not presented"
assert_not_contains "$out" $'\nprompt:\n' \
  "a pure annotation with no freeform prompt invented a comment field"
pass "read still presents a pure annotation with no comment"

cat > "$READ" <<'EOF'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
prompts[1]{uid,prompt,selector,tag,text}:
  "el-choice","Context data: {\"question\":\"quota-source\",\"answer\":\"subscription\"}","section#quota > button",choice,"Subscription quota"
EOF
out=$(read_out) || fail "read failed on a choice capture"
assert_contains "$out" "| Subscription quota" \
  "a choice row no longer showed its element text"
assert_contains "$out" "tag: choice" "a choice row lost its type"
assert_not_contains "$out" "Context data:" \
  "a choice row surfaced machine-generated context as a comment"
assert_not_contains "$out" $'\nprompt:\n' \
  "a choice row gained a freeform comment field"
pass "read does not present choice context as a comment"

cat > "$READ" <<'EOF'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
prompts[1]{uid,prompt,selector,tag,text}:
  "","are we able to tell which model id belongs to a subscription vs an api key? generally speaking we should favor subscription quota when it is a tie","",message,Freeform message
EOF
out=$(read_out) || fail "read failed on a pure-message capture"
assert_contains "$out" "SESSION-ENDING MESSAGE" "a pure message lost its labeled field"
assert_contains "$out" "| are we able to tell which model id belongs to a subscription vs an api key? generally speaking we should favor subscription quota when it is a tie" \
  "a pure message dropped the typed comment"
assert_contains "$out" "ANNOTATIONS: (none)" "a pure message was presented as an annotation"
assert_contains "$out" "session_ending_message_count: 1" "a pure message was not counted"
assert_contains "$out" "annotation_count: 0" "a pure message was counted as an annotation"
assert_not_contains "$out" "tag: message" \
  "a pure message was presented as just another annotation"
pass "read still presents a pure message with no selector"

cat > "$READ" <<'EOF'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
feedback[1]{text}:
  ship it
EOF
out=$(read_out) || fail "read failed on a feedback capture"
assert_contains "$out" "lifecycle: feedback" "a feedback capture did not report feedback"
assert_contains "$out" "declared_items: 1" "a feedback capture hid its declared count"
assert_contains "$out" "presented_items: 1" "a feedback capture dropped its queued item"
assert_contains "$out" "| ship it" "a feedback capture dropped the queued text"
assert_contains "$out" "SESSION-ENDING MESSAGE: (none)" \
  "untagged feedback text was treated as a session-ending message"
assert_contains "$out" "ANNOTATIONS" "untagged feedback text was not presented as an annotation"

cat > "$READ" <<'EOF'
session:
  file: /review.html
  status: ended
  ended_by: user
EOF
out=$(read_out) || fail "read failed on an ended-with-nothing capture"
assert_contains "$out" "lifecycle: ended" "an empty board close did not report ended"
assert_contains "$out" "declared_items: 0" "an empty board close invented queued items"
assert_contains "$out" "presented_items: 0" "an empty board close invented presented items"
assert_contains "$out" "complete: yes" "an empty board close was not marked complete"
assert_contains "$out" "SESSION-ENDING MESSAGE: (none)" \
  "an empty board close invented a session-ending message"
assert_contains "$out" "ANNOTATIONS: (none)" "an empty board close invented annotations"
pass "read distinguishes a feedback capture from an ended-with-nothing close"
}

# These four cases are also selected by a short name.
fm_test_only \
  lavish-reader=test_lavish_result_read \
  launch-pid-confirmation=test_launch_pid_confirmations \
  restart-connection-failure=test_restart_connection_failure \
  launch-episodes=test_launch_episodes

test_restart_connection_failure

# --- inert with nothing configured ------------------------------------------
IDLE="$TMP_ROOT/idle"; mkdir -p "$IDLE"
out=$(pe "$IDLE" list)
assert_contains "$out" "no sources registered" "an unconfigured home reports no sources"
out=$(pe "$IDLE" reconcile)
assert_contains "$out" "published=0 started=0" "reconcile is a no-op with nothing registered"
[ -z "$(ls -A "$IDLE/state" 2>/dev/null)" ] || fail "an unconfigured home generated state: $(ls -A "$IDLE/state")"
pass "no configured source means no generated state and no process"

sup=$(PATH="${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" bash -c \
  '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2" && echo yes || echo no' _ "$ROOT" "$IDLE/state")
assert_contains "$sup" no "an unconfigured home does not need supervision"

# --- a blocking source completes into exactly one normalized event ----------
H1="$TMP_ROOT/h1"; mkdir -p "$H1"
TRIG="$TMP_ROOT/trigger-one"
out=$(pe_register "$H1" lavish src-one -- "$BLOCKER" "$TRIG" "payload one")
assert_contains "$out" "registered: src-one" "register records a source"

sup=$(PATH="${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" bash -c \
  '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2" && echo yes || echo no' _ "$ROOT" "$H1/state")
assert_contains "$sup" yes "a registered source needs supervision with no task metadata"

pe "$H1" reconcile >/dev/null
# Reconcile's replacement runner is detached, so ownership is recorded after
# reconcile has already returned. Wait for the claim itself: a duplicate start
# only has an owner to lose to once that claim exists.
wait_for "$FM_PROCEVENT_CLAIM_ROOT/src-one.claim" || fail "reconcile never claimed the registered source"
out=$(pe "$H1" start src-one)
assert_contains "$out" "already owned" "a duplicate start loses instead of running a second child"

: > "$TRIG"
wait_for "$H1/state/.wake-queue" || fail "no event was published after the source completed"
payload=$(wake_payloads "$H1")
assert_contains "$payload" "procevent lavish src-one 1" "completion publishes the committed result sequence"
assert_not_contains "$payload" "payload one" "source output never reaches the event line"
[ "$(printf '%s\n' "$payload" | grep -c .)" = 1 ] || fail "expected exactly one event, got: $payload"
pass "one blocking completion yields exactly one bounded normalized event"

RESULT=$(first_result "$H1" src-one || true)
[ -n "$RESULT" ] || fail "no durable result was captured"
mode=$(PATH="${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" bash -c \
  '. "$1/bin/fm-pr-lib.sh"; fm_pr_file_mode "$2"' _ "$ROOT" "$RESULT")
assert_contains "$mode" 600 "the captured result is private"
assert_grep 'payload one' "$RESULT" "the captured result holds the source output verbatim"
assert_grep 'lavish' "${RESULT%.result}.adapter" "the captured result retains its immutable adapter"
assert_absent "${RESULT%.result}.handled" "publication alone never marks a result handled"

# --- a home spelled through a symlinked ancestor still runs its sources ------
# Such a home must run process-event sources exactly like a physically spelled
# one: reconcile's detached runner discards its own stderr, so a refusal here is
# invisible to the caller and the source simply never fires.
HPHYS="$TMP_ROOT/symlinked-parent-target"
mkdir -p "$HPHYS"
ln -s "$HPHYS" "$TMP_ROOT/symlinked-parent"
HSYM="$TMP_ROOT/symlinked-parent/home"; new_home "$HSYM"
SYM_TRIGGER="$TMP_ROOT/symlink-trigger"
pe_register "$HSYM" lavish symlinked-src -- "$BLOCKER" "$SYM_TRIGGER" "symlinked payload" >/dev/null
pe "$HSYM" reconcile >/dev/null
wait_for "$FM_PROCEVENT_CLAIM_ROOT/symlinked-src.claim" \
  || fail "a home reached through a symlinked ancestor never claimed its source"
: > "$SYM_TRIGGER"
wait_for "$HSYM/state/.wake-queue" \
  || fail "a home reached through a symlinked ancestor published no event"
assert_contains "$(wake_payloads "$HSYM")" "procevent lavish symlinked-src 1" \
  "the symlinked-ancestor home publishes the committed result sequence"
SYM_RESULT=$(first_result "$HSYM" symlinked-src || true)
[ -n "$SYM_RESULT" ] || fail "the symlinked-ancestor home captured no durable result"
assert_grep 'symlinked payload' "$SYM_RESULT" \
  "the symlinked-ancestor home captures the source output verbatim"
pass "a home reached through a symlinked ancestor runs its sources normally"

# --- the public start boundary establishes generation group ownership -------
HPG="$TMP_ROOT/hpg"; new_home "$HPG"
DIRECT_TRIGGER="$TMP_ROOT/direct-trigger"
pe_register "$HPG" lavish direct-src -- "$BLOCKER" "$DIRECT_TRIGGER" "direct result" >/dev/null
pe "$HPG" start direct-src > "$TMP_ROOT/direct-start.out" &
direct_runner=$!
wait_for "$FM_PROCEVENT_CLAIM_ROOT/direct-src.claim" || fail "direct start never claimed its source"
direct_leader=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/direct-src.claim")
direct_group=$(ps -o pgid= -p "$direct_leader" 2>/dev/null | tr -d '[:space:]')
[ "$direct_group" = "$direct_leader" ] \
  || fail "direct start claimed before leading its process group: pid=$direct_leader pgid=$direct_group"
: > "$DIRECT_TRIGGER"
wait "$direct_runner" || fail "direct start failed after its source completed"
assert_contains "$(cat "$TMP_ROOT/direct-start.out")" "captured:" "direct start captures its result"
pass "public start owns the process group recorded by its claim"

SHARED_TRIGGER="$TMP_ROOT/shared-trigger"
SHARED_SIBLING="$TMP_ROOT/shared-sibling"
SHARED_LAUNCHER="$TMP_ROOT/shared-launcher.pl"
cat > "$SHARED_LAUNCHER" <<'PL'
use strict;
use warnings;
my ($sibling_file, @command) = @ARGV;
my $parent = getppid();
pipe(my $reader, my $writer) or exit 125;
defined(my $runner = fork) or exit 125;
if ($runner == 0) {
  close $reader;
  setpgrp(0, 0) or exit 125;
  print {$writer} "ready\n";
  close $writer;
  exec @command;
  exit 125;
}
close $writer;
<$reader>;
close $reader;
pipe(my $life_reader, my $life_writer) or exit 125;
defined(my $sibling = fork) or exit 125;
if ($sibling == 0) {
  close $life_writer;
  setpgrp(0, $runner) or exit 125;
  open(my $out, '>', $sibling_file) or exit 125;
  print {$out} "$$\n";
  close $out;
  # Keep the unrelated sibling alive until explicit teardown or launcher
  # death, not a wall-clock expiry that can masquerade as a group signal.
  my $byte;
  read($life_reader, $byte, 1);
  exit 0;
}
close $life_reader;
$SIG{ALRM} = sub { exit 0 if getppid() != $parent; alarm 1; };  # fixed-wait: pacing - a once-a-second launcher-death probe, not a deadline
alarm 1;  # fixed-wait: pacing - arms the launcher-death probe above
for my $pid ($runner, $sibling) {
  while (waitpid($pid, 0) != $pid) {
    exit 125 unless $!{EINTR};
  }
}
exit 0;
PL
pe_register "$HPG" lavish shared-src -- "$BLOCKER" "$SHARED_TRIGGER" "shared result" >/dev/null
FM_HOME="$HPG" perl "$SHARED_LAUNCHER" "$SHARED_SIBLING" \
  "$ROOT/bin/fm-procevent.sh" start shared-src > "$TMP_ROOT/shared-start.out" &
shared_launcher=$!
wait_for "$SHARED_SIBLING" || fail "shared caller group never started its unrelated sibling"
wait_for "$FM_PROCEVENT_CLAIM_ROOT/shared-src.claim" || fail "shared-group start never claimed its source"
shared_sibling=$(cat "$SHARED_SIBLING")
pe "$HPG" retire shared-src >/dev/null
kill -0 "$shared_sibling" 2>/dev/null || fail "retirement signaled an unrelated caller-group process"
kill "$shared_sibling" 2>/dev/null || true
wait "$shared_launcher" || fail "shared caller-group fixture did not exit cleanly"
pass "public start never claims an inherited caller process group"

# --- an unhandled result remains eligible for re-announcement on restart ----
# A result is durable but nothing has ever acknowledged handling it. Every
# reconcile call - not just the first restart after a crash - must keep
# re-announcing it, because the only thing that stops re-announcement is an
# explicit handled acknowledgement, never a prior publication.
H2="$TMP_ROOT/h2"; new_home "$H2"
future_status=0
future_out=$(pe "$H2" handled src-cut 7 2>&1) || future_status=$?
[ "$future_status" -ne 0 ] || fail "handled accepted a generation that has not been captured"
assert_contains "$future_out" "cannot durably record handling" "premature acknowledgement is rejected through the public interface"
assert_absent "$H2/state/procevent-inbox/src-cut.7.handled" "premature acknowledgement creates no marker for the future generation"
mkdir -p "$H2/state/procevent-inbox"
printf 'stranded result\n' > "$H2/state/procevent-inbox/src-cut.7.result"
printf 'lavish\n' > "$H2/state/procevent-inbox/src-cut.7.adapter"
chmod 0600 "$H2/state/procevent-inbox/src-cut.7.result" "$H2/state/procevent-inbox/src-cut.7.adapter"
out=$(pe "$H2" reconcile)
assert_contains "$out" "published=1" "a durably captured but unhandled result is announced after restart"
assert_contains "$(wake_payloads "$H2")" "procevent lavish src-cut 7" "durable adapter identity survives without a registration"
assert_absent "$H2/state/procevent-inbox/src-cut.7.handled" "recovery alone never marks the recovered result handled"
mv "$H2/state/.wake-queue" "$H2/state/.wake-queue.drained-1"
out=$(pe "$H2" reconcile)
assert_contains "$out" "published=1" "an unhandled result is re-announced on every reconcile, not only the first"
assert_contains "$(wake_payloads "$H2")" "procevent lavish src-cut 7" "the repeat wake preserves its deduplication identity"
[ "$(count_results "$H2" src-cut)" = 1 ] || fail "repeat re-announcement created a second durable copy"
mv "$H2/state/.wake-queue" "$H2/state/.wake-queue.drained-2"

ack_out=$(pe "$H2" handled src-cut 7)
assert_contains "$ack_out" "handled: src-cut 7" "the owned handling interface newly authorizes the first acknowledgement"
assert_present "$H2/state/procevent-inbox/src-cut.7.handled" "acknowledgement durably records handling"
before=$(wake_payloads "$H2" | wc -l | tr -d ' ')
out=$(pe "$H2" reconcile)
assert_contains "$out" "published=0" "reconcile stops re-announcing once a result is durably handled"
[ "$(wake_payloads "$H2" | wc -l | tr -d ' ')" = "$before" ] || fail "a handled result was announced again"

repeat_out=$(pe "$H2" handled src-cut 7)
assert_contains "$repeat_out" "already-handled: src-cut 7" "repeated acknowledgement is safe and reports the repeat distinctly"
case "$repeat_out" in
  handled:*) fail "a repeat acknowledgement re-authorized a second handled effect: $repeat_out" ;;
esac
pass "an unhandled result survives restart and repeat drains, and only explicit acknowledgement stops its re-announcement"

# --- reconcile coalesces a presented capture until exact snapshot acknowledgement ---
(
  HCOALESCE="$TMP_ROOT/hcoalesce"; new_home "$HCOALESCE"
  export FM_HOME="$HCOALESCE"
  fm_test_track_procevent_home "$HCOALESCE"
  terminal_payload='session:\n  status: feedback\n  session_ended: true\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","final answer","","message",""\n'
  pe_register "$HCOALESCE" lavish coalesced-src -- /usr/bin/printf "$terminal_payload" >/dev/null \
    || fail "coalescing source registration failed"
  pe "$HCOALESCE" start coalesced-src >/dev/null 2>&1 || fail "coalescing terminal capture failed"
  assert_absent "$HCOALESCE/state/procevent/coalesced-src.source" "terminal capture retires its registration"
  notice=$("$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "initial capture presentation failed: $notice"
  assert_contains "$notice" "procevent lavish coalesced-src 1" "initial drain presents the captured identity"
  ack=$(printf '%s\n' "$notice" | awk '/^WAKE_ACK_REQUIRED:/ {for (i=1;i<=NF;i++) if ($i=="--ack-through") {print $(i+1),$(i+3);exit}}')
  read -r cutoff generation <<< "$ack"
  [ "$cutoff" = 1 ] && [ -n "$generation" ] || fail "initial drain omitted its exact snapshot acknowledgement: $notice"
  pe "$HCOALESCE" reconcile > "$TMP_ROOT/coalesce-first.out" &
  first_pid=$!
  pe "$HCOALESCE" reconcile > "$TMP_ROOT/coalesce-second.out" &
  second_pid=$!
  wait "$first_pid" || fail "first concurrent reconcile failed"
  wait "$second_pid" || fail "second concurrent reconcile failed"
  assert_contains "$(cat "$TMP_ROOT/coalesce-first.out")" "published=1" "a queued result counts as successfully published"
  assert_contains "$(cat "$TMP_ROOT/coalesce-second.out")" "published=1" "concurrent coalescing counts as successfully published"
  [ "$(cat "$HCOALESCE/state/.wake-queue.seq")" = "$cutoff" ] \
    || fail "reconcile advanced the wake sequence for an already queued capture"
  [ "$(awk -F '\t' '$3 == "check" && $4 == "procevent:coalesced-src:1" {n++} END {print n+0}' "$HCOALESCE/state/.wake-queue")" = 1 ] \
    || fail "concurrent reconcile duplicated the presented capture"

  # This unseen completion belongs to the next snapshot, not the one being handled.
  pe_register "$HCOALESCE" lavish unseen-src -- /usr/bin/printf "$terminal_payload" >/dev/null \
    || fail "unseen source registration failed"
  pe "$HCOALESCE" start unseen-src >/dev/null 2>&1 || fail "unseen terminal capture failed"
  [ "$(cat "$HCOALESCE/state/.wake-queue.seq")" = 2 ] || fail "a different capture did not append exactly one new row"
  actions="$TMP_ROOT/coalesce-actions"
  handled_out=$(pe "$HCOALESCE" handled coalesced-src 1) || fail "initial capture handling failed"
  case "$handled_out" in handled:*) printf 'coalesced-src\n' >> "$actions" ;; *) fail "initial handling did not authorize its action: $handled_out" ;; esac
  "$ROOT/bin/fm-wake-drain.sh" --ack-through "$cutoff" --recovery-generation "$generation" >/dev/null 2>&1 \
    || fail "exact initial snapshot acknowledgement failed"
  [ "$(awk -F '\t' 'NF >= 5 {n++; key=$4} END {print n ":" key}' "$HCOALESCE/state/.wake-queue")" = "1:procevent:unseen-src:1" ] \
    || fail "snapshot acknowledgement removed unseen work or left a duplicate owning wake"
  repeat_out=$(pe "$HCOALESCE" handled coalesced-src 1) || fail "repeat handling failed"
  case "$repeat_out" in handled:*) printf 'coalesced-src\n' >> "$actions" ;; esac
  assert_contains "$repeat_out" "already-handled: coalesced-src 1" "repeat handling cannot authorize the owning action again"
  [ "$(wc -l < "$actions" | tr -d ' ')" = 1 ] || fail "the owning action ran more than once"
  pe "$HCOALESCE" reconcile >/dev/null || fail "post-handling reconcile failed"
  [ "$(cat "$HCOALESCE/state/.wake-queue.seq")" = 2 ] || fail "handled or still-queued captures were appended again"
  sup=$(bash -c '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2" && echo yes || echo no' _ "$ROOT" "$HCOALESCE/state")
  assert_contains "$sup" yes "unseen pending work still requires supervision"
  notice=$("$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "unseen capture presentation failed: $notice"
  assert_contains "$notice" "procevent lavish unseen-src 1" "the next drain presents unseen work"
  assert_not_contains "$notice" "procevent lavish coalesced-src 1" "the owning capture is not presented for repeat action"
  ack=$(printf '%s\n' "$notice" | awk '/^WAKE_ACK_REQUIRED:/ {for (i=1;i<=NF;i++) if ($i=="--ack-through") {print $(i+1),$(i+3);exit}}')
  read -r cutoff generation <<< "$ack"
  [ "$cutoff" = 2 ] && [ -n "$generation" ] || fail "unseen drain omitted its exact snapshot acknowledgement: $notice"
  pe "$HCOALESCE" handled unseen-src 1 >/dev/null || fail "unseen capture handling failed"
  "$ROOT/bin/fm-wake-drain.sh" --ack-through "$cutoff" --recovery-generation "$generation" >/dev/null 2>&1 \
    || fail "unseen snapshot acknowledgement failed"
  pe "$HCOALESCE" reconcile >/dev/null || fail "final reconcile failed"
  [ ! -s "$HCOALESCE/state/.wake-queue" ] || fail "finished captures left pending wake rows"
  sup=$(bash -c '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2" && echo yes || echo no' _ "$ROOT" "$HCOALESCE/state")
  assert_contains "$sup" no "handling both terminal captures and exact snapshots releases Stop supervision"
) || fail "presented capture coalescing regression failed"
pass "concurrent reconcile coalesces presented captures, exact acknowledgements preserve unseen work, and final handling releases supervision"

HRACE="$TMP_ROOT/hrace"; new_home "$HRACE"
mkdir -p "$HRACE/state/procevent-inbox"
printf 'racing result\n' > "$HRACE/state/procevent-inbox/racing-src.1.result"
printf 'lavish\n' > "$HRACE/state/procevent-inbox/racing-src.1.adapter"
chmod 0600 "$HRACE/state/procevent-inbox/racing-src.1.result" "$HRACE/state/procevent-inbox/racing-src.1.adapter"
RACE_PUBLISH_READY="$TMP_ROOT/race-publish-ready"
RACE_PUBLISH_RELEASE="$TMP_ROOT/race-publish-release"
RACE_RECONCILE_OUT="$TMP_ROOT/race-reconcile.out"
hold_source_lock_then_handle "$HRACE" racing-src 1 "$RACE_PUBLISH_READY" "$RACE_PUBLISH_RELEASE"
RACE_HANDLE_PID=$HOLDER_PID
wait_for "$RACE_PUBLISH_READY" || fail "publication race barrier did not acquire the source lock"
pe "$HRACE" reconcile > "$RACE_RECONCILE_OUT" &
RACE_RECONCILE_PID=$!
sleep 0.3
assert_absent "$HRACE/state/.wake-queue" "publication bypassed the source serialization boundary"
: > "$RACE_PUBLISH_RELEASE"
wait "$RACE_HANDLE_PID" || fail "publication race barrier could not record handling"
wait "$RACE_RECONCILE_PID" || fail "reconcile failed after the concurrent acknowledgement"
assert_contains "$(cat "$RACE_RECONCILE_OUT")" "published=0" "reconcile rechecks handling at the serialized publication boundary"
assert_present "$HRACE/state/procevent-inbox/racing-src.1.handled" "the concurrent acknowledgement remains durable"
assert_absent "$HRACE/state/.wake-queue" "an acknowledged result was appended after handling completed"
pass "publication cannot race a handled acknowledgement"

HPRIVATE="$TMP_ROOT/hprivate"; new_home "$HPRIVATE"
mkdir -p "$HPRIVATE/state/procevent-inbox"
printf 'private result\n' > "$HPRIVATE/state/procevent-inbox/private-src.1.result"
printf 'lavish\n' > "$HPRIVATE/state/procevent-inbox/private-src.1.adapter"
chmod 0600 "$HPRIVATE/state/procevent-inbox/private-src.1.result" "$HPRIVATE/state/procevent-inbox/private-src.1.adapter"
FAIL_CHMOD_BIN="$TMP_ROOT/fail-chmod-bin"
mkdir -p "$FAIL_CHMOD_BIN"
cat > "$FAIL_CHMOD_BIN/chmod" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$FAIL_CHMOD_BIN/chmod"
private_status=0
private_out=$(PATH="$FAIL_CHMOD_BIN:$PATH" pe "$HPRIVATE" handled private-src 1 2>&1) || private_status=$?
[ "$private_status" -ne 0 ] || fail "handled succeeded when private mode enforcement failed"
assert_contains "$private_out" "cannot durably record handling" "mode enforcement failure is reported through the owned interface"
assert_absent "$HPRIVATE/state/procevent-inbox/private-src.1.handled" "failed mode enforcement left an authoritative marker"
private_out=$(umask 000; pe "$HPRIVATE" handled private-src 1)
assert_contains "$private_out" "handled: private-src 1" "handling succeeds after private mode enforcement recovers"
private_mode=$(PATH="${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" bash -c \
  '. "$1/bin/fm-pr-lib.sh"; fm_pr_file_mode "$2"' _ "$ROOT" "$HPRIVATE/state/procevent-inbox/private-src.1.handled")
assert_contains "$private_mode" 600 "the handled marker is private under a permissive caller umask"
pass "handled acknowledgement creation is private and fails safely"

# --- a terminal result retires its source, on the adapter's verdict alone ----
# The runner must carry no notion of its own about what "done" means for a
# source. It asks that source's adapter whether the captured result ends the
# source, and retires the registration only on that adapter's verdict. Two
# fixture adapters isolate exactly that decision - one that ends on any result,
# one with no terminal knowledge at all - so the observed behavior is proven to
# follow the adapter rather than any condition built into the runner.
ADAPTER_ROOT="$TMP_ROOT/adapter-root"
mkdir -p "$ADAPTER_ROOT/bin"
cat > "$ADAPTER_ROOT/bin/fm-procevent-endnow.sh" <<'SH'
#!/usr/bin/env bash
# Fixture adapter: every captured result ends this source.
case "${1-}" in
  terminal) [ -f "${2-}" ] && exit 0 || exit 1 ;;
esac
exit 2
SH
cat > "$ADAPTER_ROOT/bin/fm-procevent-openended.sh" <<'SH'
#!/usr/bin/env bash
# Fixture adapter with no terminal knowledge at all: nothing ever ends it.
exit 2
SH
cat > "$ADAPTER_ROOT/bin/fm-procevent-applying.sh" <<'SH'
#!/usr/bin/env bash
case "${1-}" in
  autohandle)
    printf '%s %s\n' "$2" "$3" >> "$FM_HOME/state/applied"
    "$FM_PROCEVENT_UNDER_TEST" handled "$2" "$3" >/dev/null
    ;;
  *) exit 2 ;;
esac
SH
cat > "$ADAPTER_ROOT/bin/fm-procevent-selfann.sh" <<'SH'
#!/usr/bin/env bash
# Fixture adapter that declares a durable downstream announcement of its own.
# FM_HOME/state/selfann-fail makes its application fail so the fallback
# publication path stays provable.
case "${1-}" in
  self-announcing) exit 0 ;;
  autohandle)
    [ ! -e "$FM_HOME/state/selfann-fail" ] || exit 1
    printf '%s %s\n' "$2" "$3" >> "$FM_HOME/state/applied"
    "$FM_PROCEVENT_UNDER_TEST" handled "$2" "$3" >/dev/null
    ;;
  *) exit 2 ;;
esac
SH
chmod +x "$ADAPTER_ROOT/bin/fm-procevent-endnow.sh" "$ADAPTER_ROOT/bin/fm-procevent-openended.sh" \
  "$ADAPTER_ROOT/bin/fm-procevent-applying.sh" "$ADAPTER_ROOT/bin/fm-procevent-selfann.sh"

pe_adapter() {  # <home> <command>...: run the runner against the fixture adapters
  local home=$1
  shift
  FM_ROOT_OVERRIDE="$ADAPTER_ROOT" FM_PROCEVENT_UNDER_TEST="$ROOT/bin/fm-procevent.sh" \
    FM_HOME="$home" "$ROOT/bin/fm-procevent.sh" "$@"
}

HPUBLISH="$TMP_ROOT/hpublish"; new_home "$HPUBLISH"
fm_test_track_procevent_home "$HPUBLISH"
pe_adapter "$HPUBLISH" register applying publish-src -- /bin/echo "apply after publish" >/dev/null
mkdir "$HPUBLISH/state/.wake-queue"
out=$(pe_adapter "$HPUBLISH" start publish-src 2>&1)
assert_contains "$out" "not-autohandled: publish-src" "failed publication did not suppress automatic application"
assert_absent "$HPUBLISH/state/applied" "a result was applied before its wake was durably published"
assert_absent "$HPUBLISH/state/procevent-inbox/publish-src.1.handled" "a result was acknowledged before its wake was durably published"
rmdir "$HPUBLISH/state/.wake-queue"
# This source's child returns instantly, so leaving it registered would have the
# recovery reconcile below start a detached poll that races every assertion after
# it for the source claim, the next sequence, and this home's applied record.
# Re-announcement is proven from the durable inbox alone and needs no
# registration, so retire it first - the same retire-before-reconcile discipline
# the blocker-backed sources rely on - and prove no competing poll was started.
pe_adapter "$HPUBLISH" retire publish-src >/dev/null
out=$(pe_adapter "$HPUBLISH" reconcile)
assert_contains "$out" "published=1" "the unpublished capture was not announced on later reconciliation"
assert_contains "$out" "started=0" "reconcile started an always-ready poll that races the recovery assertions"
assert_contains "$(wake_payloads "$HPUBLISH")" "procevent applying publish-src 1" "later reconciliation did not deliver the capture to a handler"
FM_HOME="$HPUBLISH" FM_PROCEVENT_UNDER_TEST="$ROOT/bin/fm-procevent.sh" \
  "$ADAPTER_ROOT/bin/fm-procevent-applying.sh" autohandle publish-src 1 \
    "$HPUBLISH/state/procevent-inbox/publish-src.1.result"
assert_grep 'publish-src 1' "$HPUBLISH/state/applied" "the handler could not apply the later announcement"
assert_present "$HPUBLISH/state/procevent-inbox/publish-src.1.handled" "the later handler application was not acknowledged"
pass "automatic application waits for durable publication and failed publication remains recoverable"

# A self-announcing adapter inverts that order on its own declaration: the
# runner applies first and publishes nothing for a capture the adapter fully
# applied and acknowledged, because the adapter's own durable downstream
# channel is the announcement. The declaration never silences a capture the
# adapter could NOT apply - that one still publishes for the handler.
HSELF="$TMP_ROOT/hself"; new_home "$HSELF"
fm_test_track_procevent_home "$HSELF"
pe_adapter "$HSELF" register selfann self-src -- /bin/echo "self announced" >/dev/null
out=$(pe_adapter "$HSELF" start self-src 2>&1)
assert_contains "$out" "autohandled: self-src" "the self-announcing adapter did not apply its own capture"
assert_not_contains "$out" "not-autohandled" "the applied capture was still reported as left for the handler"
assert_grep 'self-src 1' "$HSELF/state/applied" "the self-announcing capture was not applied"
assert_present "$HSELF/state/procevent-inbox/self-src.1.handled" "the self-announcing application was not acknowledged"
if [ -e "$HSELF/state/.wake-queue" ] && grep -q 'procevent selfann self-src 1' "$HSELF/state/.wake-queue"; then
  fail "a fully autohandled self-announcing capture still published a duplicate check wake"
fi
# This self-announcing source's child returns instantly, so reconcile would
# restart it and that detached poll would race the failing-path start below for
# the source claim - non-deterministically stealing its sequence or the claim
# itself. Retire it before the re-announcement check so reconcile starts no
# competing poll, then re-register for the failing-path capture, the same
# retire-before-reconcile discipline the blocker-backed sources rely on.
pe_adapter "$HSELF" retire self-src >/dev/null
out=$(pe_adapter "$HSELF" reconcile)
assert_contains "$out" "published=0" "reconcile re-announced a capture its adapter already acknowledged"
assert_contains "$out" "started=0" "reconcile restarted an always-ready acknowledged source and raced the next start"
pe_adapter "$HSELF" register selfann self-src -- /bin/echo "self announced" >/dev/null
: > "$HSELF/state/selfann-fail"
out=$(pe_adapter "$HSELF" start self-src 2>&1)
assert_contains "$out" "not-autohandled: self-src" "a failed self-announcing application was reported as applied"
assert_absent "$HSELF/state/procevent-inbox/self-src.2.handled" "a failed self-announcing application was acknowledged anyway"
assert_contains "$(wake_payloads "$HSELF")" "procevent selfann self-src 2" \
  "a capture the self-announcing adapter could not apply lost its check-wake announcement"
rm -f "$HSELF/state/selfann-fail"
pass "a self-announcing adapter applies quietly and still publishes what it could not apply"

HTERM="$TMP_ROOT/hterm"; new_home "$HTERM"
fm_test_track_procevent_home "$HTERM"
pe_adapter "$HTERM" register endnow ends-src -- /bin/echo "terminal payload" >/dev/null
out=$(pe_adapter "$HTERM" start ends-src)
assert_contains "$out" "captured:" "a terminal result is still captured durably"
assert_contains "$out" "retired: ends-src" "the runner reports the adapter-driven retirement"
assert_absent "$HTERM/state/procevent/ends-src.source" "an adapter-classified terminal result retires its registration"
assert_absent "$FM_PROCEVENT_CLAIM_ROOT/ends-src.claim" "terminal retirement releases this runner's own claim"
assert_contains "$(wake_payloads "$HTERM")" "procevent endnow ends-src 1" "the terminal result is still announced"
[ "$(count_results "$HTERM" ends-src)" = 1 ] || fail "terminal retirement lost or duplicated the captured result"
TERMINAL_RESULT=$(first_result "$HTERM" ends-src || true)
assert_grep 'terminal payload' "$TERMINAL_RESULT" "automatic retirement retains the captured output verbatim"
out=$(pe_adapter "$HTERM" reconcile)
assert_contains "$out" "started=0" "a retired terminal source is never restarted"
assert_contains "$out" "published=1" "an unhandled terminal result is still re-announced until acknowledged"
[ "$(count_results "$HTERM" ends-src)" = 1 ] || fail "a retired terminal source ran its poll again"
out=$(pe_adapter "$HTERM" retire ends-src)
assert_contains "$out" "retired: ends-src" "explicit retirement stays supported and idempotent after automatic retirement"
ack_out=$(pe_adapter "$HTERM" handled ends-src 1)
assert_contains "$ack_out" "handled: ends-src 1" "a terminal result is acknowledged through the owned interface"
out=$(pe_adapter "$HTERM" reconcile)
assert_contains "$out" "published=0" "an acknowledged terminal result stops being re-announced"
pass "an adapter-classified terminal result is captured once, announced, and retires its source automatically"

HOPEN="$TMP_ROOT/hopen"; new_home "$HOPEN"
fm_test_track_procevent_home "$HOPEN"
pe_adapter "$HOPEN" register openended open-src -- /bin/echo "open payload" >/dev/null
out=$(pe_adapter "$HOPEN" start open-src)
assert_contains "$out" "captured:" "a result from an adapter with no terminal verdict is captured"
assert_not_contains "$out" "retired:" "an adapter with no terminal verdict never retires its source"
assert_present "$HOPEN/state/procevent/open-src.source" "a source with no terminal verdict stays armed"
pe_adapter "$HOPEN" retire open-src >/dev/null
pass "a source stays armed unless its own adapter classifies the result terminal"

HREPLACE="$TMP_ROOT/hreplace"; new_home "$HREPLACE"
fm_test_track_procevent_home "$HREPLACE"
OLD_TRIGGER="$TMP_ROOT/replace-old-trigger"
OLD_STARTED="$TMP_ROOT/replace-old-started"
pe_adapter "$HREPLACE" register endnow replace-src -- \
  "$STARTED_BLOCKER" "$OLD_STARTED" "$BLOCKER" "$OLD_TRIGGER" "old terminal payload" >/dev/null
pe_adapter "$HREPLACE" start replace-src > "$TMP_ROOT/replace-old.out" 2>&1 &
replace_old_pid=$!
wait_for "$OLD_STARTED" || fail "the old registration never started"
pe_adapter "$HREPLACE" register openended replace-src -- /bin/echo "replacement payload" >/dev/null
touch "$OLD_TRIGGER"
wait "$replace_old_pid" || fail "the old terminal runner failed"
assert_contains "$(cat "$TMP_ROOT/replace-old.out")" "cannot retire terminal source" \
  "an old runner refuses to retire a replacement registration"
assert_present "$HREPLACE/state/procevent/replace-src.source" \
  "a replacement registration survives the old runner's terminal result"
assert_contains "$(cat "$HREPLACE/state/procevent/replace-src.source")" "adapter=openended" \
  "the surviving registration is the replacement generation"
out=$(pe_adapter "$HREPLACE" start replace-src)
assert_contains "$out" "captured:" "the replacement registration remains independently runnable"
[ "$(count_results "$HREPLACE" replace-src)" = 2 ] \
  || fail "the replacement generation did not capture its own result"
pe_adapter "$HREPLACE" retire replace-src >/dev/null
pass "terminal retirement preserves and releases a concurrently replaced registration"

HRETFAIL="$TMP_ROOT/hretfail"; new_home "$HRETFAIL"
fm_test_track_procevent_home "$HRETFAIL"
FAIL_RM_BIN=$(fm_fakebin "$TMP_ROOT/retire-fail-bin")
REAL_RM=$(command -v rm)
export REAL_RM
cat > "$FAIL_RM_BIN/rm" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in */retire-fail-src.source) exit 1 ;; esac
done
exec "$REAL_RM" "$@"
SH
chmod +x "$FAIL_RM_BIN/rm"
pe_adapter "$HRETFAIL" register endnow retire-fail-src -- /bin/echo "one terminal payload" >/dev/null
out=$(PATH="$FAIL_RM_BIN:$PATH" pe_adapter "$HRETFAIL" start retire-fail-src 2>&1)
assert_contains "$out" "cannot retire terminal source" "a failed registration removal is reported"
assert_present "$HRETFAIL/state/procevent/retire-fail-src.source" \
  "failed retirement preserves the exact registration"
assert_present "$FM_PROCEVENT_CLAIM_ROOT/retire-fail-src.claim" \
  "failed retirement preserves its terminal ownership claim"
out=$(PATH="$FAIL_RM_BIN:$PATH" pe_adapter "$HRETFAIL" reconcile)
assert_contains "$out" "started=0" "failed terminal retirement never restarts the poll"
[ "$(count_results "$HRETFAIL" retire-fail-src)" = 1 ] \
  || fail "failed retirement allowed recurring terminal capture"
pe_adapter "$HRETFAIL" reconcile >/dev/null
assert_absent "$HRETFAIL/state/procevent/retire-fail-src.source" \
  "repeated retirement removes the same registration once removal recovers"
assert_absent "$FM_PROCEVENT_CLAIM_ROOT/retire-fail-src.claim" \
  "the claim releases only after that registration is removed"
[ "$(count_results "$HRETFAIL" retire-fail-src)" = 1 ] \
  || fail "retirement recovery reran the terminal source"
pass "failed terminal retirement is fail-closed and idempotently recoverable"

# --- end-user-aligned regression: one Send & End, one captured result -------
# The dogfood defect: a real armed Lavish source received one human `Send & End`
# action, and the runner captured four results - the human's real feedback, then
# recurring empty ended sessions - because it kept restarting a source whose own
# adapter already knew the session had ended. Driven through the adapter's own
# arm command against a stand-in for the published poll shape, so registration,
# the runner, capture, publication, and retirement all run for real.
HLT="$TMP_ROOT/hlt"; new_home "$HLT"
LAVISH_BIN=$(fm_fakebin "$TMP_ROOT/lavish-stub")
LAVISH_POLL_COUNT="$TMP_ROOT/lavish-poll-count"
export LAVISH_POLL_COUNT
cat > "$LAVISH_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
# Stand-in for `lavish-axi poll <file>` around a human `Send & End`: the final
# feedback is delivered exactly once carrying session_ended, and every later
# poll returns an empty ended session immediately.
n=$(cat "$LAVISH_POLL_COUNT" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s\n' "$n" > "$LAVISH_POLL_COUNT"
if [ "$n" = 1 ]; then
  printf 'session:\n  file: /review.html\n  status: feedback\n  session_ended: true\n  ended_by: user\nfeedback[1]{text}:\n  ship it\n'
else
  printf 'session:\n  file: /review.html\n  status: ended\n  ended_by: user\n'
fi
SH
chmod +x "$LAVISH_BIN/lavish-axi"
REVIEW_ART="$TMP_ROOT/review.html"
printf '<h1>review</h1>\n' > "$REVIEW_ART"
lavish_session "$REVIEW_ART"
lavish_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$REVIEW_ART")
fm_test_track_procevent_home "$HLT"
PATH="$LAVISH_BIN:$PATH" FM_HOME="$HLT" "$ROOT/bin/fm-procevent-lavish.sh" arm "$REVIEW_ART" >/dev/null
for _ in $(seq 1 6); do  # fixed-wait: negative-assertion - repeated reconciles must not reopen an ended review
  PATH="$LAVISH_BIN:$PATH" pe "$HLT" reconcile >/dev/null
  sleep 0.3
done
lt_settled() { first_result "$HLT" "$lavish_id" >/dev/null && [ ! -e "$FM_PROCEVENT_CLAIM_ROOT/$lavish_id.claim" ]; }
fm_test_wait_until --progress-file "$HLT/state/procevent-inbox" --progress-file "$FM_PROCEVENT_CLAIM_ROOT/$lavish_id.claim" -- lt_settled || true
[ "$(cat "$LAVISH_POLL_COUNT")" = 1 ] \
  || fail "an ended review kept being polled: $(cat "$LAVISH_POLL_COUNT") polls for one Send & End"
[ "$(count_results "$HLT" "$lavish_id")" = 1 ] \
  || fail "one Send & End produced $(count_results "$HLT" "$lavish_id") captured results"
[ "$(wake_payloads "$HLT" | sort -u | grep -c .)" = 1 ] \
  || fail "one Send & End produced more than one distinct event: $(wake_payloads "$HLT" | sort -u)"
assert_contains "$(wake_payloads "$HLT")" "procevent lavish $lavish_id 1" "the human's final feedback is announced"
assert_absent "$HLT/state/procevent/$lavish_id.source" "the ended review source retires automatically"
assert_absent "$FM_PROCEVENT_CLAIM_ROOT/$lavish_id.claim" "the ended review releases its owned claim"
LAVISH_RESULT=$(first_result "$HLT" "$lavish_id" || true)
assert_grep 'ship it' "$LAVISH_RESULT" "automatic retirement retains the human's final feedback"
out=$(PATH="$LAVISH_BIN:$PATH" FM_HOME="$HLT" "$ROOT/bin/fm-procevent-lavish.sh" retire "$REVIEW_ART")
assert_contains "$out" "retired: $lavish_id" "explicit adapter retirement stays supported after automatic retirement"
pass "one Send & End yields exactly one captured result, automatic retirement, and no recurring poll"

# --- end-user-aligned regression: an empty board close is not news ------------
# The captain's report: closing a review surface he had said nothing on still
# put a wake in his chat whose entire content was that nothing happened. The
# adapter now answers the runner's silence seam for exactly that shape, so the
# result is captured and recorded handled without ever being announced. Driven
# through the adapter's own arm command and the real runner, so registration,
# capture, the silence verdict, and retirement all run for real.
HEMPTY="$TMP_ROOT/hempty"; new_home "$HEMPTY"
EMPTY_BIN=$(fm_fakebin "$TMP_ROOT/lavish-empty-stub")
cat > "$EMPTY_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
# Stand-in for `lavish-axi poll <file>` when the captain closes a board he said
# nothing on: an ended session carrying no queued content at all.
if [ "${1-}" = poll ] && [ -n "${QUIET_GATE-}" ]; then
  while [ ! -e "$QUIET_GATE" ]; do
    [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
    sleep 0.1
  done
fi
printf 'session:\n  file: /quiet.html\n  status: ended\n  ended_by: user\n'
SH
chmod +x "$EMPTY_BIN/lavish-axi"
QUIET_ART="$TMP_ROOT/quiet-board.html"
printf '<h1>quiet</h1>\n' > "$QUIET_ART"
lavish_session "$QUIET_ART"
quiet_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$QUIET_ART")
fm_test_track_procevent_home "$HEMPTY"
QUIET_GATE="$TMP_ROOT/quiet-gate"
PATH="$EMPTY_BIN:$PATH" FM_HOME="$HEMPTY" QUIET_GATE="$QUIET_GATE" FM_LAVISH_POLL_RETRY_DELAY=60 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$QUIET_ART" >/dev/null
quiet_runner=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/$quiet_id.claim" 2>/dev/null)
if [ -z "$quiet_runner" ] || ! kill -0 "$quiet_runner" 2>/dev/null; then
  fail "no live runner was recorded for the armed quiet board"
fi
: > "$QUIET_GATE"
QUIET_HANDLED="$HEMPTY/state/procevent-inbox/$quiet_id.1.handled"
fm_test_wait_until --while-alive "$quiet_runner" -- test -f "$QUIET_HANDLED" \
  || fail "a silenced result was not durably recorded handled, so a later reconcile would announce it"
fm_test_wait_until --while-alive "$quiet_runner" -- test ! -e "$HEMPTY/state/procevent/$quiet_id.source" || true
[ "$(count_results "$HEMPTY" "$quiet_id")" = 1 ] \
  || fail "an empty board close captured $(count_results "$HEMPTY" "$quiet_id") results instead of one"
[ -z "$(wake_payloads "$HEMPTY")" ] \
  || fail "an empty board close woke the captain: $(wake_payloads "$HEMPTY")"
# Re-announcement is exactly what the handled marker exists to stop, so the
# silence has to survive the reconcile that would otherwise republish it.
PATH="$EMPTY_BIN:$PATH" pe "$HEMPTY" reconcile >/dev/null
sleep 0.3
[ -z "$(wake_payloads "$HEMPTY")" ] \
  || fail "a later reconcile re-announced a silenced empty board close: $(wake_payloads "$HEMPTY")"
assert_absent "$HEMPTY/state/procevent/$quiet_id.source" \
  "an empty board close still retires its ended source"
for _ in $(seq 1 300); do kill -0 "$quiet_runner" 2>/dev/null || break; sleep 0.1; done  # fixed-wait: product-timeout - must exit well inside the product's 60 s poll retry delay (its maximum)
kill -0 "$quiet_runner" 2>/dev/null \
  && fail "a runner that retired its ended source still waited out the poll retry delay"
pass "an empty board close is captured and recorded handled without ever waking the captain"

# --- end-user-aligned regression: worker-owned rounds stay open until re-arm -
# One worker-owned board runs three rounds: feedback reaches only the worker's
# inbox, each re-arm acknowledges the prior capture and posts its reply once,
# and a terminal session ends without another automatic poll.
HMULTI="$TMP_ROOT/hmulti"; new_home "$HMULTI"
MULTI_BIN=$(fm_fakebin "$TMP_ROOT/lavish-multi-stub")
MULTI_ROOT="$TMP_ROOT/lavish-multi-root"
mkdir -p "$MULTI_ROOT"
export MULTI_ROOT
cat > "$MULTI_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -eu
[ "${1-}" != --version ] || { printf '0.1.79\n'; exit 0; }
n=$(cat "$MULTI_ROOT/count" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s\n' "$n" > "$MULTI_ROOT/count"
printf '%s:%s\n' "${LAVISH_AXI_HOST-unset}" "${LAVISH_AXI_PORT-unset}" >> "$MULTI_ROOT/routes"
for arg in "$@"; do
  case "$arg" in
    --agent-reply) ;;
    --*)
      printf 'error: unknown option %s\ncode: VALIDATION_ERROR\n' "$arg" >&2
      exit 2
      ;;
  esac
done
if [ "${1-}" = poll ] && [ "${3-}" = --agent-reply ]; then
  printf 'poll%s reply: %s\n' "$n" "$4" >> "$MULTI_ROOT/replies"
fi
while [ ! -e "$MULTI_ROOT/trigger$n" ]; do sleep 0.02; done
case "$n" in
  1|2)
    printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","round %s","","message",""\n' "$n"
    ;;
  3)
    printf 'session:\n  status: ended\n  session_ended: true\n'
    ;;
esac
SH
chmod +x "$MULTI_BIN/lavish-axi"
printf 'reply one\n' > "$MULTI_ROOT/reply1"
printf 'reply two\n' > "$MULTI_ROOT/reply2"
printf 'reply three\n' > "$MULTI_ROOT/reply3"
MULTI_ART="$MULTI_ROOT/board.html"
printf '<h1>multi-round</h1>\n' > "$MULTI_ART"
lavish_session "$MULTI_ART"
multi_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$MULTI_ART")
fm_test_track_procevent_home "$HMULTI"
new_task_endpoint "$HMULTI" worker-1
new_task_endpoint "$HMULTI" worker-2
mkdir -p "$HMULTI/config"
printf 'wrong-server.example\n' > "$HMULTI/config/lavish-axi-host"
PATH="$MULTI_BIN:$PATH" LAVISH_AXI_HOST=arming.example LAVISH_AXI_PORT=24387 FM_HOME="$HMULTI" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$MULTI_ART" --for worker-1 \
  --agent-reply-file "$MULTI_ROOT/reply1" >/dev/null
if PATH="$MULTI_BIN:$PATH" FM_HOME="$HMULTI" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$MULTI_ART" >/dev/null 2>"$MULTI_ROOT/firstmate-arm.err"; then
  fail "firstmate arm replaced a worker-owned board"
fi
assert_contains "$(cat "$MULTI_ROOT/firstmate-arm.err")" "owned by task worker-1" \
  "second armer refusal did not name the worker owner"
list_out=$(FM_HOME="$HMULTI" "$ROOT/bin/fm-procevent.sh" list)
assert_contains "$list_out" "task:worker-1/listening" \
  "arm did not leave the worker-owned board with a live listener"
PATH="$MULTI_BIN:$PATH" LAVISH_AXI_HOST=recovery.example LAVISH_AXI_PORT=34387 FM_HOME="$HMULTI" \
  pe "$HMULTI" start "$multi_id" > "$MULTI_ROOT/run1" 2>&1 &
MULTI_RUN=$!
multi_count() { [ "$(cat "$MULTI_ROOT/count" 2>/dev/null || true)" = "$1" ]; }
fm_test_wait_until --progress-file "$MULTI_ROOT/count" -- multi_count 1 || true
touch "$MULTI_ROOT/trigger1"
fm_test_wait_until --progress-file "$HMULTI/state/worker-1.inbox" -- test -f "$HMULTI/state/worker-1.inbox/001.msg" \
  || fail "worker-owned feedback did not reach the worker inbox"
[ -z "$(wake_payloads "$HMULTI")" ] \
  || fail "worker-owned feedback woke firstmate: $(wake_payloads "$HMULTI")"

# An open nonterminal round keeps the board with worker-1 through every
# retirement and registration path: the one source record cannot be retired out
# from under that round, and while it stands neither firstmate nor a sibling
# task can register over it or acknowledge worker-1's capture.
open_retire_status=0
PATH="$MULTI_BIN:$PATH" FM_HOME="$HMULTI" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$MULTI_ART" \
  >/dev/null 2>"$MULTI_ROOT/open-retire.err" || open_retire_status=$?
[ "$open_retire_status" -ne 0 ] \
  || fail "explicit retire removed a worker-owned board with an unacknowledged round"
assert_contains "$(cat "$MULTI_ROOT/open-retire.err")" "unacknowledged" \
  "the refused retire did not say the owner's round is still unacknowledged"
[ -e "$HMULTI/state/procevent/$multi_id.source" ] \
  || fail "a refused retire still removed the worker-owned source record"
if PATH="$MULTI_BIN:$PATH" FM_HOME="$HMULTI" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$MULTI_ART" --for worker-2 \
  >/dev/null 2>"$MULTI_ROOT/open-sibling.err"; then
  fail "a sibling task registered over an open worker-owned round"
fi
assert_contains "$(cat "$MULTI_ROOT/open-sibling.err")" "owned by task worker-1" \
  "the sibling refusal over an open round did not name the worker owner"
if PATH="$MULTI_BIN:$PATH" FM_HOME="$HMULTI" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$MULTI_ART" \
  >/dev/null 2>"$MULTI_ROOT/open-firstmate.err"; then
  fail "firstmate armed a board with an open worker-owned round"
fi
assert_contains "$(cat "$MULTI_ROOT/open-firstmate.err")" "owned by task worker-1" \
  "the firstmate refusal over an open round did not name the worker owner"
[ ! -f "$HMULTI/state/procevent-inbox/$multi_id.1.handled" ] \
  || fail "a refused retire or registration acknowledged the owner's open round"
[ ! -e "$HMULTI/state/worker-2.inbox" ] \
  || fail "a refused sibling registration took delivery of the owner's feedback"

PATH="$MULTI_BIN:$PATH" FM_HOME="$HMULTI" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$MULTI_ART" --for worker-1 \
  --agent-reply-file "$MULTI_ROOT/reply2" >/dev/null
wait "$MULTI_RUN" || true
multi_relisten() { PATH="$MULTI_BIN:$PATH" pe "$HMULTI" reconcile >/dev/null 2>&1 || true; multi_count "$1"; }
fm_test_wait_until --progress-file "$MULTI_ROOT/count" -- multi_relisten 2 || true
touch "$MULTI_ROOT/trigger2"
fm_test_wait_until --progress-file "$HMULTI/state/worker-1.inbox" -- test -f "$HMULTI/state/worker-1.inbox/002.msg" \
  || fail "the next worker-owned feedback did not reach the worker inbox"
PATH="$MULTI_BIN:$PATH" FM_HOME="$HMULTI" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$MULTI_ART" --for worker-1 \
  --agent-reply-file "$MULTI_ROOT/reply3" >/dev/null
fm_test_wait_until --progress-file "$MULTI_ROOT/count" -- multi_relisten 3 || true
touch "$MULTI_ROOT/trigger3"
fm_test_wait_until --progress-file "$HMULTI/state/worker-1.inbox" -- test -f "$HMULTI/state/worker-1.inbox/003.msg" || true
[ -f "$HMULTI/state/procevent-inbox/$multi_id.1.handled" ] \
  || fail "first worker-owned round was not acknowledged by re-arm"
[ -f "$HMULTI/state/procevent-inbox/$multi_id.2.handled" ] \
  || fail "second worker-owned round was not acknowledged by re-arm"
assert_contains "$(cat "$HMULTI/state/worker-1.inbox/003.msg" 2>/dev/null || true)" \
  "do not re-arm" "terminal worker-owned result instructed the worker to stop"
[ "$(grep -c '^poll[123] reply:' "$MULTI_ROOT/replies" 2>/dev/null || true)" = 3 ] \
  || fail "worker replies were not posted once per round"
assert_contains "$(cat "$MULTI_ROOT/replies")" "poll1 reply: reply one" \
  "the reply staged with the arm was not the one the board received"
printf '%s\n' '127.0.0.1:14387' '127.0.0.1:14387' '127.0.0.1:14387' > "$MULTI_ROOT/expected-routes"
cmp -s "$MULTI_ROOT/expected-routes" "$MULTI_ROOT/routes" \
  || fail "worker replies/polls did not use the opened session server across start and reconcile"
pass "worker board replies and recovered listeners derive their server from the board session"

# The terminal round keeps the board with worker-1 until worker-1 acknowledges
# it, so the one source record stays the only ownership evidence there is: while
# it is open neither firstmate nor a sibling task can arm the board or consume
# the round, and acknowledging it is what concludes and retires the board.
[ -e "$HMULTI/state/procevent/$multi_id.source" ] \
  || fail "the terminal round released the worker's board before it was acknowledged"
if PATH="$MULTI_BIN:$PATH" FM_HOME="$HMULTI" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$MULTI_ART" >/dev/null 2>"$MULTI_ROOT/terminal-arm.err"; then
  fail "firstmate armed a worker-owned board whose terminal round was unacknowledged"
fi
assert_contains "$(cat "$MULTI_ROOT/terminal-arm.err")" "owned by task worker-1" \
  "the refusal over an open terminal round did not name the worker owner"
if PATH="$MULTI_BIN:$PATH" FM_HOME="$HMULTI" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$MULTI_ART" --for worker-2 \
  >/dev/null 2>"$MULTI_ROOT/sibling-arm.err"; then
  fail "a sibling task took over a worker-owned board whose terminal round was unacknowledged"
fi
assert_contains "$(cat "$MULTI_ROOT/sibling-arm.err")" "owned by task worker-1" \
  "the sibling registration refusal did not name the worker owner"
terminal_retire_status=0
PATH="$MULTI_BIN:$PATH" FM_HOME="$HMULTI" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$MULTI_ART" \
  >/dev/null 2>"$MULTI_ROOT/terminal-retire.err" || terminal_retire_status=$?
[ "$terminal_retire_status" -ne 0 ] \
  || fail "explicit retire removed a worker-owned board with an unacknowledged terminal round"
[ -e "$HMULTI/state/procevent/$multi_id.source" ] \
  || fail "a refused retire removed the worker-owned record of an open terminal round"
[ ! -f "$HMULTI/state/procevent-inbox/$multi_id.3.handled" ] \
  || fail "a refused sibling registration consumed the owner's terminal round"
[ ! -f "$HMULTI/state/worker-2.inbox/001.msg" ] \
  || fail "a refused sibling registration took delivery of the owner's feedback"
chmod 0500 "$HMULTI/state/procevent"
blocked_handled_status=0
PATH="$MULTI_BIN:$PATH" pe "$HMULTI" handled "$multi_id" 3 \
  >/dev/null 2>"$MULTI_ROOT/blocked-handled.err" || blocked_handled_status=$?
chmod 0700 "$HMULTI/state/procevent"
[ "$blocked_handled_status" -ne 0 ] \
  || fail "an acknowledgement that could not retire the board still reported success"
[ ! -f "$HMULTI/state/procevent-inbox/$multi_id.3.handled" ] \
  || fail "an acknowledgement that could not retire the board still closed the round"
[ -e "$HMULTI/state/procevent/$multi_id.source" ] \
  || fail "a failed conclude left the board unowned"
PATH="$MULTI_BIN:$PATH" pe "$HMULTI" handled "$multi_id" 3 >/dev/null
[ -f "$HMULTI/state/procevent-inbox/$multi_id.3.handled" ] \
  || fail "the owner's acknowledgement of the terminal round was not recorded"
[ ! -e "$HMULTI/state/procevent/$multi_id.source" ] \
  || fail "acknowledging the terminal round did not retire the worker-owned board"
PATH="$MULTI_BIN:$PATH" pe "$HMULTI" reconcile >/dev/null 2>&1 || true
[ "$(cat "$MULTI_ROOT/count")" = 3 ] \
  || fail "the concluded board was polled again: $(cat "$MULTI_ROOT/count") polls"
[ -z "$(wake_payloads "$HMULTI")" ] \
  || fail "worker-owned rounds produced a firstmate wake: $(wake_payloads "$HMULTI")"
pass "worker-owned Lavish rounds deliver to the worker, acknowledge on re-arm, and stop at session end"

# --- end-user-aligned regression: a half-written capture does not wedge -----
# The result file is a capture's commit marker, so an owner sidecar left behind
# at a sequence with no result - a crash between publishing that sidecar and
# committing the result - is replaceable staging state. The next capture takes
# the same sequence and still routes to the owning worker.
HORPHAN="$TMP_ROOT/horphan"; new_home "$HORPHAN"
ORPHAN_BIN=$(fm_fakebin "$TMP_ROOT/lavish-orphan-stub")
ORPHAN_TRIGGER="$TMP_ROOT/lavish-orphan-hold"
export ORPHAN_TRIGGER
cat > "$ORPHAN_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
while [ ! -e "$ORPHAN_TRIGGER" ]; do sleep 0.02; done
printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","after the crash","","message",""\n'
SH
chmod +x "$ORPHAN_BIN/lavish-axi"
ORPHAN_ART="$TMP_ROOT/orphan-board.html"
printf '<h1>orphan</h1>\n' > "$ORPHAN_ART"
lavish_session "$ORPHAN_ART"
orphan_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$ORPHAN_ART")
fm_test_track_procevent_home "$HORPHAN"
new_task_endpoint "$HORPHAN" worker-4
PATH="$ORPHAN_BIN:$PATH" FM_HOME="$HORPHAN" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$ORPHAN_ART" --for worker-4 >/dev/null
(umask 077; mkdir -p "$HORPHAN/state/procevent-inbox")
chmod 0700 "$HORPHAN/state/procevent-inbox"
printf 'worker-4\n' > "$HORPHAN/state/procevent-inbox/$orphan_id.1.owner-task"
chmod 0600 "$HORPHAN/state/procevent-inbox/$orphan_id.1.owner-task"
touch "$ORPHAN_TRIGGER"
PATH="$ORPHAN_BIN:$PATH" pe "$HORPHAN" start "$orphan_id" >/dev/null 2>&1 || true
wait_for "$HORPHAN/state/procevent-inbox/$orphan_id.1.result" \
  || fail "an owner sidecar with no committed result wedged the next capture of its source"
wait_for "$HORPHAN/state/worker-4.inbox/001.msg" \
  || fail "the recovered capture did not reach its owning worker's steering inbox"
[ -f "$HORPHAN/state/procevent-inbox/$orphan_id.1.result" ] \
  || fail "an owner sidecar with no committed result wedged the next capture of its source"
[ -f "$HORPHAN/state/worker-4.inbox/001.msg" ] \
  || fail "the recovered capture did not reach its owning worker's steering inbox"
pass "a capture interrupted before its result commit does not wedge its source"

# --- end-user-aligned regression: an orphaned capture keeps its owner ---------
# An unacknowledged capture belongs to whoever it was routed to. Retiring the
# board it came from orphans that capture without handing it to anyone, so a
# worker arming the same artifact is refused rather than silently acknowledging
# a round that never reached it.
HADOPT="$TMP_ROOT/hadopt"; new_home "$HADOPT"
ADOPT_BIN=$(fm_fakebin "$TMP_ROOT/lavish-adopt-stub")
cat > "$ADOPT_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","for firstmate","","message",""\n'
SH
chmod +x "$ADOPT_BIN/lavish-axi"
ADOPT_ART="$TMP_ROOT/adopt-board.html"
printf '<h1>adopt</h1>\n' > "$ADOPT_ART"
lavish_session "$ADOPT_ART"
adopt_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$ADOPT_ART")
fm_test_track_procevent_home "$HADOPT"
new_task_endpoint "$HADOPT" worker-5
PATH="$ADOPT_BIN:$PATH" FM_HOME="$HADOPT" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$ADOPT_ART" >/dev/null
wait_for "$HADOPT/state/procevent-inbox/$adopt_id.1.result" \
  || fail "the firstmate fixture capture never landed"
[ -f "$HADOPT/state/procevent-inbox/$adopt_id.1.result" ] \
  || fail "the firstmate fixture capture never landed"
[ ! -f "$HADOPT/state/procevent-inbox/$adopt_id.1.handled" ] \
  || fail "the firstmate fixture capture was already acknowledged"
PATH="$ADOPT_BIN:$PATH" FM_HOME="$HADOPT" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$ADOPT_ART" >/dev/null
if PATH="$ADOPT_BIN:$PATH" FM_HOME="$HADOPT" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$ADOPT_ART" --for worker-5 \
  >/dev/null 2>"$TMP_ROOT/adopt-arm.err"; then
  fail "a worker armed a board carrying another owner's unacknowledged capture"
fi
assert_contains "$(cat "$TMP_ROOT/adopt-arm.err")" "firstmate" \
  "the refusal did not name the owner the orphaned capture belongs to"
[ ! -f "$HADOPT/state/procevent-inbox/$adopt_id.1.handled" ] \
  || fail "a refused arm still acknowledged another owner's capture"
[ ! -e "$HADOPT/state/procevent/$adopt_id.source" ] \
  || fail "a refused arm still published its task-owned registration"
pass "an orphaned capture is not acknowledged by a worker it never reached"

# --- end-user-aligned regression: a board is armed for a reachable owner ------
# Captured feedback goes straight to the owning task's steering inbox, so a task
# id that names no endpoint would strand every round it ever collects. The arm
# path refuses it instead of publishing a registration nobody can be told about.
HNOMETA="$TMP_ROOT/hnometa"; new_home "$HNOMETA"
NOMETA_ART="$TMP_ROOT/nometa-board.html"
printf '<h1>no endpoint</h1>\n' > "$NOMETA_ART"
lavish_session "$NOMETA_ART"
nometa_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$NOMETA_ART")
fm_test_track_procevent_home "$HNOMETA"
if PATH="$ADOPT_BIN:$PATH" FM_HOME="$HNOMETA" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$NOMETA_ART" --for worker-10 \
  >/dev/null 2>"$TMP_ROOT/nometa-arm.err"; then
  fail "a board was armed for a task id that names no endpoint"
fi
assert_contains "$(cat "$TMP_ROOT/nometa-arm.err")" "worker-10" \
  "the refusal did not name the task whose endpoint is missing"
[ ! -e "$HNOMETA/state/procevent/$nometa_id.source" ] \
  || fail "a board armed for an unreachable owner still published its registration"
new_task_endpoint "$HNOMETA" worker-10
PATH="$ADOPT_BIN:$PATH" FM_HOME="$HNOMETA" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$NOMETA_ART" --for worker-10 >/dev/null
[ -e "$HNOMETA/state/procevent/$nometa_id.source" ] \
  || fail "a board was refused for a task that does have an endpoint"
pass "a worker-owned board is only armed for an owner its feedback can reach"

# --- end-user-aligned regression: acknowledging a delivered note stops the ring
# The move into handled/ is the worker's own acknowledgement (the inbox
# contract), so a later reconcile that finds the same captured round must
# never move that note back into the active inbox or ring the worker again:
# only a write that actually creates a fresh record rings, and re-delivery of
# a still-open round is left to the inbox's own re-ring ladder.
HREDELIVER="$TMP_ROOT/hredeliver"; new_home "$HREDELIVER"
RING_BIN=$(fm_fakebin "$TMP_ROOT/ring-tmux-stub")
cat > "$RING_BIN/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    [ "$literal" = 1 ] && printf '%s\n' "${1:-}" >> "${FM_SEND_LOG:-/dev/null}"
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    printf '╭────╮\n│    │\n╰────╯\n'
    exit 0 ;;
  list-windows) printf 'fm-worker-6\n'; exit 0 ;;
esac
exit 0
SH
chmod +x "$RING_BIN/tmux"
REDELIVER_ART="$TMP_ROOT/redeliver-board.html"
printf '<h1>redeliver</h1>\n' > "$REDELIVER_ART"
lavish_session "$REDELIVER_ART"
redeliver_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$REDELIVER_ART")
fm_test_track_procevent_home "$HREDELIVER"
new_task_endpoint "$HREDELIVER" worker-6
RING_LOG="$TMP_ROOT/redeliver-ring.log"; : > "$RING_LOG"
PATH="$RING_BIN:$ADOPT_BIN:$PATH" FM_SEND_LOG="$RING_LOG" FM_HOME="$HREDELIVER" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$REDELIVER_ART" --for worker-6 >/dev/null
wait_capture "$HREDELIVER" "$redeliver_id" \
  || fail "the first worker-owned round was never captured"
[ -f "$HREDELIVER/state/worker-6.inbox/001.msg" ] \
  || fail "the first worker-owned round never reached the worker inbox"
wait_for_lines "$RING_LOG" 1 \
  || fail "the newly captured round never rang its owner's doorbell"
[ "$(wc -l < "$RING_LOG" | tr -d ' ')" = 1 ] \
  || fail "a single newly captured round rang more than once: $(cat "$RING_LOG")"
i=0
while [ "$i" -lt 5 ]; do
  PATH="$RING_BIN:$ADOPT_BIN:$PATH" FM_SEND_LOG="$RING_LOG" pe "$HREDELIVER" reconcile >/dev/null 2>&1 || true
  i=$((i + 1))
done
[ "$(wc -l < "$RING_LOG" | tr -d ' ')" = 1 ] \
  || fail "an unchanged active note re-rang the doorbell on every reconcile: $(cat "$RING_LOG")"
[ -f "$HREDELIVER/state/worker-6.inbox/001.msg" ] \
  || fail "repeated reconciles dropped the still-active note from the inbox"
mv "$HREDELIVER/state/worker-6.inbox/001.msg" \
  "$HREDELIVER/state/worker-6.inbox/handled/001.msg"
i=0
while [ "$i" -lt 5 ]; do
  PATH="$RING_BIN:$ADOPT_BIN:$PATH" FM_SEND_LOG="$RING_LOG" pe "$HREDELIVER" reconcile >/dev/null 2>&1 || true
  i=$((i + 1))
done
[ "$(wc -l < "$RING_LOG" | tr -d ' ')" = 1 ] \
  || fail "acknowledging the note did not stop repeated doorbell rings across reconciles: $(cat "$RING_LOG")"
[ ! -f "$HREDELIVER/state/worker-6.inbox/001.msg" ] \
  || fail "an already-acknowledged note was resurrected into the active inbox"
[ -f "$HREDELIVER/state/worker-6.inbox/handled/001.msg" ] \
  || fail "an already-acknowledged note vanished instead of staying acknowledged"
[ ! -f "$HREDELIVER/state/procevent-inbox/$redeliver_id.1.handled" ] \
  || fail "reconcile closed the round on its own, without the owner's explicit handled call"
pass "an acknowledged note is never resurrected and stops ringing across repeated reconciles"

# --- end-user-aligned regression: a conclude only closes its own round --------
# Acknowledging a terminal round retires the board it belongs to. The same
# acknowledgement repeated later is a no-op on a closed round, so it must not
# reach past it and retire whatever board the artifact carries by then.
HCONC="$TMP_ROOT/hconclude"; new_home "$HCONC"
CONC_BIN=$(fm_fakebin "$TMP_ROOT/lavish-conclude-stub")
cat > "$CONC_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
printf 'session:\n  status: ended\n  session_ended: true\n'
SH
chmod +x "$CONC_BIN/lavish-axi"
CONC_ART="$TMP_ROOT/conclude-board.html"
printf '<h1>conclude</h1>\n' > "$CONC_ART"
lavish_session "$CONC_ART"
conc_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$CONC_ART")
fm_test_track_procevent_home "$HCONC"
new_task_endpoint "$HCONC" worker-7
PATH="$CONC_BIN:$PATH" FM_HOME="$HCONC" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$CONC_ART" --for worker-7 >/dev/null
wait_capture "$HCONC" "$conc_id" \
  || fail "the terminal worker-owned round never landed"
[ -f "$HCONC/state/procevent-inbox/$conc_id.1.result" ] \
  || fail "the terminal worker-owned round never landed"
[ -e "$HCONC/state/procevent/$conc_id.source" ] \
  || fail "the terminal round released the board before its owner acknowledged it"
chmod 0500 "$HCONC/state/procevent-inbox"
unrecordable_status=0
PATH="$CONC_BIN:$PATH" pe "$HCONC" handled "$conc_id" 1 >/dev/null 2>&1 || unrecordable_status=$?
chmod 0700 "$HCONC/state/procevent-inbox"
[ "$unrecordable_status" -ne 0 ] \
  || fail "an acknowledgement that could not be recorded still reported success"
[ ! -f "$HCONC/state/procevent-inbox/$conc_id.1.handled" ] \
  || fail "an acknowledgement that could not be recorded still closed the round"
[ -e "$HCONC/state/procevent/$conc_id.source" ] \
  || fail "an acknowledgement that could not be recorded still released the board it was owed"
conclude_out=$(PATH="$CONC_BIN:$PATH" pe "$HCONC" handled "$conc_id" 1)
assert_contains "$conclude_out" "retired: $conc_id" \
  "acknowledging the terminal round did not report the board retired"
[ ! -e "$HCONC/state/procevent/$conc_id.source" ] \
  || fail "acknowledging the terminal round did not retire the worker-owned board"
PATH="$CONC_BIN:$PATH" FM_HOME="$HCONC" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$CONC_ART" --for worker-7 >/dev/null
repeat_out=$(PATH="$CONC_BIN:$PATH" pe "$HCONC" handled "$conc_id" 1)
assert_contains "$repeat_out" "already-handled: $conc_id 1" \
  "repeating a closed acknowledgement did not report it as already handled"
case "$repeat_out" in
  *retired:*) fail "repeating a closed acknowledgement retired a board it never belonged to" ;;
esac
[ -e "$HCONC/state/procevent/$conc_id.source" ] \
  || fail "repeating a closed acknowledgement retired the board armed after it"
pass "acknowledging a terminal round concludes that round only"

# --- end-user-aligned regression: an interrupted conclude ends the board -----
# The conclude drops the registration and then records the acknowledgement. An
# interruption between those steps must leave nothing that relaunches the ended
# board, and the same acknowledgement has to finish the job on the next try.
HINTR="$TMP_ROOT/hinterrupted"; new_home "$HINTR"
INTR_ROOT="$TMP_ROOT/lavish-interrupted-root"; mkdir -p "$INTR_ROOT"; export INTR_ROOT
INTR_BIN=$(fm_fakebin "$TMP_ROOT/lavish-interrupted-stub")
cat > "$INTR_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
n=$(cat "$INTR_ROOT/count" 2>/dev/null || echo 0)
printf '%s\n' "$((n + 1))" > "$INTR_ROOT/count"
printf 'session:\n  status: ended\n  session_ended: true\n'
SH
chmod +x "$INTR_BIN/lavish-axi"
INTR_ART="$TMP_ROOT/interrupted-board.html"
printf '<h1>interrupted</h1>\n' > "$INTR_ART"
lavish_session "$INTR_ART"
intr_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$INTR_ART")
fm_test_track_procevent_home "$HINTR"
new_task_endpoint "$HINTR" worker-12
PATH="$INTR_BIN:$PATH" FM_HOME="$HINTR" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$INTR_ART" --for worker-12 >/dev/null
wait_capture "$HINTR" "$intr_id" \
  || fail "the terminal worker-owned round was never captured"
[ "$(cat "$INTR_ROOT/count" 2>/dev/null || echo 0)" = 1 ] \
  || fail "the terminal worker-owned round was not polled exactly once"
rm -f "$HINTR/state/procevent/$intr_id.source"
PATH="$INTR_BIN:$PATH" pe "$HINTR" reconcile >/dev/null 2>&1 || true
[ "$(cat "$INTR_ROOT/count" 2>/dev/null || echo 0)" = 1 ] \
  || fail "an interrupted conclude let the ended board be polled again"
if PATH="$INTR_BIN:$PATH" FM_HOME="$HINTR" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$INTR_ART" --for worker-12 \
  >/dev/null 2>"$INTR_ROOT/intr-arm.err"; then
  fail "an interrupted conclude let its owner re-arm the ended board"
fi
assert_contains "$(cat "$INTR_ROOT/intr-arm.err")" "terminal" \
  "the refusal did not say the round still owed a conclude is terminal"
intr_out=$(PATH="$INTR_BIN:$PATH" pe "$HINTR" handled "$intr_id" 1)
assert_contains "$intr_out" "handled: $intr_id 1" \
  "repeating the interrupted acknowledgement did not record it"
[ -f "$HINTR/state/procevent-inbox/$intr_id.1.handled" ] \
  || fail "the interrupted conclude was never finished by the repeated acknowledgement"
pass "an interrupted conclude leaves the ended board unpollable and finishes on retry"

# --- end-user-aligned regression: a failed re-arm keeps the last generation ---
# Re-arm publishes the next generation and acknowledges the round it replaces.
# When that acknowledgement cannot be recorded the whole re-arm has to be off,
# leaving the generation the board is actually running untouched.
HROLL="$TMP_ROOT/hrollback"; new_home "$HROLL"
ROLL_ROOT="$TMP_ROOT/lavish-rollback-root"; mkdir -p "$ROLL_ROOT"; export ROLL_ROOT
ROLL_BIN=$(fm_fakebin "$TMP_ROOT/lavish-rollback-stub")
cat > "$ROLL_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -eu
[ "${1-}" != --version ] || { printf '0.1.79\n'; exit 0; }
[ "${3-}" != --agent-reply ] || printf '%s\n' "$4" >> "$ROLL_ROOT/replies"
printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","another round","","message",""\n'
SH
chmod +x "$ROLL_BIN/lavish-axi"
ROLL_ART="$TMP_ROOT/rollback-board.html"
printf '<h1>rollback</h1>\n' > "$ROLL_ART"
lavish_session "$ROLL_ART"
roll_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$ROLL_ART")
fm_test_track_procevent_home "$HROLL"
new_task_endpoint "$HROLL" worker-8
printf 'reply from generation one\n' > "$ROLL_ROOT/reply1"
printf 'reply from generation two\n' > "$ROLL_ROOT/reply2"
PATH="$ROLL_BIN:$PATH" FM_HOME="$HROLL" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$ROLL_ART" --for worker-8 \
  --agent-reply-file "$ROLL_ROOT/reply1" >/dev/null
wait_for "$ROLL_ROOT/replies" \
  || fail "the first generation's reply never reached the board"
[ "$(grep -c 'generation one' "$ROLL_ROOT/replies" 2>/dev/null || true)" = 1 ] \
  || fail "the first generation's reply never reached the board"
# The reply is posted before the round is captured. Making the inbox read-only
# before the runner commits and exits would fail that capture instead of the
# re-arm's acknowledgement, leaving no round for the retried re-arm.
wait_capture "$HROLL" "$roll_id" \
  || fail "the first generation's round was never captured"
cp "$HROLL/state/procevent/$roll_id.source" "$ROLL_ROOT/generation-one.source"
chmod 0500 "$HROLL/state/procevent-inbox"
rollback_status=0
PATH="$ROLL_BIN:$PATH" FM_HOME="$HROLL" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$ROLL_ART" --for worker-8 \
  --agent-reply-file "$ROLL_ROOT/reply2" >/dev/null 2>&1 || rollback_status=$?
chmod 0700 "$HROLL/state/procevent-inbox"
[ "$rollback_status" -ne 0 ] \
  || fail "a re-arm that could not acknowledge its round still reported success"
cmp -s "$ROLL_ROOT/generation-one.source" "$HROLL/state/procevent/$roll_id.source" \
  || fail "a failed re-arm replaced the generation the board is still running"
[ ! -f "$HROLL/state/procevent-inbox/$roll_id.1.handled" ] \
  || fail "a failed re-arm still acknowledged the round it could not close"
PATH="$ROLL_BIN:$PATH" FM_HOME="$HROLL" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$ROLL_ART" --for worker-8 \
  --agent-reply-file "$ROLL_ROOT/reply2" >/dev/null
wait_for_lines "$ROLL_ROOT/replies" 2 \
  || fail "the retried re-arm did not hand the board its generation's reply exactly once"
[ "$(grep -c 'generation two' "$ROLL_ROOT/replies" 2>/dev/null || true)" = 1 ] \
  || fail "the retried re-arm did not hand the board its generation's reply exactly once"
pass "a re-arm that cannot acknowledge its round leaves the running generation alone"

# --- end-user-aligned regression: re-arm is acknowledgement, nothing else -----
# The board is armed once and re-armed only to acknowledge a captured round. A
# worker that re-arms while its listener is still waiting would replace the
# generation carrying the reply it already handed over, and that reply would be
# swept away without ever reaching the board.
HREARM="$TMP_ROOT/hrearm"; new_home "$HREARM"
REARM_ROOT="$TMP_ROOT/lavish-rearm-root"; mkdir -p "$REARM_ROOT"; export REARM_ROOT
REARM_BIN=$(fm_fakebin "$TMP_ROOT/lavish-rearm-stub")
cat > "$REARM_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -eu
[ "${1-}" != --version ] || { printf '0.1.79\n'; exit 0; }
[ "${3-}" != --agent-reply ] || printf '%s\n' "$4" >> "$REARM_ROOT/replies"
while [ ! -e "$REARM_ROOT/release" ]; do sleep 0.02; done
printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","one more round","","message",""\n'
SH
chmod +x "$REARM_BIN/lavish-axi"
REARM_ART="$TMP_ROOT/rearm-board.html"
printf '<h1>rearm</h1>\n' > "$REARM_ART"
lavish_session "$REARM_ART"
rearm_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$REARM_ART")
fm_test_track_procevent_home "$HREARM"
new_task_endpoint "$HREARM" worker-11
printf 'first generation reply\n' > "$REARM_ROOT/reply1"
printf 'second generation reply\n' > "$REARM_ROOT/reply2"
PATH="$REARM_BIN:$PATH" FM_HOME="$HREARM" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$REARM_ART" --for worker-11 \
  --agent-reply-file "$REARM_ROOT/reply1" >/dev/null
[ -e "$HREARM/state/procevent/$rearm_id.source" ] \
  || fail "the initial arm of a worker-owned board did not register it"
if PATH="$REARM_BIN:$PATH" FM_HOME="$HREARM" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$REARM_ART" --for worker-11 \
  --agent-reply-file "$REARM_ROOT/reply2" >/dev/null 2>"$REARM_ROOT/idle-rearm.err"; then
  fail "a worker re-armed its own board with no captured round to acknowledge"
fi
assert_contains "$(cat "$REARM_ROOT/idle-rearm.err")" "worker-11" \
  "the refused idle re-arm did not name the task that already holds the board"
touch "$REARM_ROOT/release"
PATH="$REARM_BIN:$PATH" pe "$HREARM" start "$rearm_id" >/dev/null 2>&1 || true
wait_for "$REARM_ROOT/replies" || fail "the listener never posted the reply it was armed with"
wait_for "$HREARM/state/procevent-inbox/$rearm_id.1.result" \
  || fail "the first worker-owned round never landed"
[ "$(grep -c 'first generation reply' "$REARM_ROOT/replies" 2>/dev/null || true)" = 1 ] \
  || fail "the refused idle re-arm cost the board the reply its listener was already carrying"
[ -f "$HREARM/state/procevent-inbox/$rearm_id.1.result" ] \
  || fail "the first worker-owned round never landed"
if PATH="$REARM_BIN:$PATH" FM_HOME="$HREARM" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$REARM_ART" --for worker-11 \
  --agent-reply-file "$REARM_ROOT/never-written" >/dev/null 2>&1; then
  fail "a re-arm carrying a nonexistent reply path was accepted"
fi
[ ! -f "$HREARM/state/procevent-inbox/$rearm_id.1.handled" ] \
  || fail "a re-arm refused over its reply path still acknowledged the open round"
PATH="$REARM_BIN:$PATH" FM_HOME="$HREARM" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$REARM_ART" --for worker-11 \
  --agent-reply-file "$REARM_ROOT/reply2" >/dev/null
[ -f "$HREARM/state/procevent-inbox/$rearm_id.1.handled" ] \
  || fail "re-arming over an open round did not acknowledge that round"
wait_for_lines "$REARM_ROOT/replies" 2 \
  || fail "the acknowledging re-arm did not hand the board its own generation's reply"
[ "$(grep -c 'second generation reply' "$REARM_ROOT/replies" 2>/dev/null || true)" = 1 ] \
  || fail "the acknowledging re-arm did not hand the board its own generation's reply"
pass "a worker-owned board is armed once and re-armed only to acknowledge an open round"

# The other half of the same contract, on the same real path: a close that
# carries what the captain actually said must still reach him. Same runner, same
# adapter, one different response shape.
HANSWER="$TMP_ROOT/hanswer"; new_home "$HANSWER"
ANSWER_BIN=$(fm_fakebin "$TMP_ROOT/lavish-answer-stub")
cat > "$ANSWER_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
# Stand-in for `lavish-axi poll <file>` on a real `Send & End`: the captain's
# own choice, delivered with session_ended.
printf 'session:\n  file: /answered.html\n  status: feedback\n  session_ended: true\n  ended_by: user\nprompts[1]{tag,text,prompt}:\n  "choice","Option B","Context data: {\\"question\\":\\"noop-check-routing\\",\\"answer\\":\\"b\\"}"\n'
SH
chmod +x "$ANSWER_BIN/lavish-axi"
ANSWER_ART="$TMP_ROOT/answered-board.html"
printf '<h1>answered</h1>\n' > "$ANSWER_ART"
lavish_session "$ANSWER_ART"
answer_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$ANSWER_ART")
fm_test_track_procevent_home "$HANSWER"
PATH="$ANSWER_BIN:$PATH" FM_HOME="$HANSWER" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$ANSWER_ART" >/dev/null
PATH="$ANSWER_BIN:$PATH" pe "$HANSWER" reconcile >/dev/null
wait_for "$HANSWER/state/.wake-queue" \
  || fail "a board close carrying the captain's real answer produced no wake"
assert_contains "$(wake_payloads "$HANSWER")" "procevent lavish $answer_id 1" \
  "a real board answer still reaches the captain"
[ ! -f "$HANSWER/state/procevent-inbox/$answer_id.1.handled" ] \
  || fail "a real board answer was recorded handled without ever being handled"
pass "a board close carrying the captain's real answer is still announced"

# --- end-user-aligned regression: a transient poll interruption is not news ---
# The dogfood defect: a live board listener can answer with exactly
#     error: Lavish Editor poll response was interrupted
#     code: SERVER_ERROR
# while the board's marks remain available. Firstmate registered raw poll output,
# so the generic runner captured that transient response and woke the whole fleet
# over what is really an internal retry. Every scenario below runs through the
# adapter's own arm command and the real runner, so registration, capture, and
# publication are exercised for real.
LAVISH_SCRIPTED_BIN=$(fm_fakebin "$TMP_ROOT/lavish-scripted-stub")
cat > "$LAVISH_SCRIPTED_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
# Stand-in for `lavish-axi poll <file>`, scripted per scenario: LAVISH_SCRIPT
# names the response for each successive poll, one word per poll, and its last
# word repeats forever. `interrupt` is the exact transient response the server
# returns while the board's marks stay available. LAVISH_TIMES, when set,
# collects the monotonic time each poll began.
[ "${1-}" != --version ] || { printf '0.1.79\n'; exit 0; }
[ -z "${LAVISH_TIMES-}" ] \
  || perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'printf "%.6f\n", clock_gettime(CLOCK_MONOTONIC)' >> "$LAVISH_TIMES"
n=$(cat "$LAVISH_COUNT" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s\n' "$n" > "$LAVISH_COUNT"
for arg in "$@"; do
  case "$arg" in
    --agent-reply) ;;
    --*)
      printf 'error: unknown option %s\ncode: VALIDATION_ERROR\n' "$arg" >&2
      exit 2
      ;;
  esac
done
if [ -n "${LAVISH_REPLY_LOG-}" ] && [ "${1-}" = poll ] && [ "${3-}" = --agent-reply ]; then
  printf '%s\n' "$4" >> "$LAVISH_REPLY_LOG"
fi
read -r -a plan <<< "$LAVISH_SCRIPT"
i=$((n - 1))
[ "$i" -ge "${#plan[@]}" ] && i=$((${#plan[@]} - 1))
case "${plan[$i]}" in
  interrupt)
    printf 'error: Lavish Editor poll response was interrupted\ncode: SERVER_ERROR\n'; exit 1 ;;
  near-interrupt)
    printf 'error: Lavish Editor poll response was interrupted \ncode: SERVER_ERROR\n'; exit 1 ;;
  interrupt-help)
    # The exact bytes lavish-axi 0.1.79 prints when its server restarts under a poll.
    printf 'error: Lavish Editor poll response was interrupted\ncode: SERVER_ERROR\n'
    printf '%s%s%s\n' 'help[2]: Run `lavish-axi server --verbose` or inspect `~/.lavish-axi/server.log`' \
      ' (`LAVISH_AXI_STATE_DIR/server.log` when set) for server startup or crash diagnostics,' \
      'Re-run the last `lavish-axi poll <html-file>` command after the server is healthy'
    exit 1 ;;
  interrupt-other-help)
    printf 'error: Lavish Editor poll response was interrupted\ncode: SERVER_ERROR\nhelp[1]: Restore the session store from backup\n'; exit 1 ;;
  start-race)
    # The exact bytes lavish-axi 0.1.79 prints when another poll won the race to
    # auto-start the restarted server on this poll's port.
    printf 'error: Lavish Editor server did not start\ncode: SERVER_ERROR\n'
    printf 'help[1]: Run `lavish-axi server --port %s` to inspect server startup\n' "$LAVISH_AXI_PORT"
    exit 1 ;;
  start-other-port)
    printf 'error: Lavish Editor server did not start\ncode: SERVER_ERROR\n'
    printf 'help[1]: Run `lavish-axi server --port %s` to inspect server startup\n' "1$LAVISH_AXI_PORT"
    exit 1 ;;
  killed)
    kill -TERM $$ ;;
  other-server-error)
    printf 'error: Lavish Editor session store is unavailable\ncode: SERVER_ERROR\n'; exit 1 ;;
  no-start)
    # What the real client prints when its 500 ms health probe gives up on a
    # server that is still alive: it cannot start a second one on the same port.
    printf 'error: Lavish Editor server did not start\ncode: SERVER_ERROR\nhelp[1]: Run `lavish-axi server --port %s` to inspect server startup\n' "$LAVISH_AXI_PORT"; exit 1 ;;
  no-start-short)
    printf 'error: Lavish Editor server did not start\ncode: SERVER_ERROR\n'; exit 1 ;;
  no-start-other-port)
    printf 'error: Lavish Editor server did not start\ncode: SERVER_ERROR\nhelp[1]: Run `lavish-axi server --port %s` to inspect server startup\n' "$((LAVISH_AXI_PORT + 1))"; exit 1 ;;
  feedback)
    printf 'session:\n  file: /board.html\n  status: feedback\n  session_ended: true\n  ended_by: user\nfeedback[1]{text}:\n  ship it\n' ;;
  stream)
    printf 'x%.0s' {1..4096}
    printf 'ready\n' > "$LAVISH_STREAM_READY"
    while [ ! -e "$LAVISH_STREAM_RELEASE" ]; do sleep 0.05; done
    printf '\n' ;;
esac
SH
chmod +x "$LAVISH_SCRIPTED_BIN/lavish-axi"
export LAVISH_COUNT LAVISH_SCRIPT

DEFAULT_RATE_ART="$TMP_ROOT/default-rate-board.html"
printf '<h1>default rate</h1>\n' > "$DEFAULT_RATE_ART"
lavish_session "$DEFAULT_RATE_ART"
DEFAULT_RATE_COUNT="$TMP_ROOT/default-rate-count"
DEFAULT_RATE_TIMES="$TMP_ROOT/default-rate-times"
# Initial scheduling can be arbitrarily late; it does not buy credit for later
# retries. Observe three real poll starts within the existing progress bound,
# then require the shipped minimum between EVERY neighboring pair.
PATH="$LAVISH_SCRIPTED_BIN:$PATH" LAVISH_COUNT="$DEFAULT_RATE_COUNT" LAVISH_SCRIPT=interrupt \
  LAVISH_TIMES="$DEFAULT_RATE_TIMES" FM_LAVISH_POLL_RETRY_DELAY='' \
  "$ROOT/bin/fm-procevent-lavish.sh" poll "$DEFAULT_RATE_ART" >/dev/null 2>&1 &
DEFAULT_RATE_PID=$!
default_rate_progress=0
fm_test_wait_until --while-alive "$DEFAULT_RATE_PID" --progress-file "$DEFAULT_RATE_TIMES" \
  -- lines_at_least "$DEFAULT_RATE_TIMES" 3 && default_rate_progress=1
kill -TERM "$DEFAULT_RATE_PID" 2>/dev/null || true
wait "$DEFAULT_RATE_PID" 2>/dev/null || true
[ "$default_rate_progress" -eq 1 ] \
  || fail "the default poll governor stopped an instantly returning source from making progress"
early_poll=$(perl -e '
  my $delay = shift @ARGV;
  my @starts = <>;
  for my $k (1 .. $#starts) {
    my $gap = $starts[$k] - $starts[$k - 1];
    if ($gap < $delay) { printf "%d after %.6fs", $k + 1, $gap; last }
  }
' 5 "$DEFAULT_RATE_TIMES")
[ -z "$early_poll" ] \
  || fail "the shipped poll governor started poll $early_poll, inside its 5s neighboring-poll minimum"
pass "the shipped poll governor bounds an instantly returning source"

# A bounded test override keeps the retry policy's real bound under test without
# making the suite wait out the production delay.
export FM_LAVISH_POLL_RETRY_DELAY=1

# Two interruptions, then the captain's real feedback: the retries are silent and
# only the feedback becomes a captured result and a check wake.
HRETRY="$TMP_ROOT/hretry"; new_home "$HRETRY"
RETRY_ART="$TMP_ROOT/retry-board.html"
printf '<h1>retry</h1>\n' > "$RETRY_ART"
lavish_session "$RETRY_ART"
retry_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$RETRY_ART")
fm_test_track_procevent_home "$HRETRY"
LAVISH_COUNT="$TMP_ROOT/retry-count"; LAVISH_SCRIPT="interrupt interrupt feedback"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HRETRY" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$RETRY_ART" >/dev/null
PATH="$LAVISH_SCRIPTED_BIN:$PATH" pe "$HRETRY" reconcile >/dev/null
wait_for "$HRETRY/state/.wake-queue" || fail "feedback after interrupted polls produced no wake"
[ "$(cat "$LAVISH_COUNT")" = 3 ] \
  || fail "the interrupted listener was polled $(cat "$LAVISH_COUNT") times, not the two quiet retries plus the delivering poll"
[ "$(count_results "$HRETRY" "$retry_id")" = 1 ] \
  || fail "a retried interruption produced $(count_results "$HRETRY" "$retry_id") captured results instead of one"
[ "$(wake_payloads "$HRETRY" | sort -u | grep -c .)" = 1 ] \
  || fail "a retried interruption woke the fleet: $(wake_payloads "$HRETRY" | sort -u)"
assert_contains "$(wake_payloads "$HRETRY")" "procevent lavish $retry_id 1" \
  "feedback arriving after quiet retries is captured and announced"
assert_grep 'ship it' "$(first_result "$HRETRY" "$retry_id")" \
  "the announced result is the captain's feedback, not the interruption"
pass "a transient Lavish poll interruption is retried quietly and never announced"

# --- end-user-aligned regression: a Lavish server restart keeps every listener ---
# Seen live on lavish-axi 0.1.79: restarting the Lavish server made every armed
# board's poll return the interruption followed by a generated help footer. That
# form was captured as an `unknown` result, relisten refused it, and every board
# sat unowned until the next turn-end reconcile. The same runner must instead
# retry it quietly and still capture the captain's answer, with no reconcile.
HRESTART="$TMP_ROOT/hrestart"; new_home "$HRESTART"
RESTART_ART="$TMP_ROOT/restart-board.html"
printf '<h1>restart</h1>\n' > "$RESTART_ART"
lavish_session "$RESTART_ART"
restart_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$RESTART_ART")
fm_test_track_procevent_home "$HRESTART"
LAVISH_COUNT="$TMP_ROOT/restart-count"; LAVISH_SCRIPT="interrupt-help interrupt-help feedback"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HRESTART" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$RESTART_ART" >/dev/null
wait_capture "$HRESTART" "$restart_id" \
  || fail "the listener stopped on a server-restart interruption instead of retrying it"
[ "$(cat "$LAVISH_COUNT")" = 3 ] \
  || fail "the server-restart interruption was polled $(cat "$LAVISH_COUNT") times, not two quiet retries plus the delivering poll"
[ "$(count_results "$HRESTART" "$restart_id")" = 1 ] \
  || fail "a server-restart interruption produced $(count_results "$HRESTART" "$restart_id") captured results instead of one"
assert_grep 'ship it' "$(first_result "$HRESTART" "$restart_id")" \
  "the captured result after a server restart is the captain's answer"
wait_for "$HRESTART/state/.wake-queue" || fail "the answer after a server restart produced no wake"
assert_contains "$(wake_payloads "$HRESTART")" "procevent lavish $restart_id 1" \
  "the answer after a server restart is announced"
pass "a lavish-axi 0.1.79 server-restart interruption is retried quietly by the same listener"

# Only that exact generated footer belongs to the interruption: any other help
# text after the same two lines is a genuine error and surfaces on its first poll.
HOTHERHELP="$TMP_ROOT/hotherhelp"; new_home "$HOTHERHELP"
OTHERHELP_ART="$TMP_ROOT/other-help-board.html"
printf '<h1>other help</h1>\n' > "$OTHERHELP_ART"
lavish_session "$OTHERHELP_ART"
otherhelp_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$OTHERHELP_ART")
fm_test_track_procevent_home "$HOTHERHELP"
LAVISH_COUNT="$TMP_ROOT/other-help-count"; LAVISH_SCRIPT="interrupt-other-help feedback"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HOTHERHELP" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$OTHERHELP_ART" >/dev/null
wait_capture "$HOTHERHELP" "$otherhelp_id" \
  || fail "an interruption with unfamiliar help text was not captured"
[ "$(cat "$LAVISH_COUNT")" = 1 ] \
  || fail "an interruption with unfamiliar help text was retried instead of surfacing on its first poll"
assert_grep 'Restore the session store from backup' "$(first_result "$HOTHERHELP" "$otherhelp_id")" \
  "an interruption with unfamiliar help text is captured verbatim"
wait_for "$HOTHERHELP/state/.wake-queue" \
  || fail "an interruption with unfamiliar help text produced no wake"
assert_contains "$(wake_payloads "$HOTHERHELP")" "procevent lavish $otherhelp_id 1" \
  "an interruption with unfamiliar help text is announced"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HOTHERHELP" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$OTHERHELP_ART" >/dev/null
pass "only the exact generated help footer joins the quiet retry; other help text still surfaces"

# --- end-user-aligned regression: a restart's auto-start race keeps listeners ---
# Seen live on lavish-axi 0.1.79: after a server restart, the listeners' retried
# polls raced to auto-start that server, and each loser printed "server did not
# start" for the board's own port. That was captured as `unknown`, relisten
# refused it, and those boards sat unowned until reconcile. The same runner must
# retry it quietly and still capture the answer, with no reconcile. The same
# response for any other port is not this board's restart and still surfaces.
HSTARTRACE="$TMP_ROOT/hstartrace"; new_home "$HSTARTRACE"
STARTRACE_ART="$TMP_ROOT/start-race-board.html"
printf '<h1>start race</h1>\n' > "$STARTRACE_ART"
lavish_session "$STARTRACE_ART"
startrace_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$STARTRACE_ART")
fm_test_track_procevent_home "$HSTARTRACE"
LAVISH_COUNT="$TMP_ROOT/start-race-count"; LAVISH_SCRIPT="interrupt-help start-race feedback"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HSTARTRACE" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$STARTRACE_ART" >/dev/null
wait_capture "$HSTARTRACE" "$startrace_id" \
  || fail "the listener stopped on a lost auto-start race instead of retrying it"
[ "$(cat "$LAVISH_COUNT")" = 3 ] \
  || fail "the lost auto-start race was polled $(cat "$LAVISH_COUNT") times, not two quiet retries plus the delivering poll"
[ "$(count_results "$HSTARTRACE" "$startrace_id")" = 1 ] \
  || fail "a lost auto-start race produced $(count_results "$HSTARTRACE" "$startrace_id") captured results instead of one"
assert_grep 'ship it' "$(first_result "$HSTARTRACE" "$startrace_id")" \
  "the captured result after a lost auto-start race is the captain's answer"
pass "a lavish-axi 0.1.79 lost auto-start race after a restart is retried quietly by the same listener"

HOTHERPORT="$TMP_ROOT/hotherport"; new_home "$HOTHERPORT"
OTHERPORT_ART="$TMP_ROOT/other-port-board.html"
printf '<h1>other port</h1>\n' > "$OTHERPORT_ART"
lavish_session "$OTHERPORT_ART"
otherport_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$OTHERPORT_ART")
fm_test_track_procevent_home "$HOTHERPORT"
LAVISH_COUNT="$TMP_ROOT/other-port-count"; LAVISH_SCRIPT="start-other-port feedback"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HOTHERPORT" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$OTHERPORT_ART" >/dev/null
wait_capture "$HOTHERPORT" "$otherport_id" \
  || fail "a server start failure for another port was not captured"
[ "$(cat "$LAVISH_COUNT")" = 1 ] \
  || fail "a server start failure for another port was retried instead of surfacing on its first poll"
assert_grep 'server did not start' "$(first_result "$HOTHERPORT" "$otherport_id")" \
  "a server start failure for another port is captured verbatim"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HOTHERPORT" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$OTHERPORT_ART" >/dev/null
pass "only a start failure naming this poll's own port joins the quiet retry"

# --- end-user-aligned regression: a killed blocking poll keeps its listener ---
# Seen live: a signal to the blocking `lavish-axi poll` child, with nothing
# printed, left the board unowned until the next turn-end reconcile. Lavish keeps
# the feedback queued, so the same runner must poll again and capture the answer
# with no reconcile.
HKILLED="$TMP_ROOT/hkilled"; new_home "$HKILLED"
KILLED_ART="$TMP_ROOT/killed-board.html"
printf '<h1>killed</h1>\n' > "$KILLED_ART"
lavish_session "$KILLED_ART"
killed_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$KILLED_ART")
fm_test_track_procevent_home "$HKILLED"
LAVISH_COUNT="$TMP_ROOT/killed-count"; LAVISH_SCRIPT="killed feedback"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HKILLED" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$KILLED_ART" >/dev/null
wait_capture "$HKILLED" "$killed_id" \
  || fail "the listener stopped after its poll child was killed instead of polling again"
[ "$(cat "$LAVISH_COUNT")" = 2 ] \
  || fail "the killed poll was followed by $(cat "$LAVISH_COUNT") polls, not the one killed plus the delivering poll"
[ "$(count_results "$HKILLED" "$killed_id")" = 1 ] \
  || fail "a killed poll produced $(count_results "$HKILLED" "$killed_id") captured results instead of one"
assert_grep 'ship it' "$(first_result "$HKILLED" "$killed_id")" \
  "the captured result after a killed poll is the captain's answer"
pass "a blocking poll killed before it printed anything is followed by a new poll from the same listener"

# --- end-user-aligned regression: a retried poll does not resubmit the reply ---
# The worker hands its round reply to the adapter once. When the first poll of
# that round comes back as the transient interruption, the adapter's own quiet
# retries must keep polling WITHOUT the reply, or the board receives the same
# worker message once per retry.
HREPLY="$TMP_ROOT/hreply"; new_home "$HREPLY"
REPLY_ART="$TMP_ROOT/reply-retry-board.html"
printf '<h1>reply retry</h1>\n' > "$REPLY_ART"
lavish_session "$REPLY_ART"
fm_test_track_procevent_home "$HREPLY"
new_task_endpoint "$HREPLY" worker-9
printf 'applied round one\n' > "$TMP_ROOT/reply-retry.txt"
LAVISH_REPLY_LOG="$TMP_ROOT/reply-retry-log"; export LAVISH_REPLY_LOG
LAVISH_COUNT="$TMP_ROOT/reply-retry-count"; LAVISH_SCRIPT="interrupt interrupt feedback"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HREPLY" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$REPLY_ART" --for worker-9 \
  --agent-reply-file "$TMP_ROOT/reply-retry.txt" >/dev/null
wait_for "$HREPLY/state/worker-9.inbox/001.msg" \
  || fail "the round that delivered after quiet retries did not reach the worker inbox"
[ "$(cat "$LAVISH_COUNT")" = 3 ] \
  || fail "the reply-carrying listener was polled $(cat "$LAVISH_COUNT") times, not the two quiet retries plus the delivering poll"
[ "$(grep -c 'applied round one' "$LAVISH_REPLY_LOG" 2>/dev/null || true)" = 1 ] \
  || fail "the staged worker reply reached the board $(grep -c 'applied round one' "$LAVISH_REPLY_LOG" 2>/dev/null || true) times across the adapter's internal retries"
[ -f "$HREPLY/state/worker-9.inbox/001.msg" ] \
  || fail "the round that delivered after quiet retries did not reach the worker inbox"
unset LAVISH_REPLY_LOG
pass "a staged worker reply is handed to the board once across quiet poll retries"

# The other side of the same best-effort contract: posting a reply is allowed to
# lose it, so a listener that starts with no staged reply - because a crash
# consumed it, or because the round simply carries none - must still poll the
# board, with no reply and no refusal.
MISSING_REPLY_COUNT="$TMP_ROOT/missing-reply-count"
MISSING_REPLY_LOG="$TMP_ROOT/missing-reply-log"
missing_reply_status=0
PATH="$LAVISH_SCRIPTED_BIN:$PATH" LAVISH_COUNT="$MISSING_REPLY_COUNT" LAVISH_SCRIPT=feedback \
  LAVISH_REPLY_LOG="$MISSING_REPLY_LOG" \
  "$ROOT/bin/fm-procevent-lavish.sh" poll "$REPLY_ART" \
  --agent-reply-file "$TMP_ROOT/never-staged-reply" >/dev/null 2>&1 || missing_reply_status=$?
[ "$missing_reply_status" -eq 0 ] \
  || fail "a listener whose staged reply was gone refused to poll (status $missing_reply_status)"
[ "$(cat "$MISSING_REPLY_COUNT" 2>/dev/null || echo 0)" = 1 ] \
  || fail "a listener whose staged reply was gone never polled the board"
[ ! -s "$MISSING_REPLY_LOG" ] \
  || fail "a listener whose staged reply was gone still posted something: $(cat "$MISSING_REPLY_LOG")"
pass "a listener whose staged reply is gone polls the board without one"

# The accepted loss window is consuming-to-calling and nothing wider: a listener
# that never reaches the board at all must leave the staged reply for the next
# one. A malformed retry-delay override is one of the ordinary setup refusals
# that used to happen after the reply had already been consumed.
SETUP_GUARD_REPLY="$TMP_ROOT/setup-guard-reply"
SETUP_GUARD_COUNT="$TMP_ROOT/setup-guard-count"
printf 'kept for the next listener\n' > "$SETUP_GUARD_REPLY"
setup_guard_status=0
PATH="$LAVISH_SCRIPTED_BIN:$PATH" LAVISH_COUNT="$SETUP_GUARD_COUNT" LAVISH_SCRIPT=feedback \
  FM_LAVISH_POLL_RETRY_DELAY=not-a-number \
  "$ROOT/bin/fm-procevent-lavish.sh" poll "$REPLY_ART" \
  --agent-reply-file "$SETUP_GUARD_REPLY" >/dev/null 2>&1 || setup_guard_status=$?
[ "$setup_guard_status" -ne 0 ] \
  || fail "a malformed retry delay did not stop the listener before it polled"
[ "$(cat "$SETUP_GUARD_COUNT" 2>/dev/null || echo 0)" = 0 ] \
  || fail "a listener that refused its setup still reached the board"
[ -f "$SETUP_GUARD_REPLY" ] \
  || fail "a listener that never reached the board consumed its staged reply anyway"
pass "a listener that refuses its own setup leaves the staged reply for the next one"

# The board itself is part of that setup: an artifact that vanished between the
# re-arm and the listener's launch cannot be polled at all, so the reply it was
# carrying has to survive for the listener that polls the next one.
GONE_ART="$TMP_ROOT/artifact-gone-board.html"
GONE_REPLY="$TMP_ROOT/artifact-gone-reply"
GONE_COUNT="$TMP_ROOT/artifact-gone-count"
printf '<h1>gone</h1>\n' > "$GONE_ART"
lavish_session "$GONE_ART"
printf 'owed to the next listener\n' > "$GONE_REPLY"
rm -f "$GONE_ART"
gone_status=0
PATH="$LAVISH_SCRIPTED_BIN:$PATH" LAVISH_COUNT="$GONE_COUNT" LAVISH_SCRIPT=feedback \
  "$ROOT/bin/fm-procevent-lavish.sh" poll "$GONE_ART" \
  --agent-reply-file "$GONE_REPLY" >/dev/null 2>&1 || gone_status=$?
[ "$gone_status" -ne 0 ] \
  || fail "a listener whose artifact vanished reported a successful poll"
[ "$(cat "$GONE_COUNT" 2>/dev/null || echo 0)" = 0 ] \
  || fail "a listener whose artifact vanished still reached the board"
[ -f "$GONE_REPLY" ] \
  || fail "a listener whose artifact vanished consumed its staged reply anyway"
pass "a listener whose artifact vanished leaves the staged reply for the next one"

# Exhaustion is news: after the bounded retries the same exact response is
# captured and announced normally rather than being swallowed forever.
HEXH="$TMP_ROOT/hexh"; new_home "$HEXH"
EXH_ART="$TMP_ROOT/exhaust-board.html"
printf '<h1>exhaust</h1>\n' > "$EXH_ART"
lavish_session "$EXH_ART"
exh_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$EXH_ART")
fm_test_track_procevent_home "$HEXH"
LAVISH_COUNT="$TMP_ROOT/exhaust-count"; LAVISH_SCRIPT="interrupt"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HEXH" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$EXH_ART" >/dev/null
wait_capture "$HEXH" "$exh_id" \
  || fail "exhaustion produced no captured result"
[ "$(cat "$LAVISH_COUNT")" = 13 ] \
  || fail "the retry bound polled $(cat "$LAVISH_COUNT") times, not the first poll plus 12 bounded retries"
[ "$(count_results "$HEXH" "$exh_id")" = 1 ] \
  || fail "exhaustion produced $(count_results "$HEXH" "$exh_id") captured results instead of one"
wait_for "$HEXH/state/.wake-queue" \
  || fail "the interruption that survives the bound produced no wake"
assert_contains "$(wake_payloads "$HEXH")" "procevent lavish $exh_id 1" \
  "the interruption that survives the bound is announced normally"
assert_grep 'poll response was interrupted' "$(first_result "$HEXH" "$exh_id")" \
  "the announced result is the exact interruption the server returned"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HEXH" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$EXH_ART" >/dev/null
pass "an interruption that outlives the bounded retries is captured and announced"

# A different SERVER_ERROR is a genuine error, never a retry: no fail-open drift
# from the one exact transient response this adapter owns.
HOTHER="$TMP_ROOT/hother"; new_home "$HOTHER"
OTHER_ART="$TMP_ROOT/other-board.html"
printf '<h1>other</h1>\n' > "$OTHER_ART"
lavish_session "$OTHER_ART"
other_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$OTHER_ART")
fm_test_track_procevent_home "$HOTHER"
LAVISH_COUNT="$TMP_ROOT/other-count"; LAVISH_SCRIPT="other-server-error"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HOTHER" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$OTHER_ART" >/dev/null
wait_for "$HOTHER/state/.wake-queue" \
  || fail "an unrelated SERVER_ERROR is captured and announced immediately"
[ "$(cat "$LAVISH_COUNT")" = 1 ] \
  || fail "an unrelated SERVER_ERROR was retried $(cat "$LAVISH_COUNT") times instead of surfacing at once"
assert_contains "$(wake_payloads "$HOTHER")" "procevent lavish $other_id 1" \
  "an unrelated SERVER_ERROR is captured and announced immediately"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HOTHER" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$OTHER_ART" >/dev/null
pass "only the exact interruption is retried; an unrelated SERVER_ERROR still surfaces"
unset FM_LAVISH_POLL_RETRY_DELAY

# A whitespace variant is not the exact transient response and must surface on
# the first poll instead of drifting into the quiet retry policy.
HNEAR="$TMP_ROOT/hnear"; new_home "$HNEAR"
NEAR_ART="$TMP_ROOT/near-board.html"
printf '<h1>near</h1>\n' > "$NEAR_ART"
lavish_session "$NEAR_ART"
near_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$NEAR_ART")
fm_test_track_procevent_home "$HNEAR"
LAVISH_COUNT="$TMP_ROOT/near-count"; LAVISH_SCRIPT="near-interrupt feedback"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HNEAR" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$NEAR_ART" >/dev/null
wait_for "$HNEAR/state/.wake-queue" \
  || fail "a whitespace variant of the interruption is captured and announced immediately"
[ "$(cat "$LAVISH_COUNT")" = 1 ] \
  || fail "a near-match interruption was retried instead of surfacing on its first poll"
assert_contains "$(wake_payloads "$HNEAR")" "procevent lavish $near_id 1" \
  "a whitespace variant of the interruption is captured and announced immediately"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HNEAR" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$NEAR_ART" >/dev/null
pass "only the exact interruption forms enter the quiet retry policy"

# --- end-user-aligned regression: a slow but live server is not "did not start" ---
# The 2026-10-10 defect: lavish-axi decides no server runs when GET /health takes
# longer than its fixed 500 ms, tries to start a second one, and prints
#     error: Lavish Editor server did not start
#     code: SERVER_ERROR
# Every armed listener captured that response and woke the fleet about every six
# minutes while the server was alive. The stand-in server below answers
# /health, as lavish-axi's own does, but slower than that 500 ms.
SLOW_HEALTH="$TMP_ROOT/slow-health-server.pl"
cat > "$SLOW_HEALTH" <<'PL'
use strict;
use warnings;
use IO::Select;
use IO::Socket::IP;
use Time::HiRes qw(sleep time);
my ($portfile, $delay, $pidfile) = @ARGV;
my $server = IO::Socket::IP->new(LocalHost => "127.0.0.1", LocalPort => 0, Listen => 16, ReuseAddr => 1)
  or die "listen: $!";
open my $out, ">", "$portfile.tmp" or die $!;
print $out $server->sockport, "\n";
close $out;
rename "$portfile.tmp", $portfile or die $!;
my $select = IO::Select->new($server);
my $end = time + ($ENV{FM_TEST_STUB_MAX_BLOCK_SECONDS} || 120);
while (time < $end) {
  $select->can_read(0.5) or next;
  my $client = $server->accept or next;
  my ($request, $chunk) = ("", "");
  while ($request !~ /\r\n\r\n/ && sysread($client, $chunk, 4096)) { $request .= $chunk; }
  sleep $delay;
  my $body = '{"ok":true,"app":"lavish-axi","version":"0.1.79"}';
  syswrite $client, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " . length($body) . "\r\nConnection: close\r\n\r\n$body";
  close $client;
}
PL
# Start the slow server; its port lands in SLOW_PORT.
start_slow_health_server() {  # <name> <seconds-per-answer>
  local portfile="$TMP_ROOT/$1.port" pidfile="$TMP_ROOT/$1.process"
  rm -f "$portfile"
  perl "$SLOW_HEALTH" "$portfile" "$2" "$pidfile" >/dev/null 2>&1 &
  fm_test_record_process "$pidfile" "$!" || fail "could not record the slow health server"
  fm_test_track_process "$pidfile" "slow-health-server.pl"
  wait_for "$portfile" || fail "the slow health server never started"
  SLOW_PORT=$(cat "$portfile")
}
# A port nothing listens on: a server that is truly gone.
closed_port() {
  perl -MIO::Socket::IP -e '
    my $s = IO::Socket::IP->new(LocalHost => "127.0.0.1", LocalPort => 0, Listen => 1) or die;
    print $s->sockport, "\n";'
}

start_slow_health_server slow-answers 0.8
SLOW_ANSWERS_PORT=$SLOW_PORT
unavailable_status() {  # <home> <source-id>: the number of captured results and wakes, for failure text
  printf 'results=%s wakes=%s' "$(count_results "$1" "$2")" "$(wake_payloads "$1" | sort -u | grep -c . || true)"
}

# A live server that answers every probe, just slowly: the failures are retried
# quietly, in both response shapes, and the captain's real answer is delivered.
HSLOW="$TMP_ROOT/hslow"; new_home "$HSLOW"
SLOW_ART="$TMP_ROOT/slow-board.html"
printf '<h1>slow</h1>\n' > "$SLOW_ART"
lavish_session "$SLOW_ART" "http://127.0.0.1:$SLOW_ANSWERS_PORT/session/0123456789abcdef"
slow_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$SLOW_ART")
fm_test_track_procevent_home "$HSLOW"
LAVISH_COUNT="$TMP_ROOT/slow-count"; LAVISH_SCRIPT="no-start no-start-short no-start feedback"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HSLOW" \
  FM_LAVISH_POLL_RETRY_DELAY=1 FM_LAVISH_START_RETRY_CAP=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$SLOW_ART" >/dev/null
PATH="$LAVISH_SCRIPTED_BIN:$PATH" pe "$HSLOW" reconcile >/dev/null
wait_for "$HSLOW/state/.wake-queue" || fail "feedback after slow-server failures produced no wake"
[ "$(cat "$LAVISH_COUNT")" = 4 ] \
  || fail "the slow-server listener was polled $(cat "$LAVISH_COUNT") times, not the three quiet retries plus the delivering poll"
[ "$(count_results "$HSLOW" "$slow_id")" = 1 ] \
  || fail "a slow-server failure produced $(count_results "$HSLOW" "$slow_id") captured results instead of one"
[ "$(wake_payloads "$HSLOW" | sort -u | grep -c .)" = 1 ] \
  || fail "a slow-server failure woke the fleet before the answer: $(wake_payloads "$HSLOW" | sort -u)"
assert_contains "$(wake_payloads "$HSLOW")" "procevent lavish $slow_id 1" \
  "feedback arriving after slow-server failures is captured and announced"
assert_grep 'ship it' "$(first_result "$HSLOW" "$slow_id")" \
  "the announced result is the captain's feedback, not the start failure"
pass "a live but slow Lavish server's start failure is retried quietly and a real answer still arrives"

# The same live server that never recovers: after the bound the response is
# captured and announced once, not swallowed forever.
HSLOWX="$TMP_ROOT/hslowx"; new_home "$HSLOWX"
SLOWX_ART="$TMP_ROOT/slow-exhaust-board.html"
printf '<h1>slow exhaust</h1>\n' > "$SLOWX_ART"
lavish_session "$SLOWX_ART" "http://127.0.0.1:$SLOW_ANSWERS_PORT/session/0123456789abcdef"
slowx_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$SLOWX_ART")
fm_test_track_procevent_home "$HSLOWX"
LAVISH_COUNT="$TMP_ROOT/slow-exhaust-count"; LAVISH_SCRIPT="no-start"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HSLOWX" \
  FM_LAVISH_POLL_RETRY_DELAY=1 FM_LAVISH_START_RETRY_CAP=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$SLOWX_ART" >/dev/null
wait_capture "$HSLOWX" "$slowx_id" \
  || fail "a slow server that never recovers produced no captured result"
[ "$(cat "$LAVISH_COUNT")" = 16 ] \
  || fail "the start-failure bound polled $(cat "$LAVISH_COUNT") times, not the first poll plus 15 bounded retries"
[ "$(count_results "$HSLOWX" "$slowx_id")" = 1 ] \
  || fail "a slow server that never recovers produced $(unavailable_status "$HSLOWX" "$slowx_id")"
wait_for "$HSLOWX/state/.wake-queue" || fail "the start failure that outlived the bound produced no wake"
[ "$(wake_payloads "$HSLOWX" | sort -u | grep -c .)" = 1 ] \
  || fail "the start failure that outlived the bound woke more than once: $(wake_payloads "$HSLOWX" | sort -u)"
assert_grep 'Lavish Editor server did not start' "$(first_result "$HSLOWX" "$slowx_id")" \
  "the announced result is the exact start failure the client returned"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HSLOWX" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$SLOWX_ART" >/dev/null
pass "a start failure that outlives the bounded retries is captured and announced once"

# A server that is truly gone is not retried for the full bound: it is announced
# once after a few health probes in a row go unanswered.
HGONE="$TMP_ROOT/hgone"; new_home "$HGONE"
GONE_PORT_ART="$TMP_ROOT/gone-server-board.html"
printf '<h1>gone server</h1>\n' > "$GONE_PORT_ART"
lavish_session "$GONE_PORT_ART" "http://127.0.0.1:$(closed_port)/session/0123456789abcdef"
gone_port_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$GONE_PORT_ART")
fm_test_track_procevent_home "$HGONE"
LAVISH_COUNT="$TMP_ROOT/gone-server-count"; LAVISH_SCRIPT="no-start"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HGONE" \
  FM_LAVISH_POLL_RETRY_DELAY=1 FM_LAVISH_START_RETRY_CAP=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$GONE_PORT_ART" >/dev/null
wait_capture "$HGONE" "$gone_port_id" \
  || fail "a server that is truly gone produced no captured result"
[ "$(cat "$LAVISH_COUNT")" = 3 ] \
  || fail "a gone server was polled $(cat "$LAVISH_COUNT") times, not three unanswered health probes"
[ "$(count_results "$HGONE" "$gone_port_id")" = 1 ] \
  || fail "a gone server produced $(unavailable_status "$HGONE" "$gone_port_id")"
wait_for "$HGONE/state/.wake-queue" || fail "a server that is truly gone produced no wake"
[ "$(wake_payloads "$HGONE" | sort -u | grep -c .)" = 1 ] \
  || fail "a gone server woke more than once: $(wake_payloads "$HGONE" | sort -u)"
assert_grep 'Lavish Editor server did not start' "$(first_result "$HGONE" "$gone_port_id")" \
  "the announced result is the exact start failure the client returned"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HGONE" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$GONE_PORT_ART" >/dev/null
pass "a Lavish server that is truly gone is announced once after the unanswered-probe bound"

# Only the exact response is retried: the same words naming another port belong
# to some other Lavish installation and surface on the first poll.
HOTHERP="$TMP_ROOT/hotherp"; new_home "$HOTHERP"
OTHERP_ART="$TMP_ROOT/slow-other-port-board.html"
printf '<h1>other port</h1>\n' > "$OTHERP_ART"
lavish_session "$OTHERP_ART" "http://127.0.0.1:$SLOW_ANSWERS_PORT/session/0123456789abcdef"
otherp_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$OTHERP_ART")
fm_test_track_procevent_home "$HOTHERP"
LAVISH_COUNT="$TMP_ROOT/slow-other-port-count"; LAVISH_SCRIPT="no-start-other-port feedback"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HOTHERP" \
  FM_LAVISH_POLL_RETRY_DELAY=1 FM_LAVISH_START_RETRY_CAP=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$OTHERP_ART" >/dev/null
wait_for "$HOTHERP/state/.wake-queue" \
  || fail "a start failure naming another port is captured and announced immediately"
[ "$(cat "$LAVISH_COUNT")" = 1 ] \
  || fail "a start failure naming another port was retried instead of surfacing on its first poll"
assert_contains "$(wake_payloads "$HOTHERP")" "procevent lavish $otherp_id 1" \
  "a start failure naming another port is captured and announced immediately"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HOTHERP" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$OTHERP_ART" >/dev/null
pass "only the exact start failure for the board's own port enters the quiet retry policy"

# The public arm boundary refuses invalid retry intervals before it publishes a
# source registration, rather than arming a listener that can only fail later.
HINVALID="$TMP_ROOT/hinvalid"; new_home "$HINVALID"
INVALID_ART="$TMP_ROOT/invalid-delay-board.html"
printf '<h1>invalid delay</h1>\n' > "$INVALID_ART"
lavish_session "$INVALID_ART"
invalid_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$INVALID_ART")
for invalid_delay in 0 61 invalid; do
  invalid_status=0
  invalid_out=$(PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HINVALID" \
    FM_LAVISH_POLL_RETRY_DELAY="$invalid_delay" \
    "$ROOT/bin/fm-procevent-lavish.sh" arm "$INVALID_ART" 2>&1) || invalid_status=$?
  [ "$invalid_status" -ne 0 ] \
    || fail "arm accepted invalid retry delay: $invalid_delay"
  assert_contains "$invalid_out" "must be whole seconds from 1 to 60" \
    "arm explains the rejected retry delay"
  assert_absent "$HINVALID/state/procevent/$invalid_id.source" \
    "arm publishes no source registration for an invalid retry delay"
done
for invalid_cap in 0 61 invalid; do
  invalid_status=0
  invalid_out=$(PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HINVALID" \
    FM_LAVISH_START_RETRY_CAP="$invalid_cap" \
    "$ROOT/bin/fm-procevent-lavish.sh" arm "$INVALID_ART" 2>&1) || invalid_status=$?
  [ "$invalid_status" -ne 0 ] \
    || fail "arm accepted invalid start-retry ceiling: $invalid_cap"
  assert_contains "$invalid_out" "FM_LAVISH_START_RETRY_CAP must be whole seconds from 1 to 60" \
    "arm explains the rejected start-retry ceiling"
  assert_absent "$HINVALID/state/procevent/$invalid_id.source" \
    "arm publishes no source registration for an invalid start-retry ceiling"
done
pass "arm rejects malformed and out-of-range retry delays and ceilings before registration"

# Shell-safe cleanup must preserve a valid TMPDIR containing an apostrophe.
QUOTED_TMPDIR="$TMP_ROOT/poll's-stage"
mkdir -p "$QUOTED_TMPDIR"
LAVISH_COUNT="$TMP_ROOT/quoted-count"; LAVISH_SCRIPT="feedback"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" TMPDIR="$QUOTED_TMPDIR" \
  "$ROOT/bin/fm-procevent-lavish.sh" poll "$NEAR_ART" >/dev/null
quoted_staged=("$QUOTED_TMPDIR"/fm-lavish-poll.*)
[ ! -e "${quoted_staged[0]}" ] \
  || fail "poll left its staged response behind in an apostrophe-containing TMPDIR"
pass "poll cleanup safely handles an apostrophe-containing TMPDIR"

HSTREAM="$TMP_ROOT/hstream"; new_home "$HSTREAM"
STREAM_ART="$TMP_ROOT/stream-board.html"
STREAM_TMPDIR="$TMP_ROOT/stream-stage"
LAVISH_STREAM_READY="$TMP_ROOT/stream-ready"
LAVISH_STREAM_RELEASE="$TMP_ROOT/stream-release"
# The stream is over 4 KB, so only a bounded classifier (the longest exact response
# it recognizes, about 140 bytes) can stay under this 300-byte runner bound.
mkdir -p "$STREAM_TMPDIR"
printf '<h1>stream</h1>\n' > "$STREAM_ART"
lavish_session "$STREAM_ART"
stream_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$STREAM_ART")
fm_test_track_procevent_home "$HSTREAM"
LAVISH_COUNT="$TMP_ROOT/stream-count"; LAVISH_SCRIPT="stream"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HSTREAM" TMPDIR="$STREAM_TMPDIR" \
  LAVISH_STREAM_READY="$LAVISH_STREAM_READY" LAVISH_STREAM_RELEASE="$LAVISH_STREAM_RELEASE" \
  FM_PROCEVENT_MAX_OUTPUT_BYTES=300 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$STREAM_ART" >/dev/null
wait_for "$LAVISH_STREAM_READY" || fail "streaming poll did not start"
stream_staged=("$STREAM_TMPDIR"/fm-lavish-poll.*)
[ -e "${stream_staged[0]}" ] || fail "streaming poll created no classifier staging file"
[ "$(wc -c < "${stream_staged[0]}" | tr -d ' ')" -le 300 ] \
  || fail "streaming poll exceeded its bounded classifier staging"
: > "$LAVISH_STREAM_RELEASE"
wait_for "$HSTREAM/state/.wake-queue" || fail "streaming poll produced no wake"
stream_result=$(first_result "$HSTREAM" "$stream_id" || true)
[ "$(wc -c < "$stream_result" | tr -d ' ')" -le 300 ] \
  || fail "streaming poll bypassed the runner output bound"
PATH="$LAVISH_SCRIPTED_BIN:$PATH" FM_HOME="$HSTREAM" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$STREAM_ART" >/dev/null
pass "Lavish classification staging stays bounded while nonmatches stream"

# --- end-user-aligned regression: the exact drain-before-handling restart cut
# Reproduces the confirmed defect through the public interface end to end: a
# real blocking source completes, its result is captured and published, the
# wake is drained without any handling, a replacement session's reconcile must
# resurface the exact same source and sequence, and only the owned handling
# interface may retire it - safely and without ever authorizing a paired
# effect a second time.
HW="$TMP_ROOT/hw"; new_home "$HW"
TRIGW="$TMP_ROOT/trigger-restart-cut"
RESTART_STARTED="$TMP_ROOT/restart-cut-started"
pe_register "$HW" lavish restart-cut-src -- \
  "$STARTED_BLOCKER" "$RESTART_STARTED" "$BLOCKER" "$TRIGW" "restart cut payload" >/dev/null
pe "$HW" start restart-cut-src > "$TMP_ROOT/restart-cut-start.log" 2>&1 &
restart_cut_start_pid=$!
# Release an actually started source, not one assumed ready after a settle sleep.
if ! wait_for "$RESTART_STARTED"; then
  cat "$TMP_ROOT/restart-cut-start.log" >&2
  fail "the restart-cut source never entered its command"
fi
: > "$TRIGW"
if ! wait_for "$HW/state/.wake-queue"; then
  cat "$TMP_ROOT/restart-cut-start.log" >&2
  fail "the restart-cut source published no event"
fi
assert_contains "$(wake_payloads "$HW")" "procevent lavish restart-cut-src 1" \
  "capture and publish reaches the wake queue before any handling"

# Retire the registration now that the source has completed and captured its
# one result. The fixture's trigger file persists on disk, so a still-armed
# registration would let every further reconcile call restart the blocker and
# capture a fresh generation; retiring leaves only the durable inbox and wake
# state under test, matching the exact restart cut - the source side is done,
# only the handling side is still open.
# Publication precedes runner exit; wait for completion before retiring.
wait "$restart_cut_start_pid" || fail "the restart-cut source did not complete"
pe "$HW" retire restart-cut-src >/dev/null \
  || fail "the restart-cut registration was not retired"

# Drain the wake without handling it: the end-user experience of a session
# reading the wake queue at turn end without yet acting on this specific line.
mv "$HW/state/.wake-queue" "$HW/state/.wake-queue.drained-unhandled"
[ -z "$(wake_payloads "$HW")" ] || fail "the wake queue was not actually drained"

# Simulate a replacement Firstmate session: reconcile runs cold, as it would on
# a fresh process with no memory of the prior turn.
out=$(pe "$HW" reconcile)
assert_contains "$out" "published=1" \
  "a replacement session's reconcile resurfaces a drained-but-unhandled result"
assert_contains "$(wake_payloads "$HW")" "procevent lavish restart-cut-src 1" \
  "the exact same captured source and sequence resurfaces, never a substitute"

# Acknowledge handling through the owned interface.
ack_out=$(pe "$HW" handled restart-cut-src 1)
assert_contains "$ack_out" "handled: restart-cut-src 1" \
  "the first acknowledgement newly authorizes the paired effect"

mv "$HW/state/.wake-queue" "$HW/state/.wake-queue.post-handle"
out=$(pe "$HW" reconcile)
assert_contains "$out" "published=0" \
  "a later reconcile does not resurface a result once it is durably handled"
[ -z "$(wake_payloads "$HW")" ] || fail "a handled result was announced again: $(wake_payloads "$HW")"

auth_count=0
for _ in 1 2 3; do
  repeat_ack=$(pe "$HW" handled restart-cut-src 1)
  assert_contains "$repeat_ack" "already-handled: restart-cut-src 1" "repeated acknowledgement stays safe and idempotent"
  case "$repeat_ack" in handled:*) auth_count=$((auth_count + 1)) ;; esac
done
[ "$auth_count" -eq 0 ] || fail "a result already durably handled was authorized again: count=$auth_count"
pass "a drained-but-unhandled result survives a replacement session and is retired only by explicit handling, never twice"

HP="$TMP_ROOT/hp"; new_home "$HP"
mkdir -p "$HP/state/procevent-inbox"
for seq in 10 2 1; do
  printf '%s\n' "$seq" > "$HP/state/procevent-inbox/ordered-src.$seq.result"
  printf 'lavish\n' > "$HP/state/procevent-inbox/ordered-src.$seq.adapter"
  chmod 0600 "$HP/state/procevent-inbox/ordered-src.$seq.result" "$HP/state/procevent-inbox/ordered-src.$seq.adapter"
done
pending=$(bash -c '. "$1/bin/fm-procevent-lib.sh"; fm_procevent_pending "$2"' _ "$ROOT" "$HP/state")
expected=$(printf '%s\n' \
  "$HP/state/procevent-inbox/ordered-src.1.result" \
  "$HP/state/procevent-inbox/ordered-src.2.result" \
  "$HP/state/procevent-inbox/ordered-src.10.result")
[ "$pending" = "$expected" ] || fail "pending results were not emitted in numeric sequence order: $pending"
pe "$HP" reconcile >/dev/null
deduped=$(FM_HOME="$HP" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_wake_print_deduped "$2/state/.wake-queue" | awk -F "\t" "{print \$5}"
' _ "$ROOT" "$HP")
expected=$(printf '%s\n' \
  'check: procevent lavish ordered-src 1' \
  'check: procevent lavish ordered-src 2' \
  'check: procevent lavish ordered-src 10')
[ "$deduped" = "$expected" ] || fail "distinct result generations were coalesced or reordered: $deduped"
pass "pending results preserve numeric order and distinct wake identity"

# --- two homes cannot both own one canonical source -------------------------
HA="$TMP_ROOT/ha"; HB="$TMP_ROOT/hb"; new_home "$HA"; new_home "$HB"
TRIG2="$TMP_ROOT/trigger-two"
pe_register "$HA" lavish shared-src -- "$BLOCKER" "$TRIG2" "shared" >/dev/null
pe_register "$HB" lavish shared-src -- "$BLOCKER" "$TRIG2" "shared" >/dev/null
pe "$HA" reconcile >/dev/null
sleep 0.5
out=$(pe "$HB" start shared-src)
assert_contains "$out" "already owned" "a second home cannot own a source another home already owns"
[ -z "$(wake_payloads "$HB")" ] || fail "the losing home published an event"
pass "one owner per canonical source across homes"

# A source whose child never completes must not survive retirement. This is the
# leak that reparented four orphaned runners: the fixture directory was removed
# while the detached child kept blocking, with nothing left to reap it.
runner_pid=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/shared-src.claim" 2>/dev/null)
[ -n "$runner_pid" ] || fail "no runner pid recorded for the blocked source"
kill -0 "$runner_pid" 2>/dev/null || fail "the blocked runner is not live before retirement"
pe "$HA" retire shared-src >/dev/null
wait_gone "$runner_pid" || fail "retire left the blocked runner alive"
assert_absent "$FM_PROCEVENT_CLAIM_ROOT/shared-src.claim" "retire releases the claim"
pass "retiring a never-completing source stops its runner and its blocked child"

# reconcile must also stop a runner whose registration was removed out from under
# it. The input is a runner already blocked inside its source command, so wait for
# the start marker rather than a settle window: a runner still short of that
# command retires itself when the registration disappears, which on a loaded host
# turns this into a test of the other outcome and reports uncertain=1.
TRIG4="$TMP_ROOT/trigger-four"
ORPHAN_STARTED="$TMP_ROOT/orphan-src.started"
HZ="$TMP_ROOT/hz"; new_home "$HZ"
pe_register "$HZ" lavish orphan-src \
  -- "$STARTED_BLOCKER" "$ORPHAN_STARTED" "$BLOCKER" "$TRIG4" "orphan" >/dev/null
pe "$HZ" reconcile >/dev/null
wait_for "$ORPHAN_STARTED" || fail "the orphan fixture runner never entered its source command"
orphan_pid=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/orphan-src.claim" 2>/dev/null)
if [ -z "$orphan_pid" ] || ! kill -0 "$orphan_pid" 2>/dev/null; then
  fail "orphan fixture runner did not start"
fi
rm -f "$HZ/state/procevent/orphan-src.source"
out=$(pe "$HZ" reconcile)
assert_contains "$out" "stopped=1" "reconcile stops a runner whose registration was removed"
wait_gone "$orphan_pid" || fail "reconcile left an orphaned runner alive"
pass "reconcile reaps a runner whose source registration is gone"

# --- a stale claim is reclaimable, a live one is not ------------------------
CLAIM="$FM_PROCEVENT_CLAIM_ROOT/stale-src.claim"
mkdir -p "$FM_PROCEVENT_CLAIM_ROOT"
HC="$TMP_ROOT/hc"; new_home "$HC"
printf '%s\n%s\nstale-token\nstale-identity\n' "$HC" "999999" > "$CLAIM"
chmod 0600 "$CLAIM"
pe_register "$HC" lavish stale-src -- /bin/echo recovered >/dev/null
printf 'partial sensitive output\n' > "$HC/state/procevent/.stale-src.stale-token.output"
chmod 0600 "$HC/state/procevent/.stale-src.stale-token.output"
out=$(pe "$HC" start stale-src)
assert_contains "$out" "captured:" "a claim whose runner is gone is reclaimable"
assert_absent "$CLAIM" "the replacement claim generation is released after completion"
assert_absent "$HC/state/procevent/.stale-src.stale-token.output" "stale claim recovery removes its abandoned staging generation"
pass "stale-owner recovery removes abandoned output without displacing a live owner"

HC_OLD="$TMP_ROOT/hc-old"; new_home "$HC_OLD"
HC_NEW="$TMP_ROOT/hc-new"; new_home "$HC_NEW"
HC_OLD_STATE="$TMP_ROOT/hc-old-state"
mkdir -p "$HC_OLD_STATE/procevent"
printf '%s\n%s\ncross-home-token\ncross-home-identity\n%s\n' \
  "$HC_OLD" "999999" "$HC_OLD_STATE/procevent" > "$FM_PROCEVENT_CLAIM_ROOT/cross-home-src.claim"
chmod 0600 "$FM_PROCEVENT_CLAIM_ROOT/cross-home-src.claim"
printf 'partial cross-home output\n' > "$HC_OLD_STATE/procevent/.cross-home-src.cross-home-token.output"
chmod 0600 "$HC_OLD_STATE/procevent/.cross-home-src.cross-home-token.output"
pe_register "$HC_NEW" lavish cross-home-src -- /bin/echo recovered >/dev/null
out=$(pe "$HC_NEW" start cross-home-src)
assert_contains "$out" "captured:" "a second home can replace a stale source owner"
assert_absent "$HC_OLD_STATE/procevent/.cross-home-src.cross-home-token.output" "cross-home reclaim removes the old generation's recorded staging file"
pass "cross-home stale recovery removes abandoned output from the old state directory"

HR="$TMP_ROOT/hr"; new_home "$HR"
RACE_TRIGGER="$TMP_ROOT/race-trigger"
RACE_LOG="$TMP_ROOT/race-executions"
RACE_PROGRESS="$TMP_ROOT/race-progress"
RACE_BLOCKER="$TMP_ROOT/race-blocker.sh"
cat > "$RACE_BLOCKER" <<'SH'
#!/usr/bin/env bash
printf 'started\n' >> "$1"
idle_since=$SECONDS
progress_seen=
while [ ! -e "$2" ]; do
  progress=
  [ -z "${3:-}" ] || IFS= read -r progress 2>/dev/null < "$3" || true
  if [ "$progress" != "$progress_seen" ]; then
    progress_seen=$progress
    idle_since=$SECONDS
  fi
  [ "$((SECONDS - idle_since))" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ] || exit 75
  sleep 0.05
done
printf 'race result\n'
SH
chmod +x "$RACE_BLOCKER"
pe_register "$HR" lavish race-src -- "$RACE_BLOCKER" "$RACE_LOG" "$RACE_TRIGGER" "$RACE_PROGRESS" >/dev/null
printf '%s\n%s\nold-token\nold-identity\n' "$TMP_ROOT/gone-home" 999999 > "$FM_PROCEVENT_CLAIM_ROOT/race-src.claim"
chmod 0600 "$FM_PROCEVENT_CLAIM_ROOT/race-src.claim"
race_pids=()
for race_index in $(seq 1 24); do
  : > "$TMP_ROOT/race-contender-$race_index.out"
  pe "$HR" start race-src > "$TMP_ROOT/race-contender-$race_index.out" 2>&1 &
  race_pids+=("$!")
done
# Wait for every loser to record that it observed the winning claim before
# waiting on the source marker: the winner must reacquire the same source lock
# for its launch floor after the contenders' expensive claim reads. The winner
# blocks until the trigger, so each loser's record is its own completion, not a
# settle sleep that lets late contenders arrive after ownership is released.
# Only a stretch with no new record fails this wait, however long the whole
# group takes, and the winner's own safety exit counts from the last new record
# through the progress file, so it stays blocked while records keep arriving.
# A second runner also blocks, and stops this wait on its second start marker.
race_expected_losers=$((${#race_pids[@]} - 1))
race_observed_losers() {
  awk '/^already owned: race-src$/ && !seen[FILENAME]++ { n++ } END { print n+0 }' \
    "$TMP_ROOT"/race-contender-*.out
}
race_settled() {
  local losers
  losers=$(race_observed_losers)
  [ "$losers" -ge "$race_expected_losers" ] && return 0
  [ ! -e "$RACE_LOG" ] || [ "$(wc -l < "$RACE_LOG" | tr -d ' ')" = 1 ] || return 0
  [ "$losers" -le "$(cat "$RACE_PROGRESS" 2>/dev/null || echo 0)" ] || printf '%s\n' "$losers" > "$RACE_PROGRESS"
  return 1
}
if ! fm_test_wait_until --progress-file "$RACE_PROGRESS" --progress-file "$RACE_LOG" -- race_settled; then
  cat "$TMP_ROOT"/race-contender-*.out >&2
  fail "stale-claim contenders stopped observing the winning owner"
fi
if ! wait_for "$RACE_LOG"; then
  cat "$TMP_ROOT"/race-contender-*.out >&2
  fail "no contender acquired the stale claim"
fi
race_losers=$(race_observed_losers)
if [ "$race_losers" -ne "$race_expected_losers" ]; then
  cat "$TMP_ROOT"/race-contender-*.out >&2
  fail "not every stale-claim contender observed the winning owner"
fi
[ "$(wc -l < "$RACE_LOG" | tr -d ' ')" = 1 ] || fail "stale-claim race started more than one runner"
: > "$RACE_TRIGGER"
for race_pid in "${race_pids[@]}"; do wait "$race_pid" 2>/dev/null || true; done
pass "concurrent stale-claim replacement starts exactly one runner"

# --- a crashed runner leader must not make its live child group look stale ---
# The runner is its own process group leader, so SIGKILL on the leader alone
# leaves the blocking source child running in that group. Classifying the
# missing leader as stale would release ownership and start a second poller
# against one canonical source, which for a destructive source means two
# concurrent long polls racing on the same session. The surviving group must be
# stopped before ownership can move.
HG="$TMP_ROOT/hg"; new_home "$HG"
ORPHAN_TRIGGER="$TMP_ROOT/orphan-trigger"
ORPHAN_LOG="$TMP_ROOT/orphan-executions"
ORPHAN_GROUP="$TMP_ROOT/orphan-group"
ORPHAN_OVERLAP="$TMP_ROOT/orphan-overlap"
ORPHAN_BLOCKER="$TMP_ROOT/orphan-blocker.sh"
cat > "$ORPHAN_BLOCKER" <<'SH'
#!/usr/bin/env bash
printf 'started\n' >> "$1"
if [ -s "$3" ]; then
  IFS= read -r old_group < "$3"
  if kill -0 "-$old_group" 2>/dev/null; then
    printf 'overlap\n' > "$4"
  fi
fi
while [ ! -e "$2" ]; do sleep 0.05; done
printf 'orphan result\n'
SH
chmod +x "$ORPHAN_BLOCKER"
pe_register "$HG" lavish orphan-src -- \
  "$ORPHAN_BLOCKER" "$ORPHAN_LOG" "$ORPHAN_TRIGGER" "$ORPHAN_GROUP" "$ORPHAN_OVERLAP" >/dev/null
pe "$HG" reconcile >/dev/null
wait_for "$FM_PROCEVENT_CLAIM_ROOT/orphan-src.claim" || fail "leader-crash fixture never claimed its source"
wait_for "$ORPHAN_LOG" || fail "leader-crash fixture source never started"
orphan_leader=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/orphan-src.claim")
case "$orphan_leader" in ''|*[!0-9]*) fail "could not read the runner leader pid: $orphan_leader" ;; esac
printf '%s\n' "$orphan_leader" > "$ORPHAN_GROUP"

kill -KILL "$orphan_leader" 2>/dev/null || fail "could not kill the runner leader"
wait_gone "$orphan_leader" || fail "the runner leader survived SIGKILL"
kill -0 -"$orphan_leader" 2>/dev/null || fail "fixture invalid: the owned child group did not survive the leader"

orphan_out=$(pe "$HG" reconcile)
kill -0 -"$orphan_leader" 2>/dev/null \
  || fail "reconcile signalled an ambiguous leaderless process group: $orphan_out"
assert_contains "$orphan_out" "started=0" \
  "reconcile does not replace an ambiguous leaderless generation"
[ -e "$FM_PROCEVENT_CLAIM_ROOT/orphan-src.claim" ] \
  || fail "refusing ambiguous cleanup must preserve the claim"
[ "$(wc -l < "$ORPHAN_LOG" | tr -d ' ')" = 1 ] \
  || fail "reconcile started a source beside an ambiguous leaderless group"
assert_absent "$ORPHAN_OVERLAP" "no replacement source starts while the leaderless group remains"
# This is the ordinary crash shape, and it is refused permanently: `orphaned`
# in a listing and `uncertain=1` in output the supervision cycle discards
# reach nobody, so the strand has to announce itself durably, exactly once,
# under a key the watcher can tell apart from a captured result.
orphan_token=$(sed -n '3p' "$FM_PROCEVENT_CLAIM_ROOT/orphan-src.claim")
[ -n "$orphan_token" ] || fail "could not read the leaderless claim's token"
[ "$(stranded_wake_count "$HG" orphan-src)" = 1 ] \
  || fail "reconcile stranded a leaderless source without announcing it: $orphan_out"
[ "$(stranded_wake_keys "$HG" orphan-src)" = "procevent:orphan-src:stranded:$orphan_token" ] \
  || fail "the stranded wake is not keyed by source and claim generation: $(stranded_wake_keys "$HG" orphan-src)"
orphan_wake=$(stranded_wake_payloads "$HG" orphan-src)
assert_contains "$orphan_wake" "orphan-src" \
  "the leaderless stranded wake does not name the source it is about: $orphan_wake"
assert_contains "$orphan_wake" "polling" \
  "the leaderless stranded wake does not say what a human should check: $orphan_wake"
# `start` reports this claim as owned and reclaims nothing, so a wake that
# named it as the clearing command would send someone to a no-op.
case "$orphan_wake" in
  *"start orphan-src"*) fail "the leaderless stranded wake names start as clearing it: $orphan_wake" ;;
esac
orphan_start=$(pe "$HG" start orphan-src 2>&1)
assert_contains "$orphan_start" "already owned" \
  "start displaced a leaderless group's claim: $orphan_start"
[ "$(wc -l < "$ORPHAN_LOG" | tr -d ' ')" = 1 ] \
  || fail "start ran the source beside an ambiguous leaderless group"
orphan_again=$(pe "$HG" reconcile)
assert_contains "$orphan_again" "started=0" \
  "the second cycle replaced an ambiguous leaderless generation: $orphan_again"
assert_contains "$orphan_again" "uncertain=1" \
  "the second cycle stopped reporting the claim it could not settle: $orphan_again"
[ "$(stranded_wake_count "$HG" orphan-src)" = 1 ] \
  || fail "reconcile re-announced the same leaderless strand: $orphan_again"
[ "$(wc -l < "$ORPHAN_LOG" | tr -d ' ')" = 1 ] \
  || fail "the second cycle started a source beside an ambiguous leaderless group"
kill -0 -"$orphan_leader" 2>/dev/null \
  || fail "announcing the strand signalled the leaderless process group"
kill -KILL -"$orphan_leader" 2>/dev/null || true
wait_gone "-$orphan_leader" || fail "could not clean up the leaderless fixture group"
pe "$HG" retire orphan-src >/dev/null
pass "an ambiguous leaderless group is preserved without replacement"

# Counterexample: a genuinely dead generation - no leader and no surviving
# group - must still be reclaimable, or crash recovery would deadlock.
HG2="$TMP_ROOT/hg2"; new_home "$HG2"
DEAD_TRIGGER="$TMP_ROOT/dead-gen-trigger"
DEAD_LOG="$TMP_ROOT/dead-gen-executions"
pe_register "$HG2" lavish dead-gen-src -- "$RACE_BLOCKER" "$DEAD_LOG" "$DEAD_TRIGGER" >/dev/null
printf '%s\n%s\ndead-token\ndead-identity\n%s\n' "$HG2" 999999 "$HG2/state/procevent" \
  > "$FM_PROCEVENT_CLAIM_ROOT/dead-gen-src.claim"
chmod 0600 "$FM_PROCEVENT_CLAIM_ROOT/dead-gen-src.claim"
dead_out=$(pe "$HG2" reconcile)
assert_contains "$dead_out" "started=1" "a generation with no leader and no group is still reclaimable"
wait_for "$DEAD_LOG" || fail "the replacement source never started for a truly dead generation"
: > "$DEAD_TRIGGER"
pe "$HG2" retire dead-gen-src >/dev/null
pass "a truly dead generation with no surviving group is still safely reclaimed"

# --- a dead generation stays reclaimable when the state root cannot be
# revalidated -----------------------------------------------------------------
# The reported wedge. Reclaiming a dead generation ran the claim's
# capture-reservation cleanup first, and that cleanup re-verifies the recorded
# state-root identity. Once that identity stopped matching, a claim naming a pid
# and a process group that were both provably gone could not be cleared:
# reconcile kept reporting a start while nothing ever attached, and retire
# refused with "cannot release source ownership". Reservation records are keyed
# by claim token and a replacement always claims a fresh one, so they can never
# collide with the generation that replaces them - they are hygiene, not an
# ownership invariant, and they must not veto an ownership move that the
# documented promise already grants.
#
# The claim below is the modern shape (it carries the state-root identity block
# a legacy claim does not have), which is why the existing dead-generation case
# above never reached this path.
HSR="$TMP_ROOT/hsr"; new_home "$HSR"
SR_TRIGGER="$TMP_ROOT/state-root-trigger"
SR_LOG="$TMP_ROOT/state-root-executions"
pe_register "$HSR" lavish state-root-src -- "$RACE_BLOCKER" "$SR_LOG" "$SR_TRIGGER" >/dev/null
pe "$HSR" reconcile >/dev/null
wait_for "$FM_PROCEVENT_CLAIM_ROOT/state-root-src.claim" \
  || fail "state-root fixture never claimed its source"
wait_for "$SR_LOG" || fail "state-root fixture source never started"
sr_leader=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/state-root-src.claim")
case "$sr_leader" in ''|*[!0-9]*) fail "could not read the state-root fixture leader pid" ;; esac
[ -n "$(sed -n '8p' "$FM_PROCEVENT_CLAIM_ROOT/state-root-src.claim")" ] \
  || fail "fixture invalid: the claim carries no state-root identity to invalidate"

kill -KILL -"$sr_leader" 2>/dev/null || true
kill -KILL "$sr_leader" 2>/dev/null || true
wait_gone "-$sr_leader" || fail "fixture invalid: the owned group outlived the whole generation"
kill -0 "$sr_leader" 2>/dev/null && fail "the state-root fixture leader survived SIGKILL"
# Drift the live state root away from what the claim recorded.
chmod 750 "$HSR/state" || fail "could not drift the state-root identity"

sr_out=$(pe "$HSR" reconcile)
assert_contains "$sr_out" "started=1" "a dead generation was not reclaimed after the state root drifted: $sr_out"
# Reporting a start is not the same fact as listening: the previous behavior
# reported exactly this while the replacement silently failed to claim.
wait_for_lines "$SR_LOG" 2 \
  || fail "reconcile reported a start but no replacement source ever ran: $(cat "$SR_LOG")"
sr_new=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/state-root-src.claim")
[ "$sr_new" != "$sr_leader" ] || fail "the dead generation's claim was never replaced"
kill -0 "$sr_new" 2>/dev/null || fail "the replacement runner did not take ownership"
: > "$SR_TRIGGER"
pe "$HSR" retire state-root-src >/dev/null
pass "reconcile reclaims a dead generation whose state-root identity no longer matches"

# Retire must release the same wedged claim rather than refusing forever.
HSR2="$TMP_ROOT/hsr2"; new_home "$HSR2"
pe_register "$HSR2" lavish wedged-src -- /bin/echo recovered >/dev/null
sr2_identity=$(bash -c '. "$1/bin/fm-pr-lib.sh"; fm_pr_file_identity "$2"' _ \
  "$ROOT" "$HSR2/state/procevent/wedged-src.source") \
  || fail "could not read the wedged fixture registration identity"
{
  printf '%s\n%s\nwedged-token\nwedged-identity\n' "$HSR2" 999999
  printf '%s\n%s\nactive\n' "$HSR2/state/procevent" "$sr2_identity"
  # A state-root identity that names the right directory with the wrong inode:
  # exactly what a claim recorded before its home was re-created looks like.
  printf '%s\n%s\n%s\n%s\n%s\n' "$HSR2/state" 1 1 "$(id -u)" 755
} > "$FM_PROCEVENT_CLAIM_ROOT/wedged-src.claim"
chmod 0600 "$FM_PROCEVENT_CLAIM_ROOT/wedged-src.claim"
wedged_out=$(pe "$HSR2" retire wedged-src 2>&1) \
  || fail "retire refused to release a claim whose whole generation is gone: $wedged_out"
assert_contains "$wedged_out" "retired: wedged-src" "retire did not report releasing the wedged source: $wedged_out"
assert_absent "$FM_PROCEVENT_CLAIM_ROOT/wedged-src.claim" "retire left the dead generation owning the source"
assert_absent "$HSR2/state/procevent/wedged-src.source" "retire left the wedged source registered"
pass "retire releases a dead generation's claim instead of refusing forever"

# The guard is not weakened in the other direction: the same unrevalidatable
# state root must NOT let anything take a source away from a live generation.
HSR3="$TMP_ROOT/hsr3"; new_home "$HSR3"
SR3_TRIGGER="$TMP_ROOT/state-root-live-trigger"
SR3_LOG="$TMP_ROOT/state-root-live-executions"
pe_register "$HSR3" lavish live-drift-src -- "$RACE_BLOCKER" "$SR3_LOG" "$SR3_TRIGGER" >/dev/null
pe "$HSR3" reconcile >/dev/null
wait_for "$FM_PROCEVENT_CLAIM_ROOT/live-drift-src.claim" \
  || fail "live-drift fixture never claimed its source"
wait_for "$SR3_LOG" || fail "live-drift fixture source never started"
sr3_leader=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/live-drift-src.claim")
chmod 750 "$HSR3/state" || fail "could not drift the live owner's state-root identity"
sr3_out=$(pe "$HSR3" start live-drift-src)
assert_contains "$sr3_out" "already owned" "a live generation was displaced after its state root drifted: $sr3_out"
[ "$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/live-drift-src.claim")" = "$sr3_leader" ] \
  || fail "the live generation's claim was replaced"
kill -0 "$sr3_leader" 2>/dev/null || fail "the live owner was killed by a reclaim attempt"
sr3_reconcile=$(pe "$HSR3" reconcile)
assert_contains "$sr3_reconcile" "started=0" "reconcile started a second poller beside a live owner: $sr3_reconcile"
[ "$(wc -l < "$SR3_LOG" | tr -d ' ')" = 1 ] \
  || fail "a second source ran beside the live owner: $(cat "$SR3_LOG")"
: > "$SR3_TRIGGER"
pe "$HSR3" retire live-drift-src >/dev/null
pass "a live generation is never reclaimed, drifted state root or not"

HSR4="$TMP_ROOT/hsr4"; new_home "$HSR4"
SR4_TRIGGER="$TMP_ROOT/state-root-reused-trigger"
SR4_LOG="$TMP_ROOT/state-root-reused-executions"
pe_register "$HSR4" lavish reused-group-src -- "$RACE_BLOCKER" "$SR4_LOG" "$SR4_TRIGGER" >/dev/null
pe "$HSR4" reconcile >/dev/null
wait_for "$FM_PROCEVENT_CLAIM_ROOT/reused-group-src.claim" \
  || fail "reused-group fixture never claimed its source"
wait_for "$SR4_LOG" || fail "reused-group fixture source never started"
sr4_claim="$FM_PROCEVENT_CLAIM_ROOT/reused-group-src.claim"
sr4_leader=$(sed -n '2p' "$sr4_claim")
sr4_identity=$(sed -n '4p' "$sr4_claim")
kill -0 -"$sr4_leader" 2>/dev/null \
  || fail "fixture invalid: the reused-pid process group is not alive"
awk 'NR == 4 { print "different-live-process-identity"; next } { print }' \
  "$sr4_claim" > "$sr4_claim.tmp" && mv "$sr4_claim.tmp" "$sr4_claim"
chmod 0600 "$sr4_claim"
chmod 750 "$HSR4/state" || fail "could not drift the reused-group state root"
sr4_out=$(pe "$HSR4" reconcile)
sleep 0.5
[ "$(wc -l < "$SR4_LOG" | tr -d ' ')" = 1 ] \
  || fail "reconcile started a replacement beside a reused pid's live group: $sr4_out"
# Ownership cannot move here by design, so a replacement could only die on the
# claim it cannot take - once per reconcile cycle, forever.
assert_contains "$sr4_out" "started=0" \
  "reconcile reported a start into a claim nothing can take: $sr4_out"
assert_contains "$sr4_out" "uncertain=1" \
  "reconcile did not report the claim it could not settle: $sr4_out"
[ "$(sed -n '2p' "$sr4_claim")" = "$sr4_leader" ] \
  || fail "reconcile replaced the reused-pid generation's claim"
# Nothing can take this source, so reporting it as unowned reads like an idle
# source waiting to be started - the reassuring answer this surface gave while a
# review board collected nothing.
sr4_owner=$(pe "$HSR4" list | awk '$1 == "reused-group-src" { print $3 }')
[ "$sr4_owner" = orphaned ] \
  || fail "a source no caller can claim is listed as '$sr4_owner'"
# `orphaned` in a listing and `uncertain=1` in output the supervision cycle
# discards reach nobody. The strand has to announce itself durably, exactly
# once, and say which command clears it.
[ "$(stranded_wake_count "$HSR4" reused-group-src)" = 1 ] \
  || fail "reconcile stranded a source without announcing it: $sr4_out"
# The key carries the source and its claim generation in a shape the watcher
# can tell apart from a captured result, so the strand is never headlined as one.
[ "$(stranded_wake_keys "$HSR4" reused-group-src)" = "procevent:reused-group-src:stranded:$(sed -n '3p' "$sr4_claim")" ] \
  || fail "the stranded wake is not keyed by source and claim generation: $(stranded_wake_keys "$HSR4" reused-group-src)"
sr4_wake=$(stranded_wake_payloads "$HSR4" reused-group-src)
assert_contains "$sr4_wake" "reused-group-src" \
  "the stranded wake does not name the source it is about: $sr4_wake"
assert_contains "$sr4_wake" "bin/fm-procevent.sh start reused-group-src" \
  "the stranded wake does not name the command that clears it: $sr4_wake"
# A wake nobody can silence is as unusable as one nobody gets: the same stranded
# generation must not re-announce on every supervision cycle.
sr4_again=$(pe "$HSR4" reconcile)
assert_contains "$sr4_again" "uncertain=1" \
  "the second cycle stopped reporting the claim it could not settle: $sr4_again"
[ "$(stranded_wake_count "$HSR4" reused-group-src)" = 1 ] \
  || fail "reconcile re-announced the same stranded generation: $sr4_again"
[ "$(wc -l < "$SR4_LOG" | tr -d ' ')" = 1 ] \
  || fail "the second cycle started a replacement beside a reused pid's live group: $sr4_again"
# The wake names `start` as the recovery, so run it against the state it will
# actually meet. The earlier end-to-end demonstration of that command used an
# UNDRIFTED fixture and therefore proved only the easy case; on this one the
# state root has drifted, so the dead generation's reservation records cannot
# be tidied, and the claim path waives that tidy-up only for a generation
# proven gone - which a surviving group is not. `start` must refuse here, keep
# the claim, and start no second source beside the live group, and the wake
# must have said so rather than promising a reclaim.
assert_contains "$sr4_wake" "cannot claim source" \
  "the stranded wake promises an unconditional reclaim: $sr4_wake"
# Capture expected refusals without changing the suite's shell options; turning
# on errexit here used to bypass later fixture-state assertions during setup.
sr4_start_rc=0
sr4_start=$(pe "$HSR4" start reused-group-src 2>&1) || sr4_start_rc=$?
[ "$sr4_start_rc" -ne 0 ] \
  || fail "start reported success against a claim it could not tidy: $sr4_start"
assert_contains "$sr4_start" "cannot claim source" \
  "start did not refuse by name on the drifted reused-pid fixture: $sr4_start"
[ "$(sed -n '2p' "$sr4_claim")" = "$sr4_leader" ] \
  || fail "a refused start replaced the reused-pid generation's claim"
sleep 0.3
[ "$(wc -l < "$SR4_LOG" | tr -d ' ')" = 1 ] \
  || fail "a refused start ran a second source beside a reused pid's live group: $(cat "$SR4_LOG")"
sr4_rc=0
sr4_retire=$(pe "$HSR4" retire reused-group-src 2>&1) || sr4_rc=$?
[ "$sr4_rc" -ne 0 ] || fail "retire released a claim whose process group survives: $sr4_retire"
[ -e "$sr4_claim" ] || fail "retire removed the reused-pid generation's claim"
[ -e "$HSR4/state/procevent/reused-group-src.source" ] \
  || fail "retire removed the reused-pid generation's registration"
awk -v identity="$sr4_identity" 'NR == 4 { print identity; next } { print }' \
  "$sr4_claim" > "$sr4_claim.tmp" && mv "$sr4_claim.tmp" "$sr4_claim"
chmod 0600 "$sr4_claim"
chmod 755 "$HSR4/state"
# Keep the child blocked so retirement alone ends the restored generation;
# releasing it races natural exit against the first signal's ownership check.
pe "$HSR4" retire reused-group-src >/dev/null \
  || fail "retirement failed after restoring the reused-group fixture's identity"
kill -0 -"$sr4_leader" 2>/dev/null \
  && fail "retirement left the restored reused-group fixture running"
pass "a reused pid never makes its surviving process group reclaimable"

# --- the easy case the wake promises: an undrifted reused-pid claim ----------
# Same strand, no state-root drift: the dead generation's reservation records
# can be tidied, so the attached `start` the wake names takes the claim and
# runs the source. The claim path does not consult the process group; that is
# the documented asymmetry between reconcile and a deliberate start.
HSR5="$TMP_ROOT/hsr5"; new_home "$HSR5"
SR5_TRIGGER="$TMP_ROOT/reused-plain-trigger"
SR5_LOG="$TMP_ROOT/reused-plain-executions"
pe_register "$HSR5" lavish reused-plain-src -- "$RACE_BLOCKER" "$SR5_LOG" "$SR5_TRIGGER" >/dev/null \
  || fail "fixture step failed: register reused-plain-src"
pe "$HSR5" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HSR5"
wait_for "$FM_PROCEVENT_CLAIM_ROOT/reused-plain-src.claim" \
  || fail "undrifted reused-pid fixture never claimed its source"
wait_for "$SR5_LOG" || fail "undrifted reused-pid fixture source never started"
sr5_claim="$FM_PROCEVENT_CLAIM_ROOT/reused-plain-src.claim"
sr5_leader=$(sed -n '2p' "$sr5_claim")
awk 'NR == 4 { print "different-live-process-identity"; next } { print }' \
  "$sr5_claim" > "$sr5_claim.tmp" && mv "$sr5_claim.tmp" "$sr5_claim"
chmod 0600 "$sr5_claim"
sr5_out=$(pe "$HSR5" reconcile)
assert_contains "$sr5_out" "uncertain=1" \
  "reconcile did not strand the undrifted reused-pid claim: $sr5_out"
[ "$(stranded_wake_count "$HSR5" reused-plain-src)" = 1 ] \
  || fail "the undrifted strand was not announced: $sr5_out"
pe "$HSR5" start reused-plain-src > "$TMP_ROOT/reused-plain-start.out" 2>&1 &
sr5_start_pid=$!
wait_for_lines "$SR5_LOG" 2 \
  || fail "start did not reclaim the undrifted reused-pid claim: $(cat "$TMP_ROOT/reused-plain-start.out")"
[ "$(sed -n '2p' "$sr5_claim")" != "$sr5_leader" ] \
  || fail "start ran the source without taking the claim from the dead generation"
: > "$SR5_TRIGGER"
wait "$sr5_start_pid" \
  || fail "start failed after reclaiming the undrifted claim: $(cat "$TMP_ROOT/reused-plain-start.out")"
assert_contains "$(cat "$TMP_ROOT/reused-plain-start.out")" "captured:" \
  "the reclaiming start did not capture the source's result"
for _ in $(seq 1 50); do kill -0 -"$sr5_leader" 2>/dev/null || break; sleep 0.1; done  # fixed-wait: pacing - teardown courtesy wait; it never decides pass/fail
pe "$HSR5" retire reused-plain-src >/dev/null 2>&1 || true
pass "start reclaims a reused-pid claim whose leftovers can still be tidied"

test_launch_episodes

# --- the launch-failed key fits the watcher's seen marker at the id limit ----
# bin/fm-watch.sh names the marker for a surfaced key `.seen-procevent-<hex>`,
# 16 + 2 * keylen bytes against NAME_MAX 255, so a key longer than 119 chars
# cannot be marked and its wake would re-surface every cycle. The longest id
# the validator accepts is 64 chars; the executed key for such an id must fit.
HLK="$TMP_ROOT/hlk"; new_home "$HLK"
LK_ID=$(printf 'k%.0s' $(seq 1 64))
[ "${#LK_ID}" -eq 64 ] || fail "fixture invalid: long source id is ${#LK_ID} chars"
pe_register "$HLK" lavish "$LK_ID" -- "$EP_SOURCE_CMD" >/dev/null \
  || fail "fixture step failed: register HLK"
LK_SOURCE="$HLK/state/procevent/$LK_ID.source"
if ! { awk '/^argv:$/ { print; exit } { print }' "$LK_SOURCE" > "$LK_SOURCE.tmp" \
  && cat "$LK_SOURCE.tmp" > "$LK_SOURCE" && rm -f -- "$LK_SOURCE.tmp"; }; then
  fail "could not damage the long-id registration"
fi
lk_out=$(FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=2 pe "$HLK" reconcile) || true
assert_contains "$lk_out" "failed=1" "the long-id launch was not reported failed: $lk_out"
lk_key=$(launch_failed_wake_keys "$HLK" "$LK_ID")
[ -n "$lk_key" ] || fail "the long-id launch failure was not announced: $lk_out"
[ "${#lk_key}" -le 119 ] \
  || fail "a 64-char source id yields a ${#lk_key}-char launch-failed key, which the watcher cannot mark: $lk_key"
pe "$HLK" retire "$LK_ID" >/dev/null 2>&1 || true
pass "a 64-char source id keeps the launch-failed key within the watcher's marker bound"

# --- reconcile reports only launches it actually confirmed -------------------
# The reported incident. A review board the captain had answered sat collecting
# nothing while `reconcile` reported a start on every run: `detach_runner` is
# fire-and-forget with the child's stderr discarded, so a runner that died
# before it could claim was counted exactly like one that is listening. A
# surface that presents as armed while being a dead drop is worse than one that
# visibly fails, because the answers look recorded.
#
# The damaged registration below makes the runner die BEFORE it claims, which
# is what keeps this deterministic: a runner that claims and then dies would
# race the confirmation either way, and the next reconcile cycle is what covers
# that case.
HUF="$TMP_ROOT/huf"; new_home "$HUF"
UF_TRIGGER="$TMP_ROOT/unstartable-trigger"
pe_register "$HUF" lavish unstartable-src -- "$BLOCKER" "$UF_TRIGGER" "unstartable" >/dev/null \
  || fail "fixture step failed: register unstartable-src"
UF_SOURCE="$HUF/state/procevent/unstartable-src.source"
if ! awk '/^argv:$/ { print; exit } { print }' "$UF_SOURCE" > "$UF_SOURCE.tmp"; then
  fail "could not damage the unstartable registration"
fi
mv "$UF_SOURCE.tmp" "$UF_SOURCE" || fail "could not damage the unstartable registration"
chmod 0600 "$UF_SOURCE"
uf_rc=0
uf_out=$(FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=2 pe "$HUF" reconcile) || uf_rc=$?
assert_contains "$uf_out" "started=0" \
  "reconcile counted a runner that never started as a start: $uf_out"
assert_contains "$uf_out" "failed=1" \
  "reconcile did not report the launch it could not confirm: $uf_out"
[ "$uf_rc" -ne 0 ] || fail "reconcile reported success while a source could not start: $uf_out"
uf_owner=$(pe "$HUF" list | awk '$1 == "unstartable-src" { print $3 }')
[ "$uf_owner" = none ] || fail "the unstartable source reports an owner: $uf_owner"
pe "$HUF" retire unstartable-src >/dev/null 2>&1 || true
pass "reconcile reports a launch it could not confirm instead of counting it as a start"

# --- a launch that finished before the first poll is still confirmed ---------
# Confirmation has to read evidence a finished runner leaves behind. A runner
# removes its own runner record on the way out, so a source that claims, runs
# and exits before confirmation looks at it once returns every transient signal
# to exactly what it was before the launch - and a good run gets reported as a
# failure, on every cycle, for a source that is working perfectly.
#
# The second registration is what makes that deterministic rather than a race:
# reconcile launches the fast source first, then blocks acquiring the held
# lock of the second source, and the holder is released only once the fast
# runner has captured its result and let go of both its claim and its runner
# record. Confirmation therefore starts strictly after the fast runner is gone.
HFC="$TMP_ROOT/hfc"; new_home "$HFC"
FC_FAST="$TMP_ROOT/fast-source.sh"
cat > "$FC_FAST" <<'SH'
#!/usr/bin/env bash
printf 'fast payload\n'
SH
chmod +x "$FC_FAST"
FC_TRIGGER="$TMP_ROOT/fast-hold-trigger"
pe_register "$HFC" lavish aa-fast-src -- "$FC_FAST" >/dev/null \
  || fail "fixture step failed: register aa-fast-src"
pe_register "$HFC" lavish zz-hold-src -- "$BLOCKER" "$FC_TRIGGER" "held" >/dev/null \
  || fail "fixture step failed: register zz-hold-src"
FC_READY="$TMP_ROOT/fast-hold-ready"; FC_RELEASE="$TMP_ROOT/fast-hold-release"
hold_source_lock zz-hold-src "$FC_READY" "$FC_RELEASE"
wait_for "$FC_READY" || fail "the fast-source fixture could not hold a source lock"
fc_fast_done() { captured "$HFC" aa-fast-src && [ ! -e "$HFC/state/procevent/aa-fast-src.runner" ]; }
(
  fm_test_wait_until --progress-file "$HFC/state/procevent-inbox" -- fc_fast_done || true
  : > "$FC_RELEASE"
) &
FC_RELEASER=$!
fc_rc=0
fc_out=$(FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=2 pe "$HFC" reconcile) || fc_rc=$?
wait "$FC_RELEASER" 2>/dev/null || true
wait "$HOLDER_PID" 2>/dev/null || true
first_result "$HFC" aa-fast-src >/dev/null \
  || fail "fixture invalid: the fast source never produced a result: $fc_out"
assert_contains "$fc_out" "started=2" \
  "reconcile did not report both launches as started: $fc_out"
assert_contains "$fc_out" "failed=0" \
  "reconcile reported a launch that ran to completion as a failure: $fc_out"
[ "$fc_rc" -eq 0 ] || fail "reconcile exited non-zero with every launch confirmed: $fc_out"
: > "$FC_TRIGGER"
pe "$HFC" retire aa-fast-src >/dev/null 2>&1 || true
pe "$HFC" retire zz-hold-src >/dev/null 2>&1 || true
pass "a launch that finished before confirmation looked is still reported as started"

# --- a zero-padded confirm window is read as base 10 -------------------------
# The window's validator reads base 10, so `08` is a value it accepts. Read as
# octal in arithmetic it is not a number at all, which under `set -u` takes the
# confirmation down with it and turns every launch of the cycle - including a
# perfectly healthy one - into a reported failure and a non-zero exit.
HZP="$TMP_ROOT/hzp"; new_home "$HZP"
ZP_TRIGGER="$TMP_ROOT/zeropad-trigger"
pe_register "$HZP" lavish zeropad-src -- "$BLOCKER" "$ZP_TRIGGER" "zeropad" >/dev/null \
  || fail "fixture step failed: register zeropad-src"
zp_rc=0
zp_out=$(FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=08 pe "$HZP" reconcile 2>/dev/null) || zp_rc=$?
assert_contains "$zp_out" "started=1" \
  "a zero-padded confirm window lost the launch reconcile started: $zp_out"
assert_contains "$zp_out" "failed=0" \
  "a zero-padded confirm window reported a healthy launch as failed: $zp_out"
[ "$zp_rc" -eq 0 ] || fail "a zero-padded confirm window made reconcile exit non-zero: $zp_out"
: > "$ZP_TRIGGER"
pe "$HZP" retire zeropad-src >/dev/null 2>&1 || true
pass "a zero-padded launch confirm window is honored as base 10"

# --- a runner's identity is fixed once its launch hand-off unblocks ----------
# Confirmation records the runner's identity as soon as the launcher reports
# its first exec. A runner that reached its interpreter through a second exec
# (the script's env shebang) changed identity after that read, so a healthy,
# merely slow-to-claim runner was refused as exited. The PATH bash here takes a
# second to become the real interpreter for a runner, which a shebang launch
# goes through and a direct interpreter launch does not.
HSE="$TMP_ROOT/hse"; new_home "$HSE"
SE_TRIGGER="$TMP_ROOT/single-exec-trigger"
mkdir -p "$TMP_ROOT/single-exec-bin"
SE_REAL_BASH=$(command -v bash)
cat > "$TMP_ROOT/single-exec-bin/bash" <<SH
#!/bin/sh
case " \$* " in *" _start "*) sleep 1 ;; esac
exec "$SE_REAL_BASH" "\$@"
SH
chmod +x "$TMP_ROOT/single-exec-bin/bash"
pe_register "$HSE" lavish single-exec-src -- "$BLOCKER" "$SE_TRIGGER" "single exec" >/dev/null \
  || fail "fixture step failed: register single-exec-src"
se_rc=0
se_out=$(PATH="$TMP_ROOT/single-exec-bin:$PATH" pe "$HSE" reconcile 2>/dev/null) || se_rc=$?
assert_contains "$se_out" "started=1" \
  "a runner launched through a second exec lost its confirmation: $se_out"
assert_contains "$se_out" "failed=0" \
  "a runner launched through a second exec was reported failed: $se_out"
[ "$se_rc" -eq 0 ] || fail "a runner launched through a second exec made reconcile exit non-zero: $se_out"
[ "$(launch_failed_wake_count "$HSE" single-exec-src)" -eq 0 ] \
  || fail "a healthy runner launched through a second exec published a launch-failed wake"
: > "$SE_TRIGGER"
pe "$HSE" retire single-exec-src >/dev/null 2>&1 || true
pass "a detached runner keeps the identity its launch hand-off reported"

# --- an unusable confirm window is refused by name --------------------------
# A window this command cannot use makes every launch unconfirmable. Reported
# from inside the confirmation it comes out as a fleet of healthy runners that
# all "could not start", blaming the sources instead of the typo. Every other
# tunable on this path - the launch floor, the output bound - refuses a bad
# value by name before anything runs, and so does this one.
HIW="$TMP_ROOT/hiw"; new_home "$HIW"
IW_TRIGGER="$TMP_ROOT/invalid-window-trigger"
IW_STARTED="$TMP_ROOT/invalid-window-started"
pe_register "$HIW" lavish invalid-window-src -- \
  "$STARTED_BLOCKER" "$IW_STARTED" "$BLOCKER" "$IW_TRIGGER" "window" >/dev/null \
  || fail "fixture step failed: register invalid-window-src"
for iw_value in 5s 0 700; do
  iw_rc=0
  iw_out=$(FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS="$iw_value" pe "$HIW" reconcile 2>&1) || iw_rc=$?
  [ "$iw_rc" -ne 0 ] \
    || fail "reconcile accepted the unusable confirm window '$iw_value': $iw_out"
  assert_contains "$iw_out" "FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS" \
    "the unusable confirm window '$iw_value' was not named by what refused it: $iw_out"
  case "$iw_out" in
    *failed=*) fail "the unusable confirm window '$iw_value' was blamed on the sources: $iw_out" ;;
  esac
  [ ! -e "$FM_PROCEVENT_CLAIM_ROOT/invalid-window-src.claim" ] \
    || fail "reconcile launched a runner before refusing the confirm window '$iw_value'"
done
# The successful clause tests refusal recovery, not a scheduler latency bound.
# Arrange real producer startup during its first confirmation stamp read, using
# the same external-read seam as the final-boundary cases below.
IW_BIN="$TMP_ROOT/invalid-window-bin"; mkdir -p "$IW_BIN"
IW_REAL_CAT=$(command -v cat); IW_READS="$TMP_ROOT/invalid-window-reads"
export IW_STARTED IW_REAL_CAT IW_READS
cat > "$IW_BIN/cat" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *invalid-window-src.*.last-launch)
    if [ "${FM_PROCEVENT_IN_RUNNER:-0}" != 1 ]; then
      n=0; [ ! -e "$IW_READS" ] || read -r n < "$IW_READS"
      n=$((n + 1)); printf '%s\n' "$n" > "$IW_READS"
      if [ "$n" -eq 2 ]; then
        until [ -s "$IW_STARTED" ]; do sleep 0.1; done
      fi
    fi
    ;;
esac
exec "$IW_REAL_CAT" "$@"
SH
chmod +x "$IW_BIN/cat"
iw_rc=0
iw_ok=$(PATH="$IW_BIN:$PATH" pe "$HIW" reconcile) || iw_rc=$?
assert_contains "$iw_ok" "started=1" \
  "the source did not arm once its confirm window was usable: $iw_ok"
assert_contains "$iw_ok" "failed=0" \
  "the source was reported as failed once its confirm window was usable: $iw_ok"
[ "$iw_rc" -eq 0 ] || fail "default valid confirmation exited non-zero: $iw_ok"
wait_for "$IW_STARTED" || fail "the valid source never actually started"
iw_owner=$(pe "$HIW" list | awk '$1 == "invalid-window-src" { print $3 }')
[ "$iw_owner" = live ] || fail "the valid default source has no live owner: $iw_owner"
assert_contains "$(pe "$HIW" start invalid-window-src)" "already owned" \
  "the valid default source does not retain exclusive ownership"
: > "$IW_TRIGGER"
pe "$HIW" retire invalid-window-src >/dev/null 2>&1 || true
pass "an unusable launch confirm window is refused by name instead of blamed on the sources"

# --- a dead generation's untidyable leftovers never wedge ownership ----------
# The same wedge as the state-root case above, reached through the sibling
# cleanups in the stale-claim branch rather than the capture reservation. Every
# one of them tidies leftovers keyed by the DEAD generation's claim token, so
# none can collide with the replacement, yet a failure in any of them used to
# refuse the claim outright - permanently, because the condition never clears on
# its own. Here the recorded registry directory no longer resolves to a
# directory at all, which is what a claim recorded before its home was replaced
# looks like.
HUW="$TMP_ROOT/huw"; new_home "$HUW"
UW_TRIGGER="$TMP_ROOT/untidyable-trigger"
UW_LOG="$TMP_ROOT/untidyable-executions"
pe_register "$HUW" lavish untidyable-src -- "$RACE_BLOCKER" "$UW_LOG" "$UW_TRIGGER" >/dev/null \
  || fail "fixture step failed: register untidyable-src"
UW_REG_FILE="$TMP_ROOT/untidyable-recorded-registry"
: > "$UW_REG_FILE"
uw_identity=$(bash -c '. "$1/bin/fm-pr-lib.sh"; fm_pr_file_identity "$2"' _ \
  "$ROOT" "$HUW/state/procevent/untidyable-src.source") \
  || fail "could not read the untidyable fixture registration identity"
UW_CLAIM="$FM_PROCEVENT_CLAIM_ROOT/untidyable-src.claim"
{
  printf '%s\n%s\nuntidyable-token\nuntidyable-identity\n' "$HUW" 999999
  printf '%s\n%s\nactive\n' "$UW_REG_FILE" "$uw_identity"
  printf '%s\n%s\n%s\n%s\n%s\n' "$HUW/state" \
    "$(bash -c '. "$1/bin/fm-pr-lib.sh"; fm_pr_file_device "$2"' _ "$ROOT" "$HUW/state")" \
    "$(bash -c '. "$1/bin/fm-pr-lib.sh"; fm_pr_file_inode "$2"' _ "$ROOT" "$HUW/state")" \
    "$(id -u)" 755
} > "$UW_CLAIM"
chmod 0600 "$UW_CLAIM"
kill -0 999999 2>/dev/null && fail "fixture invalid: the untidyable claim names a live pid"
kill -0 -999999 2>/dev/null && fail "fixture invalid: the untidyable claim's process group is alive"
uw_rc=0
uw_out=$(pe "$HUW" reconcile) || uw_rc=$?
[ "$uw_rc" -eq 0 ] || fail "reconcile could not repair a provably dead generation: $uw_out"
# Reporting a start is not the same fact as listening, so prove the listening
# half first: before this fix reconcile reported exactly this start on every run
# while the dead generation kept the claim and nothing ever attached.
wait_for "$UW_LOG" || fail "reconcile reported a start but no replacement source ever ran: $uw_out"
uw_new=$(sed -n '2p' "$UW_CLAIM")
[ "$uw_new" != 999999 ] || fail "the dead generation kept owning the source: $uw_out"
kill -0 "$uw_new" 2>/dev/null || fail "the replacement runner did not take ownership: $uw_out"
assert_contains "$uw_out" "started=1" "reconcile did not report the replacement it started: $uw_out"
assert_contains "$uw_out" "failed=0" "reconcile could not confirm the replacement: $uw_out"
: > "$UW_TRIGGER"
pe "$HUW" retire untidyable-src >/dev/null \
  || fail "fixture step failed: retire untidyable-src"
pass "a dead generation whose leftovers cannot be tidied never keeps owning its source"

HJ="$TMP_ROOT/hj"; new_home "$HJ"
TORN_TRIGGER="$TMP_ROOT/torn-trigger"
pe_register "$HJ" lavish torn-src -- "$BLOCKER" "$TORN_TRIGGER" "torn" >/dev/null \
  || fail "fixture step failed: register torn-src"
pe "$HJ" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HJ"
wait_for "$FM_PROCEVENT_CLAIM_ROOT/torn-src.claim" || fail "torn-read fixture runner did not claim its source"
awk 'NR == 3 { print "replacement-token"; next } { print }' \
  "$FM_PROCEVENT_CLAIM_ROOT/torn-src.claim" > "$TMP_ROOT/torn-next.claim"
chmod 0600 "$TMP_ROOT/torn-next.claim"
TORN_READY="$TMP_ROOT/torn-lock-ready"
TORN_RELEASE="$TMP_ROOT/torn-lock-release"
hold_source_lock torn-src "$TORN_READY" "$TORN_RELEASE"
torn_holder_pid=$HOLDER_PID
wait_for "$TORN_READY" || fail "could not hold the torn-read source boundary"
pe "$HJ" list > "$TMP_ROOT/torn-list.out" &
torn_list_pid=$!
sleep 0.2
kill -0 "$torn_list_pid" 2>/dev/null || fail "claim reader escaped the source boundary during replacement"
mv "$TMP_ROOT/torn-next.claim" "$FM_PROCEVENT_CLAIM_ROOT/torn-src.claim"
: > "$TORN_RELEASE"
wait "$torn_list_pid" || fail "claim reader failed after serialized replacement"
wait "$torn_holder_pid" || fail "torn-read source boundary holder failed"
assert_contains "$(cat "$TMP_ROOT/torn-list.out")" "live" "claim reader observes one coherent replacement generation"
pe "$HJ" retire torn-src >/dev/null \
  || fail "fixture step failed: retire torn-src"
pass "claim replacement cannot produce a torn ownership snapshot"

HK="$TMP_ROOT/hk"; new_home "$HK"
START_LOG="$TMP_ROOT/retire-start-executions"
START_BLOCKER="$TMP_ROOT/retire-start-blocker.sh"
cat > "$START_BLOCKER" <<'SH'
#!/usr/bin/env bash
printf 'started\n' >> "$1"
sleep 30
SH
chmod +x "$START_BLOCKER"
pe_register "$HK" lavish retire-start-src -- "$START_BLOCKER" "$START_LOG" >/dev/null \
  || fail "fixture step failed: register retire-start-src"
START_READY="$TMP_ROOT/retire-start-lock-ready"
START_RELEASE="$TMP_ROOT/retire-start-lock-release"
hold_source_lock retire-start-src "$START_READY" "$START_RELEASE"
retire_start_holder_pid=$HOLDER_PID
wait_for "$START_READY" || fail "could not hold the retire-start source boundary"
pe "$HK" start retire-start-src > "$TMP_ROOT/retire-start.out" 2>&1 &
retire_start_pid=$!
sleep 0.2
kill -0 "$retire_start_pid" 2>/dev/null || fail "start did not wait for the source lifecycle boundary"
rm -f "$HK/state/procevent/retire-start-src.source"
: > "$START_RELEASE"
wait "$retire_start_pid" 2>/dev/null || true
wait "$retire_start_holder_pid" || fail "retire-start source boundary holder failed"
assert_absent "$START_LOG" "a start queued before retirement must revalidate the registration"
assert_absent "$FM_PROCEVENT_CLAIM_ROOT/retire-start-src.claim" "retirement cannot leave a late claim"
pass "retirement and start share one serialized lifecycle boundary"

HI="$TMP_ROOT/hi"; new_home "$HI"
pe_register "$HI" lavish reused-src -- /bin/true >/dev/null \
  || fail "fixture step failed: register reused-src"
sleep 60 &
innocent_pid=$!
printf '%s\n%s\nreused-token\nnot-the-live-process-identity\n' \
  "$HI" "$innocent_pid" > "$FM_PROCEVENT_CLAIM_ROOT/reused-src.claim"
chmod 0600 "$FM_PROCEVENT_CLAIM_ROOT/reused-src.claim"
pe "$HI" retire reused-src >/dev/null \
  || fail "fixture step failed: retire reused-src"
kill -0 "$innocent_pid" 2>/dev/null || fail "retirement signaled a PID whose identity did not match the claim"
kill "$innocent_pid" 2>/dev/null || true
wait "$innocent_pid" 2>/dev/null || true
assert_absent "$FM_PROCEVENT_CLAIM_ROOT/reused-src.claim" "retirement releases the exact reused-pid claim"
pass "detected PID reuse is refused before signalling"

HL="$TMP_ROOT/hl"; new_home "$HL"
IDENTITY_TRIGGER="$TMP_ROOT/identity-trigger"
pe_register "$HL" lavish identity-src -- "$BLOCKER" "$IDENTITY_TRIGGER" "identity" >/dev/null \
  || fail "fixture step failed: register identity-src"
pe "$HL" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HL"
wait_for "$FM_PROCEVENT_CLAIM_ROOT/identity-src.claim" || fail "identity fixture runner did not claim its source"
identity_pid=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/identity-src.claim")
IDENTITY_FAKEBIN=$(fm_fakebin "$TMP_ROOT/identity-tools")
cat > "$IDENTITY_FAKEBIN/ps" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$IDENTITY_FAKEBIN/ps"
identity_status=0
identity_out=$(PATH="$IDENTITY_FAKEBIN:$PATH" FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-proc" \
  pe "$HL" retire identity-src 2>&1) || identity_status=$?
[ "$identity_status" -ne 0 ] || fail "retirement succeeded despite uncertain live identity"
assert_contains "$identity_out" "source remains registered" "uncertain retirement reports preserved state"
kill -0 "$identity_pid" 2>/dev/null || fail "uncertain retirement signaled the runner"
assert_present "$HL/state/procevent/identity-src.source" "uncertain retirement preserves registration"
assert_present "$FM_PROCEVENT_CLAIM_ROOT/identity-src.claim" "uncertain retirement preserves claim generation"
pe "$HL" retire identity-src >/dev/null \
  || fail "fixture step failed: retire identity-src"
pass "transient identity failure preserves the live source for retry"

HM="$TMP_ROOT/hm"; new_home "$HM"
SWEEP_TRIGGER_ONE="$TMP_ROOT/sweep-trigger-one"
SWEEP_TRIGGER_TWO="$TMP_ROOT/sweep-trigger-two"
pe_register "$HM" lavish sweep-one -- "$BLOCKER" "$SWEEP_TRIGGER_ONE" "sweep one" >/dev/null \
  || fail "fixture step failed: register sweep-one"
pe_register "$HM" lavish sweep-two -- "$BLOCKER" "$SWEEP_TRIGGER_TWO" "sweep two" >/dev/null \
  || fail "fixture step failed: register sweep-two"
pe "$HM" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HM"
wait_for "$FM_PROCEVENT_CLAIM_ROOT/sweep-one.claim" || fail "home sweep fixture one did not start"
wait_for "$FM_PROCEVENT_CLAIM_ROOT/sweep-two.claim" || fail "home sweep fixture two did not start"
sweep_pid_one=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/sweep-one.claim")
sweep_pid_two=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/sweep-two.claim")
# The claim-only case is an owned claim with no live runner, so build exactly
# that: kill the runner's group so it cannot run its own cleanup, confirm the
# whole group is gone, and only then drop the registration. Deleting the registration out from
# under a LIVE runner no longer produces this case, because a superseded
# generation now observes the identity mismatch, self-retires, and releases its
# claim - so the sweep would race that exit and see one source or two depending
# on which won.
kill -KILL -"$sweep_pid_two" 2>/dev/null || true
wait_gone "-$sweep_pid_two" || fail "the claim-only sweep fixture runner group did not stop"
assert_present "$FM_PROCEVENT_CLAIM_ROOT/sweep-two.claim" \
  "a killed runner leaves its owned claim behind for the sweep"
rm -f "$HM/state/procevent/sweep-two.source"
out=$(pe "$HM" sweep-home --preflight)
assert_contains "$out" "sweep preflight: ready" "home sweep preflight validates the full bounded snapshot"
assert_present "$HM/state/procevent/sweep-one.source" "home sweep preflight does not remove registrations"
assert_present "$FM_PROCEVENT_CLAIM_ROOT/sweep-one.claim" "home sweep preflight does not release claims"
out=$(pe "$HM" sweep-home)
assert_contains "$out" "swept: attempted=2" "home sweep retires registrations and owned claim-only sources"
for sweep_pid in "$sweep_pid_one" "$sweep_pid_two"; do
  wait_gone "$sweep_pid" || fail "home sweep left a runner alive"
done
assert_absent "$HM/state/procevent/sweep-one.source" "home sweep removes registrations"
assert_absent "$FM_PROCEVENT_CLAIM_ROOT/sweep-one.claim" "home sweep releases the first claim"
assert_absent "$FM_PROCEVENT_CLAIM_ROOT/sweep-two.claim" "home sweep releases a claim with no registration"
pass "bounded home sweep preflights then retires every locally owned source"

HN="$TMP_ROOT/hn"; HO="$TMP_ROOT/ho"; new_home "$HN"; new_home "$HO"
FOREIGN_TRIGGER="$TMP_ROOT/foreign-trigger"
pe_register "$HN" lavish foreign-src -- "$BLOCKER" "$FOREIGN_TRIGGER" "foreign" >/dev/null \
  || fail "fixture step failed: register foreign-src"
pe_register "$HO" lavish foreign-src -- "$BLOCKER" "$FOREIGN_TRIGGER" "foreign" >/dev/null \
  || fail "fixture step failed: register foreign-src"
pe "$HN" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HN"
wait_for "$FM_PROCEVENT_CLAIM_ROOT/foreign-src.claim" || fail "foreign-owner fixture did not start"
foreign_pid=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/foreign-src.claim")
out=$(pe "$HO" sweep-home)
assert_contains "$out" "swept: attempted=1" "home sweep retires the local registration"
kill -0 "$foreign_pid" 2>/dev/null || fail "home sweep signaled a foreign-home runner"
assert_present "$FM_PROCEVENT_CLAIM_ROOT/foreign-src.claim" "home sweep preserves a foreign-home claim"
[ "$(sed -n '1p' "$FM_PROCEVENT_CLAIM_ROOT/foreign-src.claim")" = "$HN" ] || fail "home sweep changed foreign claim ownership"
assert_absent "$HO/state/procevent/foreign-src.source" "home sweep removes only the local registration"
pe "$HN" retire foreign-src >/dev/null \
  || fail "fixture step failed: retire foreign-src"
pass "home sweep leaves foreign-home claims and runners untouched"

HU="$TMP_ROOT/hu"; new_home "$HU"
SWEEP_UNCERTAIN_TRIGGER="$TMP_ROOT/sweep-uncertain-trigger"
pe_register "$HU" lavish sweep-uncertain -- "$BLOCKER" "$SWEEP_UNCERTAIN_TRIGGER" "uncertain" >/dev/null \
  || fail "fixture step failed: register sweep-uncertain"
pe "$HU" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HU"
wait_for "$FM_PROCEVENT_CLAIM_ROOT/sweep-uncertain.claim" || fail "uncertain sweep fixture did not start"
sweep_uncertain_pid=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/sweep-uncertain.claim")
sweep_status=0
sweep_out=$(PATH="$IDENTITY_FAKEBIN:$PATH" FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-sweep-proc" \
  pe "$HU" sweep-home 2>&1) || sweep_status=$?
[ "$sweep_status" -ne 0 ] || fail "home sweep succeeded with an uncertain runner identity"
assert_contains "$sweep_out" "home sweep preflight failed" "uncertain home sweep reports a retryable refusal"
kill -0 "$sweep_uncertain_pid" 2>/dev/null || fail "uncertain home sweep signaled the runner"
assert_present "$HU/state/procevent/sweep-uncertain.source" "uncertain home sweep preserves registration"
assert_present "$FM_PROCEVENT_CLAIM_ROOT/sweep-uncertain.claim" "uncertain home sweep preserves the claim"
pe "$HU" sweep-home >/dev/null \
  || fail "fixture step failed: sweep-home"
pass "home sweep refuses safely until runner identity is readable"

HV="$TMP_ROOT/hv"; new_home "$HV"
mkdir -p "$HV/state/procevent-inbox"
printf 'already captured\n' > "$HV/state/procevent-inbox/result-only.1.result"
sup=$(bash -c '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2" && echo yes || echo no' _ "$ROOT" "$HV/state")
assert_contains "$sup" no "registration-free results do not broaden continuous supervision"
out=$(pe "$HV" sweep-home)
assert_contains "$out" "swept: attempted=0" "result-only homes need no process cleanup"
pass "healthy runtime behavior remains registration-only"

# --- argv boundaries, stderr, exit status, bounds, malformed output ---------
HD="$TMP_ROOT/hd"; new_home "$HD"
TRIG3="$TMP_ROOT/trigger-three"
pe_register "$HD" lavish argv-src -- "$BLOCKER" "$TRIG3" "one arg with spaces" "second; rm -rf /tmp/nope" >/dev/null \
  || fail "fixture step failed: register argv-src"
pe "$HD" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HD"
: > "$TRIG3"
wait_for "$HD/state/.wake-queue" || fail "argv source published no event"
R=$(first_result "$HD" argv-src || true)
assert_grep 'one arg with spaces' "$R" "an argument containing spaces survives as one argument"
assert_grep 'second; rm -rf /tmp/nope' "$R" "a shell-looking argument is passed literally, never interpreted"
assert_absent /tmp/nope "no shell interpretation occurred"
assert_not_contains "$(wake_payloads "$HD")" "rm -rf" "argv content never reaches the event line"

newline_status=0
newline_out=$(pe_register "$HD" lavish newline-src -- /bin/echo $'first\nsecond' 2>&1) || newline_status=$?
[ "$newline_status" -ne 0 ] || fail "registration accepted an argv element containing a newline"
assert_contains "$newline_out" "cannot contain newlines" "newline rejection explains the unsupported representation"
assert_absent "$HD/state/procevent/newline-src.source" "newline rejection publishes no corrupt registration"
pass "registration rejects unrepresentable newline arguments"

HE="$TMP_ROOT/he"; new_home "$HE"
pe_register "$HE" lavish fail-src -- /bin/sh -c 'exit 7' >/dev/null \
  || fail "fixture step failed: register fail-src"
out=$(pe "$HE" start fail-src)
assert_contains "$out" "no-result" "a failing source with no output publishes nothing"
[ -z "$(wake_payloads "$HE")" ] || fail "a failing source published an event"
assert_present "$HE/state/procevent/fail-src.source" "a failing source stays registered for retry"
pass "nonzero exit with no output stays armed and silent"

HF="$TMP_ROOT/hf"; new_home "$HF"
# shellcheck disable=SC2016  # single quotes are deliberate: the child shell expands this.
pe_register "$HF" lavish big-src -- /bin/sh -c 'printf "x%.0s" $(seq 1 5000)' >/dev/null \
  || fail "fixture step failed: register big-src"
FM_PROCEVENT_MAX_OUTPUT_BYTES=100 FM_HOME="$HF" "$ROOT/bin/fm-procevent.sh" start big-src >/dev/null 2>&1
RB=$(first_result "$HF" big-src || true)
[ -n "$RB" ] || fail "bounded output was not captured at all"
[ "$(wc -c < "$RB" | tr -d ' ')" -le 100 ] || fail "output bound was not enforced"
pass "oversized output is bounded rather than published whole or dropped"

HG="$TMP_ROOT/hg-live"; new_home "$HG"
NOISY="$TMP_ROOT/noisy.sh"
NOISY_PID="$TMP_ROOT/noisy.pid"
cat > "$NOISY" <<'SH'
#!/usr/bin/env bash
trap '' TERM PIPE
printf '%s\n' "$$" > "$1"
while :; do
  printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n'
done
SH
chmod +x "$NOISY"
pe_register "$HG" lavish noisy-src -- "$NOISY" "$NOISY_PID" >/dev/null \
  || fail "fixture step failed: register noisy-src"
FM_PROCEVENT_MAX_OUTPUT_BYTES=100 pe "$HG" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HG"
wait_for "$NOISY_PID" || fail "noisy source child did not start"
noisy_child=$(cat "$NOISY_PID")
noisy_staged() {
  local candidate
  for candidate in "$HG/state/procevent"/.noisy-src.*.output; do
    [ -f "$candidate" ] && { printf '%s\n' "$candidate"; return 0; }
  done
  return 1
}
fm_test_wait_until --progress-file "$HG/state/procevent" -- noisy_staged \
  || fail "noisy source created no bounded staging file"
staged=$(noisy_staged)
sleep 0.2
[ "$(wc -c < "$staged" | tr -d ' ')" -le 100 ] || fail "live staging exceeded the configured output bound"
pe "$HG" retire noisy-src >/dev/null \
  || fail "fixture step failed: retire noisy-src"
kill -0 "$noisy_child" 2>/dev/null && fail "TERM-resistant source child survived runner retirement"
assert_absent "$staged" "retirement removes the tracked partial staging file"
pass "live output stays bounded and retirement reaps the whole source group"

# When a fixture never records TERM, capture the claim, leader, group, and
# retirement output to help distinguish a blocked stop from a refused signal.
# Collect this evidence only on the failure path so passing cases stay quiet.
post_term_evidence() {  # <case> <runner-pid> <claim> <signals> <started-epoch> <retire-output>
  local case=$1 runner=$2 claim=$3 signals=$4 started=$5 out=$6
  {
    printf 'post-TERM evidence (%s case)\n' "$case"
    printf '  elapsed since retire started: %ss\n' "$(( $(date +%s) - started ))"
    printf '  identity recorded at claim time: %s\n' "$(sed -n '4p' "$claim" 2>/dev/null || echo '<claim unreadable>')"
    printf '  identity readable now (real ps): %s\n' "$(LC_ALL=C ps -p "$runner" -o lstart= 2>/dev/null || echo '<ps failed>')"
    printf '  signals file: %s (%s bytes)\n' "$signals" "$(wc -c < "$signals" 2>/dev/null | tr -d ' ' || echo 0)"
    printf '  leader state: %s\n' "$(ps -o pid=,ppid=,pgid=,stat= -p "$runner" 2>/dev/null || echo '<leader gone>')"
    printf '  leader wchan: %s\n' "$(ps -o wchan= -p "$runner" 2>/dev/null || echo '<none>')"
    printf '  live members of the runner group:\n'
    ps -Ao pid,ppid,pgid,stat,wchan,command 2>/dev/null | awk -v g="$runner" 'NR==1 || $3==g' | sed 's/^/    /'
    printf '  retire said: %s\n' "${out:-<no output>}"
  } >&2
}

for post_term_case in mismatch unreadable unreadable-pgid nonleader; do
  HPOST_TERM="$TMP_ROOT/post-term-$post_term_case"; new_home "$HPOST_TERM"
  POST_TERM_SOURCE="$HPOST_TERM/source.sh"
  POST_TERM_PID="$HPOST_TERM/child.pid"
  POST_TERM_SIGNALS="$HPOST_TERM/child.signals"
  cat > "$POST_TERM_SOURCE" <<'SH'
#!/usr/bin/env bash
trap 'printf "signalled\n" >> "$2"' TERM
printf '%s\n' "$$" > "$1"
while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
SH
  chmod +x "$POST_TERM_SOURCE"
  POST_TERM_BIN=$(fm_fakebin "$HPOST_TERM/tools")
  REAL_PS=$(command -v ps) || fail "the post-TERM reuse fixture requires ps"
  pe_register "$HPOST_TERM" lavish post-term-src -- \
    "$POST_TERM_SOURCE" "$POST_TERM_PID" "$POST_TERM_SIGNALS" >/dev/null
  FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-post-term-proc" \
    FM_PROCEVENT_OWNER_CHECK_SECONDS=5 pe "$HPOST_TERM" reconcile >/dev/null
  wait_for "$POST_TERM_PID" || fail "the post-TERM reuse fixture did not start"
  wait_for "$FM_PROCEVENT_CLAIM_ROOT/post-term-src.claim" \
    || fail "the post-TERM reuse fixture did not claim its source"
  POST_TERM_RUNNER=$(sed -n '2p' "$FM_PROCEVENT_CLAIM_ROOT/post-term-src.claim")
  # The child can publish its PID before startup releases the source lock.
  # Cross that boundary before suspending the runner, or retirement waits on
  # a stopped lock owner instead of exercising the signal checks below.
  FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-post-term-proc" pe "$HPOST_TERM" list >/dev/null \
    || fail "the post-TERM fixture never finished its source launch"
  kill -STOP "$POST_TERM_RUNNER" || fail "the post-TERM fixture could not keep its leader alive"
  cat > "$POST_TERM_BIN/ps" <<SH
#!/usr/bin/env bash
if [ "\${1-}" = -p ] && [ "\${2-}" = "$POST_TERM_RUNNER" ] \
  && [ "\${3-}" = -o ] && [ "\${4-}" = lstart= ]; then
  if [ "$post_term_case" = mismatch ]; then
    printf 'reused identity\n'
    exit 0
  fi
  [ ! -s "$POST_TERM_SIGNALS" ] || exit 1
fi
if [ "\${1-}" = -o ] && [ "\${2-}" = pgid= ] \
  && [ "\${3-}" = -p ] && [ "\${4-}" = "$POST_TERM_RUNNER" ]; then
  case "$post_term_case" in
    unreadable-pgid) [ ! -s "$POST_TERM_SIGNALS" ] || exit 1 ;;
    nonleader) printf '0\n'; exit 0 ;;
  esac
fi
exec "$REAL_PS" "\$@"
SH
  chmod +x "$POST_TERM_BIN/ps"
  post_term_status=0
  post_term_started=$(date +%s)
  post_term_out=$(PATH="$POST_TERM_BIN:$PATH" FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-post-term-proc" \
    pe "$HPOST_TERM" retire post-term-src 2>&1) || post_term_status=$?
  case "$post_term_case" in
    mismatch|nonleader)
      assert_absent "$POST_TERM_SIGNALS" "the first signal refuses $post_term_case evidence"
      [ "$post_term_status" -ne 0 ] || fail "retirement escalated despite $post_term_case evidence"
      assert_contains "$post_term_out" "cannot confirm runner identity" \
        "first-signal $post_term_case evidence refuses retirement"
      kill -0 "$POST_TERM_RUNNER" 2>/dev/null \
        || fail "the post-TERM fixture lost its leader instead of exercising $post_term_case evidence"
      kill -0 -"$POST_TERM_RUNNER" 2>/dev/null \
        || fail "a $post_term_case group was killed during escalation"
      assert_present "$HPOST_TERM/state/procevent/post-term-src.source" \
        "first-signal $post_term_case evidence preserves registration"
      assert_present "$FM_PROCEVENT_CLAIM_ROOT/post-term-src.claim" \
        "first-signal $post_term_case evidence preserves its claim"
      kill -KILL -"$POST_TERM_RUNNER" 2>/dev/null || true
      ;;
    *)
      if [ ! -s "$POST_TERM_SIGNALS" ]; then
        post_term_evidence "$post_term_case" "$POST_TERM_RUNNER" \
          "$FM_PROCEVENT_CLAIM_ROOT/post-term-src.claim" "$POST_TERM_SIGNALS" \
          "$post_term_started" "$post_term_out"
        fail "the post-TERM fixture never received TERM"
      fi
      [ "$post_term_status" -eq 0 ] \
        || fail "retirement abandoned a proved stop after $post_term_case identity: $post_term_out"
      assert_absent "$HPOST_TERM/state/procevent/post-term-src.source" \
        "proved escalation retires the source after $post_term_case identity"
      assert_absent "$FM_PROCEVENT_CLAIM_ROOT/post-term-src.claim" \
        "proved escalation releases its claim after $post_term_case identity"
      ;;
  esac
  wait_gone "-$POST_TERM_RUNNER" || fail "the post-TERM fixture group survived: $post_term_case"
  pe "$HPOST_TERM" retire post-term-src >/dev/null
  pass "stop $post_term_case evidence preserves the proved-stop boundary"
done

HBAD="$TMP_ROOT/hbad"; new_home "$HBAD"
pe_register "$HBAD" lavish bad-limit -- /bin/true >/dev/null \
  || fail "fixture step failed: register bad-limit"
bad_limit_status=0
bad_limit_out=$(FM_PROCEVENT_MAX_OUTPUT_BYTES=invalid pe "$HBAD" start bad-limit 2>&1) || bad_limit_status=$?
[ "$bad_limit_status" -ne 0 ] || fail "an invalid output bound was accepted"
assert_contains "$bad_limit_out" "must be a nonnegative integer" "invalid output bound reports its contract"
assert_absent "$FM_PROCEVENT_CLAIM_ROOT/bad-limit.claim" "invalid output bound leaves no source claim"
pass "invalid output bounds fail closed"

# --- the Lavish adapter uses the published poll shape -----------------------
ART="$TMP_ROOT/artifact.html"
printf '<h1>fixture</h1>\n' > "$ART"
lavish_session "$ART"
sid=$(FM_HOME="$TMP_ROOT/hg" "$ROOT/bin/fm-procevent-lavish.sh" source-id "$ART")
case "$sid" in lavish-*) : ;; *) fail "adapter source id has an unexpected shape: $sid" ;; esac
sid2=$(FM_HOME="$TMP_ROOT/hg" "$ROOT/bin/fm-procevent-lavish.sh" source-id "$ART")
[ "$sid" = "$sid2" ] || fail "adapter source id is not stable"
ART_ALIAS="$TMP_ROOT/artifact-alias.html"
ln -s "$ART" "$ART_ALIAS"
sid3=$(FM_HOME="$TMP_ROOT/hg" "$ROOT/bin/fm-procevent-lavish.sh" source-id "$ART_ALIAS")
[ "$sid" = "$sid3" ] || fail "a final-component symlink produced a second source id"
ART_NEWLINE="$TMP_ROOT/line-ending"$'\n'
printf '<h1>newline fixture</h1>\n' > "$ART_NEWLINE"
printf '<h1>sibling fixture</h1>\n' > "$TMP_ROOT/line-ending"
newline_artifact_status=0
newline_artifact_out=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$ART_NEWLINE" 2>&1) || newline_artifact_status=$?
[ "$newline_artifact_status" -ne 0 ] || fail "Lavish source identity accepted an artifact path ending in a newline"
assert_contains "$newline_artifact_out" "cannot contain newlines" "Lavish rejects newline paths before canonicalization"
pass "the adapter derives physical identity without newline path corruption"

HS="$TMP_ROOT/hs"; new_home "$HS"
mkdir -p "$HS/state/procevent"
: > "$HS/state/procevent/source-only.source"
guard_out=$(FM_ROOT_OVERRIDE="$TMP_ROOT/guard-root" FM_HOME="$HS" FM_GUARD_GRACE=1 \
  "$ROOT/bin/fm-guard.sh" 2>&1)
assert_contains "$guard_out" "WATCHER DOWN - SUPERVISION IS OFF" \
  "the general guard warns when only a process-event source needs supervision"
assert_contains "$guard_out" "1 process-event source(s) registered" \
  "the general guard identifies the source-only supervision need"
pass "source-only homes trigger the general supervision guard"

CLS="$TMP_ROOT/cls"
while IFS='|' read -r status expected; do
  printf 'session:\n  file: /a.html\n  status: %s\n' "$status" > "$CLS"
  out=$("$ROOT/bin/fm-procevent-lavish.sh" classify "$CLS") \
    || fail "classify failed for handled Lavish status: $status"
  [ "$out" = "$expected" ] \
    || fail "handled Lavish status $status classified as '$out', expected '$expected'"
done <<'EOF'
feedback|feedback
ended|ended
waiting|waiting
browser_disconnected|disconnected
EOF
printf 'session:\n  file: /a.html\n  status: feedback\nprompts[1]{text}:\n  No active Lavish Editor session; code: NOT_FOUND\n' > "$CLS"
[ "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$CLS")" = feedback ] \
  || fail "prompt text overrode a valid session status"
printf 'error: No active Lavish Editor session for this file\ncode: NOT_FOUND\n' > "$CLS"
assert_contains "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$CLS")" missing "an explicit missing session classifies as missing"
printf '%s\n' 'error: "Lavish Editor already has an active poll listener (current listener: agent-listener; active for 11175ms)"' \
  'code: LISTENER_ACTIVE' 'help[1]: Use --takeover only when you intend to displace the current listener' > "$CLS"
assert_equals waiting "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$CLS")" \
  "a second poller refused with LISTENER_ACTIVE classifies as waiting"
printf '%s\n' 'error: Lavish Editor poll listener was replaced by a takeover' 'code: LISTENER_REPLACED' \
  'help[1]: Re-run lavish-axi poll /a.html only if you intend to take over listening' > "$CLS"
assert_equals waiting "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$CLS")" \
  "a listener replaced by another poll classifies as waiting"
printf 'garbage that is not a session block\n' > "$CLS"
assert_contains "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$CLS")" unknown "malformed output classifies as unknown rather than a lifecycle state"
pass "the adapter classifies published poll output safely"

HOST_HOME="$TMP_ROOT/host-config"
mkdir -p "$HOST_HOME/config"
printf '%s\n' '100.99.161.42' > "$HOST_HOME/config/lavish-axi-host"
HOST_ART="$TMP_ROOT/board, '评审'.html"
printf '<h1>session routing</h1>\n' > "$HOST_ART"
HOST_SEEN="$TMP_ROOT/session-route-seen"
HOST_BIN=$(fm_fakebin "$TMP_ROOT/session-route-bin")
cat > "$HOST_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
[ "${1-}" != --version ] || { printf '0.1.79\n'; exit 0; }
[ "${1-}" = poll ] || exit 2
printf '%s:%s\n' "${LAVISH_AXI_HOST-unset}" "${LAVISH_AXI_PORT-unset}" >> "$HOST_SEEN"
printf '%s\0' "$@" >> "$HOST_SEEN.argv"
if [ -n "${HOST_RETRY-}" ] && [ "$(wc -l < "$HOST_SEEN" | tr -d ' ')" = 1 ]; then
  rm -f "$HOST_CONFIG_FILE"
  printf 'error: Lavish Editor poll response was interrupted\ncode: SERVER_ERROR\n'
else
  printf 'session:\n  status: ended\n  ended_by: user\n'
fi
SH
chmod +x "$HOST_BIN/lavish-axi"
# Re-reading the session makes its saved endpoint authoritative without a
# Firstmate route record, even when the same artifact is subsequently reopened.
for endpoint in '127.0.0.1:14387' 'board.example:24387' '[::1]:34387'; do
  lavish_session "$HOST_ART" "http://$endpoint/session/0123456789abcdef"
  : > "$HOST_SEEN"
  PATH="$HOST_BIN:$PATH" HOST_SEEN="$HOST_SEEN" LAVISH_AXI_HOST=wrong.example \
    LAVISH_AXI_PORT=44387 FM_HOME="$HOST_HOME" \
    "$ROOT/bin/fm-procevent-lavish.sh" poll "$HOST_ART" >/dev/null
  expected=${endpoint//\[/}; expected=${expected//\]/}
  [ "$(cat "$HOST_SEEN")" = "$expected" ] \
    || fail "poll did not derive the endpoint from the Unicode-path board session"
done
pass "poll derives host and port from the artifact session, not ambient or configured routing"

lavish_session "$HOST_ART"
: > "$HOST_SEEN"
PATH="$HOST_BIN:$PATH" HOST_SEEN="$HOST_SEEN" HOST_RETRY=1 \
  HOST_CONFIG_FILE="$HOST_HOME/config/lavish-axi-host" LAVISH_AXI_HOST=ambient.example \
  LAVISH_AXI_PORT=44387 FM_LAVISH_POLL_RETRY_DELAY=1 FM_HOME="$HOST_HOME" \
  "$ROOT/bin/fm-procevent-lavish.sh" poll "$HOST_ART" >/dev/null
printf '%s\n%s\n' '127.0.0.1:14387' '127.0.0.1:14387' > "$HOST_HOME/expected"
cmp -s "$HOST_HOME/expected" "$HOST_SEEN" \
  || fail "a retry switched away from the session server after config removal"
pass "quiet retries use the board session regardless of configuration changes"

# Route lookup is read-only and precedes reply consumption. Bad or absent
# session evidence never falls back to an unrelated daemon or loses the reply.
BAD_STORE="$TMP_ROOT/bad-lavish-state"
mkdir -p "$BAD_STORE"
for shape in missing malformed no-session invalid-url; do
  rm -f "$BAD_STORE/state.json"
  case "$shape" in
    malformed) printf '{private_fixture_text' > "$BAD_STORE/state.json" ;;
    no-session) printf '{"sessions":{}}\n' > "$BAD_STORE/state.json" ;;
    invalid-url) LAVISH_AXI_STATE_DIR="$BAD_STORE" lavish_session "$HOST_ART" 'not-a-url' ;;
  esac
  printf 'reply to preserve\n' > "$HOST_HOME/reply"
  : > "$HOST_SEEN"
  bad_status=0
  bad_out=$(PATH="$HOST_BIN:$PATH" HOST_SEEN="$HOST_SEEN" LAVISH_AXI_HOST=wrong.example \
    LAVISH_AXI_STATE_DIR="$BAD_STORE" FM_LAVISH_POLL_RETRY_DELAY=1 FM_HOME="$HOST_HOME" \
    "$ROOT/bin/fm-procevent-lavish.sh" poll "$HOST_ART" \
    --agent-reply-file "$HOST_HOME/reply" 2>&1) || bad_status=$?
  [ "$bad_status" -ne 0 ] || fail "$shape session evidence was accepted"
  [ ! -s "$HOST_SEEN" ] || fail "$shape session evidence reached the CLI"
  [ "$(cat "$HOST_HOME/reply")" = 'reply to preserve' ] \
    || fail "$shape session evidence consumed the staged reply"
  assert_not_contains "$bad_out" private_fixture_text "JSON errors must not print session content"
done
pass "missing or unreadable session routing preserves replies and never guesses another server"

# Lavish rewrites its shared session store in place, so a poll can read an empty
# or partial snapshot. That is a quiet retry: never a missing session, never a
# stopped listener, and the staged reply is posted only once routing resolves.
TORN_STORE="$TMP_ROOT/torn-lavish-state"
mkdir -p "$TORN_STORE"
LAVISH_AXI_STATE_DIR="$TORN_STORE" lavish_session "$HOST_ART"
mv "$TORN_STORE/state.json" "$TORN_STORE/complete"
TORN_BIN=$(fm_fakebin "$TMP_ROOT/torn-session-bin")
TORN_REAL_PERL=$(command -v perl) || fail "this host has no perl to observe routing retry waits"
cat > "$TORN_BIN/perl" <<'SH'
#!/usr/bin/env bash
if [ "${1-}" = '-MTime::HiRes=clock_gettime,sleep,CLOCK_MONOTONIC' ]; then
  "$TORN_REAL_PERL" "$@" || exit "$?"
  printf 'waited\n' > "$TORN_RETRY_SEEN"
  exit 0
fi
exec "$TORN_REAL_PERL" "$@"
SH
chmod +x "$TORN_BIN/perl"
for shape in empty partial; do
  case "$shape" in
    empty) : > "$TORN_STORE/state.json" ;;
    partial) head -c 24 "$TORN_STORE/complete" > "$TORN_STORE/state.json" ;;
  esac
  printf 'reply to deliver\n' > "$HOST_HOME/reply"
  : > "$HOST_SEEN"
  : > "$HOST_SEEN.argv"
  printf '%s\0' poll "$HOST_ART" --agent-reply 'reply to deliver' > "$TORN_STORE/expected-argv"
  PATH="$TORN_BIN:$HOST_BIN:$PATH" HOST_SEEN="$HOST_SEEN" LAVISH_AXI_HOST=wrong.example \
    TORN_REAL_PERL="$TORN_REAL_PERL" TORN_RETRY_SEEN="$TORN_STORE/$shape.retry" \
    LAVISH_AXI_STATE_DIR="$TORN_STORE" FM_LAVISH_POLL_RETRY_DELAY=1 FM_HOME="$HOST_HOME" \
    "$ROOT/bin/fm-procevent-lavish.sh" poll "$HOST_ART" \
    --agent-reply-file "$HOST_HOME/reply" > "$TORN_STORE/out" 2>&1 &
  torn_pid=$!
  wait_for "$TORN_STORE/$shape.retry" \
    || fail "a $shape session-store snapshot never reached the routing retry wait"
  kill -0 "$torn_pid" 2>/dev/null || fail "a $shape session-store snapshot stopped the listener"
  [ ! -s "$HOST_SEEN" ] || fail "a $shape session-store snapshot reached the CLI"
  [ "$(cat "$HOST_HOME/reply")" = 'reply to deliver' ] \
    || fail "a $shape session-store snapshot consumed the staged reply"
  cat "$TORN_STORE/complete" > "$TORN_STORE/state.json"
  wait "$torn_pid" || fail "poll did not recover once the $shape session store was rewritten"
  [ "$(cat "$HOST_SEEN")" = '127.0.0.1:14387' ] \
    || fail "poll did not route to the board session after a $shape snapshot"
  cmp -s "$TORN_STORE/expected-argv" "$HOST_SEEN.argv" \
    || fail "the recovered $shape poll did not receive the exact staged reply in exactly one CLI invocation"
  assert_contains "$(cat "$TORN_STORE/out")" 'status: ended' \
    "the recovered poll returns the published result"
  assert_not_contains "$(cat "$TORN_STORE/out")" NOT_FOUND \
    "a $shape session-store snapshot is not a missing session"
  assert_absent "$HOST_HOME/reply" "the recovered poll posts the staged reply"
done
pass "a half-written session store is retried quietly instead of stopping the listener"

# The adapter, not the runner, decides which results end a Lavish source. A
# final feedback delivery still classifies as feedback for the handler while
# reporting terminal, because the published poll marks that last delivery with
# session_ended and stops producing results afterward.
TRM="$TMP_ROOT/terminal-verdict"
printf 'session:\n  file: /a.html\n  status: feedback\n  session_ended: true\n  ended_by: user\n' > "$TRM"
assert_contains "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$TRM")" feedback \
  "a final feedback delivery still classifies as feedback for the handler"
"$ROOT/bin/fm-procevent-lavish.sh" terminal "$TRM" \
  || fail "a feedback delivery carrying session_ended was not reported terminal"
printf 'session:\n  file: /a.html\n  status: feedback\n' > "$TRM"
"$ROOT/bin/fm-procevent-lavish.sh" terminal "$TRM" \
  && fail "an ordinary feedback delivery was reported terminal"
printf 'session:\n  file: /a.html\n  status: ended\n  ended_by: user\n' > "$TRM"
"$ROOT/bin/fm-procevent-lavish.sh" terminal "$TRM" || fail "an ended session was not reported terminal"
printf 'error: No active Lavish Editor session for this file\ncode: NOT_FOUND\n' > "$TRM"
"$ROOT/bin/fm-procevent-lavish.sh" terminal "$TRM" || fail "a missing session was not reported terminal"
printf 'session:\n  file: /a.html\n  status: waiting\n' > "$TRM"
"$ROOT/bin/fm-procevent-lavish.sh" terminal "$TRM" && fail "a waiting session was reported terminal"
printf '%s\n' 'error: Lavish Editor poll listener was replaced by a takeover' 'code: LISTENER_REPLACED' \
  'help[1]: Re-run lavish-axi poll /a.html only if you intend to take over listening' > "$TRM"
"$ROOT/bin/fm-procevent-lavish.sh" terminal "$TRM" \
  && fail "a listener replaced by another poll was reported terminal"
printf 'session:\n  file: /a.html\n  status: browser_disconnected\n' > "$TRM"
"$ROOT/bin/fm-procevent-lavish.sh" terminal "$TRM" \
  && fail "a browser-disconnected session was reported terminal"
printf 'garbage that is not a session block\n' > "$TRM"
"$ROOT/bin/fm-procevent-lavish.sh" terminal "$TRM" && fail "an unreadable result was reported terminal"
printf 'session:\n  file: /a.html\n  status: feedback\nfeedback[1]{text}:\n  session_ended: true\n' > "$TRM"
"$ROOT/bin/fm-procevent-lavish.sh" terminal "$TRM" \
  && fail "prompt payload text was read as a session-level terminal marker"
pass "the adapter owns which Lavish results end a source, and payload text cannot forge one"

# The adapter, not the runner, decides which Lavish results are routine no-ops
# the runner should record without announcing. Exercised through the published
# `silent` command's exit status, which is the whole contract the runner reads.
SIL="$TMP_ROOT/silent-verdict"
silent_says() {  # <expected: yes|no> <description>
  if "$ROOT/bin/fm-procevent-lavish.sh" silent "$SIL" >/dev/null 2>&1; then
    [ "$1" = yes ] || fail "silent suppressed a result that must reach the handler: $2"
  else
    [ "$1" = no ] || fail "silent announced a result that carries no news: $2"
  fi
}
printf 'session:\n  file: /a.html\n  status: ended\n  ended_by: user\n' > "$SIL"
silent_says yes "an ended session carrying nothing is an empty board close"
printf 'session:\n  file: /a.html\n  status: ended\n  ended_by: user\nprompts[0]{tag,text}:\n' > "$SIL"
silent_says no "a declared-empty content block is still present"
printf 'session:\n  file: /a.html\n  status: ended\n  ended_by: user\nprompts[many]{tag,text}:\n' > "$SIL"
silent_says no "a malformed top-level content header is indeterminate"
printf 'session:\n  file: /a.html\n  status: feedback\n  session_ended: true\n  ended_by: user\nfeedback[1]{text}:\n  ship it\n' > "$SIL"
silent_says no "a Send & End close carrying the captain's answer is news"
printf 'session:\n  file: /a.html\n  status: feedback\nprompts[1]{tag,text}:\n  "message","some prose"\n' > "$SIL"
silent_says no "a freeform captain message is news"
printf 'session:\n  file: /a.html\n  status: ended\n  ended_by: user\nprompts[1]{tag,text}:\n  "choice","late answer"\n' > "$SIL"
silent_says no "an ended session still carrying content is never assumed empty"
printf 'session:\n  file: /a.html\n  status: waiting\n' > "$SIL"
silent_says no "a waiting session proves nothing about what was said"
printf 'session:\n  file: /a.html\n  status: browser_disconnected\n' > "$SIL"
silent_says yes "a browser disconnect carries no answer and keeps the session open"
printf 'error: No active Lavish Editor session for this file\ncode: NOT_FOUND\n' > "$SIL"
silent_says no "a missing session is not a no-op"
printf 'error: Lavish Editor poll response was interrupted\ncode: SERVER_ERROR\n' > "$SIL"
silent_says no "a server error is not a no-op"
printf 'garbage that is not a session block\n' > "$SIL"
silent_says no "an unreadable result fails closed and is announced"
printf 'session:\n  file: /a.html\n  status: ended\n  ended_by: user\nfeedback[1]{text}:\n  prompts[0]{x}:\n' > "$SIL"
silent_says no "indented payload text cannot forge an empty content block"
# A content check that cannot complete is not proof that nothing was said. Root
# reads through the mode bits, so this drives the real distinction only where
# the filesystem can actually deny the read.
if [ "$(id -u)" != 0 ]; then
  printf 'session:\n  file: /a.html\n  status: ended\n  ended_by: user\n' > "$SIL"
  chmod 000 "$SIL"
  silent_says no "a content check that cannot complete announces rather than assuming silence"
  chmod 600 "$SIL"
fi
pass "the adapter owns which Lavish results are silent, and fails closed on everything else"

# `read` is the handler's presentation of a captured result. Exercised through
# the published command against representative captures, not by inspecting the
# adapter's source. A tag=message row is the session-ending freeform message
# and must appear as its own field, not as just another annotation.
test_lavish_result_read

# The runner's silence seam is generic and closed by default: an adapter with no
# `silent` command must keep announcing, so adding the seam changed nothing for
# every adapter that has no notion of a no-op.
printf 'session:\n  file: /a.html\n  status: ended\n  ended_by: user\n' > "$SIL"
for adapter in remote-reply when; do
  ! "$ROOT/bin/fm-procevent-$adapter.sh" silent "$SIL" >/dev/null 2>&1 \
    || fail "the $adapter adapter declared silence without implementing the seam"
done
pass "an adapter with no silence verdict keeps announcing every result"

# --- the loss limitation is stated on the public interface ------------------
# Checked through --help, the operator-facing surface, rather than by reading
# implementation bytes.
adapter_help=$("$ROOT/bin/fm-procevent-lavish.sh" --help 2>&1 || true)
assert_contains "$adapter_help" "destructively clears" \
  "the adapter's help states the destructive-source loss limitation"
assert_contains "$adapter_help" "Never describe" \
  "the adapter's help forbids an at-least-once or lossless description"
assert_contains "$adapter_help" "read <result-file>" \
  "the adapter's help publishes the structured read command"

runner_help=$("$ROOT/bin/fm-procevent.sh" --help 2>&1 || true)
assert_contains "$runner_help" "Durability boundary" \
  "the runner's help scopes what it actually proves"
assert_not_contains "$runner_help" "exactly-once" \
  "the runner's help claims no exactly-once delivery"
pass "the published interfaces state the loss limitation and claim no lossless delivery"

# --- launch pacing and guard startup ----------------------------------------

FAST_SOURCE="$TMP_ROOT/fast-source.sh"
cat > "$FAST_SOURCE" <<'SH'
#!/usr/bin/env bash
perl -MTime::HiRes=time -e 'printf "%.6f\n", time' >> "$1"
exit 1
SH
chmod +x "$FAST_SOURCE"

STORM_SOURCE="$TMP_ROOT/storm-source.sh"
cat > "$STORM_SOURCE" <<'SH'
#!/usr/bin/env bash
# Record the launch-pacing stamp this launch's runner persisted just before
# running it: the runner's own launch time, free of this script's startup delay.
stamps=("$2"/state/procevent/*.last-launch)
cat -- "${stamps[@]}" >> "$1" 2>/dev/null || printf 'missing\n' >> "$1"
# The orphaned reconcile waits for this launch's runner to exit, so it always
# finds the source unowned and relaunches it rather than racing that runner's
# claim release and sometimes ending the storm.
FM_HOME="$2" perl -MPOSIX=setsid -e '
  my ($runner, @command) = @ARGV;
  defined(my $pid = fork) or exit 1;
  exit 0 if $pid;
  setsid() >= 0 or exit 1;
  open STDIN, "<", "/dev/null" or exit 1;
  open STDOUT, ">", "/dev/null" or exit 1;
  open STDERR, ">", "/dev/null" or exit 1;
  select undef, undef, undef, 0.05 while kill 0, $runner;
  exec @command;
' "$PPID" "$3/bin/fm-procevent.sh" reconcile
exit 1
SH
chmod +x "$STORM_SOURCE"

HFLOOR="$TMP_ROOT/launch-floor"; new_home "$HFLOOR"
fm_test_track_procevent_home "$HFLOOR"
pe_register "$HFLOOR" lavish floor-src -- \
  "$STORM_SOURCE" "$TMP_ROOT/launch-times" "$HFLOOR" "$ROOT" \
  || fail "fixture step failed: register floor-src"
# The orphaned reconciles never refresh the owner lease, so it alone ends the
# storm, however few launches a loaded host fits inside it. Keep the owner
# present while three launches happen, then retire the fixture as soon as
# sampled rather than leaving its orphan loop running alongside the remaining
# tests. The floor is longer than one unthrottled relaunch cycle, so launches
# that skipped it would show up as too close together.
FM_PROCEVENT_OWNER_LEASE_SECONDS=30 FM_PROCEVENT_OWNER_CHECK_SECONDS=1 \
  FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=3 pe "$HFLOOR" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HFLOOR"
floor_progress=0
floor_launched() { lines_at_least "$TMP_ROOT/launch-times" 3 || { pe "$HFLOOR" list >/dev/null; return 1; }; }
fm_test_wait_until --progress-file "$TMP_ROOT/launch-times" -- floor_launched && floor_progress=1
[ "$floor_progress" -eq 1 ] \
  || fail "the orphan-storm fixture stopped relaunching its source command"
launch_count=$(wc -l < "$TMP_ROOT/launch-times" | tr -d ' ')
launch_gap=$(perl -e '
  my $floor = shift;
  my @t = <>;
  for my $k (1 .. $#t) {
    my $gap = $t[$k] - $t[$k - 1];
    if ($gap < $floor) { printf "%.3f", $gap; last }
  }
' 3 "$TMP_ROOT/launch-times")
pe "$HFLOOR" retire floor-src >/dev/null \
  || fail "fixture step failed: retire floor-src"
[ -z "$launch_gap" ] \
  || fail "an orphaned source relaunched ${launch_gap}s after its previous launch, inside its 3s launch floor"
[ "$launch_count" -le 6 ] \
  || fail "an orphaned source stormed $launch_count launches during its owner-dead grace window"
pass "an orphaned source command obeys the launch floor during its grace window"

HPACE="$TMP_ROOT/registration-pacing"; new_home "$HPACE"
fm_test_track_procevent_home "$HPACE"
PACE_LOG="$TMP_ROOT/registration-pacing.log"
# A runner sleeps out a launch floor only from the pacing stamp a prior launch
# left on disk, so observe that persisted input instead of timing the attached
# replacement start, which alone can outrun any fixed bound on a loaded host.
# The first launch must leave its floor behind, or the absence below proves
# nothing.
pace_stamp_count() {
  find "$HPACE/state/procevent" -maxdepth 1 -type f -name 'pace-src.*last-launch' \
    | wc -l | tr -d ' '
}
pe_register "$HPACE" lavish pace-src -- "$FAST_SOURCE" "$PACE_LOG" >/dev/null \
  || fail "fixture step failed: register pace-src"
FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=3600 pe "$HPACE" start pace-src >/dev/null \
  || fail "fixture step failed: start pace-src"
[ "$(pace_stamp_count)" = 1 ] || fail "the first launch left no launch floor behind"
pe "$HPACE" retire pace-src >/dev/null \
  || fail "fixture step failed: retire pace-src"
pe_register "$HPACE" lavish pace-src -- "$FAST_SOURCE" "$PACE_LOG" >/dev/null \
  || fail "fixture step failed: register pace-src"
[ "$(pace_stamp_count)" = 0 ] \
  || fail "a replacement registration inherited the prior launch floor"
FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=3600 pe "$HPACE" start pace-src >/dev/null \
  || fail "the replacement registration failed"
[ "$(wc -l < "$PACE_LOG" | tr -d ' ')" = 2 ] \
  || fail "a replacement registration did not launch immediately"
[ "$(pace_stamp_count)" = 1 ] || fail "replacement registrations accumulated stale pacing state"
pass "a replacement registration starts with one fresh launch floor"

HPACE_RACE="$TMP_ROOT/registration-pacing-race"; new_home "$HPACE_RACE"
fm_test_track_procevent_home "$HPACE_RACE"
PACE_RACE_LOG="$TMP_ROOT/registration-pacing-race.log"
pe_register "$HPACE_RACE" lavish pace-race-src -- "$FAST_SOURCE" "$PACE_RACE_LOG" >/dev/null \
  || fail "fixture step failed: register pace-race-src"
FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=3 pe "$HPACE_RACE" start pace-race-src >/dev/null \
  || fail "fixture step failed: start pace-race-src"
# The superseded runner sleeps out its whole floor before it rechecks the
# registration, so the floor must outlast the claim wait and re-registration
# below even on a loaded machine; a 3s floor let the stale command launch.
FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=15 \
  pe "$HPACE_RACE" start pace-race-src > "$TMP_ROOT/registration-pacing-race.out" 2>&1 &
PACE_RACE_PID=$!
wait_for "$FM_PROCEVENT_CLAIM_ROOT/pace-race-src.claim" \
  || fail "the superseded pacing fixture did not claim its registration"
[ "$(wc -l < "$PACE_RACE_LOG" | tr -d ' ')" = 1 ] \
  || fail "the superseded pacing fixture was not waiting on its launch floor"
pe_register "$HPACE_RACE" lavish pace-race-src -- "$FAST_SOURCE" "$PACE_RACE_LOG" >/dev/null \
  || fail "fixture step failed: register pace-race-src"
wait "$PACE_RACE_PID" || fail "the superseded paced runner failed"
[ "$(wc -l < "$PACE_RACE_LOG" | tr -d ' ')" = 1 ] \
  || fail "the superseded paced runner invoked its stale command"
# The runner marker is written before the launch floor is waited on, and a home
# sweep counts a marker with no owned claim as a preflight failure. A superseded
# generation that exits without clearing its marker therefore makes the whole
# home refuse to sweep, so assert the marker is gone and the sweep still runs.
assert_absent "$HPACE_RACE/state/procevent/pace-race-src.runner" \
  "a superseded paced runner leaves no runner marker behind"
FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=3 pe "$HPACE_RACE" start pace-race-src >/dev/null \
  || fail "fixture step failed: start pace-race-src"
PACE_RACE_STAMPS=$(find "$HPACE_RACE/state/procevent" -maxdepth 1 -type f \
  -name 'pace-race-src.*.last-launch' | wc -l | tr -d ' ')
[ "$PACE_RACE_STAMPS" = 1 ] \
  || fail "a superseded sleeping runner recreated stale pacing state"
pass "a superseded sleeping runner cannot recreate stale pacing state"

HCOMMIT="$TMP_ROOT/registration-commit"; new_home "$HCOMMIT"
fm_test_track_procevent_home "$HCOMMIT"
COMMIT_LOG="$TMP_ROOT/registration-commit.log"
mkdir -p "$HCOMMIT/state/procevent/commit-src.1-2.last-launch"
pe_register "$HCOMMIT" lavish commit-src -- "$FAST_SOURCE" "$COMMIT_LOG" >/dev/null \
  || fail "post-commit pacing cleanup made registration report failure"
FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1 pe "$HCOMMIT" start commit-src >/dev/null \
  || fail "a successfully published registration was not executable"
[ "$(wc -l < "$COMMIT_LOG" | tr -d ' ')" = 1 ] \
  || fail "the committed registration did not invoke its source"
pass "post-commit pacing cleanup cannot veto registration publication"

HROLLBACK="$TMP_ROOT/rollback-pacing"; new_home "$HROLLBACK"
fm_test_track_procevent_home "$HROLLBACK"
ROLLBACK_LOG="$TMP_ROOT/rollback-pacing.log"
pe_register "$HROLLBACK" lavish rollback-src -- "$FAST_SOURCE" "$ROLLBACK_LOG" >/dev/null \
  || fail "fixture step failed: register rollback-src"
FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1 pe "$HROLLBACK" start rollback-src >/dev/null \
  || fail "fixture step failed: start rollback-src"
ROLLBACK_STAMP=
for candidate in "$HROLLBACK/state/procevent"/rollback-src.*.last-launch; do
  [ -f "$candidate" ] && ROLLBACK_STAMP=$candidate
done
[ -n "$ROLLBACK_STAMP" ] || fail "the first launch did not persist its pacing state"
# Seed a stamp one floor ahead of this boot's monotonic clock, as a reading
# taken before a reboot would be. The runner rewrites the stamp on the same
# clock just before it launches, so that rewrite shows whether it slept out the
# floor, however long a loaded host takes to reach it. A runner that honoured
# the stale stamp sleeps at least one floor and then returns on its own.
rollback_floor=60
rollback_started=$(perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e \
  'printf "%.6f\n", clock_gettime(CLOCK_MONOTONIC)')
perl -e 'printf "%.6f\n", $ARGV[0] + $ARGV[1]' "$rollback_started" "$rollback_floor" \
  > "$ROLLBACK_STAMP"
FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=$rollback_floor pe "$HROLLBACK" start rollback-src >/dev/null \
  || fail "the rollback-paced source failed"
[ "$(wc -l < "$ROLLBACK_LOG" | tr -d ' ')" = 2 ] \
  || fail "the rollback-paced source did not invoke twice"
rollback_delay=$(perl -e '
  my ($started, $floor, $path) = @ARGV;
  open my $in, "<", $path or exit 1;
  my $launched = <$in>;
  defined $launched or exit 1;
  my $delay = $launched - $started;
  printf "%.3f\n", $delay if $delay >= $floor;
' "$rollback_started" "$rollback_floor" "$ROLLBACK_STAMP") \
  || fail "the rollback-paced launch left no readable pacing state"
[ -z "$rollback_delay" ] \
  || fail "a pre-reboot monotonic stamp delayed the first launch by ${rollback_delay}s"
pass "a pre-reboot monotonic stamp is treated as expired"

# The storm's own launches are the peer cycles: the 30 s lease spans at most ten
# 3 s-floored launches, so twenty without a quiet window mean it survived.
storm_quiet() {
  local before
  before=$(wc -l < "$TMP_ROOT/launch-times" | tr -d ' ')
  printf '%s\n' "$before" > "$TMP_ROOT/storm-launches"
  sleep 2
  [ "$before" = "$(wc -l < "$TMP_ROOT/launch-times" | tr -d ' ')" ]
}
wc -l < "$TMP_ROOT/launch-times" | tr -d ' ' > "$TMP_ROOT/storm-launches"
fm_test_wait_until --cycles 20 "$TMP_ROOT/storm-launches" -- storm_quiet \
  || fail "an orphaned self-relaunching source survived its expired owner lease"
pass "an expired owner lease stops a self-relaunching source generation"

HRECREATED="$TMP_ROOT/recreated-owner"; new_home "$HRECREATED"
fm_test_track_procevent_home "$HRECREATED"
RECREATED_TRIGGER="$TMP_ROOT/recreated-owner.trigger"
pe_register "$HRECREATED" lavish recreated-src -- \
  "$BLOCKER" "$RECREATED_TRIGGER" "recreated payload" >/dev/null \
  || fail "fixture step failed: register recreated-src"
(
  fm_test_export_sleep_counter cmd_owner_watchdog
  FM_TEST_SLEEP_COUNT="$TMP_ROOT/recreated-checks" FM_PROCEVENT_OWNER_LEASE_SECONDS=30 \
    FM_PROCEVENT_OWNER_CHECK_SECONDS=1 pe "$HRECREATED" reconcile >/dev/null
) || fail "fixture step failed: reconcile HRECREATED"
RECREATED_RUNNER_PID=$(runner_pid "$HRECREATED/state/procevent/recreated-src.runner") \
  || fail "the recreated-path fixture never launched its source"
mv "$HRECREATED/state" "$TMP_ROOT/recreated-owner-old-state"
pe_register "$HRECREATED" lavish recreated-src -- \
  "$BLOCKER" "$RECREATED_TRIGGER" "replacement payload" >/dev/null \
  || fail "fixture step failed: register recreated-src"
FM_PROCEVENT_OWNER_LEASE_SECONDS=30 FM_PROCEVENT_OWNER_CHECK_SECONDS=1 \
  pe "$HRECREATED" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HRECREATED"
# The old runner's owner guard sees the new state root within a few of its own
# checks; its 30 s lease would end it only after dozens.
fm_test_wait_until --cycles 10 "$TMP_ROOT/recreated-checks" \
  -- gone "$RECREATED_RUNNER_PID" || fail "a fresh lease at a recreated state path preserved the old runner"
pass "a recreated state path does not preserve the old runner"

HGUARDFAIL="$TMP_ROOT/guard-failure"; new_home "$HGUARDFAIL"
fm_test_track_procevent_home "$HGUARDFAIL"
pe_register "$HGUARDFAIL" lavish guard-fail-src -- "$FAST_SOURCE" "$TMP_ROOT/unguarded-launches" \
  || fail "fixture step failed: register guard-fail-src"
guard_fail_status=0
guard_fail_out=$(FM_PROCEVENT_OWNER_LEASE_SECONDS=invalid \
  pe "$HGUARDFAIL" start guard-fail-src 2>&1) || guard_fail_status=$?
[ "$guard_fail_status" -ne 0 ] || fail "a runner continued after its owner guard failed to initialize"
assert_contains "$guard_fail_out" "cannot start the runner's owner guard" \
  "guard initialization failure is reported at the runner boundary"
assert_absent "$TMP_ROOT/unguarded-launches" \
  "a source command ran without a successfully initialized owner guard"
pass "a runner fails closed when its owner guard cannot initialize"

HATTACHED="$TMP_ROOT/attached-owner"; new_home "$HATTACHED"
fm_test_track_procevent_home "$HATTACHED"
ATTACHED_TRIGGER="$TMP_ROOT/attached.trigger"
pe_register "$HATTACHED" lavish attached-src -- "$BLOCKER" "$ATTACHED_TRIGGER" "attached payload" \
  || fail "fixture step failed: register attached-src"
FM_PROCEVENT_OWNER_LEASE_SECONDS=1 FM_PROCEVENT_OWNER_CHECK_SECONDS=1 \
  pe "$HATTACHED" start attached-src > "$TMP_ROOT/attached.out" 2>&1 &
ATTACHED_START_PID=$!
wait_for "$HATTACHED/state/procevent/attached-src.runner" \
  || fail "the attached start never launched its source"
sleep 4
kill -0 "$ATTACHED_START_PID" 2>/dev/null \
  || fail "a foreground start lost its owner lease while its caller remained attached"
touch "$ATTACHED_TRIGGER"
wait "$ATTACHED_START_PID" || fail "the attached start did not complete after its source returned"
assert_contains "$(cat "$TMP_ROOT/attached.out")" "captured:" \
  "the attached source result was not captured"
pass "a foreground start refreshes its lease while its caller remains attached"

HCLOCK="$TMP_ROOT/lease-clock"; new_home "$HCLOCK"
fm_test_track_procevent_home "$HCLOCK"
CLOCK_TRIGGER="$TMP_ROOT/lease-clock.trigger"
CLOCK_STATE="$TMP_ROOT/lease-clock-state"
CLOCK_BIN=$(fm_fakebin "$TMP_ROOT/lease-clock-bin")
REAL_DATE=$(command -v date) || fail "the lease clock fixture requires date"
cat > "$CLOCK_BIN/date" <<SH
#!/usr/bin/env bash
if [ "\${1-}" = +%s ]; then
  while ! mkdir "$CLOCK_STATE.lock" 2>/dev/null; do sleep 0.01; done
  value=0
  [ ! -f "$CLOCK_STATE" ] || value=\$(cat "$CLOCK_STATE")
  value=\$((value + 10000))
  printf '%s\n' "\$value" > "$CLOCK_STATE"
  rmdir "$CLOCK_STATE.lock"
  printf '%s\n' "\$value"
  exit 0
fi
exec "$REAL_DATE" "\$@"
SH
chmod +x "$CLOCK_BIN/date"
pe_register "$HCLOCK" lavish lease-clock-src -- \
  "$BLOCKER" "$CLOCK_TRIGGER" "clock payload" >/dev/null \
  || fail "fixture step failed: register lease-clock-src"
PATH="$CLOCK_BIN:$PATH" FM_PROCEVENT_OWNER_LEASE_SECONDS=1 FM_PROCEVENT_OWNER_CHECK_SECONDS=1 \
  pe "$HCLOCK" start lease-clock-src > "$TMP_ROOT/lease-clock.out" 2>&1 &
CLOCK_START_PID=$!
wait_for "$HCLOCK/state/procevent/lease-clock-src.runner" \
  || fail "the clock-shift fixture never launched its source"
sleep 4
kill -0 "$CLOCK_START_PID" 2>/dev/null \
  || fail "wall-clock corrections expired a live foreground owner"
touch "$CLOCK_TRIGGER"
wait "$CLOCK_START_PID" || fail "the clock-shift fixture did not complete"
pass "wall-clock corrections do not alter owner lease age"

HDETACHED="$TMP_ROOT/detached-attached-owner"; new_home "$HDETACHED"
fm_test_track_procevent_home "$HDETACHED"
DETACHED_TRIGGER="$TMP_ROOT/detached-attached.trigger"
pe_register "$HDETACHED" lavish detached-attached-src -- \
  "$BLOCKER" "$DETACHED_TRIGGER" "detached attached payload" \
  || fail "fixture step failed: register detached-attached-src"
FM_PROCEVENT_OWNER_LEASE_SECONDS=1 FM_PROCEVENT_OWNER_CHECK_SECONDS=1 FM_HOME="$HDETACHED" \
  perl -MPOSIX=setsid -e 'setsid() >= 0 or exit 1; exec @ARGV' \
    "$ROOT/bin/fm-procevent.sh" start detached-attached-src \
    > "$TMP_ROOT/detached-attached.out" 2>&1 &
DETACHED_START_PID=$!
DETACHED_RUNNER_PID=$(runner_pid "$HDETACHED/state/procevent/detached-attached-src.runner") \
  || fail "the detachable foreground start never launched its source"
kill "$DETACHED_START_PID"
wait "$DETACHED_START_PID" 2>/dev/null || true
if ! wait_gone "$DETACHED_RUNNER_PID"; then
  pe "$HDETACHED" retire detached-attached-src >/dev/null 2>&1 || true
  fail "an orphaned attached-start keeper preserved its owner's lease"
fi
pass "an attached-start keeper stops refreshing after its parent exits"

HREUSED_GROUP="$TMP_ROOT/reused-runner-group"; new_home "$HREUSED_GROUP"
fm_test_track_procevent_home "$HREUSED_GROUP"
REUSED_GROUP_MARKER="$TMP_ROOT/reused-runner-group.marker"
REUSED_GROUP_TRIGGER="$TMP_ROOT/reused-runner-group.trigger"
REUSED_GROUP_BIN=$(fm_fakebin "$TMP_ROOT/reused-runner-group-bin")
REAL_PS=$(command -v ps) || fail "the reused-group fixture requires ps"
cat > "$REUSED_GROUP_BIN/ps" <<SH
#!/usr/bin/env bash
if [ -e "$REUSED_GROUP_MARKER" ] && [ "\${1-}" = -p ] \
  && [ "\${3-}" = -o ] && [ "\${4-}" = lstart= ]; then
  printf 'reused runner identity\n'
  exit 0
fi
exec "$REAL_PS" "\$@"
SH
chmod +x "$REUSED_GROUP_BIN/ps"
pe_register "$HREUSED_GROUP" lavish reused-runner-group-src -- \
  "$BLOCKER" "$REUSED_GROUP_TRIGGER" "reused group payload" >/dev/null \
  || fail "fixture step failed: register reused-runner-group-src"
PATH="$REUSED_GROUP_BIN:$PATH" FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-reused-group-proc" \
  FM_PROCEVENT_OWNER_LEASE_SECONDS=30 FM_PROCEVENT_OWNER_CHECK_SECONDS=1 \
  pe "$HREUSED_GROUP" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HREUSED_GROUP"
REUSED_GROUP_RUNNER=$(runner_pid "$HREUSED_GROUP/state/procevent/reused-runner-group-src.runner") \
  || fail "the reused-group fixture runner did not start"
touch "$REUSED_GROUP_MARKER"
sleep 3
kill -0 -"$REUSED_GROUP_RUNNER" 2>/dev/null \
  || fail "the guard killed a process group after its runner identity became ambiguous"
# Retiring here must read identity from the source this runner was recorded
# under, so the override stays in place: without it the read falls back to
# /proc where that exists, which is a different source than the recorded ps
# identity, and the guard would refuse this retirement on Linux while accepting
# it on macOS. Clearing the marker restores the matching identity, so this also
# asserts the complementary guarantee - once the ambiguity is gone, retirement
# reaps the whole group rather than leaving it behind.
rm -f "$REUSED_GROUP_MARKER"
PATH="$REUSED_GROUP_BIN:$PATH" FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-reused-group-proc" \
  pe "$HREUSED_GROUP" retire reused-runner-group-src >/dev/null \
  || fail "fixture step failed: retire reused-runner-group-src"
wait_gone "-$REUSED_GROUP_RUNNER" \
  || fail "retirement left the group alive once runner identity was unambiguous"
pass "a detected ambiguous reused-PID group is not signalled"

# --- an accidentally orphaned runner is bounded by its owner ----------------
#
# Reproduces the shape that wedged a host: a listener detached into its own
# process group, reparented to init when its session ended, and left running for
# a day with its blocking child - and everything that child spawned - still
# executing. The cost was not the runner itself but the process churn under it,
# which is why this asserts the whole descendant tree stops, not just the leader.
#
# Scope is asserted alongside it, in the same run and against the same stub: a
# home whose session is still there keeps its runner. Reaping that keyed on the
# script or process name instead of the owning session would take both.

ORPHAN_STUB="$TMP_ROOT/orphan-stub.sh"
cat > "$ORPHAN_STUB" <<'SH'
#!/usr/bin/env bash
# A blocking source whose child keeps spawning processes, which is what a poll
# stub waiting on a trigger file actually does. The spawn rate is what turned a
# leftover listener into a host-wide storm, so the tick log is the evidence that
# the storm stopped and not merely that one pid went away.
marker=$1
( while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
    printf 'tick\n' >> "$marker.ticks"
    sleep 0.1
  done ) &
printf '%s\n' "$!" > "$marker.descendant"
while [ ! -e "$marker.trigger" ]; do
  [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
  sleep 0.1
done
printf 'orphan payload\n'
SH
chmod +x "$ORPHAN_STUB"

# The same shape without the spawn churn, for the home that exercises explicit
# retirement rather than the storm. Retirement refuses instead of signalling
# when it cannot confirm the runner's identity, that identity is read through
# `ps`, and the churning stub above starves that read often enough to make a
# single retirement attempt a race. The storm itself is already covered against
# the churning stub by the owner-loss reaping above, which asserts the tick log
# stops, so this home only needs a reparented listener holding a real
# descendant in its group.
QUIET_STUB="$TMP_ROOT/quiet-stub.sh"
cat > "$QUIET_STUB" <<'SH'
#!/usr/bin/env bash
marker=$1
( sleep "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ) &
printf '%s\n' "$!" > "$marker.descendant"
while [ ! -e "$marker.trigger" ]; do
  [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
  sleep 0.1
done
printf 'orphan payload\n'
SH
chmod +x "$QUIET_STUB"

# Short enough to observe, and driven through the same environment a real home
# uses, so the bound under test is the shipped one rather than a test-only path.
# One source of truth for the shortened lease and check these fixtures run under.
PROOF_LEASE_SECONDS=2
PROOF_CHECK_SECONDS=1
# The stop's allowance for a stub that exits on the ordinary signal.
PROOF_PROMPT_STOP=1
# Additive scheduling slack. The strict timing case below owns and enforces its
# relation to BOUND_CHECK_SECONDS.
PROOF_LOAD_SLACK=2

orphan_pe() {  # <home> <command...>
  local home=$1
  shift
  FM_PROCEVENT_OWNER_LEASE_SECONDS="$PROOF_LEASE_SECONDS" \
    FM_PROCEVENT_OWNER_CHECK_SECONDS="$PROOF_CHECK_SECONDS" \
    FM_HOME="$home" "$ROOT/bin/fm-procevent.sh" "$@"
}

HORPHAN="$TMP_ROOT/orphan-dead-owner"; new_home "$HORPHAN"
fm_test_track_procevent_home "$HORPHAN"
HKEEP="$TMP_ROOT/orphan-live-owner"; new_home "$HKEEP"
fm_test_track_procevent_home "$HKEEP"
# Keep both owners present while constructing and checking the reproduction.
# Otherwise the first home's deliberately short lease can expire during the
# second launch, before the test has even established a live descendant.
keep_setup_owner() {
  local home=$1 marker=$2 started=$SECONDS
  # shellcheck source=bin/fm-procevent-lib.sh
  . "$ROOT/bin/fm-procevent-lib.sh"
  while [ -e "$marker" ] && [ "$((SECONDS - started))" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do
    fm_procevent_owner_lease_touch "$home/state" || true
    sleep 0.25
  done
}
ORPHAN_OWNER_PRESENT="$TMP_ROOT/orphan-owner-present"
KEEP_OWNER_PRESENT="$TMP_ROOT/keep-owner-present"
touch "$ORPHAN_OWNER_PRESENT" "$KEEP_OWNER_PRESENT"
keep_setup_owner "$HORPHAN" "$ORPHAN_OWNER_PRESENT" & ORPHAN_SETUP_OWNER=$!
keep_setup_owner "$HKEEP" "$KEEP_OWNER_PRESENT" & KEEP_SETUP_OWNER=$!
orphan_pe "$HORPHAN" register lavish orphan-src -- "$ORPHAN_STUB" "$TMP_ROOT/orphan-dead" >/dev/null \
  || fail "fixture step failed: register orphan-src"
orphan_pe "$HKEEP" register lavish keep-src -- "$QUIET_STUB" "$TMP_ROOT/orphan-live" >/dev/null \
  || fail "fixture step failed: register keep-src"
orphan_pe "$HORPHAN" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HORPHAN"
orphan_pe "$HKEEP" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HKEEP"

ORPHAN_PID=$(runner_pid "$HORPHAN/state/procevent/orphan-src.runner") \
  || fail "the dead-owner listener never recorded its runner"
KEEP_PID=$(runner_pid "$HKEEP/state/procevent/keep-src.runner") \
  || fail "the live-owner listener never recorded its runner"
wait_for "$TMP_ROOT/orphan-dead.descendant" \
  || fail "the dead-owner listener's child never spawned its own descendant"
ORPHAN_DESCENDANT=$(cat "$TMP_ROOT/orphan-dead.descendant")

# The reproduction condition itself: the listener is already an orphan in the
# kernel's sense before anything is asserted about reaping it.
orphan_ppid=$(ps -o ppid= -p "$ORPHAN_PID" 2>/dev/null | tr -d '[:space:]')
[ "$orphan_ppid" = 1 ] \
  || fail "the listener under test was not reparented away from its session (ppid $orphan_ppid)"
kill -0 -"$ORPHAN_PID" 2>/dev/null \
  || fail "the listener's process group was not running"
kill -0 "$ORPHAN_DESCENDANT" 2>/dev/null \
  || fail "the listener's descendant was not running"
pass "a detached listener starts reparented, with a live descendant tree under it"
# Start owner absence only after every initial liveness assertion succeeds.
# The lease, check cadence, detection/stop ceilings and descendant assertions
# below are unchanged; this prevents setup scheduling from consuming the case.
rm -f "$ORPHAN_OWNER_PRESENT"
wait "$ORPHAN_SETUP_OWNER"

# Only the second home's session stays present, on the same short bound, so the
# owning session is the single difference between the two listeners.
keep_owner_present() { orphan_pe "$HKEEP" reconcile >/dev/null 2>&1 || true; sleep 0.25; }

# The timing case below pins the bound's worst case; this one asserts that the
# reaping happens at all, while the other home's owner stays present. The
# descendant goes down with the same group signal.
reaped_keeping_owner() { keep_owner_present; gone "$1"; }
fm_test_wait_until --progress-file "$TMP_ROOT/orphan-dead.descendant" -- reaped_keeping_owner "-$ORPHAN_PID" \
  || fail "a listener whose owning session was gone kept its process group running"
fm_test_wait_until --progress-file "$TMP_ROOT/orphan-dead.descendant" -- reaped_keeping_owner "$ORPHAN_DESCENDANT" \
  || fail "a listener whose owning session was gone left a descendant running"
pass "a listener whose owning session is gone stops itself and its whole process group"

keep_owner_present
before=$(wc -l < "$TMP_ROOT/orphan-dead.ticks" | tr -d ' ')
deadline=$((SECONDS + 2))
while [ "$SECONDS" -lt "$deadline" ]; do keep_owner_present; done  # fixed-wait: negative-assertion - the reaped descendant must spawn nothing within this window
after=$(wc -l < "$TMP_ROOT/orphan-dead.ticks" | tr -d ' ')
[ "$before" = "$after" ] \
  || fail "the reaped listener's descendant kept spawning processes ($before then $after)"
pass "reaping the listener stops the process churn under it"

keep_owner_present
kill -0 -"$KEEP_PID" 2>/dev/null \
  || fail "an identical listener in a home whose session is still there was reaped too"
pass "an identical listener in a home whose session is still there is untouched"

# Retirement remains the explicit path, and it must reach a listener that has
# already reparented, along with everything under it.
wait_for "$TMP_ROOT/orphan-live.descendant" \
  || fail "the live-owner listener's child never spawned its own descendant"
KEEP_DESCENDANT=$(cat "$TMP_ROOT/orphan-live.descendant")
keep_owner_present
orphan_pe "$HKEEP" retire keep-src >/dev/null \
  || fail "fixture step failed: retire keep-src"
wait_gone "-$KEEP_PID" \
  || fail "retiring a source left its reparented listener's process group running"
wait_gone "$KEEP_DESCENDANT" \
  || fail "retiring a source left a descendant of its listener running"
pass "retiring a source reaps its reparented listener and every descendant under it"
rm -f "$KEEP_OWNER_PRESENT"
wait "$KEEP_SETUP_OWNER"

# --- an expired runner's guard retries unproved cleanup ---------------------
#
# A stop the guard cannot PROVE must not end the guard. A descendant still
# finishing uninterruptible work outlives even the group KILL, and a guard that
# gave up after one attempt would walk away from a still-running expired runner.
#
# The unprovable attempt is injected through the signal the real path actually
# reads: `ps` answers ONE process-group query for the runner with a group it
# does not lead, which is exactly how a stop that cannot be proved is reported.
# Every other `ps` call, and every later one, is the real command.

RETRY_HOME="$TMP_ROOT/stop-retry"; new_home "$RETRY_HOME"
fm_test_track_procevent_home "$RETRY_HOME"
RETRY_STATE="$TMP_ROOT/stop-retry-state"; mkdir -p "$RETRY_STATE"
RETRY_BIN=$(fm_fakebin "$TMP_ROOT/stop-retry-bin")
REAL_PS=$(command -v ps) || fail "this host has no ps to build the retry fixture on"
cat > "$RETRY_BIN/ps" <<SH
#!/usr/bin/env bash
if [ "\$1" = -o ] && [ "\$2" = "pgid=" ] && [ "\$3" = -p ] \\
  && [ -s "\$STOP_RETRY_STATE/target" ] \\
  && [ "\$4" = "\$(cat "\$STOP_RETRY_STATE/target")" ] \\
  && [ ! -e "\$STOP_RETRY_STATE/spent" ]; then
  : > "\$STOP_RETRY_STATE/spent"
  printf ' 999999\n'
  exit 0
fi
exec "$REAL_PS" "\$@"
SH
chmod +x "$RETRY_BIN/ps"

retry_pe() {  # <command...>
  PATH="$RETRY_BIN:$PATH" STOP_RETRY_STATE="$RETRY_STATE" \
    FM_PROCEVENT_OWNER_LEASE_SECONDS=2 FM_PROCEVENT_OWNER_CHECK_SECONDS=1 \
    FM_HOME="$RETRY_HOME" "$ROOT/bin/fm-procevent.sh" "$@"
}

# Keep the owner present until the injected stop is armed, as the orphan cases
# above do, so the short lease cannot end the runner during its own startup or
# before the test reads the pid it must arm. The lease, check cadence and
# give-up bound below are unchanged.
RETRY_OWNER_PRESENT="$TMP_ROOT/stop-retry-owner-present"
touch "$RETRY_OWNER_PRESENT"
keep_setup_owner "$RETRY_HOME" "$RETRY_OWNER_PRESENT" & RETRY_SETUP_OWNER=$!
retry_pe register lavish retry-src -- "$ORPHAN_STUB" "$TMP_ROOT/stop-retry-marker" >/dev/null \
  || fail "fixture step failed: register retry-src"
retry_pe reconcile >/dev/null \
  || fail "fixture step failed: reconcile retry_pe"
RETRY_PID=$(runner_pid "$RETRY_HOME/state/procevent/retry-src.runner") \
  || fail "the retry listener never recorded its runner"
# Armed only now: the runner already proved its own process group at startup,
# and arming earlier would fail that assertion instead of the stop under test.
printf '%s\n' "$RETRY_PID" > "$RETRY_STATE/target"
wait_for "$TMP_ROOT/stop-retry-marker.descendant" \
  || fail "the retry listener's child never spawned its own descendant"
RETRY_DESCENDANT=$(cat "$TMP_ROOT/stop-retry-marker.descendant")
rm -f "$RETRY_OWNER_PRESENT"
wait "$RETRY_SETUP_OWNER"

wait_gone "-$RETRY_PID" || fail "the guard gave up on an expired runner after a stop it could not prove"
[ -e "$RETRY_STATE/spent" ] \
  || fail "the unprovable stop attempt this test injects never happened"
wait_gone "$RETRY_DESCENDANT" \
  || fail "the guard stopped retrying before the expired runner's descendant was reaped"
pass "a stop the guard cannot prove is retried until the expired runner is reaped"

# --- a stop reaches a child that does not die on the ordinary signal ---------
#
# Every reaper here sends the ordinary stop signal to the runner's process group
# and escalates only if the group outlives it. Both halves of that escalation
# were broken, in ways that hid each other:
#
#   - The stop held the per-source lock across its wait while the runner's own
#     exit cleanup waited for that same lock, so the runner outlived the ordinary
#     signal every time and the forced kill silently became the normal path.
#   - The escalation re-derived ownership from the leader, so once the leader did
#     die to the stop's own signal it read that success as a leaderless group and
#     refused to escalate at all.
#
# With only the first repaired, the second turned every stop of a signal-proof
# child into a refusal that left it running. They are asserted together because
# they only hold together.
#
# Earlier fixtures include TERM-resistant children and deliberately kept-alive
# leaders. Below, an opted-in child kills its own recorded runner upon group
# TERM, forcing absent/zombie transitions even when runner cleanup drains children.
# The stop must retain its verified ownership proof and escalate the survivor.

# Millisecond clock for supplementary retirement and stop-window measurements;
# the healthy-stop verdict below requires attached-start status 143 (TERM).
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }

SIGNAL_PROOF_STUB="$TMP_ROOT/signal-proof-stub.sh"
cat > "$SIGNAL_PROOF_STUB" <<'SH'
#!/usr/bin/env bash
# A blocking source whose child handles the ordinary stop signal and keeps
# waiting - the shape a poll client with its own shutdown handler presents while
# a request is still outstanding. Reaching it requires a real escalation. The
# signal log is what proves the child was signalled and survived, rather than
# never having been signalled at all. The wait stays bounded so an escaped stub
# cannot outlive the suite.
marker=$1
on_signal() {
  printf 'signalled\n' >> "$marker.signals"
  # Only the absent/zombie fixtures opt in, after startup records ownership.
  # The child removes its own runner only after the stop delivers group TERM;
  # other users retain the ordinary TERM-resistant shutdown behavior.
  if [ -s "$marker.kill-leader" ]; then
    read -r leader < "$marker.kill-leader"
    [ "$leader" = "$PPID" ] || exit 76
    kill -KILL "$leader"
  fi
}
trap on_signal TERM
trap 'printf "signalled\n" >> "$marker.signals"' INT HUP
printf '%s\n' "$$" > "$marker.child"
while [ ! -e "$marker.trigger" ]; do
  [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
  sleep 0.1 &
  wait $!
done
printf 'signal-proof payload\n'
SH
chmod +x "$SIGNAL_PROOF_STUB"

trap '[ -z "${PROOF_RELEASE:-}" ] || touch "$PROOF_RELEASE"; fm_test_cleanup' EXIT
for proof_state in absent zombie; do
  HPROOF="$TMP_ROOT/signal-proof-retire-$proof_state"; new_home "$HPROOF"
  PROOF_MARKER="$HPROOF/poll"
  pe_register "$HPROOF" lavish proof-src -- "$SIGNAL_PROOF_STUB" "$PROOF_MARKER" >/dev/null
  PROOF_RELEASE=
  if [ "$proof_state" = zombie ]; then
    PROOF_RELEASE="$HPROOF/reap"
    FM_HOME="$HPROOF" FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-proof-proc" \
      perl - "$PROOF_RELEASE" "$ROOT/bin/fm-procevent.sh" _start proof-src >"$HPROOF/start.log" 2>&1 <<'PL' &
my $release = shift @ARGV;
defined(my $pid = fork) or exit 125;
if ($pid == 0) {
  setpgrp(0, 0) or exit 125;
  $ENV{FM_PROCEVENT_RUNNER_GROUP} = $$;
  exec @ARGV;
  exit 125;
}
my $deadline = time + ($ENV{FM_TEST_STUB_MAX_BLOCK_SECONDS} // 120);
while (!-e $release && time < $deadline) { select undef, undef, undef, 0.05; }
waitpid($pid, 0) == $pid or exit 125;
PL
  else
    FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-proof-proc" \
      pe "$HPROOF" start proof-src >"$HPROOF/start.log" 2>&1 &
  fi
  PROOF_START=$!
  PROOF_PID=$(runner_pid "$HPROOF/state/procevent/proof-src.runner") \
    || fail "the signal-proof listener never recorded its runner"
  wait_for "$PROOF_MARKER.child" || fail "the signal-proof child never started"
  PROOF_CHILD=$(cat "$PROOF_MARKER.child")
  [ "$(ps -o ppid= -p "$PROOF_CHILD" | tr -d '[:space:]')" = "$PROOF_PID" ] \
    || fail "the signal-proof child is not owned by its recorded runner"
  printf '%s\n' "$PROOF_PID" > "$PROOF_MARKER.kill-leader"
  FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-proof-proc" \
    pe "$HPROOF" retire proof-src >"$HPROOF/retire.log" 2>&1 &
  PROOF_STOP=$!
  proof_transitioned() {
    [ "$proof_state" = zombie ] || { gone "$PROOF_PID"; return; }
    case "$(ps -o stat= -p "$PROOF_PID" 2>/dev/null | tr -d '[:space:]')" in Z*) return 0 ;; esac
    return 1
  }
  proof_transition=0
  fm_test_wait_until --while-alive "$PROOF_STOP" -- proof_transitioned && proof_transition=1
  proof_survivor=0
  kill -0 "$PROOF_CHILD" 2>/dev/null && proof_survivor=1
  proof_reaped=0
  wait_gone "$PROOF_CHILD" && proof_reaped=1
  [ -z "$PROOF_RELEASE" ] || touch "$PROOF_RELEASE"
  PROOF_RELEASE=
  proof_status=0
  wait "$PROOF_STOP" || proof_status=$?
  [ "$proof_reaped" -eq 1 ] || kill -KILL -"$PROOF_PID" 2>/dev/null || true
  wait "$PROOF_START" 2>/dev/null || true
  [ "$proof_transition" -eq 1 ] || fail "the runner never became $proof_state after TERM"
  [ "$proof_survivor" -eq 1 ] || fail "no child survived the $proof_state leader's TERM"
  [ "$proof_reaped" -eq 1 ] || fail "escalation abandoned a child behind a $proof_state leader"
  [ "$proof_status" -eq 0 ] || fail "retiring the $proof_state leader's group reported failure"
  wait_gone "-$PROOF_PID" || fail "retirement left the $proof_state leader's group running"
  [ -s "$PROOF_MARKER.signals" ] || fail "the signal-proof child never received TERM"
  pass "retirement escalates after TERM leaves a surviving child ($proof_state leader)"
done
trap fm_test_cleanup EXIT

# --- the owner guard reaps a signal-proof child too --------------------------
#
# The guard is where the time bound on a leaked listener lives, so it is the half
# that matters most: a guard that signals, loses its leader to its own signal and
# then walks away leaves the survivor unreachable by anything at all - worse than
# no guard, because the leader it destroyed was the only proof of ownership left.

HPGUARD="$TMP_ROOT/signal-proof-guard"; new_home "$HPGUARD"
fm_test_track_procevent_home "$HPGUARD"
orphan_pe "$HPGUARD" register lavish proof-guard-src \
  -- "$SIGNAL_PROOF_STUB" "$TMP_ROOT/proof-guard" >/dev/null \
  || fail "fixture step failed: register proof-guard-src"
orphan_pe "$HPGUARD" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HPGUARD"
# The owner is kept present until the fixture is fully up, because the input
# under test is an owner that GOES AWAY, not a runner that never finished
# starting: on a loaded host the short lease here can otherwise expire while the
# runner is still between fork and its first recorded state.
guard_up() {
  [ -s "$HPGUARD/state/procevent/proof-guard-src.runner" ] && [ -s "$TMP_ROOT/proof-guard.child" ] && return 0
  orphan_pe "$HPGUARD" reconcile >/dev/null 2>&1 || true
  sleep 0.25
  return 1
}
fm_test_wait_until --progress-file "$HPGUARD/state/procevent/proof-guard-src.runner" \
  --progress-file "$TMP_ROOT/proof-guard.child" -- guard_up || fail "the guarded signal-proof listener never started"
GUARD_PID=$(runner_pid "$HPGUARD/state/procevent/proof-guard-src.runner") \
  || fail "the guarded signal-proof listener never recorded its runner"
GUARD_CHILD=$(cat "$TMP_ROOT/proof-guard.child")

# Nothing refreshes this home's lease from here on, which is the whole input.
# This case proves cleanup completes past a child that ignores the ordinary
# signal; the strict timing case below owns how long detection may take.
wait_gone "-$GUARD_PID" || fail "the guard never reaped the expired runner's group"
wait_gone "$GUARD_CHILD" \
  || fail "the guard stopped at the leader and left the signal-proof child running"
[ -s "$TMP_ROOT/proof-guard.signals" ] \
  || fail "the guarded child was never signalled, so nothing about escalation was exercised"
pass "an expired runner's guard escalates past a signal-proof child"

# --- the guard's bound is one check interval, not two ------------------------
#
# The case above proves the guard reaps at all. This one measures HOW LONG it
# may take, because that is the number the operating contract states and the one
# a later change can quietly double.
#
# The bound: the lease term, plus ONE check interval. The guard still refuses to
# act on a single failed read - the debounce case below is what defends that -
# but its two confirming reads are spaced half an interval apart, so the pair
# fits inside the one interval budgeted here. A guard that put a whole interval
# between them would spend two, and this deadline is sized to catch exactly that.
#
# THE PHASE IS OBSERVED AND ENFORCED, NOT ASSUMED. Where the lease expiry falls
# relative to the guard's own check clock decides whether a run lands near the
# bound or well inside it, and a sampled phase would let a guard spending two
# intervals slip under this deadline on a lucky alignment. So the lease is
# synchronized to the guard's own FIRST observed lease read, every later real
# read is recorded, and the case then REFUSES unless one of those reads proves
# the required phase: fresh, before expiry, and late enough that two further
# full intervals could not finish before the deadline.
#
# Pinning the phase by construction instead - from an assumed startup time - is
# what an earlier version of this case did, and it is not enough: the day
# startup reaches two seconds it silently stops rejecting a two-interval guard
# and goes on passing. A bound that cannot fail for the reason it names is the
# defect this whole delivery exists to correct, so an unestablished precondition
# refuses here rather than proceeding on trust.
BOUND_LEASE_SECONDS=7
BOUND_CHECK_SECONDS=6
# The whole-second lease comparison is part of the bound, not slack: a lease of
# N is honoured until its age reads N+1.
bound_lease_term=$((BOUND_LEASE_SECONDS + 1))
bound_detect=$((bound_lease_term + BOUND_CHECK_SECONDS))
# This stub exits on the ordinary signal, so the stop's escalation ceiling is
# not spent here; one second covers signalling and exit against a measured
# ~0.4s for a whole retire command on this host.
bound_total=$((bound_detect + PROOF_PROMPT_STOP))
# Additive load slack, under half a check interval for the reason above. The
# invariant is asserted rather than left to a comment, because a later widening
# is exactly what would disarm the deadline below.
bound_deadline_s=$((bound_total + PROOF_LOAD_SLACK))
[ "$((PROOF_LOAD_SLACK * 2))" -lt "$BOUND_CHECK_SECONDS" ] \
  || fail "the bound fixture's load slack must stay below half a check interval"

now_mono() {
  perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e \
    'printf "%.3f\n", clock_gettime(CLOCK_MONOTONIC)'
}
mono_since() {  # <monotonic-reference>: seconds elapsed, one decimal
  perl -e 'printf "%.1f\n", $ARGV[0] - $ARGV[1]' "$(now_mono)" "$1"
}

HBOUND="$TMP_ROOT/guard-bound"; new_home "$HBOUND"
fm_test_track_procevent_home "$HBOUND"
BOUND_STATE="$TMP_ROOT/guard-bound-state"; mkdir -p "$BOUND_STATE"
BOUND_BIN=$(fm_fakebin "$TMP_ROOT/guard-bound-bin")
REAL_PERL=$(command -v perl) || fail "this host has no perl to observe the guard's lease reads"
# Observes the real lease-age reads, identified by the lease-age program's own
# text, and changes nothing about what they return. The FIRST such read becomes
# the lease reference - that is the synchronization - and every later one is
# recorded with the value it read and the interval it spanned, which is the
# evidence the phase assertion below consumes.
cat > "$BOUND_BIN/perl" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case \$arg in
    *'int(\$now - \$value)'*)
      started=\$("$REAL_PERL" -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e \\
        'printf "%.6f\\n", clock_gettime(CLOCK_MONOTONIC)') || exit 1
      age=\$("$REAL_PERL" "\$@") || exit \$?
      finished=\$("$REAL_PERL" -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e \\
        'printf "%.6f\\n", clock_gettime(CLOCK_MONOTONIC)') || exit 1
      if [ ! -s "\$GUARD_BOUND_STATE/reference" ]; then
        printf '%s\\n' "\$finished" > "\$FM_HOME/state/procevent/.owner-lease" || exit 1
        printf '%s\\n' "\$finished" > "\$GUARD_BOUND_STATE/reference" || exit 1
      else
        printf '%s\\t%s\\t%s\\t%s\\n' "\$started" "\$finished" "\$age" "\${!#}" \\
          >> "\$GUARD_BOUND_STATE/reads" || exit 1
      fi
      printf '%s\\n' "\$age"
      exit 0
      ;;
  esac
done
exec "$REAL_PERL" "\$@"
SH
chmod +x "$BOUND_BIN/perl"
bound_pe() {
  PATH="$BOUND_BIN:$PATH" GUARD_BOUND_STATE="$BOUND_STATE" \
    FM_PROCEVENT_OWNER_LEASE_SECONDS="$BOUND_LEASE_SECONDS" \
    FM_PROCEVENT_OWNER_CHECK_SECONDS="$BOUND_CHECK_SECONDS" \
    FM_HOME="$HBOUND" "$ROOT/bin/fm-procevent.sh" "$@"
}
bound_pe register lavish bound-src -- "$QUIET_STUB" "$TMP_ROOT/guard-bound-marker" >/dev/null \
  || fail "fixture step failed: register bound-src"
bound_pe reconcile >/dev/null \
  || fail "fixture step failed: reconcile bound_pe"
BOUND_PID=$(runner_pid "$HBOUND/state/procevent/bound-src.runner") \
  || fail "the bound fixture's listener never recorded its runner"
wait_for "$TMP_ROOT/guard-bound-marker.descendant" \
  || fail "the bound fixture's listener never spawned its descendant"
BOUND_DESCENDANT=$(cat "$TMP_ROOT/guard-bound-marker.descendant")
# Elapsed is measured from the refresh the guard itself reads, not from a
# wall-clock moment near it, so the fixture's own startup cost cannot be
# mistaken for guard latency in either direction.
bound_reference=$(cat "$HBOUND/state/procevent/.owner-lease") \
  || fail "the bound fixture recorded no owner lease to measure against"
[ "$bound_reference" = "$(cat "$BOUND_STATE/reference" 2>/dev/null)" ] \
  || fail "the bound fixture did not synchronize its lease to an observed guard read"
while kill -0 -"$BOUND_PID" 2>/dev/null; do
  # fixed-wait: product-timeout - this case measures the guard's documented lease-plus-one-check bound
  [ "$(mono_since "$bound_reference" | cut -d. -f1)" -lt "$bound_deadline_s" ] \
    || fail "the guard exceeded its bound: group still running $(mono_since "$bound_reference")s after the last owner activity, against a documented bound of ${bound_total}s (lease term ${bound_lease_term}s + one ${BOUND_CHECK_SECONDS}s check interval + ${PROOF_PROMPT_STOP}s stop)"
  sleep 0.2
done
bound_elapsed=$(mono_since "$bound_reference")
# The loop above only ever checks the clock while the group is still alive, so a
# sampler descheduled past the deadline would see the group already gone and
# report success. Check the OBSERVED completion time too: a late observation
# must not certify timely completion.
# fixed-wait: product-timeout - the observed completion against the documented bound under test
[ "${bound_elapsed%%.*}" -lt "$bound_deadline_s" ] \
  || fail "the guard's completion was first observed ${bound_elapsed}s after the last owner activity, beyond its ${bound_deadline_s}s deadline"
# FAIL CLOSED ON THE PHASE. One recorded read must prove the run was in the part
# of the interval this deadline can actually judge: it read the synchronized
# reference, it was still fresh (pre-expiry), and it began late enough that two
# further FULL intervals could not finish before the deadline. Without such a
# read the case refuses - it does not pass on trust, however quickly the group
# happened to stop.
perl - "$BOUND_STATE/reads" "$bound_reference" "$BOUND_LEASE_SECONDS" \
  "$BOUND_CHECK_SECONDS" "$bound_deadline_s" <<'PL' \
  || fail "the bound fixture could not establish the required pre-expiry guard-read phase"
use strict;
use warnings;
my ($path, $reference, $lease, $check, $deadline) = @ARGV;
open my $reads, '<', $path or exit 1;
while (<$reads>) {
  chomp;
  my ($started, $finished, $age, $value) = split /\t/;
  next unless defined $value && $value eq $reference && $age <= $lease;
  next unless $started >= $reference && $finished >= $started;
  next unless $finished < $reference + $lease + 1;
  next unless $started + 2 * $check >= $reference + $deadline;
  printf "guard phase: fresh read %.3f-%.3fs, expiry %ss, two full intervals could not finish before %.3fs (deadline %ss)\n",
    $started - $reference, $finished - $reference, $lease + 1,
    $started - $reference + 2 * $check, $deadline;
  exit 0;
}
exit 1;
PL
wait_gone "$BOUND_DESCENDANT" \
  || fail "the guard stopped at the leader and left its descendant running"
printf 'guard bound: lease=%ss check=%ss reaped %ss after the last owner activity, documented bound %ss\n' \
  "$BOUND_LEASE_SECONDS" "$BOUND_CHECK_SECONDS" "$bound_elapsed" "$bound_total"
pass "an orphaned runner is reaped within the lease plus ONE check interval"

# --- a zero-prefixed interval still starts a listener, and halves correctly ---
#
# OUR OWN REGRESSION, found in review before this change was published. The
# interval validator accepts a zero-prefixed value and `[` compares it as
# decimal, but the half-interval arithmetic introduced above reads `$(( ))`,
# which is octal for a leading zero: 010 halved to 4 instead of 5, and 08 was
# not a number at all, so the guard died before reporting ready and the runner
# failed closed and never listened.
#
# Asserted through the executable interface rather than by reading the source:
# a real listener is started at each value, and the guard's actual sleep
# argument is observed. Reading `10#` out of the script would prove nothing.
INTERVAL_BIN=$(fm_fakebin "$TMP_ROOT/decimal-interval-bin")
REAL_SLEEP=$(command -v sleep) || fail "this host has no sleep to observe guard intervals"
cat > "$INTERVAL_BIN/sleep" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\$INTERVAL_SLEEP_LOG"
exec "$REAL_SLEEP" "\$@"
SH
chmod +x "$INTERVAL_BIN/sleep"
for interval in 08 010; do
  case "$interval" in
    08) expected_half=4 ;;
    010) expected_half=5 ;;
  esac
  HINTERVAL="$TMP_ROOT/decimal-interval-$interval"; new_home "$HINTERVAL"
  pe_register "$HINTERVAL" lavish "interval-$interval" \
    -- "$QUIET_STUB" "$HINTERVAL/poll" >/dev/null
  PATH="$INTERVAL_BIN:$PATH" INTERVAL_SLEEP_LOG="$HINTERVAL/sleeps" \
    FM_PROCEVENT_OWNER_CHECK_SECONDS="$interval" \
    pe "$HINTERVAL" reconcile >/dev/null
  wait_for "$HINTERVAL/poll.descendant" \
    || fail "a zero-prefixed decimal interval ($interval) prevented the listener from starting"
  fm_test_wait_until --progress-file "$HINTERVAL/sleeps" -- grep -qx "$expected_half" "$HINTERVAL/sleeps" \
    || fail "the guard did not sleep half of the decimal interval $interval (expected ${expected_half}s)"
  pe "$HINTERVAL" retire "interval-$interval" >/dev/null \
    || fail "retiring the decimal-interval listener ($interval) reported failure"
  printf 'decimal interval: %s halves to %ss and its listener started\n' "$interval" "$expected_half"
done
pass "a zero-prefixed decimal interval starts its listener and halves as decimal"

# --- the default detection interval ------------------------------------------
# With no setting the guard looks every 60 seconds (two reads, 30 seconds apart),
# and an explicit setting still wins.
# shellcheck disable=SC2016
default_check=$(env -u FM_PROCEVENT_OWNER_CHECK_SECONDS bash -c '
  . "$1/bin/fm-pr-lib.sh"; . "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-procevent-lib.sh"
  fm_procevent_owner_check_seconds' _ "$ROOT")
[ "$default_check" = 60 ] || fail "the default owner-check interval must be 60 seconds, got '$default_check'"
HDEFAULT="$TMP_ROOT/default-interval"; new_home "$HDEFAULT"
pe_register "$HDEFAULT" lavish default-interval \
  -- "$QUIET_STUB" "$HDEFAULT/poll" >/dev/null
env -u FM_PROCEVENT_OWNER_CHECK_SECONDS PATH="$INTERVAL_BIN:$PATH" INTERVAL_SLEEP_LOG="$HDEFAULT/sleeps" \
  FM_HOME="$HDEFAULT" "$ROOT/bin/fm-procevent.sh" reconcile >/dev/null
wait_for "$HDEFAULT/poll.descendant" \
  || fail "the default interval prevented the listener from starting"
fm_test_wait_until --progress-file "$HDEFAULT/sleeps" -- grep -qx 30 "$HDEFAULT/sleeps" \
  || fail "the guard did not sleep half of the default 60-second interval: $(tr '\n' ' ' < "$HDEFAULT/sleeps" 2>/dev/null)"
pe "$HDEFAULT" retire default-interval >/dev/null \
  || fail "retiring the default-interval listener reported failure"
pass "the owner guard defaults to a 60-second detection interval, read as two 30-second halves"

# --- one unreadable read still does not end a live runner --------------------
#
# The bound above was tightened by moving the guard's two reads closer together,
# NOT by dropping the second one. This is what that second read is for, asserted
# separately so the two cannot be traded for each other by accident: against a
# home that is still alive, an isolated failed read must not stop the runner.
#
# Inject at the lease-age command boundary: ONE read fails after startup and
# every other age is zero. A real lease refreshed only during reconcile can
# expire while a loaded host schedules startup or the observation, making the
# supposed isolated failure into consecutive misses. Expiry and detection bounds
# have their own real-clock cases above; this case isolates read recovery.

DEBOUNCE_HOME="$TMP_ROOT/lease-debounce"; new_home "$DEBOUNCE_HOME"
fm_test_track_procevent_home "$DEBOUNCE_HOME"
DEBOUNCE_STATE="$TMP_ROOT/lease-debounce-state"; mkdir -p "$DEBOUNCE_STATE"
DEBOUNCE_BIN=$(fm_fakebin "$TMP_ROOT/lease-debounce-bin")
REAL_PERL=$(command -v perl) || fail "this host has no perl to build the debounce fixture on"
cat > "$DEBOUNCE_BIN/perl" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case \$arg in
    *'int(\$now - \$value)'*)
      if [ -s "\$LEASE_DEBOUNCE_STATE/armed" ]; then
        if [ ! -s "\$LEASE_DEBOUNCE_STATE/spent" ]; then
          printf 'spent\n' > "\$LEASE_DEBOUNCE_STATE/spent"
          exit 1
        elif [ ! -s "\$LEASE_DEBOUNCE_STATE/recovered" ]; then
          printf 'recovered\n' > "\$LEASE_DEBOUNCE_STATE/recovered"
        else
          printf 'observed\n' > "\$LEASE_DEBOUNCE_STATE/observed"
        fi
      fi
      printf '0\n'
      exit 0
      ;;
  esac
done
exec "$REAL_PERL" "\$@"
SH
chmod +x "$DEBOUNCE_BIN/perl"

# Keep the ordinary lease/check settings; freshness is supplied independently
# above, so scheduling delay cannot manufacture another failed lease check.
DEBOUNCE_LEASE_SECONDS=30
DEBOUNCE_CHECK_SECONDS=1
debounce_pe() {
  PATH="$DEBOUNCE_BIN:$PATH" LEASE_DEBOUNCE_STATE="$DEBOUNCE_STATE" \
    FM_PROCEVENT_OWNER_LEASE_SECONDS="$DEBOUNCE_LEASE_SECONDS" \
    FM_PROCEVENT_OWNER_CHECK_SECONDS="$DEBOUNCE_CHECK_SECONDS" \
    FM_HOME="$DEBOUNCE_HOME" "$ROOT/bin/fm-procevent.sh" "$@"
}
debounce_pe register lavish debounce-src -- "$QUIET_STUB" "$TMP_ROOT/lease-debounce-marker" >/dev/null \
  || fail "fixture step failed: register debounce-src"
debounce_pe reconcile >/dev/null \
  || fail "fixture step failed: reconcile debounce_pe"
wait_for "$TMP_ROOT/lease-debounce-marker.descendant" \
  || fail "the debounce fixture's source never started"
DEBOUNCE_PID=$(runner_pid "$DEBOUNCE_HOME/state/procevent/debounce-src.runner") \
  || fail "the debounce fixture's listener never recorded its runner"
# Armed only now. The guard proves the lease once before it reports ready, and
# failing THAT read would refuse the runner outright instead of exercising the
# debounce this case is about.
printf 'armed\n' > "$DEBOUNCE_STATE/armed"
wait_for "$DEBOUNCE_STATE/spent" \
  || fail "the single failed lease read this case injects never happened"
# The next read can begin only after the guard consumed the recovery result.
# Waiting for that causal boundary proves the guard advanced past the miss;
# a fixed observation sleep neither proves recovery nor keeps a lease fresh.
wait_for "$DEBOUNCE_STATE/observed" \
  || fail "one unreadable lease read ended a runner whose home was still alive"
kill -0 -"$DEBOUNCE_PID" 2>/dev/null \
  || fail "one unreadable lease read ended a runner whose home was still alive"
debounce_pe retire debounce-src >/dev/null \
  || fail "retiring the debounce fixture's source reported failure"
wait_gone "-$DEBOUNCE_PID" \
  || fail "retiring the debounce fixture left its process group running"
pass "one unreadable read does not end a live runner"

# --- the ordinary stop signal is what stops a runner ------------------------
#
# The forced kill is the backstop, not the normal path. When it carries every
# stop, it stops being able to report that anything went wrong - which is exactly
# how a listener that could not be stopped looked identical to one that could.

HPROMPT="$TMP_ROOT/prompt-stop"; new_home "$HPROMPT"
pe_register "$HPROMPT" lavish prompt-src -- "$QUIET_STUB" "$TMP_ROOT/prompt-stop" >/dev/null \
  || fail "fixture step failed: register prompt-src"
pe "$HPROMPT" start prompt-src >"$TMP_ROOT/prompt-start.log" 2>&1 &
PROMPT_START_PID=$!
PROMPT_PID=$(runner_pid "$HPROMPT/state/procevent/prompt-src.runner") \
  || fail "the promptly-stopping listener never recorded its runner"
wait_for "$TMP_ROOT/prompt-stop.descendant" \
  || fail "the promptly-stopping listener's child never spawned its own descendant"
stop_window_ms() {
  local from to
  from=$(now_ms)
  for _ in $(seq 1 20); do sleep 0.1; done  # fixed-wait: pacing - samples scheduler latency for the diagnostic; never decides pass/fail
  to=$(now_ms)
  printf '%s\n' "$((to - from))"
}
window_before=$(stop_window_ms)
start=$(now_ms)
pe "$HPROMPT" retire prompt-src >/dev/null || fail "retiring a healthy listener reported failure"
elapsed=$(( $(now_ms) - start ))
window_after=$(stop_window_ms)
prompt_status=0
wait "$PROMPT_START_PID" || prompt_status=$?
wait_gone "-$PROMPT_PID" || fail "retiring a healthy listener left its process group running"
[ "$prompt_status" -eq 143 ] \
  || fail "the runner did not exit on TERM (start status=$prompt_status, retirement=${elapsed}ms, sampled windows=${window_before}/${window_after}ms)"
printf 'ordinary stop: start status=%s retirement=%sms sampled windows=%s/%sms\n' \
  "$prompt_status" "$elapsed" "$window_before" "$window_after"
pass "a runner exits on the ordinary stop signal instead of outliving it"

# --- a crashed leader's group is still refused -------------------------------
#
# The escalation above accepts a leaderless group in exactly one place: inside
# the stop that just proved and signalled that generation itself. Whether a group
# whose leader died to something ELSE may ever be signalled is a separate open
# question, and this pins that it stays refused - so the escalation cannot widen
# into an answer to it by accident.

HCRASH="$TMP_ROOT/crashed-leader"; new_home "$HCRASH"
pe_register "$HCRASH" lavish crash-src -- "$QUIET_STUB" "$TMP_ROOT/crash-leader" >/dev/null \
  || fail "fixture step failed: register crash-src"
pe "$HCRASH" reconcile >/dev/null \
  || fail "fixture step failed: reconcile HCRASH"
CRASH_PID=$(runner_pid "$HCRASH/state/procevent/crash-src.runner") \
  || fail "the crash-fixture listener never recorded its runner"
wait_for "$TMP_ROOT/crash-leader.descendant" \
  || fail "the crash-fixture listener's child never spawned its own descendant"
kill -KILL "$CRASH_PID" 2>/dev/null || fail "the crash fixture could not stop its own leader"
wait_gone "$CRASH_PID" || fail "the crash fixture's leader never died"
kill -0 -"$CRASH_PID" 2>/dev/null \
  || fail "the crash fixture left no surviving group, so nothing was refused"

out=$(pe "$HCRASH" retire crash-src 2>&1) && fail "retirement claimed success on a crashed leader's group"
assert_contains "$out" "cannot confirm runner identity" \
  "a crashed leader's group is refused with its own diagnostic"
assert_present "$HCRASH/state/procevent/crash-src.source" \
  "a refused retirement leaves the source registered"
kill -0 -"$CRASH_PID" 2>/dev/null \
  || fail "a refused retirement signalled the leaderless group anyway"
pass "a group whose leader died to something else is still refused, not signalled"
kill -KILL -"$CRASH_PID" 2>/dev/null || true

# The deadline-crossing stamp read must leave the runner unclaimed. During the
# second final stamp read, retain an absent snapshot, release the real runner,
# and prove its ownership before returning that snapshot. The ownership proof
# must follow BOTH stamp reads, not just the first final read.
# Reconcile and arm must preserve their polling window and one-owner checks.
confirm_live_at_boundary() {
  local operation=$1 BOUNDARY_HOLD=${2:-0} window=1 BOUNDARY REAL_CAT REAL_PS BOUNDARY_ROOT BOUNDARY_ID BOUNDARY_READ rc=0 output
  local -a command=()
  BOUNDARY="$TMP_ROOT/boundary-$operation-$BOUNDARY_HOLD"
  [ "$BOUNDARY_HOLD" -eq 0 ] || window=''
  mkdir -p "$BOUNDARY/bin" "$BOUNDARY/home/state"
  REAL_CAT=$(command -v cat); REAL_PS=$(command -v ps)
  BOUNDARY_ROOT=$ROOT
  export BOUNDARY REAL_CAT REAL_PS BOUNDARY_ROOT BOUNDARY_ID BOUNDARY_READ BOUNDARY_HOLD
  cat > "$BOUNDARY/bin/ps" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_PROCEVENT_RUNNER_GROUP:-}" ]; then
  while [ ! -e "$BOUNDARY/release" ]; do
    [ "$SECONDS" -lt 120 ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
    sleep 0.02
  done
fi
exec "$REAL_PS" "$@"
SH
  cat > "$BOUNDARY/bin/cat" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *.last-launch)
    if [ "${FM_PROCEVENT_IN_RUNNER:-0}" != 1 ]; then
      n=0; [ ! -e "$BOUNDARY/reads" ] || read -r n < "$BOUNDARY/reads"
      n=$((n + 1)); printf '%s\n' "$n" > "$BOUNDARY/reads"
      if [ "$n" -eq "$BOUNDARY_READ" ]; then
        rc=0; snapshot=$("$REAL_CAT" "$@" 2>/dev/null) || rc=$?
        if [ "$BOUNDARY_HOLD" -eq 1 ]; then sleep 4; else sleep 2; fi
        printf '%s' "$snapshot"
        exit "$rc"
      fi
      if [ "$n" -eq "$((BOUNDARY_READ + 2))" ]; then
        rc=0; snapshot=$("$REAL_CAT" "$@" 2>/dev/null) || rc=$?
        : > "$BOUNDARY/release"
        until [ "$("$BOUNDARY_ROOT/bin/fm-procevent.sh" list 2>/dev/null \
          | awk -v id="$BOUNDARY_ID" '$1 == id { print $3 }')" = live ]; do
          sleep 0.1
        done
        printf verified-live > "$BOUNDARY/verified"
        if [ "$BOUNDARY_HOLD" -eq 1 ]; then
          # The real command has started, so its generation's stamp exists.
          # Hold the ownership lock while returning the earlier absent snapshot:
          # confirmation must refresh that stamp after its failed ownership read.
          until [ -s "$BOUNDARY/polls" ]; do sleep 0.1; done
          FM_HOME="$BOUNDARY/home" /bin/bash -c '
            . "$1/bin/fm-pr-lib.sh"
            . "$1/bin/fm-wake-lib.sh"
            . "$1/bin/fm-procevent-lib.sh"
            fm_procevent_source_lock_acquire "$2" || exit 1
            trap "fm_procevent_source_lock_release \"$2\"" EXIT
            printf ready > "$3/held"
            while [ ! -e "$3/unlock" ]; do
              [ "$SECONDS" -lt 120 ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
              sleep 0.05
            done
          ' _ "$BOUNDARY_ROOT" "$BOUNDARY_ID" "$BOUNDARY" >/dev/null 2>&1 &
          until [ -s "$BOUNDARY/held" ]; do sleep 0.1; done
        fi
        sleep 2
        printf '%s' "$snapshot"
        exit "$rc"
      fi
    fi
    ;;
esac
exec "$REAL_CAT" "$@"
SH
  cat > "$BOUNDARY/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
printf 'started\n' >> "$BOUNDARY/polls"
while [ ! -e "$BOUNDARY/poll-release" ]; do
  [ "$SECONDS" -lt 120 ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
  sleep 0.05
done
printf 'session:\n  status: ended\n'
SH
  chmod +x "$BOUNDARY/bin/ps" "$BOUNDARY/bin/cat" "$BOUNDARY/bin/lavish-axi"
  if [ "$operation" = reconcile ]; then
    BOUNDARY_ID=boundary-src; BOUNDARY_READ=2
    pe_register "$BOUNDARY/home" lavish "$BOUNDARY_ID" -- \
      "$STARTED_BLOCKER" "$BOUNDARY/polls" "$BLOCKER" "$BOUNDARY/poll-release" "done" >/dev/null
    command=("$ROOT/bin/fm-procevent.sh" reconcile)
  else
    printf '<h1>boundary</h1>\n' > "$BOUNDARY/board.html"
    lavish_session "$BOUNDARY/board.html"
    BOUNDARY_ID=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$BOUNDARY/board.html")
    # Delay the first loop read, before launch setup can consume the window.
    BOUNDARY_READ=2
    fm_test_track_procevent_home "$BOUNDARY/home"
    command=("$ROOT/bin/fm-procevent-lavish.sh" arm "$BOUNDARY/board.html")
  fi
  PATH="$BOUNDARY/bin:$PATH" FM_HOME="$BOUNDARY/home" FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS="$window" \
    "${command[@]}" > "$BOUNDARY/out" 2> "$BOUNDARY/err" || rc=$?
  : > "$BOUNDARY/unlock"
  if [ ! -s "$BOUNDARY/verified" ]; then
    cat "$BOUNDARY/out" "$BOUNDARY/err" "$BOUNDARY/reads" >&2
    fail "boundary fixture never verified live ownership"
  fi
  [ "$rc" -eq 0 ] || fail "$operation rejected already verified live ownership: $(cat "$BOUNDARY/err")"
  output=$(cat "$BOUNDARY/out")
  if [ "$operation" = reconcile ]; then
    assert_contains "$output" "started=1" "reconcile lost a live boundary launch"
    assert_contains "$output" "failed=0" "reconcile reported a live boundary launch failed"
    [ "$(launch_failed_wake_count "$BOUNDARY/home" "$BOUNDARY_ID")" -eq 0 ] \
      || fail "reconcile published a false launch-failure event"
  else
    assert_contains "$output" "armed: $BOUNDARY_ID" "arm lost a live boundary launch"
  fi
  assert_contains "$(pe "$BOUNDARY/home" start "$BOUNDARY_ID")" "already owned" \
    "a boundary confirmation lost the one-owner claim"
  : > "$BOUNDARY/poll-release"
  pe "$BOUNDARY/home" retire "$BOUNDARY_ID" >/dev/null 2>&1 || true
  if [ "$BOUNDARY_HOLD" -eq 1 ]; then
    pass "$operation refreshes a late launch stamp after contended final ownership at the default boundary"
  else
    pass "$operation proves ownership after the final stamp read at the unchanged confirmation boundary"
  fi
}
confirm_live_at_boundary reconcile
confirm_live_at_boundary arm
confirm_live_at_boundary reconcile 1
confirm_live_at_boundary arm 1

# A confirmation reader must not become the obstacle to publication. Gate the
# real runner until a post-launch stamp read, and make a reader-owned mutex
# publication return slowly. Taking it just to inspect an absent or old stale
# claim would make this healthy replacement fail at the unchanged default window.
confirm_without_unproved_reader_contention() {
  local operation=$1 claim_kind=${2:-absent} CONTENDED CONTENDED_ID CONTENDED_CORE CONTENDED_CLAIM CONTENDED_LOCK
  local REAL_CAT REAL_LN rc=0 output owner
  local -a command=()
  CONTENDED="$TMP_ROOT/$claim_kind-reader-$operation"
  CONTENDED_ID="$claim_kind-reader-$operation"
  CONTENDED_CORE="$ROOT/bin/fm-procevent.sh"
  CONTENDED_CLAIM="$FM_PROCEVENT_CLAIM_ROOT/$CONTENDED_ID.claim"
  CONTENDED_LOCK="$FM_PROCEVENT_CLAIM_ROOT/$CONTENDED_ID.lock"
  REAL_CAT=$(command -v cat)
  REAL_LN=$(command -v ln)
  mkdir -p "$CONTENDED/bin" "$CONTENDED/home/state"
  pe_register "$CONTENDED/home" lavish "$CONTENDED_ID" -- \
    "$STARTED_BLOCKER" "$CONTENDED/started" "$BLOCKER" "$CONTENDED/release" "done" >/dev/null
  if [ "$claim_kind" = stale ]; then
    printf '%s\n999999\ndead-token\ndead-identity\n%s\n' \
      "$CONTENDED/home" "$CONTENDED/home/state/procevent" > "$CONTENDED_CLAIM"
    chmod 0600 "$CONTENDED_CLAIM"
    printf 'abandoned output\n' > "$CONTENDED/home/state/procevent/.$CONTENDED_ID.dead-token.output"
  fi
  export CONTENDED CONTENDED_ID CONTENDED_CORE CONTENDED_CLAIM CONTENDED_LOCK REAL_CAT REAL_LN
  cat > "$CONTENDED/bin/bash" <<'SH'
#!/bin/bash
case "${1-}" in
  "$CONTENDED_CORE")
    case "${2-}" in
      reconcile|ensure-listening) export CONTENDED_READER=1 ;;
      _start)
        unset CONTENDED_READER
        : > "$CONTENDED/runner-waiting"
        while [ ! -e "$CONTENDED/runner-release" ]; do
          [ "$SECONDS" -lt 120 ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
          /bin/sleep 0.01
        done
        ;;
    esac
    ;;
esac
exec /bin/bash "$@"
SH
  cat > "$CONTENDED/bin/cat" <<'SH'
#!/bin/bash
last=; for arg in "$@"; do last=$arg; done
case "$last" in
  *"/$CONTENDED_ID."*.last-launch)
    if [ "${CONTENDED_READER:-0}" = 1 ] && [ -e "$CONTENDED/runner-waiting" ]; then
      "$REAL_CAT" "$@"; rc=$?
      if [ -e "$CONTENDED/post-launch-read" ] && [ ! -e "$CONTENDED/reader-hold-applied" ]; then
        # Observe that the previous pass skipped the unproved claim's mutex,
        # then retain this stale stamp snapshot until the real publisher ran.
        : > "$CONTENDED/runner-release"
        until [ -s "$CONTENDED/started" ]; do /bin/sleep 0.01; done
      fi
      : > "$CONTENDED/post-launch-read"
      exit "$rc"
    fi
    ;;
esac
exec "$REAL_CAT" "$@"
SH
  cat > "$CONTENDED/bin/ln" <<'SH'
#!/bin/bash
last=; for arg in "$@"; do last=$arg; done
if [ "$last" = "$CONTENDED_LOCK" ] && [ -e "$CONTENDED/post-launch-read" ]; then
  unproved=0; token=
  if [ ! -e "$CONTENDED_CLAIM" ] && [ ! -L "$CONTENDED_CLAIM" ]; then
    unproved=1
  elif [ -f "$CONTENDED_CLAIM" ] && [ ! -L "$CONTENDED_CLAIM" ]; then
    { IFS= read -r home; IFS= read -r pid; IFS= read -r token; } < "$CONTENDED_CLAIM"
    [ "$token" != dead-token ] || unproved=1
  fi
  if [ "${CONTENDED_READER:-0}" = 1 ] && [ "$unproved" -eq 1 ] \
    && [ ! -e "$CONTENDED/reader-hold-applied" ]; then
    "$REAL_LN" "$@" || exit $?
    : > "$CONTENDED/reader-hold-applied"
    : > "$CONTENDED/runner-release"
    /bin/sleep 5
    exit 0
  elif [ "${CONTENDED_READER:-0}" != 1 ] && [ -e "$CONTENDED/reader-hold-applied" ] \
    && [ ! -e "$CONTENDED/reader-finished" ]; then
    "$REAL_LN" "$@"; rc=$?
    if [ "$rc" -ne 0 ]; then
      printf 'blocked by reader\n' > "$CONTENDED/runner-blocked"
      # Preserve the actual refused publisher attempt until the consumer returns,
      # so an over-deadline retry cannot rescue a reader that obstructed startup.
      while [ ! -e "$CONTENDED/reader-finished" ]; do
        [ "$SECONDS" -lt 120 ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
        /bin/sleep 0.01
      done
    fi
    exit "$rc"
  fi
fi
exec "$REAL_LN" "$@"
SH
  chmod +x "$CONTENDED/bin/bash" "$CONTENDED/bin/cat" "$CONTENDED/bin/ln"
  command=("$CONTENDED_CORE" "$operation")
  [ "$operation" = reconcile ] || command+=("$CONTENDED_ID")
  PATH="$CONTENDED/bin:$PATH" FM_HOME="$CONTENDED/home" FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS='' \
    "${command[@]}" > "$CONTENDED/out" 2> "$CONTENDED/err" || rc=$?
  : > "$CONTENDED/reader-finished"
  [ "$rc" -eq 0 ] || fail "$operation delayed a healthy claim while inspecting $claim_kind ownership: $(cat "$CONTENDED/err")"
  assert_absent "$CONTENDED/reader-hold-applied" \
    "$operation took a confirmation mutex for an absent or old stale claim"
  wait_for "$CONTENDED/started" || fail "$operation did not launch the actual source command"
  owner=$(pe "$CONTENDED/home" list | awk -v id="$CONTENDED_ID" '$1 == id { print $3 }')
  [ "$owner" = live ] || fail "$operation accepted an unproved owner: $owner"
  assert_contains "$(pe "$CONTENDED/home" start "$CONTENDED_ID")" "already owned" \
    "$operation failed to retain exclusive live ownership"
  if [ "$claim_kind" = stale ]; then
    assert_absent "$CONTENDED/home/state/procevent/.$CONTENDED_ID.dead-token.output" \
      "$operation bypassed the old generation's staging cleanup"
  fi
  if [ "$operation" = reconcile ]; then
    output=$(cat "$CONTENDED/out")
    assert_contains "$output" "started=1" "reconcile did not confirm the healthy launch"
    assert_contains "$output" "failed=0" "reconcile falsely reported the healthy launch failed"
    [ "$(launch_failed_wake_count "$CONTENDED/home" "$CONTENDED_ID")" -eq 0 ] \
      || fail "reconcile published a false failure while obstructing claim publication"
  fi
  : > "$CONTENDED/release"
  pe "$CONTENDED/home" retire "$CONTENDED_ID" >/dev/null 2>&1 || true
  unset CONTENDED CONTENDED_ID CONTENDED_CORE CONTENDED_CLAIM CONTENDED_LOCK REAL_CAT REAL_LN
  pass "$operation confirms a healthy default-window $claim_kind-claim launch without obstructing publication"
}
confirm_without_unproved_reader_contention reconcile
confirm_without_unproved_reader_contention ensure-listening
confirm_without_unproved_reader_contention reconcile stale
confirm_without_unproved_reader_contention ensure-listening stale

test_launch_pid_confirmations

# --- arm reports ready only once this registration's listener is running ----
# The public arm path used to print armed as soon as registration was stored.
# A listener that has not claimed the source is not ready, so arm waits for the
# same live-claim or launch-stamp evidence reconcile uses and fails closed when
# that evidence does not appear within the confirm window.
READY="$TMP_ROOT/ready-arm"
mkdir -p "$READY/bin" "$READY/home/state"
cat > "$READY/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
printf 'started\n' >> "${READY_MARK:?}"
while [ ! -e "${READY_RELEASE:?}" ]; do sleep 0.02; done
printf 'session:\n  status: ended\n'
SH
chmod +x "$READY/bin/lavish-axi"
ready_art="$READY/board.html"
printf '<h1>ready</h1>\n' > "$ready_art"
lavish_session "$ready_art"
ready_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$ready_art")
fm_test_track_procevent_home "$READY/home"
export READY_MARK="$READY/mark" READY_RELEASE="$READY/release"
: > "$READY_MARK"
PATH="$READY/bin:$PATH" FM_HOME="$READY/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$ready_art" > "$READY/arm.out"
assert_contains "$(cat "$READY/arm.out")" "armed: $ready_id" "a live listener was not reported ready"
[ -e "$FM_PROCEVENT_CLAIM_ROOT/$ready_id.claim" ] \
  || fail "arm reported ready without a listener claim"
fm_test_wait_until --progress-file "$READY_MARK" -- grep -q started "$READY_MARK" \
  || fail "arm reported ready before the listener command ran"
touch "$READY_RELEASE"
for _ in $(seq 1 50); do  # fixed-wait: pacing - settles before teardown; it never decides pass/fail
  [ -e "$FM_PROCEVENT_CLAIM_ROOT/$ready_id.claim" ] || break
  sleep 0.05
done
PATH="$READY/bin:$PATH" FM_HOME="$READY/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$ready_art" >/dev/null 2>&1 || true
pass "arm reports ready only after the listener is running"

# Delayed start: the source lock is held so the listener cannot claim, and arm
# must not print armed until that lock clears and the listener does.
DELAY="$TMP_ROOT/delay-arm"
mkdir -p "$DELAY/bin" "$DELAY/home/state"
cp "$READY/bin/lavish-axi" "$DELAY/bin/lavish-axi"
delay_art="$DELAY/board.html"
printf '<h1>delay</h1>\n' > "$delay_art"
lavish_session "$delay_art"
delay_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$delay_art")
fm_test_track_procevent_home "$DELAY/home"
export READY_MARK="$DELAY/mark" READY_RELEASE="$DELAY/release"
: > "$READY_MARK"
delay_ready="$DELAY/lock-ready"
delay_rel="$DELAY/lock-release"
hold_source_lock "$delay_id" "$delay_ready" "$delay_rel"
wait_for "$delay_ready" || fail "delayed-start fixture could not hold the source lock"
PATH="$DELAY/bin:$PATH" FM_HOME="$DELAY/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$delay_art" > "$DELAY/arm.out" 2>"$DELAY/arm.err" &
delay_arm=$!
sleep 0.4
assert_not_contains "$(cat "$DELAY/arm.out" 2>/dev/null || true)" "armed:" \
  "arm reported ready while the listener could not start"
[ ! -e "$FM_PROCEVENT_CLAIM_ROOT/$delay_id.claim" ] \
  || fail "a listener claimed the source while its lock was held"
touch "$delay_rel"
wait "$delay_arm" || fail "arm failed after the delayed listener was allowed to start: $(cat "$DELAY/arm.err")"
assert_contains "$(cat "$DELAY/arm.out")" "armed: $delay_id" \
  "arm did not report ready once the delayed listener was running"
fm_test_wait_until --progress-file "$READY_MARK" -- grep -q started "$READY_MARK" || fail "the delayed listener never ran"
touch "$READY_RELEASE"
wait "$HOLDER_PID" 2>/dev/null || true
for _ in $(seq 1 50); do  # fixed-wait: pacing - settles before teardown; it never decides pass/fail
  [ -e "$FM_PROCEVENT_CLAIM_ROOT/$delay_id.claim" ] || break
  sleep 0.05
done
PATH="$DELAY/bin:$PATH" FM_HOME="$DELAY/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$delay_art" >/dev/null 2>&1 || true
pass "arm waits out a delayed listener start before reporting ready"

# A claim path that is a directory can never be owned, so the runner dies before
# the listener command. Arm must not print ready, and it must retain the
# registration for a later reconcile after the claim obstruction is resolved.
arm_blocked_claim() {  # <dir> <confirm-seconds>
  local dir=$1 secs=$2 art id began rc elapsed
  mkdir -p "$dir/bin" "$dir/home/state"
  cat > "$dir/bin/lavish-axi" <<'SH'
#!/bin/sh
printf started >> "${READY_MARK:?}"
SH
  chmod +x "$dir/bin/lavish-axi"
  art="$dir/board.html"
  printf '<h1>blocked</h1>\n' > "$art"
  lavish_session "$art"
  id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$art")
  fm_test_track_procevent_home "$dir/home"
  mkdir -p "$FM_PROCEVENT_CLAIM_ROOT/$id.claim"
  export READY_MARK="$dir/mark"
  : > "$READY_MARK"
  began=$(date +%s)
  rc=0
  PATH="$dir/bin:$PATH" FM_HOME="$dir/home" FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS="$secs" \
    "$ROOT/bin/fm-procevent-lavish.sh" arm "$art" > "$dir/arm.out" 2>"$dir/arm.err" || rc=$?
  elapsed=$(( $(date +%s) - began ))
  [ "$rc" -ne 0 ] || fail "arm reported success when no listener could claim ($dir)"
  assert_not_contains "$(cat "$dir/arm.out")" "armed:" \
    "arm printed ready when no listener could claim ($dir)"
  [ ! -s "$READY_MARK" ] || fail "the listener command ran without a claim ($dir)"
  # Missing readiness does not authorize arm to retire the registration.
  [ -e "$dir/home/state/procevent/$id.source" ] \
    || fail "arm removed the registration after refusing listener readiness ($dir)"
  printf '%s\n' "$elapsed" > "$dir/elapsed"  # fixed-wait: pacing - records the elapsed time; not a wait
  rmdir "$FM_PROCEVENT_CLAIM_ROOT/$id.claim" 2>/dev/null || true
  PATH="$dir/bin:$PATH" FM_HOME="$dir/home" \
    "$ROOT/bin/fm-procevent-lavish.sh" retire "$art" >/dev/null 2>&1 || true
}

arm_blocked_claim "$TMP_ROOT/immediate-arm" 1
pass "arm fails when the listener cannot claim, and retains its registration"

arm_blocked_claim "$TMP_ROOT/timeout-arm" 2
tout_elapsed=$(cat "$TMP_ROOT/timeout-arm/elapsed")
[ "$tout_elapsed" -ge 2 ] \
  || fail "arm did not wait out the confirm window (${tout_elapsed}s)"
pass "arm waits out the confirm window before reporting that the listener is not running"

# Re-arming a firstmate-owned board publishes a new registration while the
# earlier generation's listener still holds the claim. When that listener still
# holds it as the confirm window ends, it keeps serving the board, so arm must
# say so instead of reporting failure, and must never claim this generation is
# the one listening.
LIVE="$TMP_ROOT/live-rearm"
mkdir -p "$LIVE/bin" "$LIVE/home/state"
cp "$READY/bin/lavish-axi" "$LIVE/bin/lavish-axi"
live_art="$LIVE/board.html"
printf '<h1>live</h1>\n' > "$live_art"
lavish_session "$live_art"
live_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$live_art")
fm_test_track_procevent_home "$LIVE/home"
export READY_MARK="$LIVE/mark" READY_RELEASE="$LIVE/release"
: > "$READY_MARK"
PATH="$LIVE/bin:$PATH" FM_HOME="$LIVE/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$live_art" > "$LIVE/arm1.out"
assert_contains "$(cat "$LIVE/arm1.out")" "armed: $live_id" "the first arm was not reported ready"
wait_for_lines "$READY_MARK" 1 || fail "the first generation's listener never ran"
live_rc=0
PATH="$LIVE/bin:$PATH" FM_HOME="$LIVE/home" FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$live_art" > "$LIVE/arm2.out" 2> "$LIVE/arm2.err" || live_rc=$?
[ "$live_rc" -eq 0 ] \
  || fail "re-arm over a live earlier listener failed ($live_rc): $(cat "$LIVE/arm2.err")"
assert_contains "$(cat "$LIVE/arm2.out")" "still-listening: $live_id" \
  "re-arm did not say the earlier listener is still serving the board"
assert_contains "$(cat "$LIVE/arm2.out")" "retired and armed again" \
  "re-arm did not say how the new registration takes effect"
assert_not_contains "$(cat "$LIVE/arm2.out")" "armed: $live_id" \
  "re-arm reported ready for a registration whose own listener is not running"
assert_not_contains "$(cat "$LIVE/arm2.err")" "error:" \
  "re-arm over a live earlier listener printed an error"
[ "$(pe "$LIVE/home" list | awk -v id="$live_id" '$1 == id { print $3 }')" = live ] \
  || fail "re-arm disturbed the live earlier listener"
sleep 0.3
[ "$(wc -l < "$READY_MARK" | tr -d ' ')" = 1 ] \
  || fail "re-arm started a second listener beside the live earlier one"
touch "$READY_RELEASE"
PATH="$LIVE/bin:$PATH" FM_HOME="$LIVE/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$live_art" >/dev/null 2>&1 || true
pass "re-arm over a live earlier listener reports it still serving the board"

# Old compatible Lavish versions keep using their existing poll reply path.
LEGACY="$TMP_ROOT/legacy-reply"
mkdir -p "$LEGACY/bin" "$LEGACY/home/state"
export LEGACY
cat > "$LEGACY/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1-}" in
  --version) printf '0.1.79\n' ;;
  poll)
    [ "${3-}" = --agent-reply ] || exit 3
    printf '%s\n' "$4" > "$LEGACY/reply"
    printf 'started\n' > "$LEGACY/started"
    while [ ! -e "$LEGACY/release" ]; do sleep 0.02; done
    printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","next round","","message",""\n'
    ;;
  *) exit 2 ;;
esac
SH
chmod +x "$LEGACY/bin/lavish-axi"
legacy_art="$LEGACY/board.html"
printf '<h1>legacy reply</h1>\n' > "$legacy_art"
lavish_session "$legacy_art"
legacy_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$legacy_art")
fm_test_track_procevent_home "$LEGACY/home"
new_task_endpoint "$LEGACY/home" worker-legacy
printf 'legacy reply body\n' > "$LEGACY/reply-file"
PATH="$LEGACY/bin:$PATH" FM_HOME="$LEGACY/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$legacy_art" --for worker-legacy \
  --agent-reply-file "$LEGACY/reply-file" >/dev/null \
  || fail "the older compatible Lavish reply path did not arm"
wait_for "$LEGACY/reply" || fail "the older compatible poll never received its staged reply"
[ "$(cat "$LEGACY/reply")" = 'legacy reply body' ] \
  || fail "the legacy poll received different reply text"
touch "$LEGACY/release"
wait_for "$LEGACY/home/state/procevent-inbox/$legacy_id.1.result" \
  || fail "the legacy Lavish reply round was not captured"
pass "older compatible Lavish versions retain the poll-with-reply behavior"

# A failed synchronous reply must leave the worker board unarmed.
REPLY_FAIL="$TMP_ROOT/reply-fail"
mkdir -p "$REPLY_FAIL/bin" "$REPLY_FAIL/home/state"
export REPLY_FAIL
cat > "$REPLY_FAIL/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1-}" in
  --version) printf '0.1.80\n' ;;
  reply) printf 'simulated reply timeout\n' >&2; exit 1 ;;
  poll) : > "$REPLY_FAIL/polled"; exit 0 ;;
  *) exit 2 ;;
esac
SH
chmod +x "$REPLY_FAIL/bin/lavish-axi"
reply_fail_art="$REPLY_FAIL/board.html"
printf '<h1>reply failure</h1>\n' > "$reply_fail_art"
lavish_session "$reply_fail_art"
reply_fail_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$reply_fail_art")
fm_test_track_procevent_home "$REPLY_FAIL/home"
new_task_endpoint "$REPLY_FAIL/home" worker-reply-fail
printf 'reply that will fail\n' > "$REPLY_FAIL/reply-file"
reply_fail_rc=0
reply_fail_out=$(PATH="$REPLY_FAIL/bin:$PATH" FM_HOME="$REPLY_FAIL/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$reply_fail_art" --for worker-reply-fail \
  --agent-reply-file "$REPLY_FAIL/reply-file" 2>&1) || reply_fail_rc=$?
[ "$reply_fail_rc" -ne 0 ] || fail "a refused reply let arm report success"
assert_contains "$reply_fail_out" 'Lavish did not accept the staged reply' \
  "a refused reply lacked a clear arm diagnostic: $reply_fail_out"
[ ! -e "$REPLY_FAIL/home/state/procevent/$reply_fail_id.source" ] \
  || fail "arm registered a board after Lavish refused its reply"
[ ! -e "$REPLY_FAIL/polled" ] || fail "arm started a listener after Lavish refused its reply"
pass "a refused synchronous reply fails arm before source registration"

cat > "$REPLY_FAIL/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1-}" in
  --version) printf '0.1.80\n' ;;
  reply) printf '%s\n' "$(cat -- "$4")" >> "$REPLY_FAIL/replies" ;;
  poll) while [ ! -e "$REPLY_FAIL/release" ]; do sleep 0.02; done; exit 1 ;;
  *) exit 2 ;;
esac
SH
PATH="$REPLY_FAIL/bin:$PATH" FM_HOME="$REPLY_FAIL/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$reply_fail_art" --for worker-reply-fail \
  --agent-reply-file "$REPLY_FAIL/reply-file" >/dev/null \
  || fail "arm was not retryable with the same reply after Lavish refused it"
[ "$(cat "$REPLY_FAIL/replies")" = 'reply that will fail' ] \
  || fail "the retried arm did not post the worker's staged reply exactly once"
pass "a refused synchronous reply leaves the same arm retryable"

# An arm that fails ownership, pending-round, or endpoint eligibility must
# leave the board untouched: the reply is never posted.
: > "$REPLY_FAIL/replies"
printf 'foreign reply\n' > "$REPLY_FAIL/foreign-reply"
new_task_endpoint "$REPLY_FAIL/home" worker-intruder
refused_rc=0
refused_out=$(PATH="$REPLY_FAIL/bin:$PATH" FM_HOME="$REPLY_FAIL/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$reply_fail_art" --for worker-intruder \
  --agent-reply-file "$REPLY_FAIL/foreign-reply" 2>&1) || refused_rc=$?
[ "$refused_rc" -ne 0 ] || fail "a non-owner arm with a reply was not refused"
assert_contains "$refused_out" "owned by task worker-reply-fail" \
  "the non-owner arm was refused for an unexpected reason: $refused_out"
refused_rc=0
refused_out=$(PATH="$REPLY_FAIL/bin:$PATH" FM_HOME="$REPLY_FAIL/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$reply_fail_art" --for worker-reply-fail \
  --agent-reply-file "$REPLY_FAIL/foreign-reply" 2>&1) || refused_rc=$?
[ "$refused_rc" -ne 0 ] || fail "an owner re-arm with no waiting round was not refused"
assert_contains "$refused_out" "no captured round is waiting" \
  "the roundless re-arm was refused for an unexpected reason: $refused_out"
unreachable_art="$REPLY_FAIL/unreachable.html"
printf '<h1>unreachable owner</h1>\n' > "$unreachable_art"
lavish_session "$unreachable_art"
refused_rc=0
refused_out=$(PATH="$REPLY_FAIL/bin:$PATH" FM_HOME="$REPLY_FAIL/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$unreachable_art" --for worker-no-endpoint \
  --agent-reply-file "$REPLY_FAIL/foreign-reply" 2>&1) || refused_rc=$?
[ "$refused_rc" -ne 0 ] || fail "an arm for a task with no endpoint was not refused"
assert_contains "$refused_out" "would reach no endpoint" \
  "the endpointless arm was refused for an unexpected reason: $refused_out"
[ ! -s "$REPLY_FAIL/replies" ] || fail "a refused arm posted its reply to the board: $(cat "$REPLY_FAIL/replies")"
PATH="$REPLY_FAIL/bin:$PATH" FM_HOME="$REPLY_FAIL/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$reply_fail_art" >/dev/null 2>&1 || true
touch "$REPLY_FAIL/release"
pass "an arm refused for ownership, round, or endpoint never posts its reply"

# Direct poll callers use the same synchronous reply command on new Lavish builds.
POLL_REPLY="$TMP_ROOT/poll-reply"
mkdir -p "$POLL_REPLY/bin"
export POLL_REPLY
cat > "$POLL_REPLY/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1-}" in
  --version) printf '0.1.80\n' ;;
  reply)
    [ "${3-}" = --agent-reply-file ] || exit 2
    [ "$(cat -- "$4")" = 'direct poll reply' ] || exit 3
    printf 'reply\n' >> "$POLL_REPLY/order"
    ;;
  poll)
    [ "$#" -eq 2 ] || exit 4
    printf 'poll\n' >> "$POLL_REPLY/order"
    printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","next round","","message",""\n'
    ;;
  *) exit 2 ;;
esac
SH
chmod +x "$POLL_REPLY/bin/lavish-axi"
poll_reply_art="$POLL_REPLY/board.html"
printf '<h1>direct poll reply</h1>\n' > "$poll_reply_art"
lavish_session "$poll_reply_art"
printf 'direct poll reply\n' > "$POLL_REPLY/reply-file"
PATH="$POLL_REPLY/bin:$PATH" \
  "$ROOT/bin/fm-procevent-lavish.sh" poll "$poll_reply_art" \
  --agent-reply-file "$POLL_REPLY/reply-file" >/dev/null \
  || fail "direct poll did not complete after synchronously posting its reply"
[ "$(cat "$POLL_REPLY/order")" = $'reply\npoll' ] \
  || fail "direct poll did not post the reply before entering the long-poll"
[ ! -e "$POLL_REPLY/reply-file" ] || fail "direct poll left its accepted staged reply behind"
pass "direct poll confirms a new-version reply before polling"

# An unreadable Lavish version is not a confirmed older release: arm and a
# reply-carrying listener fail closed without posting or falling back to poll.
UNKNOWN="$TMP_ROOT/unknown-version"
mkdir -p "$UNKNOWN/bin" "$UNKNOWN/home/state"
export UNKNOWN
cat > "$UNKNOWN/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
case "${1-}" in
  --version) exit 1 ;;
  reply|poll) printf '%s\n' "$*" >> "$UNKNOWN/calls"; exit 0 ;;
  *) exit 2 ;;
esac
SH
chmod +x "$UNKNOWN/bin/lavish-axi"
unknown_art="$UNKNOWN/board.html"
printf '<h1>unknown version</h1>\n' > "$unknown_art"
lavish_session "$unknown_art"
unknown_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$unknown_art")
fm_test_track_procevent_home "$UNKNOWN/home"
new_task_endpoint "$UNKNOWN/home" worker-unknown
printf 'reply for an unknown version\n' > "$UNKNOWN/reply-file"
unknown_rc=0
unknown_out=$(PATH="$UNKNOWN/bin:$PATH" FM_HOME="$UNKNOWN/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$unknown_art" --for worker-unknown \
  --agent-reply-file "$UNKNOWN/reply-file" 2>&1) || unknown_rc=$?
[ "$unknown_rc" -ne 0 ] || fail "arm fell back to a legacy reply when the Lavish version was unknown"
assert_contains "$unknown_out" 'cannot confirm a supported lavish-axi version' \
  "an unknown Lavish version lacked a clear arm diagnostic: $unknown_out"
[ ! -e "$UNKNOWN/home/state/procevent/$unknown_id.source" ] \
  || fail "arm registered a board while the Lavish version was unknown"
[ ! -e "$UNKNOWN/calls" ] || fail "arm reached the board with an unknown Lavish version: $(cat "$UNKNOWN/calls")"
[ "$(cat "$UNKNOWN/reply-file")" = 'reply for an unknown version' ] \
  || fail "arm consumed the worker's reply while the Lavish version was unknown"
cp "$UNKNOWN/reply-file" "$UNKNOWN/staged-reply"
unknown_rc=0
PATH="$UNKNOWN/bin:$PATH" "$ROOT/bin/fm-procevent-lavish.sh" poll "$unknown_art" \
  --agent-reply-file "$UNKNOWN/staged-reply" >/dev/null 2>&1 || unknown_rc=$?
[ "$unknown_rc" -ne 0 ] || fail "a reply-carrying poll proceeded with an unknown Lavish version"
[ ! -e "$UNKNOWN/calls" ] || fail "a reply-carrying poll reached the board with an unknown Lavish version: $(cat "$UNKNOWN/calls")"
[ "$(cat "$UNKNOWN/staged-reply")" = 'reply for an unknown version' ] \
  || fail "a reply-carrying poll consumed its staged reply with an unknown Lavish version"
pass "an unknown Lavish version fails arm and poll closed, keeping the staged reply"

# Malformed, inverted, or raised Lavish registry floors must fail closed and
# never select the legacy reply path (exit 1) during arm or poll.
for bad_case in malformed inverted raised; do
  BADFLR="$TMP_ROOT/lavish-floor-$bad_case"
  mkdir -p "$BADFLR/bin" "$BADFLR/home/state"
  cat > "$BADFLR/bin/lavish-axi" <<SH
#!/usr/bin/env bash
case "\${1-}" in
  --version) printf '0.1.79\n' ;;
  reply|poll) printf '%s\n' "\$*" >> "$BADFLR/calls"; exit 0 ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$BADFLR/bin/lavish-axi"
  case "$bad_case" in
    malformed)
      awk -F '\t' -v OFS='\t' '$1=="tool" && $2=="lavish-axi" { $4="not-a-ver" } { print }' \
        "$ROOT/bin/fm-tools.tsv" > "$BADFLR/tools.tsv" ;;
    inverted)
      awk -F '\t' -v OFS='\t' \
        '$1=="tool" && $2=="lavish-axi" { $4="0.1.77" } $1=="tool" && $2=="lavish-axi-board" { $4="0.1.80" } { print }' \
        "$ROOT/bin/fm-tools.tsv" > "$BADFLR/tools.tsv" ;;
    raised)
      awk -F '\t' -v OFS='\t' \
        '$1=="tool" && $2=="lavish-axi" { $4="0.1.82" } $1=="tool" && $2=="lavish-axi-board" { $4="0.1.80" } { print }' \
        "$ROOT/bin/fm-tools.tsv" > "$BADFLR/tools.tsv" ;;
  esac
  bad_art="$BADFLR/board.html"
  printf '<h1>%s floor</h1>\n' "$bad_case" > "$bad_art"
  lavish_session "$bad_art"
  bad_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$bad_art")
  fm_test_track_procevent_home "$BADFLR/home"
  new_task_endpoint "$BADFLR/home" "worker-$bad_case"
  printf 'reply under %s floor\n' "$bad_case" > "$BADFLR/reply-file"
  bad_rc=0
  bad_out=$(FM_TOOLS_FILE="$BADFLR/tools.tsv" PATH="$BADFLR/bin:$PATH" FM_HOME="$BADFLR/home" \
    "$ROOT/bin/fm-procevent-lavish.sh" arm "$bad_art" --for "worker-$bad_case" \
    --agent-reply-file "$BADFLR/reply-file" 2>&1) || bad_rc=$?
  [ "$bad_rc" -ne 0 ] || fail "$bad_case Lavish floor entered legacy reply path on arm"
  assert_contains "$bad_out" 'cannot confirm a supported lavish-axi version' \
    "$bad_case Lavish floor lacked clear arm diagnostic: $bad_out"
  [ ! -e "$BADFLR/home/state/procevent/$bad_id.source" ] || fail "$bad_case floor registered a board"
  [ ! -e "$BADFLR/calls" ] || fail "$bad_case floor called lavish-axi: $(cat "$BADFLR/calls")"
  [ "$(cat "$BADFLR/reply-file")" = "reply under $bad_case floor" ] || fail "$bad_case floor consumed reply-file"
  bad_rc=0
  FM_TOOLS_FILE="$BADFLR/tools.tsv" PATH="$BADFLR/bin:$PATH" \
    "$ROOT/bin/fm-procevent-lavish.sh" poll "$bad_art" \
    --agent-reply-file "$BADFLR/reply-file" >/dev/null 2>&1 || bad_rc=$?
  [ "$bad_rc" -ne 0 ] || fail "$bad_case Lavish floor proceeded on poll"
  [ ! -e "$BADFLR/calls" ] || fail "$bad_case floor reached board on poll"
done
pass "malformed, inverted, and raised Lavish floors fail arm and poll closed instead of entering the legacy reply path"

# A worker re-arms as soon as its round is published, which can land while the
# earlier generation's runner is still finishing and holding the claim. The
# Lavish 0.1.80 stand-in records synchronous reply acceptance before its poll.
DRAIN="$TMP_ROOT/draining-rearm"
mkdir -p "$DRAIN/bin" "$DRAIN/home/state"
export DRAIN
cat > "$DRAIN/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1-}" in
  --version) printf '0.1.80\n' ;;
  reply)
    [ "${3-}" = --agent-reply-file ] || exit 2
    printf '%s\n' "$(cat -- "$4")" >> "$DRAIN/replies"
    printf 'reply\n' >> "$DRAIN/order"
    ;;
  poll)
    printf 'poll\n' >> "$DRAIN/polls"
    printf 'poll\n' >> "$DRAIN/order"
    if [ "$(wc -l < "$DRAIN/polls")" -eq 1 ]; then
      while [ ! -e "$DRAIN/release1" ]; do sleep 0.02; done
    fi
    [ "${3-}" != --agent-reply ] || exit 3
    if [ "$(wc -l < "$DRAIN/polls")" -ge 2 ]; then
      while [ ! -e "$DRAIN/release2" ]; do sleep 0.02; done
    fi
    printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","next round","","message",""\n'
    ;;
  *) exit 2 ;;
esac
SH
chmod +x "$DRAIN/bin/lavish-axi"
drain_art="$DRAIN/board.html"
printf '<h1>drain</h1>\n' > "$drain_art"
lavish_session "$drain_art"
drain_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$drain_art")
fm_test_track_procevent_home "$DRAIN/home"
new_task_endpoint "$DRAIN/home" worker-drain
printf 'first drain reply\n' > "$DRAIN/reply1"
printf 'second drain reply\n' > "$DRAIN/reply2"
PATH="$DRAIN/bin:$PATH" FM_HOME="$DRAIN/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$drain_art" --for worker-drain \
  --agent-reply-file "$DRAIN/reply1" >/dev/null \
  || fail "the first generation of the draining fixture did not arm"
[ "$(cat "$DRAIN/replies" 2>/dev/null || true)" = "first drain reply" ] \
  || fail "arm returned before Lavish accepted its staged reply"
[ "$(head -n 1 "$DRAIN/order")" = reply ] \
  || fail "arm started the long-poll before Lavish accepted the reply"
pass "arm posts and confirms the staged reply before reporting listener readiness"
drain_claim="$FM_PROCEVENT_CLAIM_ROOT/$drain_id.claim"
cp "$drain_claim" "$DRAIN/generation-one.claim"
touch "$DRAIN/release1"
wait_for "$DRAIN/home/state/procevent-inbox/$drain_id.1.result" \
  || fail "the first generation of the draining fixture never captured its round"
fm_test_wait_until --progress-file "$drain_claim" -- test ! -e "$drain_claim" \
  || fail "the first generation of the draining fixture never exited"
# Stand the first generation's claim back up on a live process so the re-arm
# meets it still held, then release it partway through the confirm window.
perl -MPOSIX=setsid -e 'setsid() >= 0 or exit 1; exec @ARGV' sleep 60 &
drain_holder=$!
# Read the identity only once the holder has exec'd sleep: mid-exec its cmdline
# can read empty, and a pre-exec identity would never match the live holder.
drain_holder_execd() { case "$(ps -p "$drain_holder" -o comm= 2>/dev/null)" in *sleep) return 0 ;; esac; return 1; }
fm_test_wait_until --while-alive "$drain_holder" -- drain_holder_execd || true
drain_holder_identity=$(bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$ROOT" "$drain_holder") \
  || fail "could not read the draining holder's identity"
awk -v pid="$drain_holder" -v ident="$drain_holder_identity" \
  'NR == 2 { print pid; next } NR == 4 { print ident; next } { print }' \
  "$DRAIN/generation-one.claim" > "$drain_claim"
chmod 0600 "$drain_claim"
[ "$(pe "$DRAIN/home" list | awk -v id="$drain_id" '$1 == id { print $3 }')" = task:worker-drain/round-open ] \
  || fail "fixture invalid: the stood-up first generation is not reported live: $(pe "$DRAIN/home" list)"
PATH="$DRAIN/bin:$PATH" FM_HOME="$DRAIN/home" FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=5 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$drain_art" --for worker-drain \
  --agent-reply-file "$DRAIN/reply2" > "$DRAIN/arm2.out" 2> "$DRAIN/arm2.err" &
drain_arm=$!
sleep 1
kill -KILL "$drain_holder" 2>/dev/null || true
wait "$drain_holder" 2>/dev/null || true
wait "$drain_arm" \
  || fail "re-arm failed after the earlier claim was released: $(cat "$DRAIN/arm2.err")"
assert_contains "$(cat "$DRAIN/arm2.out")" "armed: $drain_id" \
  "re-arm did not launch the new generation once the earlier claim was released"
assert_not_contains "$(cat "$DRAIN/arm2.out")" "still-listening" \
  "re-arm reported the released earlier listener as still serving the board"
wait_for_lines "$DRAIN/replies" 2 \
  || fail "the new generation never handed the board the worker's reply"
[ "$(grep -c 'second drain reply' "$DRAIN/replies" 2>/dev/null || true)" = 1 ] \
  || fail "the new generation did not hand the board its own reply exactly once"
touch "$DRAIN/release2"
wait_for "$DRAIN/home/state/procevent-inbox/$drain_id.2.result" \
  || fail "the new generation never captured its round"
pass "re-arm launches the new generation once a draining earlier claim is released"

# A stale claim whose process group is still alive may still have its polling
# child on the board's session. Reconcile refuses to launch beside it, and arm
# must apply the same rule instead of adding a second destructive poller.
UNDISP="$TMP_ROOT/undisplaceable-arm"
mkdir -p "$UNDISP/bin" "$UNDISP/home/state"
cp "$READY/bin/lavish-axi" "$UNDISP/bin/lavish-axi"
undisp_art="$UNDISP/board.html"
printf '<h1>undisplaceable</h1>\n' > "$undisp_art"
lavish_session "$undisp_art"
undisp_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$undisp_art")
fm_test_track_procevent_home "$UNDISP/home"
export READY_MARK="$UNDISP/mark" READY_RELEASE="$UNDISP/release"
: > "$READY_MARK"
PATH="$UNDISP/bin:$PATH" FM_HOME="$UNDISP/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$undisp_art" >/dev/null
wait_for_lines "$READY_MARK" 1 || fail "the undisplaceable fixture's listener never ran"
undisp_claim="$FM_PROCEVENT_CLAIM_ROOT/$undisp_id.claim"
undisp_identity=$(sed -n '4p' "$undisp_claim")
awk 'NR == 4 { print "different-live-process-identity"; next } { print }' \
  "$undisp_claim" > "$undisp_claim.tmp" && mv "$undisp_claim.tmp" "$undisp_claim"
chmod 0600 "$undisp_claim"
[ "$(pe "$UNDISP/home" list | awk -v id="$undisp_id" '$1 == id { print $3 }')" = orphaned ] \
  || fail "fixture invalid: the reused-pid claim is not reported orphaned"
undisp_rc=0
PATH="$UNDISP/bin:$PATH" FM_HOME="$UNDISP/home" FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$undisp_art" > "$UNDISP/arm2.out" 2>/dev/null || undisp_rc=$?
sleep 0.5
[ "$(wc -l < "$READY_MARK" | tr -d ' ')" = 1 ] \
  || fail "arm started a second listener beside a stale claim's live process group"
[ "$undisp_rc" -ne 0 ] || fail "arm reported success beside an undisplaceable claim"
assert_not_contains "$(cat "$UNDISP/arm2.out")" "armed: $undisp_id" \
  "arm reported ready beside an undisplaceable claim"
[ -e "$UNDISP/home/state/procevent/$undisp_id.source" ] \
  || fail "arm retired a source whose earlier listener may still be polling"
awk -v v="$undisp_identity" 'NR == 4 { print v; next } { print }' \
  "$undisp_claim" > "$undisp_claim.tmp" && mv "$undisp_claim.tmp" "$undisp_claim"
chmod 0600 "$undisp_claim"
touch "$READY_RELEASE"
PATH="$UNDISP/bin:$PATH" FM_HOME="$UNDISP/home" \
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$undisp_art" >/dev/null 2>&1 || true
pass "arm does not launch beside a stale claim whose process group is alive"

# --- lost-answer regression: a board whose page scripts do not parse ---------
# The captain's report: he picked options on a decision board and pressed Queue
# answer, saw a "no longer current" notice, and a reload did not help; none of
# his answers reached the process-event result. The cause was one form whose
# inline onsubmit held a decision title pasted into a quoted JavaScript string.
# An apostrophe ended the string, the handler failed to parse, the browser
# submitted the form natively, and the sandboxed artifact frame landed on
# Lavish's 409 page. The file stays broken across reloads, so every retry fails.
# The adapter now refuses to arm such a board and names the form, and a drop-in
# guard turns any form that fails to cancel its own submit into a visible error.
BOARD_DIR="$TMP_ROOT/boards"; mkdir -p "$BOARD_DIR"
cat > "$BOARD_DIR/broken.html" <<'HTML'
<!doctype html><h1>board</h1>
<form data-lavish-question="d5-branch-pointer" onsubmit="event.preventDefault(); const c=new FormData(event.currentTarget).get('d5-branch-pointer'); if(c) window.lavish.queuePrompt('Decision: '+c, {tag:'choice', text:'1. Repair lane d5&#x27;s broken branch pointer: '+c, data:{question:'d5-branch-pointer', answer:c}});">
<input type="radio" name="d5-branch-pointer" value="Repair it"><button type="submit">Queue answer</button></form>
HTML
cat > "$BOARD_DIR/fixed.html" <<'HTML'
<!doctype html><h1>board</h1>
<form data-lavish-question="d5-branch-pointer" onsubmit="event.preventDefault(); const c=new FormData(event.currentTarget).get('d5-branch-pointer'); if(c) window.lavish.queuePrompt('Decision: '+c, {tag:'choice', text:&quot;1. Repair lane d5's broken branch pointer: &quot;+c, data:{question:'d5-branch-pointer', answer:c}});">
<input type="radio" name="d5-branch-pointer" value="Repair it"><button type="submit">Queue answer</button></form>
HTML
cat > "$BOARD_DIR/plain.html" <<'HTML'
<!doctype html><h1>nothing to compile</h1><p>It's fine.</p>
HTML
cat > "$BOARD_DIR/badscript.html" <<'HTML'
<!doctype html><h1>board</h1>
<script>
const ok = 1;
const broken = ;
</script>
HTML
cat > "$BOARD_DIR/skipped.html" <<'HTML'
<!doctype html><h1>board</h1>
<script type="application/json">{"title": "d5's \" not javascript"</script>
<script type="module">import broken from ;;; </script>
<script src="external.js"></script>
HTML
cat > "$BOARD_DIR/commented.html" <<'HTML'
<!doctype html><h1>board</h1>
<!-- <form onsubmit="const x = ;"> a commented-out form is not a live handler -->
<!-- <script>const broken = ;</script> -->
<!-- <script data-fm-lavish-form-guard>const guard = true;</script> -->
<script>const example = "<!-- <script data-fm-lavish-form-guard> -->";</script>
<form onsubmit="event.preventDefault()"><button>ok</button></form>
HTML
cat > "$BOARD_DIR/script-comments.html" <<'HTML'
<!doctype html><h1>board</h1>
<script>
const open = "<!--";
const broken = ;
const close = "-->";
</script>
HTML

if ! command -v node >/dev/null 2>&1; then
  printf 'skip: node not found; the board script check needs it\n'
else
  out=$("$ROOT/bin/fm-procevent-lavish.sh" check "$BOARD_DIR/plain.html" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 0 ] || fail "a board with nothing to compile failed the check: $out"
  assert_contains "$out" "check: ok handlers=0 scripts=0" "a board with no scripts passes without needing a compiler"

  out=$("$ROOT/bin/fm-procevent-lavish.sh" check "$BOARD_DIR/broken.html" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 1 ] || fail "the apostrophe-in-handler board did not fail the check (rc=$rc): $out"
  assert_contains "$out" "question d5-branch-pointer onsubmit (line 2)" "the failure names the form, the handler, and its line"
  assert_contains "$out" "would be lost" "the failure says what it costs"

  out=$("$ROOT/bin/fm-procevent-lavish.sh" check "$BOARD_DIR/fixed.html" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 0 ] || fail "the correctly quoted board failed the check: $out"
  assert_contains "$out" "check: ok handlers=1 scripts=0" "the same title quoted safely passes"
  assert_contains "$out" "warning:" "a board with inline form handlers and no guard is warned about"

  out=$("$ROOT/bin/fm-procevent-lavish.sh" check "$BOARD_DIR/badscript.html" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 1 ] || fail "an inline script that does not parse passed the check: $out"
  assert_contains "$out" "inline script (line 2)" "an inline script failure names its line"

  out=$("$ROOT/bin/fm-procevent-lavish.sh" check "$BOARD_DIR/skipped.html" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 0 ] || fail "JSON, module, or external scripts were compiled as classic scripts: $out"

  out=$("$ROOT/bin/fm-procevent-lavish.sh" check "$BOARD_DIR/commented.html" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 0 ] || fail "commented-out markup was treated as live: $out"
  assert_contains "$out" "handlers=1 scripts=1" "only the live handler and script are counted"
  assert_contains "$out" "warning:" "a commented-out guard does not silence the missing-guard warning"

  out=$("$ROOT/bin/fm-procevent-lavish.sh" check "$BOARD_DIR/script-comments.html" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 1 ] || fail "HTML comment markers inside live JavaScript hid a syntax error: $out"
  assert_contains "$out" "inline script (line 2)" "live script bodies retain HTML-like comment text"

  # The drop-in guard satisfies the warning without any other change.
  { cat "$BOARD_DIR/fixed.html"; cat "$ROOT/.agents/skills/bearings/assets/lavish-form-guard.html"; } > "$BOARD_DIR/guarded.html"
  out=$("$ROOT/bin/fm-procevent-lavish.sh" check "$BOARD_DIR/guarded.html" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 0 ] || fail "the guarded board failed the check: $out"
  assert_not_contains "$out" "warning:" "the guard silences the missing-guard warning"
  pass "check refuses page scripts that do not parse and names the form"

  # arm refuses the broken board before anything is registered or listening.
  HBOARD="$TMP_ROOT/hboard"; new_home "$HBOARD"
  fm_test_track_procevent_home "$HBOARD"
  BOARD_BIN=$(fm_fakebin "$TMP_ROOT/lavish-board-stub")
  BOARD_POLLS="$TMP_ROOT/board-polls"; : > "$BOARD_POLLS"; export BOARD_POLLS
  BOARD_RELEASE="$TMP_ROOT/board-release"; export BOARD_RELEASE
  cat > "$BOARD_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
printf 'poll\n' >> "$BOARD_POLLS"
while [ ! -e "$BOARD_RELEASE" ]; do
  [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
  sleep 0.05
done
printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","board answer","","message",""\n'
SH
  chmod +x "$BOARD_BIN/lavish-axi"
  lavish_session "$BOARD_DIR/broken.html"
  broken_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$BOARD_DIR/broken.html")
  out=$(PATH="$BOARD_BIN:$PATH" FM_HOME="$HBOARD" "$ROOT/bin/fm-procevent-lavish.sh" arm "$BOARD_DIR/broken.html" 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "arm armed a board whose form handler does not parse: $out"
  assert_contains "$out" "question d5-branch-pointer" "arm's refusal names the broken form"
  assert_not_contains "$out" "armed: $broken_id" "arm did not report the broken board armed"
  assert_absent "$HBOARD/state/procevent/$broken_id.source" "arm registered nothing for the broken board"
  sleep 0.5
  [ ! -s "$BOARD_POLLS" ] || fail "arm started a listener for a board whose form handler does not parse"

  lavish_session "$BOARD_DIR/guarded.html"
  guarded_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$BOARD_DIR/guarded.html")
  out=$(PATH="$BOARD_BIN:$PATH" FM_HOME="$HBOARD" "$ROOT/bin/fm-procevent-lavish.sh" arm "$BOARD_DIR/guarded.html" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 0 ] || fail "arm refused a board whose scripts all parse: $out"
  assert_contains "$out" "armed: $guarded_id" "arm still arms a sound board with handlers"
  PATH="$BOARD_BIN:$PATH" FM_HOME="$HBOARD" "$ROOT/bin/fm-procevent-lavish.sh" retire "$BOARD_DIR/guarded.html" >/dev/null 2>&1 || true
  pass "arm refuses a board whose form handler does not parse and still arms a sound one"

  lavish_session "$BOARD_DIR/commented.html"
  commented_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$BOARD_DIR/commented.html")
  out=$(PATH="$BOARD_BIN:$PATH" FM_HOME="$HBOARD" "$ROOT/bin/fm-procevent-lavish.sh" arm "$BOARD_DIR/commented.html" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 0 ] || fail "arm refused a sound board containing inactive scripts: $out"
  assert_contains "$out" "armed: $commented_id" "arm ignores a commented-out broken script"
  assert_contains "$out" "warning:" "arm warns when the guard is only commented out"
  PATH="$BOARD_BIN:$PATH" FM_HOME="$HBOARD" "$ROOT/bin/fm-procevent-lavish.sh" retire "$BOARD_DIR/commented.html" >/dev/null 2>&1 || true

  ln -s "$BOARD_DIR/guarded.html" "$BOARD_DIR/guarded-alias.html"
  for board_owner in firstmate task; do
    board_owner_args=()
    if [ "$board_owner" = task ]; then
      new_task_endpoint "$HBOARD" board-worker
      board_owner_args=(--for board-worker)
    fi
    board_poll_count=$(wc -l < "$BOARD_POLLS" | tr -d ' ')
    out=$(PATH="$BOARD_BIN:$PATH" FM_HOME="$HBOARD" "$ROOT/bin/fm-procevent-lavish.sh" arm "$BOARD_DIR/guarded-alias.html" ${board_owner_args[@]+"${board_owner_args[@]}"} 2>&1) && rc=0 || rc=$?
    [ "$rc" -eq 0 ] || fail "$board_owner arm refused a sound board through a symlink: $out"
    assert_contains "$out" "armed: $guarded_id" "symlink arming retains the canonical source identity"
    assert_contains "$out" "artifact: $BOARD_DIR/guarded.html" "symlink arming reports the checked physical file"
    wait_for_lines "$BOARD_POLLS" "$((board_poll_count + 1))" || fail "symlink arming did not start a listener"
    out=$(PATH="$BOARD_BIN:$PATH" FM_HOME="$HBOARD" FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=1 "$ROOT/bin/fm-procevent-lavish.sh" arm "$BOARD_DIR/guarded-alias.html" ${board_owner_args[@]+"${board_owner_args[@]}"} 2>&1) && rc=0 || rc=$?
    if [ "$board_owner" = firstmate ]; then
      [ "$rc" -eq 0 ] || fail "firstmate re-arm refused the symlink: $out"
      assert_contains "$out" "still-listening: $guarded_id" "symlink re-arm retains the existing listener"
      [ "$(wc -l < "$BOARD_POLLS" | tr -d ' ')" -eq "$((board_poll_count + 1))" ] || fail "symlink re-arm started a second listener"
    else
      [ "$rc" -ne 0 ] || fail "task symlink re-arm discarded a listener with no captured round"
      assert_contains "$out" "no captured round" "task symlink re-arm reaches the ownership boundary"
      [ "$(wc -l < "$BOARD_POLLS" | tr -d ' ')" -eq "$((board_poll_count + 1))" ] || fail "refused task re-arm started another listener"
      touch "$BOARD_RELEASE"
      wait_capture "$HBOARD" "$guarded_id" || fail "the symlink-armed task never captured its round"
      rm -f "$BOARD_RELEASE"
      out=$(PATH="$BOARD_BIN:$PATH" FM_HOME="$HBOARD" "$ROOT/bin/fm-procevent-lavish.sh" arm "$BOARD_DIR/guarded-alias.html" --for board-worker 2>&1) && rc=0 || rc=$?
      [ "$rc" -eq 0 ] || fail "task re-arm refused the symlink after capturing a round: $out"
      assert_contains "$out" "armed: $guarded_id" "task symlink re-arm starts the next round"
      [ -f "$HBOARD/state/procevent-inbox/$guarded_id.1.handled" ] || fail "task symlink re-arm did not acknowledge its captured round"
      wait_for_lines "$BOARD_POLLS" "$((board_poll_count + 2))" || fail "task symlink re-arm did not start its next listener"
    fi
    PATH="$BOARD_BIN:$PATH" FM_HOME="$HBOARD" "$ROOT/bin/fm-procevent-lavish.sh" retire "$BOARD_DIR/guarded-alias.html" >/dev/null 2>&1 || fail "could not retire the symlink-armed board"
  done
  pass "sound boards arm and re-arm through symlinks for both owners"

  # The guard's behavior, run for real against a stand-in document: a native
  # submit nobody cancelled is cancelled, shown, and reported to the agent; a
  # submit its own handler already cancelled is left alone.
  GUARD_JS="$TMP_ROOT/form-guard.js"
  sed -n '/<script data-fm-lavish-form-guard>/,/<\/script>/p' \
    "$ROOT/.agents/skills/bearings/assets/lavish-form-guard.html" | sed '1d;$d' > "$GUARD_JS"
  [ -s "$GUARD_JS" ] || fail "could not extract the guard script from its asset"
  cat > "$TMP_ROOT/form-guard-run.js" <<'JS'
const fs = require("fs"), vm = require("vm");
const source = fs.readFileSync(process.argv[2], "utf8");
function element() {
  return { children: [], style: {}, attrs: {}, textContent: "",
    setAttribute(k, v) { this.attrs[k] = v; }, getAttribute(k) { return k in this.attrs ? this.attrs[k] : null; },
    appendChild(c) { this.children.push(c); } };
}
function load(lavish) {
  const state = { listener: null, queued: [] };
  const document = { createElement: element, body: element(),
    addEventListener(type, fn) { if (type === "submit") state.listener = fn; } };
  const window = lavish ? { lavish: { queuePrompt(prompt, options) { state.queued.push({ prompt, options }); } } } : {};
  vm.runInNewContext(source, { document, window });
  state.submit = (defaultPrevented) => {
    const form = element(); form.attrs["data-lavish-question"] = "q1";
    const event = { defaultPrevented, target: form, cancelled: false, preventDefault() { this.cancelled = true; } };
    state.listener(event);
    return { form, event };
  };
  return state;
}
const a = load(true);
const broken = a.submit(false);
const handled = a.submit(true);
const b = load(false);
const noSdk = b.submit(false);
console.log(JSON.stringify({
  brokenCancelled: broken.event.cancelled,
  brokenNotice: broken.form.children.length === 1 && /NOT recorded/.test(broken.form.children[0].textContent),
  brokenNoticeIsAlert: broken.form.children[0].attrs.role === "alert",
  queuedCount: a.queued.length,
  queuedTag: a.queued[0] && a.queued[0].options.tag,
  queuedQuestion: a.queued[0] && a.queued[0].options.data.question,
  handledCancelledByGuard: handled.event.cancelled,
  handledChildren: handled.form.children.length,
  noSdkStillNotices: noSdk.event.cancelled && noSdk.form.children.length === 1,
}));
JS
  guard_out=$(node "$TMP_ROOT/form-guard-run.js" "$GUARD_JS" 2>&1) || fail "the guard script failed to run: $guard_out"
  assert_contains "$guard_out" '"brokenCancelled":true' "the guard cancels a native submit nobody cancelled"
  assert_contains "$guard_out" '"brokenNotice":true' "the guard shows a visible notice on the form"
  assert_contains "$guard_out" '"brokenNoticeIsAlert":true' "the notice is announced as an alert"
  assert_contains "$guard_out" '"queuedCount":1' "exactly one error prompt reaches the agent, and none for the handled submit"
  assert_contains "$guard_out" '"queuedTag":"form-error"' "the error prompt is tagged so it is never mistaken for a choice"
  assert_contains "$guard_out" '"queuedQuestion":"q1"' "the error prompt names the form"
  assert_contains "$guard_out" '"handledCancelledByGuard":false' "a submit its own handler cancelled is left alone"
  assert_contains "$guard_out" '"handledChildren":0' "a handled submit gets no notice"
  assert_contains "$guard_out" '"noSdkStillNotices":true' "the notice still shows when the Lavish SDK is missing"
  pass "the form guard turns an uncancelled submit into a visible error and an agent prompt"
fi

# Ordinary reviews keep their exclusive listener through disconnected, empty,
# and multiple unhandled answer rounds without any watcher reconciliation.
CONT="$TMP_ROOT/continuous-lavish"
mkdir -p "$CONT/bin" "$CONT/home/state"
cat > "$CONT/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
mkdir "$CONT/current-poller" || { touch "$CONT/duplicate"; exit 1; }
trap 'rmdir "$CONT/current-poller"' EXIT
n=$(cat "$CONT/count" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s\n' "$n" > "$CONT/count"
printf '%s\n' "$n" >> "$CONT/started"
while [ ! -f "$CONT/round$n" ]; do
  [ "$SECONDS" -lt 120 ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
  sleep 0.05
done
cat "$CONT/round$n"
SH
chmod +x "$CONT/bin/lavish-axi"
# The held-page round has no real second poller, so this fixture's view of every
# poll process on the host is the empty one that round describes; every other
# ps read, including each process's own identity, goes to the real ps.
REAL_PS=$(command -v ps) || fail "the continuous-Lavish fixture requires ps"
cat > "$CONT/bin/ps" <<SH
#!/usr/bin/env bash
if [ "\$#" -eq 2 ] && [ "\$1" = -axo ] && [ "\$2" = pid=,ppid=,pgid=,lstart=,command= ]; then
  exit 0
fi
exec "$REAL_PS" "\$@"
SH
chmod +x "$CONT/bin/ps"
export CONT
cont_art="$CONT/review.html"
printf '<h1>continuous review</h1>\n' > "$cont_art"
lavish_session "$cont_art"
cont_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$cont_art")
fm_test_track_procevent_home "$CONT/home"
cont_rc=0
PATH="$CONT/bin:$PATH" FM_HOME="$CONT/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$cont_art" > "$CONT/arm.out" 2> "$CONT/arm.err" || cont_rc=$?
[ "$cont_rc" -eq 0 ] \
  || fail "the continuous listener arm failed ($cont_rc): $(cat "$CONT/arm.err")"
assert_contains "$(cat "$CONT/arm.out")" "armed: $cont_id" "the continuous listener was not reported ready"
wait_for_lines "$CONT/started" 1 || fail "continuous listener never started"
cont_claim=$(cat "$FM_PROCEVENT_CLAIM_ROOT/$cont_id.claim")
if ! { printf 'session:\n  status: browser_disconnected\n' > "$CONT/round1.tmp" \
  && mv -f -- "$CONT/round1.tmp" "$CONT/round1"; }; then
  fail "disconnect round publication failed"
fi
wait_for_lines "$CONT/started" 2 || fail "disconnect did not resume listening without reconcile"
assert_present "$CONT/home/state/procevent-inbox/$cont_id.1.handled" \
  "the disconnect remains a silent no-op"
: > "$CONT/round2"
wait_for_lines "$CONT/started" 3 || fail "empty poll return stranded the listener"
# lavish-axi 0.1.79 refuses a poll while a leftover poller holds the page.
if ! { printf '%s\n' 'error: "Lavish Editor already has an active poll listener (current listener: agent-listener; active for 11175ms)"' \
  'code: LISTENER_ACTIVE' 'help[1]: Use --takeover only when you intend to displace the current listener' > "$CONT/round3.tmp" \
  && mv -f -- "$CONT/round3.tmp" "$CONT/round3"; }; then
  fail "held-page round publication failed"
fi
wait_for_lines "$CONT/started" 4 || fail "a page held by a leftover poller stranded the listener"
if ! { printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,first answer\n' > "$CONT/round4.tmp" \
  && mv -f -- "$CONT/round4.tmp" "$CONT/round4"; }; then
  fail "first answer publication failed"
fi
wait_for_lines "$CONT/started" 5 || fail "unhandled answer stranded the listener"
assert_absent "$CONT/home/state/procevent-inbox/$cont_id.4.handled" \
  "keeping the listener never acknowledges the answer"
if ! { printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,second answer\n' > "$CONT/round5.tmp" \
  && mv -f -- "$CONT/round5.tmp" "$CONT/round5"; }; then
  fail "second answer publication failed"
fi
wait_for_lines "$CONT/started" 6 || fail "second answer stranded the listener"
assert_contains "$(wake_payloads "$CONT/home")" "procevent lavish $cont_id 4" \
  "first answer is announced with its own sequence"
assert_contains "$(wake_payloads "$CONT/home")" "procevent lavish $cont_id 5" \
  "second answer is announced with its own sequence"
[ "$(cat "$FM_PROCEVENT_CLAIM_ROOT/$cont_id.claim")" = "$cont_claim" ] \
  || fail "nonterminal rounds replaced the exclusive owner"
PATH="$CONT/bin:$PATH" pe "$CONT/home" start "$cont_id" >/dev/null \
  || fail "fixture step failed: start CONT"
[ "$(cat "$CONT/count")" = 6 ] || fail "a competing start opened a duplicate poll"
assert_absent "$CONT/duplicate" "each source has at most one active polling child"
assert_contains "$(pe "$CONT/home" list --age)" "$cont_id" "age report retains the open review"
age_row=$(pe "$CONT/home" list --age | awk -v id="$cont_id" '$1 == id { print $3, $5 }')
case "$age_row" in live\ [0-9]*) ;; *) fail "age report did not show live owner and numeric age: $age_row" ;; esac
if ! { printf 'session:\n  status: ended\n  ended_by: user\n' > "$CONT/round6.tmp" \
  && mv -f -- "$CONT/round6.tmp" "$CONT/round6"; }; then
  fail "ended round publication failed"
fi
fm_test_wait_until --progress-file "$CONT/home/state/procevent/$cont_id.source" \
  -- test ! -e "$CONT/home/state/procevent/$cont_id.source" || true
assert_absent "$CONT/home/state/procevent/$cont_id.source" "user-ended review retires automatically"
PATH="$CONT/bin:$PATH" pe "$CONT/home" reconcile >/dev/null \
  || fail "fixture step failed: reconcile CONT"
[ "$(cat "$CONT/count")" = 6 ] || fail "ended review reopened its listener"
pass "one exclusive listener survives disconnects and multiple unhandled answers, then retires on user end"

# Losing the saved session is a terminal missing result, not an unowned
# registration that the watcher keeps trying to launch.
MISSING="$TMP_ROOT/missing-session"
mkdir -p "$MISSING/home/state" "$MISSING/lavish"
missing_art="$MISSING/review.html"
printf '<h1>missing review</h1>\n' > "$missing_art"
printf '{"sessions":{}}\n' > "$MISSING/lavish/state.json"
missing_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$missing_art")
pe_register "$MISSING/home" lavish "$missing_id" -- \
  "$ROOT/bin/fm-procevent-lavish.sh" poll "$missing_art" >/dev/null \
  || fail "fixture step failed: register ?"
PATH="$CONT/bin:$PATH" LAVISH_AXI_STATE_DIR="$MISSING/lavish" pe "$MISSING/home" start "$missing_id" >/dev/null \
  || fail "fixture step failed: start MISSING"
assert_absent "$MISSING/home/state/procevent/$missing_id.source" "missing session retires its listener"
assert_contains "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$MISSING/home/state/procevent-inbox/$missing_id.1.result")" \
  missing "missing saved session produces adapter-owned terminal evidence"
assert_contains "$(wake_payloads "$MISSING/home")" "procevent lavish $missing_id 1" \
  "missing session still informs its owner"
[ "$(cat "$CONT/count")" = 6 ] || fail "a missing saved session contacted the poll backend"
pass "a missing saved Lavish session retires through the existing adapter path"

# A second poller left on a page answers every round with `waiting`, and each
# round is announced. The wait before the next poll must grow with the streak.
WAITBACK="$TMP_ROOT/waiting-backoff"
mkdir -p "$WAITBACK/bin" "$WAITBACK/inbox"
cat > "$WAITBACK/bin/sleep" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$WAITBACK/sleeps"
SH
chmod +x "$WAITBACK/bin/sleep"
waiting_delay() {  # <result-file>
  rm -f "$WAITBACK/sleeps"
  PATH="$WAITBACK/bin:$PATH" "$ROOT/bin/fm-procevent-lavish.sh" relisten "$1" \
    || fail "relisten refused ${1##*/}"
  cat "$WAITBACK/sleeps"
}
for seq in 1 2 3 4 5 6 7; do
  printf 'session:\n  status: waiting\n' > "$WAITBACK/inbox/lavish-streak.$seq.result"
done
assert_equals 5 "$(waiting_delay "$WAITBACK/inbox/lavish-streak.1.result")" "first waiting round keeps the quiet delay"
assert_equals 10 "$(waiting_delay "$WAITBACK/inbox/lavish-streak.2.result")" "second consecutive waiting round doubles the delay"
assert_equals 20 "$(waiting_delay "$WAITBACK/inbox/lavish-streak.3.result")" "third consecutive waiting round doubles again"
assert_equals 40 "$(waiting_delay "$WAITBACK/inbox/lavish-streak.4.result")" "fourth consecutive waiting round doubles again"
assert_equals 60 "$(waiting_delay "$WAITBACK/inbox/lavish-streak.5.result")" "waiting delay stops at the maximum"
assert_equals 60 "$(waiting_delay "$WAITBACK/inbox/lavish-streak.7.result")" "a long waiting streak stays at the maximum"
printf 'session:\n  status: browser_disconnected\n' > "$WAITBACK/inbox/lavish-streak.5.result"
assert_equals 5 "$(waiting_delay "$WAITBACK/inbox/lavish-streak.6.result")" "a different round ends the waiting streak"
assert_equals 10 "$(waiting_delay "$WAITBACK/inbox/lavish-streak.7.result")" "the streak restarts after the different round"
assert_equals 5 "$(waiting_delay "$WAITBACK/inbox/lavish-streak.5.result")" "a disconnected round keeps the quiet delay"
printf 'session:\n  status: waiting\n' > "$WAITBACK/inbox/lavish-other.5.result"
assert_equals 5 "$(waiting_delay "$WAITBACK/inbox/lavish-streak.6.result")" "another source's rounds do not join the streak"
for seq in 1 2; do
  printf 'error: "Lavish Editor already has an active poll listener"\ncode: LISTENER_ACTIVE\n' > "$WAITBACK/inbox/lavish-held.$seq.result"
done
assert_equals 5 "$(waiting_delay "$WAITBACK/inbox/lavish-held.1.result")" "a LISTENER_ACTIVE refusal keeps listening after the quiet delay"
assert_equals 10 "$(waiting_delay "$WAITBACK/inbox/lavish-held.2.result")" "consecutive LISTENER_ACTIVE refusals back off like waiting rounds"
pass "consecutive waiting rounds back off from the quiet delay to the maximum and reset on any other round"

# The poller record `poll` writes in its home's registry is an owned persisted
# contract: "pid\nlstart\npgid\n", with lstart from the C-locale `ps` and its
# whitespace collapsed. A fixture seeds one to stand in for a firstmate adapter.
poller_seed() {  # <home> <source-id> <pid> [<lstart>]
  local lstart=${4-} pgid
  [ -n "$lstart" ] || lstart=$(LC_ALL=C ps -o lstart= -p "$3" | awk '{ $1 = $1; print }')
  pgid=$(ps -o pgid= -p "$3" | tr -d ' ')
  mkdir -p "$1/state/procevent"
  printf '%s\n%s\n%s\n' "$3" "$lstart" "$pgid" > "$1/state/procevent/$2.$3.poller"
}

# Leftover poll processes: listed only when firstmate's own poll is proved by
# its exact identity and no claim owns it, and signalled only on request.
ORPH="$TMP_ROOT/orphans"
mkdir -p "$ORPH/bin" "$ORPH/home/state/procevent" "$ORPH/home/state/procevent-inbox" "$ORPH/other"
# shellcheck disable=SC2016  # single quotes are deliberate: the stub shell expands this.
printf '#!/usr/bin/env bash\nwhile [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done\n' > "$ORPH/bin/lavish-axi"  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
orph_art="$ORPH/review.html"; orph_foreign="$ORPH/other/review.html"
printf '<h1>orphan review</h1>\n' > "$orph_art"
printf '<h1>foreign review</h1>\n' > "$orph_foreign"
orph_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$orph_art")
orphans() { FM_HOME="$ORPH/home" "$ROOT/bin/fm-procevent-lavish.sh" orphans "$@"; }
bash "$ORPH/bin/lavish-axi" poll "$orph_art" & orph_pid=$!
bash "$ORPH/bin/lavish-axi" poll "$orph_foreign" & orph_foreign_pid=$!
orph_line() { orphans "${@:2}" | awk -v pid="$1" '$2 == pid'; }
orph_listed() { [ -n "$(orph_line "$1")" ]; }
fm_test_wait_until --while-alive "$orph_pid" -- orph_listed "$orph_pid" || true
assert_contains "$(orph_line "$orph_pid")" "kept: $orph_pid (no poller record)" \
  "a poll with no poller record in this home is kept"
poller_seed "$ORPH/home" "$orph_id" "$orph_pid" "Thu Jan 1 00:00:00 2015"
assert_contains "$(orph_line "$orph_pid")" "kept: $orph_pid (no poller record)" \
  "a record for the same pid with another start time, as after pid reuse, proves nothing"
assert_absent "$ORPH/home/state/procevent/$orph_id.$orph_pid.poller" \
  "the scan drops a record whose process started at another time"
poller_seed "$ORPH/home" "$orph_id" "$orph_pid"
orph_pgid=$(ps -o pgid= -p "$orph_pid" | tr -d ' ')
mkdir -p "$FM_PROCEVENT_CLAIM_ROOT"
printf '%s\n' "$ORPH/home" "$orph_pgid" orphan-token orphan-identity '' '' active \
  > "$FM_PROCEVENT_CLAIM_ROOT/$orph_id.claim"
assert_contains "$(orph_line "$orph_pid")" "kept: $orph_pid (owned by a claim)" \
  "a poll inside a claimed runner's process group is kept"
printf 'not a claim\n' > "$FM_PROCEVENT_CLAIM_ROOT/$orph_id.claim"
assert_contains "$(orph_line "$orph_pid")" "kept: $orph_pid (claim cannot be read)" \
  "an unreadable claim keeps the poll"
rm -f "$FM_PROCEVENT_CLAIM_ROOT/$orph_id.claim"
assert_contains "$(orph_line "$orph_pid")" "orphan: $orph_pid $orph_id " \
  "an unowned poll proved by its poller record is listed"
kill -0 "$orph_pid" 2>/dev/null || fail "listing orphans signalled a process"
assert_contains "$(orph_line "$orph_pid" --kill)" "killed: $orph_pid $orph_id " \
  "the explicit flag signals the listed orphan"
wait_gone "$orph_pid" || fail "the listed orphan survived the explicit kill"
kill -0 "$orph_foreign_pid" 2>/dev/null || fail "the kill reached a poll with no poller record"
orphans >/dev/null
assert_absent "$ORPH/home/state/procevent/$orph_id.$orph_pid.poller" \
  "the next scan drops the record of the stopped orphan"
kill "$orph_foreign_pid" 2>/dev/null || true
wait "$orph_pid" "$orph_foreign_pid" 2>/dev/null || true
pass "orphaned Lavish polls are listed by default and signalled only on request, only when proved by identity"

# The native poll a ledgered adapter launches carries the options the adapter
# adds - `--takeover` after a held page, the legacy `--agent-reply <text>` - and
# is proved through its parent's poller record all the same. The same options on
# a poll with no poller record prove nothing.
(
  bash "$ORPH/bin/lavish-axi" poll "$orph_art" --takeover & orph_takeover_pid=$!
  bash "$ORPH/bin/lavish-axi" poll "$orph_art" --agent-reply 'staged reply text' & orph_reply_pid=$!
  printf '%s\n%s\n' "$orph_takeover_pid" "$orph_reply_pid" > "$ORPH/children.tmp"
  mv -f -- "$ORPH/children.tmp" "$ORPH/children"
  wait
) & orph_parent=$!
bash "$ORPH/bin/lavish-axi" poll "$orph_art" --takeover & orph_bare_pid=$!
wait_for "$ORPH/children" || fail "the ledgered adapter stand-in never started its native polls"
{ read -r orph_takeover_pid; read -r orph_reply_pid; } < "$ORPH/children"
poller_seed "$ORPH/home" "$orph_id" "$orph_parent"
fm_test_wait_until --while-alive "$orph_parent" -- orph_listed "$orph_reply_pid" || true
assert_equals "orphan: $orph_takeover_pid $orph_id $orph_art" "$(orph_line "$orph_takeover_pid")" \
  "a ledgered adapter's native --takeover poll is proved a stray of its page"
assert_equals "orphan: $orph_reply_pid $orph_id $orph_art" "$(orph_line "$orph_reply_pid")" \
  "a ledgered adapter's native --agent-reply poll is proved a stray of its page"
assert_equals "kept: $orph_bare_pid (no poller record) $orph_art" "$(orph_line "$orph_bare_pid")" \
  "a --takeover poll with no poller record is kept"
orph_kill=$(orphans --kill)
assert_contains "$orph_kill" "killed: $orph_takeover_pid $orph_id $orph_art" \
  "the explicit flag signals the ledgered --takeover poll"
assert_contains "$orph_kill" "killed: $orph_reply_pid $orph_id $orph_art" \
  "the explicit flag signals the ledgered --agent-reply poll"
assert_contains "$orph_kill" "kept: $orph_bare_pid (no poller record) $orph_art" \
  "the explicit flag keeps the --takeover poll with no poller record"
wait_gone "$orph_takeover_pid" || fail "the ledgered --takeover poll survived the explicit kill"
wait_gone "$orph_reply_pid" || fail "the ledgered --agent-reply poll survived the explicit kill"
kill -0 "$orph_bare_pid" 2>/dev/null || fail "the kill reached a --takeover poll with no poller record"
kill "$orph_bare_pid" 2>/dev/null || true
wait "$orph_parent" "$orph_bare_pid" 2>/dev/null || true
pass "native polls with the adapter's own options are proved through a ledgered parent, and only then"

# A held page: lavish-axi 0.1.79 refuses a poll with LISTENER_ACTIVE while
# another poll holds the page, before it publishes any `--agent-reply`. The fake
# keeps the page held while `held` exists; a `--takeover` poll displaces the
# holder, which then reports LISTENER_REPLACED. `replaced` makes a listening
# poll report LISTENER_REPLACED once and leaves the page held by the taker.
# An accepted poll records its `--agent-reply` text in `replies`.
held_fixture() {  # <dir>
  mkdir -p "$1/bin" "$1/home/state"
  cat > "$1/bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
replaced() { printf 'error: Lavish Editor poll listener was replaced by a takeover\ncode: LISTENER_REPLACED\n'; }
[ "${1-}" != --version ] || { printf '0.1.79\n'; exit 0; }
if [ -n "${HELD_HOLDER-}" ]; then
  while [ -f "$HELD/held" ]; do [ "$SECONDS" -lt 120 ] || exit 1; sleep 0.05; done  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
  [ ! -f "$HELD/taken-over" ] || replaced > "$HELD/holder.out"
  exit 1
fi
printf '%s\n' "$*" >> "$HELD/polls"
if [ -f "$HELD/gate" ]; then
  printf entered > "$HELD/gate-entered"
  while [ -f "$HELD/gate" ]; do [ "$SECONDS" -lt 120 ] || exit 1; sleep 0.05; done  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
fi
case " $* " in *" --takeover "*) touch "$HELD/taken-over"; rm -f "$HELD/held" ;; esac
if [ -f "$HELD/held" ]; then
  printf '%s\n' 'error: "Lavish Editor already has an active poll listener (current listener: agent-listener; active for 5ms)"' \
    'code: LISTENER_ACTIVE' 'help[1]: Use --takeover only when you intend to displace the current listener'
  exit 1
fi
case " $* " in *" --agent-reply "*) printf '%s\n' "${!#}" >> "$HELD/replies" ;; esac
printf listening > "$HELD/listening"
while ! mv "$HELD/answer" "$HELD/answer.sent" 2>/dev/null; do
  [ "$SECONDS" -lt 120 ] || exit 75  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
  if mv "$HELD/replaced" "$HELD/replaced.sent" 2>/dev/null; then
    touch "$HELD/held"
    replaced
    exit 1
  fi
  if [ -n "${HELD_LEFTOVER-}" ] && [ -f "$HELD/taken-over" ]; then
    replaced
    touch "$HELD/leftover-replaced"
    exit 1
  fi
  sleep 0.05
done
cat "$HELD/answer.sent"
if [ -f "$HELD/answer-gate" ]; then
  printf answered > "$HELD/answered"
  while [ -f "$HELD/answer-gate" ]; do [ "$SECONDS" -lt 120 ] || exit 1; sleep 0.05; done  # fixed-wait: pacing - stub leak cap; the test releases the stub long before it
fi
SH
  chmod +x "$1/bin/lavish-axi"
  printf '<h1>held review</h1>\n' > "$1/review.html"
  lavish_session "$1/review.html"
}
held_results() {  # <home> <source-id>
  local result
  for result in "$1/state/procevent-inbox/$2".*.result; do
    [ -f "$result" ] || continue
    [ "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$result")" = waiting ] && printf '%s\n' "$result"
  done
}
held_orphans_keep() {  # <holder-pid> <label>
  local out
  out=$(FM_HOME="$HELD/home" "$ROOT/bin/fm-procevent-lavish.sh" orphans --kill)
  assert_contains "$out" "kept: $1 (no poller record)" "orphans --kill keeps $2"
  sleep 0.5
  kill -0 "$1" 2>/dev/null || fail "orphans --kill stopped $2"
}
held_result_with() { grep -l "$1" "$HELD/home/state/procevent-inbox/$held_id".*.result 2>/dev/null | head -n 1 | grep .; }
held_woke() { wake_payloads "$HELD/home" | grep -qF -- "procevent lavish $held_id $1"; }
held_answer_announced() {  # <text>
  local answer seq
  fm_test_wait_until --progress-file "$HELD/home/state/procevent-inbox" -- held_result_with "$1" \
    || fail "the answer '$1' was not captured"
  answer=$(held_result_with "$1")
  assert_equals feedback "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$answer")" \
    "the captured answer classifies as feedback"
  seq=${answer%.result}
  seq=${seq##*.}
  fm_test_wait_until --progress-file "$HELD/home/state/.wake-queue" -- held_woke "$seq" || true
  assert_contains "$(wake_payloads "$HELD/home")" "procevent lavish $held_id $seq" \
    "the answer '$1' is announced"
}

# A leftover poll the `orphans` test proves stray by its poller record is taken
# over, and the next captain answer reaches firstmate instead of the leftover.
HELD=$TMP_ROOT/held-stray
held_fixture "$HELD"
export HELD
held_art=$(cd "$HELD" && pwd -P)/review.html
held_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$held_art")
fm_test_track_procevent_home "$HELD/home"
touch "$HELD/held"
HELD_HOLDER=stray bash "$HELD/bin/lavish-axi" poll "$held_art" & held_stray_pid=$!
poller_seed "$HELD/home" "$held_id" "$held_stray_pid"
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$held_art" > "$HELD/arm.out" 2>&1 \
  || fail "arming a page held by a stray failed: $(cat "$HELD/arm.out")"
fm_test_wait_until --while-alive "$held_stray_pid" -- test -f "$HELD/holder.out" || true
assert_contains "$(cat "$HELD/holder.out" 2>/dev/null)" "code: LISTENER_REPLACED" \
  "the proved stray was displaced by a takeover"
assert_contains "$(cat "$HELD/polls")" "$held_art --takeover" "the listener polled with --takeover"
wait "$held_stray_pid" 2>/dev/null || true
printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,answer after takeover\n' > "$HELD/answer.tmp"
mv -f -- "$HELD/answer.tmp" "$HELD/answer"
held_answer_announced 'answer after takeover'
PATH="$HELD/bin:$PATH" pe "$HELD/home" retire "$held_id" >/dev/null || fail "fixture step failed: retire HELD"
pass "a page held by a proved stray poll is taken over and the next answer is captured"

# A staged legacy worker reply refused with LISTENER_ACTIVE was never posted, so
# the takeover carries it and Lavish receives it exactly once.
HELD=$TMP_ROOT/held-stray-reply
held_fixture "$HELD"
export HELD
held_art=$(cd "$HELD" && pwd -P)/review.html
held_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$held_art")
fm_test_track_procevent_home "$HELD/home"
new_task_endpoint "$HELD/home" worker-held
touch "$HELD/held"
HELD_HOLDER=stray bash "$HELD/bin/lavish-axi" poll "$held_art" & held_stray_pid=$!
poller_seed "$HELD/home" "$held_id" "$held_stray_pid"
printf 'legacy reply body\n' > "$HELD/reply-file"
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$held_art" --for worker-held \
  --agent-reply-file "$HELD/reply-file" > "$HELD/arm.out" 2>&1 \
  || fail "arming a held page with a staged legacy reply failed: $(cat "$HELD/arm.out")"
wait_for "$HELD/replies" || fail "the takeover did not post the staged legacy reply"
assert_contains "$(cat "$HELD/polls")" "$held_art --agent-reply legacy reply body" \
  "the refused first attempt carried the staged reply"
assert_contains "$(cat "$HELD/polls")" "$held_art --takeover --agent-reply legacy reply body" \
  "the takeover carries the reply the refusal never posted"
assert_equals 'legacy reply body' "$(cat "$HELD/replies")" "Lavish receives the staged reply exactly once"
for held_staged in "$HELD/home/state/procevent/.$held_id.reply."*; do assert_absent "$held_staged" "the posted reply is consumed"; done
wait "$held_stray_pid" 2>/dev/null || true
PATH="$HELD/bin:$PATH" pe "$HELD/home" retire "$held_id" >/dev/null || fail "fixture step failed: retire HELD"
pass "a staged legacy reply refused on a held page survives the takeover"

# The same refused reply on a page an unproved poll holds is staged again before
# the hold report, so the next round posts it exactly once when the page frees.
HELD=$TMP_ROOT/held-live-reply
held_fixture "$HELD"
export HELD
held_art=$(cd "$HELD" && pwd -P)/review.html
held_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$held_art")
touch "$HELD/held"
HELD_HOLDER=live bash "$HELD/bin/lavish-axi" poll "$held_art" & held_live_pid=$!
printf 'legacy reply body\n' > "$HELD/reply-file"
held_rc=0
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" poll "$held_art" --agent-reply-file "$HELD/reply-file" \
  > "$HELD/round1.out" 2>&1 || held_rc=$?
[ "$held_rc" -ne 0 ] || fail "the held round did not report its hold"
assert_contains "$(cat "$HELD/round1.out")" "held-page: another poll holds $held_art" "the round reports the held page"
assert_contains "$(cat "$HELD/polls")" "$held_art --agent-reply legacy reply body" \
  "the refused attempt carried the staged reply"
assert_absent "$HELD/replies" "no reply is posted while the page is held"
assert_equals 'legacy reply body' "$(cat "$HELD/reply-file" 2>/dev/null)" \
  "the refused reply is staged again before the hold report"
kill -0 "$held_live_pid" 2>/dev/null || fail "the unproved holder was stopped"
assert_absent "$HELD/taken-over" "a staged reply never makes the listener displace an unproved holder"
rm -f "$HELD/held"
wait "$held_live_pid" 2>/dev/null || true
printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,answer after the hold\n' > "$HELD/answer"
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" poll "$held_art" --agent-reply-file "$HELD/reply-file" \
  > "$HELD/round2.out" 2>&1 || fail "the next round failed: $(cat "$HELD/round2.out")"
assert_contains "$(cat "$HELD/round2.out")" "answer after the hold" "the next round collects the answer"
assert_equals 'legacy reply body' "$(cat "$HELD/replies")" "Lavish receives the refused reply exactly once"
assert_absent "$HELD/reply-file" "the posted reply is consumed"
pass "a staged legacy reply refused on a page an unproved poll holds is posted by the next round"

# A holder the `orphans` test cannot prove stray - here a poll with options
# firstmate never passes - is never displaced. The hold is reported once while
# the same runner keeps its claim and retries with back-off. A later
# LISTENER_REPLACED is reported once too, and the listener regains the page
# when the poll that took it over ends.
HELD=$TMP_ROOT/held-live
held_fixture "$HELD"
export HELD
held_art=$(cd "$HELD" && pwd -P)/review.html
held_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$held_art")
fm_test_track_procevent_home "$HELD/home"
touch "$HELD/held"
HELD_HOLDER=live bash "$HELD/bin/lavish-axi" poll "$held_art" --owner captain-agent & held_live_pid=$!
sleep 2
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$held_art" > "$HELD/arm.out" 2>&1 \
  || fail "arming a page held by a live poll failed: $(cat "$HELD/arm.out")"
held_claim=$(cat "$FM_PROCEVENT_CLAIM_ROOT/$held_id.claim")
wait_for_lines "$HELD/polls" 4 || fail "the held listener stopped retrying"
assert_absent "$HELD/taken-over" "a poll the orphans test cannot prove stray is never displaced"
kill -0 "$held_live_pid" 2>/dev/null || fail "the live holder was stopped"
assert_equals 1 "$(held_results "$HELD/home" "$held_id" | wc -l | tr -d ' ')" \
  "four refusals in one hold produce exactly one report"
held_report=$(held_results "$HELD/home" "$held_id")
assert_contains "$(cat "$held_report")" "held-page: another poll holds $held_art" "the report names the held page"
assert_contains "$(cat "$held_report")" "held-by: $held_live_pid (artifact cannot be resolved)" \
  "the report names the unproved holder and why it is kept"
assert_equals 1 "$(wake_payloads "$HELD/home" | grep -c "procevent lavish $held_id ")" \
  "the hold wakes firstmate once"
[ "$(cat "$FM_PROCEVENT_CLAIM_ROOT/$held_id.claim")" = "$held_claim" ] \
  || fail "the hold replaced the listener's exclusive claim"
kill "$held_live_pid" 2>/dev/null || true
wait "$held_live_pid" 2>/dev/null || true
# Once the listener regains the page, another poll takes it over: the listener's
# poll returns LISTENER_REPLACED and the page stays held by the taker.
touch "$HELD/replaced"
rm -f "$HELD/held"
fm_test_wait_until --progress-file "$HELD/home/state/procevent-inbox" -- held_result_with 'code: LISTENER_REPLACED' \
  || fail "the takeover by another poll was not captured"
held_replaced=$(held_result_with 'code: LISTENER_REPLACED')
assert_equals waiting "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$held_replaced")" \
  "a LISTENER_REPLACED result classifies as waiting"
HELD_HOLDER=live bash "$HELD/bin/lavish-axi" poll "$held_art" --takeover & held_taker_pid=$!
held_polls=$(wc -l < "$HELD/polls" | tr -d ' ')
wait_for_lines "$HELD/polls" $((held_polls + 2)) || fail "the replaced listener stopped retrying"
assert_present "$HELD/home/state/procevent/$held_id.source" "LISTENER_REPLACED keeps the source"
assert_absent "$HELD/taken-over" "the replaced listener never displaces the poll that took the page over"
kill -0 "$held_taker_pid" 2>/dev/null || fail "the poll that took the page over was stopped"
assert_equals 2 "$(held_results "$HELD/home" "$held_id" | wc -l | tr -d ' ')" \
  "the takeover is reported once, beside the earlier hold"
assert_equals 2 "$(wake_payloads "$HELD/home" | grep -c "procevent lavish $held_id ")" \
  "the takeover wakes firstmate once"
[ "$(cat "$FM_PROCEVENT_CLAIM_ROOT/$held_id.claim")" = "$held_claim" ] \
  || fail "the takeover replaced the listener's exclusive claim"
rm -f "$HELD/held"
wait "$held_taker_pid" 2>/dev/null || true
printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,answer after the other poll ended\n' > "$HELD/answer.tmp"
mv -f -- "$HELD/answer.tmp" "$HELD/answer"
held_answer_announced 'answer after the other poll ended'
PATH="$HELD/bin:$PATH" pe "$HELD/home" retire "$held_id" >/dev/null || fail "fixture step failed: retire HELD"
pass "an unproved holder is never displaced, its hold is reported once, and after a takeover by another poll the listener regains the page"

# A bare `lavish-axi poll` that starts after this listener's claim has no
# poller record, so neither the refusal nor the held-page report written after
# it started proves it stray, and `orphans --kill` keeps it.
HELD=$TMP_ROOT/held-after-claim
held_fixture "$HELD"
export HELD
held_art=$(cd "$HELD" && pwd -P)/review.html
held_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$held_art")
fm_test_track_procevent_home "$HELD/home"
touch "$HELD/gate"
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$held_art" > "$HELD/arm.out" 2>&1 \
  || fail "arming the page before its holder started failed: $(cat "$HELD/arm.out")"
wait_for "$HELD/gate-entered" || fail "the listener never reached its first poll"
touch "$HELD/held"
HELD_HOLDER=live bash "$HELD/bin/lavish-axi" poll "$held_art" & held_late_pid=$!
sleep 2  # the first refusal must come at least 1 s after the holder started
rm -f "$HELD/gate"
wait_for_lines "$HELD/polls" 3 || fail "the held listener stopped retrying"
assert_absent "$HELD/taken-over" "a holder that started after the claim is not displaced after the hold report"
kill -0 "$held_late_pid" 2>/dev/null || fail "the holder that started after the claim was stopped"
held_report=$(held_results "$HELD/home" "$held_id")
assert_equals 1 "$(printf '%s\n' "$held_report" | grep -c .)" "the late holder's hold is reported once"
assert_contains "$(cat "$held_report")" "held-by: $held_late_pid (no poller record)" \
  "the report names the late holder and why it is kept"
held_orphans_keep "$held_late_pid" "the holder that started after the claim"
PATH="$HELD/bin:$PATH" pe "$HELD/home" retire "$held_id" >/dev/null || fail "fixture step failed: retire HELD"
kill "$held_late_pid" 2>/dev/null || true
wait "$held_late_pid" 2>/dev/null || true
pass "a bare poll that started after the claim is not taken over or killed after this listener reports its hold"

# The runner rewrites its launch stamp before every poll round. A bare poll that
# starts during the relisten delay after a captured round, before that stamp,
# has no poller record, so neither refusal proves it stray.
HELD=$TMP_ROOT/held-between-rounds
held_fixture "$HELD"
export HELD
held_art=$(cd "$HELD" && pwd -P)/review.html
held_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$held_art")
fm_test_track_procevent_home "$HELD/home"
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=4 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$held_art" > "$HELD/arm.out" 2>&1 \
  || fail "arming the page before the round failed: $(cat "$HELD/arm.out")"
wait_for "$HELD/listening" || fail "the listener never reached its first poll"
touch "$HELD/gate"  # the next round's poll waits here until the holder is live
printf 'session:\n  status: browser_disconnected\n' > "$HELD/answer.tmp"
mv -f -- "$HELD/answer.tmp" "$HELD/answer"
wait_for "$HELD/home/state/procevent-inbox/$held_id.1.result" || fail "the first round was not captured"
sleep 1  # the holder must start after the captured round, inside the relisten delay
touch "$HELD/held"
HELD_HOLDER=live bash "$HELD/bin/lavish-axi" poll "$held_art" & held_gap_pid=$!
held_gap_visible() { case "$(ps -o command= -p "$held_gap_pid" 2>/dev/null)" in *"lavish-axi poll $held_art"*) return 0 ;; esac; return 1; }
fm_test_wait_until --while-alive "$held_gap_pid" -- held_gap_visible \
  || fail "the between-rounds holder never became a visible poll"
rm -f "$HELD/gate"
wait_for_lines "$HELD/polls" 4 || true
assert_absent "$HELD/taken-over" "a holder that started between rounds is not displaced by either refusal"
lines_at_least "$HELD/polls" 4 || fail "the held listener stopped retrying"
kill -0 "$held_gap_pid" 2>/dev/null || fail "the holder that started between rounds was stopped"
held_report=$(held_results "$HELD/home" "$held_id")
assert_equals 1 "$(printf '%s\n' "$held_report" | grep -c .)" "the between-rounds hold is reported once"
assert_contains "$(cat "$held_report")" "held-by: $held_gap_pid (no poller record)" \
  "the report names the between-rounds holder and why it is kept"
held_orphans_keep "$held_gap_pid" "the holder that started between rounds"
PATH="$HELD/bin:$PATH" pe "$HELD/home" retire "$held_id" >/dev/null || fail "fixture step failed: retire HELD"
kill "$held_gap_pid" 2>/dev/null || true
wait "$held_gap_pid" 2>/dev/null || true
pass "a bare poll that started between poll rounds is not taken over or killed"

# A bare poll that starts after our poll returned the captain's answer but
# before the runner wrote the capture has no poller record, so the newer
# capture does not prove it stray.
HELD=$TMP_ROOT/held-before-capture
held_fixture "$HELD"
export HELD
held_art=$(cd "$HELD" && pwd -P)/review.html
held_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$held_art")
fm_test_track_procevent_home "$HELD/home"
touch "$HELD/answer-gate"
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$held_art" > "$HELD/arm.out" 2>&1 \
  || fail "arming the page before the answer failed: $(cat "$HELD/arm.out")"
printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,answer before the holder\n' > "$HELD/answer.tmp"
mv -f -- "$HELD/answer.tmp" "$HELD/answer"
wait_for "$HELD/answered" || fail "the listener's poll never returned the answer"
touch "$HELD/held"
HELD_HOLDER=live bash "$HELD/bin/lavish-axi" poll "$held_art" & held_cap_pid=$!
sleep 1  # the capture must be written at least 1 s after the holder started
rm -f "$HELD/answer-gate"
wait_for_lines "$HELD/polls" 4 || true
assert_absent "$HELD/taken-over" "a holder that started before the capture was written is not displaced"
lines_at_least "$HELD/polls" 4 || fail "the held listener stopped retrying"
kill -0 "$held_cap_pid" 2>/dev/null || fail "the holder that started before the capture was stopped"
held_answer_announced 'answer before the holder'
held_report=$(held_results "$HELD/home" "$held_id")
assert_equals 1 "$(printf '%s\n' "$held_report" | grep -c .)" "the before-capture hold is reported once"
assert_contains "$(cat "$held_report")" "held-by: $held_cap_pid (no poller record)" \
  "the report names the before-capture holder and why it is kept"
held_orphans_keep "$held_cap_pid" "the holder that started before the capture"
PATH="$HELD/bin:$PATH" pe "$HELD/home" retire "$held_id" >/dev/null || fail "fixture step failed: retire HELD"
kill "$held_cap_pid" 2>/dev/null || true
wait "$held_cap_pid" 2>/dev/null || true
pass "a bare poll that started before the capture was written is not taken over or killed"

# A poller record for the holder's pid with another start time - a reused pid -
# proves nothing: the holder is never taken over, and the scan drops the record.
HELD=$TMP_ROOT/held-reused
held_fixture "$HELD"
export HELD
held_art=$(cd "$HELD" && pwd -P)/review.html
held_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$held_art")
fm_test_track_procevent_home "$HELD/home"
touch "$HELD/held"
HELD_HOLDER=live bash "$HELD/bin/lavish-axi" poll "$held_art" & held_reused_pid=$!
poller_seed "$HELD/home" "$held_id" "$held_reused_pid" "Thu Jan 1 00:00:00 2015"
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$held_art" > "$HELD/arm.out" 2>&1 \
  || fail "arming a page held under a reused pid failed: $(cat "$HELD/arm.out")"
wait_for_lines "$HELD/polls" 3 || true
assert_absent "$HELD/taken-over" "a holder whose pid matches a record with another start time is not displaced"
lines_at_least "$HELD/polls" 3 || fail "the held listener stopped retrying"
kill -0 "$held_reused_pid" 2>/dev/null || fail "the holder under a reused pid was stopped"
assert_absent "$HELD/home/state/procevent/$held_id.$held_reused_pid.poller" \
  "the scan drops the record whose start time does not match"
held_report=$(held_results "$HELD/home" "$held_id")
assert_contains "$(cat "$held_report")" "held-by: $held_reused_pid (no poller record)" \
  "the report names the holder under a reused pid and why it is kept"
held_orphans_keep "$held_reused_pid" "the holder under a reused pid"
PATH="$HELD/bin:$PATH" pe "$HELD/home" retire "$held_id" >/dev/null || fail "fixture step failed: retire HELD"
kill "$held_reused_pid" 2>/dev/null || true
wait "$held_reused_pid" 2>/dev/null || true
pass "a reused pid with another start time is never taken over"

# A firstmate leftover whose runner was SIGKILLed - its adapter and native poll
# left behind under no claim, with the adapter's own poller record - is proved by
# identity, the native poll through its parent, and taken over.
HELD=$TMP_ROOT/held-leftover
held_fixture "$HELD"
export HELD
held_art=$(cd "$HELD" && pwd -P)/review.html
held_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$held_art")
fm_test_track_procevent_home "$HELD/home"
mkdir -p "$HELD/home/state/procevent"
(
  PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" HELD_LEFTOVER=1 \
    "$ROOT/bin/fm-procevent-lavish.sh" poll "$held_art" > "$HELD/leftover.out" 2>&1 &
  printf '%s\n' "$!" > "$HELD/leftover.pid"
  wait
) & held_dead_runner=$!
wait_for "$HELD/leftover.pid" || fail "the leftover adapter never started"
held_leftover_pid=$(cat "$HELD/leftover.pid")
wait_for_lines "$HELD/polls" 1 || fail "the leftover adapter never polled"
assert_present "$HELD/home/state/procevent/$held_id.$held_leftover_pid.poller" \
  "the adapter records itself at entry"
kill -KILL "$held_dead_runner" 2>/dev/null || true
wait "$held_dead_runner" 2>/dev/null || true
kill -0 "$held_leftover_pid" 2>/dev/null || fail "the leftover adapter died with its runner"
touch "$HELD/held"
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$held_art" > "$HELD/arm.out" 2>&1 \
  || fail "arming a page held by a firstmate leftover failed: $(cat "$HELD/arm.out")"
fm_test_wait_until --while-alive "$held_leftover_pid" -- test -f "$HELD/leftover-replaced" || true
assert_present "$HELD/leftover-replaced" "the ledgered leftover was displaced by a takeover"
assert_contains "$(cat "$HELD/polls")" "$held_art --takeover" "the listener polled with --takeover"
wait_gone "$held_leftover_pid" || fail "the displaced leftover adapter kept running"
assert_absent "$HELD/home/state/procevent/$held_id.$held_leftover_pid.poller" \
  "the adapter removes its record on exit"
printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,answer after the leftover\n' > "$HELD/answer.tmp"
mv -f -- "$HELD/answer.tmp" "$HELD/answer"
held_answer_announced 'answer after the leftover'
PATH="$HELD/bin:$PATH" pe "$HELD/home" retire "$held_id" >/dev/null || fail "fixture step failed: retire HELD"
pass "a ledgered firstmate leftover is proved by identity and taken over"

# A leftover whose native poll itself took the page over runs as
# `lavish-axi poll <page> --takeover`; its ledgered parent still proves it stray.
HELD=$TMP_ROOT/held-leftover-takeover
held_fixture "$HELD"
export HELD
held_art=$(cd "$HELD" && pwd -P)/review.html
held_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$held_art")
fm_test_track_procevent_home "$HELD/home"
touch "$HELD/held"
(
  HELD_HOLDER=stray bash "$HELD/bin/lavish-axi" poll "$held_art" --takeover &
  printf '%s\n' "$!" > "$HELD/holder.pid.tmp"
  mv -f -- "$HELD/holder.pid.tmp" "$HELD/holder.pid"
  wait
) & held_parent=$!
wait_for "$HELD/holder.pid" || fail "the leftover's native --takeover poll never started"
poller_seed "$HELD/home" "$held_id" "$held_parent"
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$held_art" > "$HELD/arm.out" 2>&1 \
  || fail "arming a page held by a leftover --takeover poll failed: $(cat "$HELD/arm.out")"
fm_test_wait_until --while-alive "$held_parent" -- test -f "$HELD/holder.out" || true
assert_contains "$(cat "$HELD/holder.out" 2>/dev/null)" "code: LISTENER_REPLACED" \
  "the ledgered leftover's native --takeover poll was displaced by a takeover"
assert_contains "$(cat "$HELD/polls")" "$held_art --takeover" "the listener polled with --takeover"
wait "$held_parent" 2>/dev/null || true
printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,answer after the native takeover\n' > "$HELD/answer.tmp"
mv -f -- "$HELD/answer.tmp" "$HELD/answer"
held_answer_announced 'answer after the native takeover'
PATH="$HELD/bin:$PATH" pe "$HELD/home" retire "$held_id" >/dev/null || fail "fixture step failed: retire HELD"
pass "a ledgered leftover's native --takeover poll is proved through its parent and taken over"

# A foreign `lavish-axi poll <page> --takeover` with no poller record is never
# taken over or killed; its hold is reported once.
HELD=$TMP_ROOT/held-foreign-takeover
held_fixture "$HELD"
export HELD
held_art=$(cd "$HELD" && pwd -P)/review.html
held_id=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$held_art")
fm_test_track_procevent_home "$HELD/home"
touch "$HELD/held"
HELD_HOLDER=live bash "$HELD/bin/lavish-axi" poll "$held_art" --takeover & held_foreign_pid=$!
PATH="$HELD/bin:$PATH" FM_HOME="$HELD/home" FM_LAVISH_POLL_RETRY_DELAY=1 \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$held_art" > "$HELD/arm.out" 2>&1 \
  || fail "arming a page held by a foreign --takeover poll failed: $(cat "$HELD/arm.out")"
wait_for_lines "$HELD/polls" 3 || true
assert_absent "$HELD/taken-over" "a foreign --takeover holder is not displaced"
lines_at_least "$HELD/polls" 3 || fail "the held listener stopped retrying"
kill -0 "$held_foreign_pid" 2>/dev/null || fail "the foreign --takeover holder was stopped"
held_report=$(held_results "$HELD/home" "$held_id")
assert_equals 1 "$(printf '%s\n' "$held_report" | grep -c .)" "the foreign --takeover hold is reported once"
assert_contains "$(cat "$held_report")" "held-by: $held_foreign_pid (no poller record)" \
  "the report names the foreign --takeover holder and why it is kept"
held_orphans_keep "$held_foreign_pid" "the foreign --takeover holder"
PATH="$HELD/bin:$PATH" pe "$HELD/home" retire "$held_id" >/dev/null || fail "fixture step failed: retire HELD"
kill "$held_foreign_pid" 2>/dev/null || true
wait "$held_foreign_pid" 2>/dev/null || true
pass "a foreign --takeover poll with no poller record is never taken over or killed"

printf '\nall procevent tests passed\n'
