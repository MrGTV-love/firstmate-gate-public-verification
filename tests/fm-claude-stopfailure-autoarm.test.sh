#!/usr/bin/env bash
# Behavior tests for Claude StopFailure auto-arm continuity and pacing
# (bin/fm-claude-stop-autoarm.sh, docs/watcher-continuity.md).
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME expands inside the fake harness child
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-stopfailure-autoarm)
fm_git_identity fmtest fmtest@example.invalid

FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"
export FAKE_CLAUDE

install_autoarm_scripts() {
  local dir=$1 f
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-stop-autoarm.sh"
  cp "$ROOT/bin/fm-claude-hold-release.sh" "$dir/bin/fm-claude-hold-release.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-secondmate-parent-lib.sh" "$dir/bin/fm-secondmate-parent-lib.sh"
  for f in fm-session-lock-lib.sh fm-omp-process-lib.sh fm-claude-fast-lock-lib.sh fm-proc-chain.py fm-proc-info.py; do cp "$ROOT/bin/$f" "$dir/bin/$f"; done
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  cp "$ROOT/bin/fm-dsh-lib.sh" "$dir/bin/fm-dsh-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-lock.sh" "$dir/bin/fm-lock.sh"
  cp "$ROOT/bin/fm-afk-contract.sh" "$dir/bin/fm-afk-contract.sh"
  cp "$ROOT/bin/fm-classify-lib.sh" "$dir/bin/fm-classify-lib.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-hold-release.sh" "$dir/bin/fm-lock.sh" "$dir/bin/fm-afk-contract.sh" "$dir/bin/fm-claude-fast-lock-lib.sh" "$dir/bin/fm-proc-chain.py"
}

make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state" "$dir/config"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/config/supervision-host-off"
  install_autoarm_scripts "$dir"
  printf '%s\n' "$dir"
}

run_autoarm() {
  local dir=$1 payload=${2:-'{"session_id":"sess-autoarm","stop_hook_active":false}'} rc=0
  printf '%s\n' "$payload" \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1 || rc=$?
  printf 'RC=%s\n' "$rc" >&2
  return "$rc"
}

write_arm_fixture() {
  local dir=$1 kind=$2
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
  printf 'arm=%s predecessor=%s\n' "$$" "$FM_WATCH_PREDECESSOR_ARM_PID" >> "$FM_HOME/state/successor-ran"
  if [ -e "$FM_HOME/state/successor-fail" ]; then
    printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
    exit 1
  fi
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  while [ -e "$FM_HOME/state/successor-park" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 0.05; done  # fixed-wait: pacing - polling stub's leak cap; the test removes the park file first
  exit 0
fi
echo "$$" >> "$FM_HOME/state/arm-ran"
SH
  case "$kind" in
    actionable)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    failed)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: FAILED - fixture arm failed\n'
exit 1
SH
      ;;
    blocking-actionable)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
[ "$(wc -l < "$FM_HOME/state/arm-ran")" -gt 1 ] || while [ ! -e "$FM_HOME/state/arm-release" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 0.05; done  # fixed-wait: pacing - polling stub's leak cap; the test releases the first arm once its rivals have run
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
  esac
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

epoch_outcome() {
  sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$1/state/.claude-autoarm-epoch" 2>/dev/null || true
}

epoch_field() {
  local dir=$1 field=$2
  sed -n "s/^.*[[:space:]]\{0,1\}$field=\([A-Za-z0-9._-]*\).*\$/\1/p" \
    "$dir/state/.claude-autoarm-epoch" 2>/dev/null || true
}

test_stopfailure_close_rewakes_paced_per_cooldown() {
  local dir out status fail_payload marker t0 elapsed
  fail_payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"connection_failed","transcript_path":"/tmp/sess.jsonl"}'

  dir=$(make_primary_dir "$TMP_ROOT/stopfailure")
  marker="$dir/state/.claude-autoarm-stopfailure-rewake"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  expect_code 2 "$status" "a StopFailure firing with an actionable close must rewake like Stop"
  assert_contains "$out" "stale: fixture-win actionable" "StopFailure rewake must carry the arm's reason line"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "StopFailure epoch must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ -e "$dir/state/arm-ran" ] || fail "the StopFailure hook never ran the arm"
  [ -e "$marker" ] || fail "the committed StopFailure rewake never recorded its cooldown marker"

  fm_touch_epoch $(( $(date +%s) - 1 )) "$marker"
  t0=$(date +%s)
  # Decimal configuration accepts leading zeros: 08 must wait eight seconds,
  # not abort as an invalid octal once the previous commit's marker exists.
  out=$(FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=08 run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  elapsed=$(( $(date +%s) - t0 ))
  expect_code 2 "$status" "a StopFailure inside the cooldown must still deliver its rewake once the cooldown elapses"
  assert_contains "$out" "stale: fixture-win actionable" "the paced StopFailure rewake must carry the arm's reason line"
  [ "$elapsed" -ge 5 ] || fail "a StopFailure inside an 08s decimal cooldown set 1s ago must wait it out before delivering, took ${elapsed}s"  # fixed-wait: product-timeout - a lower bound proving the product waited out its own cooldown
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the paced StopFailure must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ "$(stat -c %Y "$marker" 2>/dev/null || stat -f %m "$marker")" -ge $(( t0 + 5 )) ] || fail "the paced StopFailure rewake must restart the cooldown at its commit"

  : > "$marker"
  t0=$(date +%s)
  out=$(FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=60 run_autoarm "$dir" 2>/dev/null); status=$?
  elapsed=$(( $(date +%s) - t0 ))
  expect_code 2 "$status" "an ordinary Stop inside the cooldown window must still rewake"
  [ "$elapsed" -lt 60 ] || fail "an ordinary Stop must never wait out the StopFailure cooldown, took ${elapsed}s"  # fixed-wait: negative-assertion - the 60s product cooldown must NOT be waited out by a Stop
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the ordinary Stop must record outcome=rewake, got: $(epoch_outcome "$dir")"

  fm_touch_epoch $(( $(date +%s) - 400 )) "$marker"
  out=$(run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  expect_code 2 "$status" "a StopFailure after the cooldown must rewake the still-pending wake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the post-cooldown StopFailure must record outcome=rewake, got: $(epoch_outcome "$dir")"

  pass "auto-arm: StopFailure rewakes are paced to one per cooldown and never dropped"
}

test_stopfailure_failure_continuations_are_paced() {
  local dir out status fail_payload marker t0 elapsed
  fail_payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed","transcript_path":"/tmp/sess.jsonl"}'

  dir=$(make_primary_dir "$TMP_ROOT/stopfailure-failed")
  marker="$dir/state/.claude-autoarm-stopfailure-rewake"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  expect_code 2 "$status" "a StopFailure with a broken watcher start must deliver the failure notice"
  assert_contains "$out" "automatic supervision mechanism is broken" "the StopFailure failure notice must describe the broken mechanism"
  [ -e "$marker" ] || fail "the StopFailure failure notice must start the continuation cooldown"

  fm_touch_epoch $(( $(date +%s) - 1 )) "$marker"
  t0=$(date +%s)
  out=$(FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=6 run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  elapsed=$(( $(date +%s) - t0 ))
  expect_code 2 "$status" "a suppressed StopFailure failure retry must still keep the retry alive"
  [ "$elapsed" -ge 3 ] || fail "a StopFailure failure retry inside a 6s cooldown set 1s ago must wait it out, took ${elapsed}s"  # fixed-wait: product-timeout - a lower bound proving the product waited out its own cooldown
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "the paced failure retry must record failed-suppressed, got: $(epoch_outcome "$dir")"
  [ "$(stat -c %Y "$marker" 2>/dev/null || stat -f %m "$marker")" -ge $(( t0 + 3 )) ] || fail "the paced failure retry must restart the cooldown at its commit"

  pass "auto-arm: StopFailure failure continuations are paced by the same cooldown"
}

test_stopfailure_paced_rewake_honors_afk_and_need_after_wait() {
  local dir case_name status fail_payload rcfile hook_pid
  fail_payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"connection_failed","transcript_path":"/tmp/sess.jsonl"}'
  for case_name in afk need; do
    dir=$(make_primary_dir "$TMP_ROOT/stopfailure-wait-$case_name")
    : > "$dir/state/task.meta"
    write_arm_fixture "$dir" actionable
    : > "$dir/state/.claude-autoarm-stopfailure-rewake"
    rcfile="$dir/hook-rc"
    ( FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=5 run_autoarm "$dir" "$fail_payload" >/dev/null 2>&1; echo "$?" > "$rcfile" ) &
    hook_pid=$!
    fm_test_wait_until --while-alive "$hook_pid" -- test -e "$dir/state/successor-ran" || fail "$case_name: the paced StopFailure never reached its handling successor"
    sleep 0.5
    [ ! -e "$rcfile" ] || fail "$case_name: the StopFailure inside the cooldown finished before waiting it out"
    if [ "$case_name" = afk ]; then
      : > "$dir/state/.afk"
    else
      rm -f "$dir/state/task.meta"
    fi
    wait "$hook_pid"
    status=$(cat "$rcfile")
    expect_code 0 "$status" "$case_name appearing during the StopFailure cooldown wait must end the firing silently"
    if [ "$case_name" = afk ]; then
      [ "$(epoch_outcome "$dir")" = afk ] || fail "AFK during the wait must record outcome=afk, got: $(epoch_outcome "$dir")"
    else
      [ "$(epoch_outcome "$dir")" = clean ] || fail "a vanished need during the wait must record outcome=clean, got: $(epoch_outcome "$dir")"
    fi
  done
  pass "auto-arm: a paced StopFailure rewake stands down when AFK or a lost need appears during its wait"
}

test_open_claim_from_an_earlier_session_is_superseded() {
  local dir a_out b_out b_status c_out c_status a_status count
  dir=$(make_primary_dir "$TMP_ROOT/earlier-session-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" blocking-actionable
  a_out="$dir/state/a.out"
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    fire() { printf "%s\n" "{\"session_id\":\"$2\",\"stop_hook_active\":false}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/$1.out" 2>&1; echo $? > "$FM_HOME/state/$1.rc"; }
    fire a sess-before-fork &
    a_pid=$!
    while ! grep -q "outcome=arming" "$FM_HOME/state/.claude-autoarm-epoch" 2>/dev/null || [ ! -e "$FM_HOME/state/arm-ran" ]; do
      kill -0 "$a_pid" 2>/dev/null || { echo "owner A never published its arming claim" > "$FM_HOME/state/scenario-fail"; exit 1; }
      sleep 0.1
    done
    fire b sess-before-fork
    cp "$FM_HOME/state/arm-ran" "$FM_HOME/state/arm-ran.after-b"
    kill -0 "$a_pid" 2>/dev/null || { echo "owner A finished before the session change could be exercised" > "$FM_HOME/state/scenario-fail"; exit 1; }
    fire c sess-after-fork
    : > "$FM_HOME/state/arm-release"; wait "$a_pid"
  '
  [ ! -e "$dir/state/scenario-fail" ] || fail "$(cat "$dir/state/scenario-fail")"
  b_status=$(cat "$dir/state/b.rc"); b_out=$(cat "$dir/state/b.out")
  c_status=$(cat "$dir/state/c.rc"); c_out=$(cat "$dir/state/c.out")
  a_status=$(cat "$dir/state/a.rc")
  expect_code 0 "$b_status" "a firing from the claim's own session must still defer to its open claim"
  [ -z "$b_out" ] || fail "same-session deferring firing produced output: $b_out"
  count=$(wc -l < "$dir/state/arm-ran.after-b" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "same-session deferring firing must not arm, saw $count arms"
  expect_code 2 "$c_status" "a firing from the continued session must take over and translate its own close"
  assert_contains "$c_out" "firstmate watcher wake" "the continued session's generation must carry the rewake banner"
  expect_code 0 "$a_status" "the earlier session's owner must exit 0 instead of translating into the abandoned session"
  [ ! -s "$a_out" ] || fail "the earlier session's owner emitted output after losing its generation: $(cat "$a_out")"
  [ "$(epoch_field "$dir" epoch)" = 2 ] || fail "expected the continued session's generation on the ledger: $(epoch_field "$dir" epoch)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the continued session's outcome was overwritten: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" claude_session)" = sess-after-fork ] \
    || fail "the rewake entry must name the continued session it wakes: $(sed -n '1p' "$dir/state/.claude-autoarm-epoch")"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 2 ] || fail "expected exactly the earlier owner's and the continued session's arms, saw $count"
  pass "auto-arm: a claim from an earlier Claude session no longer defers the continued session's firings"
}

test_stopfailure_close_rewakes_paced_per_cooldown
test_stopfailure_failure_continuations_are_paced
test_stopfailure_paced_rewake_honors_afk_and_need_after_wait
test_open_claim_from_an_earlier_session_is_superseded
