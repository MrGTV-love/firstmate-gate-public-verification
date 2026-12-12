#!/usr/bin/env bash
# Behavior tests for non-supervisor session isolation across Stop/TurnEnd hooks:
# bin/fm-turnend-guard.sh, bin/fm-claude-stop-autoarm.sh, and bin/fm-turnend-guard-cursor.sh
# (CLAUDE_BG_SESSION_CREDENTIAL, FM_NON_SUPERVISOR=1, and FM_SUPERVISOR=1 override).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

unset NO_MISTAKES_GATE

TMP_ROOT=$(fm_test_tmproot fm-turnend-non-supervisor)
FAKE_CLAUDE="$TMP_ROOT/claude"
ln -s /bin/bash "$FAKE_CLAUDE" || fail "could not create fake claude launcher"
fm_git_identity fmtest fmtest@example.invalid

make_primary_fixture() {
  local dir=$1 f
  mkdir -p "$dir/bin" "$dir/state" "$dir/config" "$dir/docs"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/config/supervision-host-off"
  for f in \
    fm-turnend-guard.sh fm-turnend-guard-cursor.sh fm-claude-stop-autoarm.sh \
    fm-claude-hold-release.sh fm-lock.sh fm-afk-contract.sh fm-classify-lib.sh \
    fm-operational-input.sh fm-supervision-instructions.sh fm-harness.sh \
    fm-primary-scope-lib.sh fm-supervision-lib.sh fm-supervision-liveness-lib.sh \
    fm-supervision-engine-lib.sh fm-wake-lib.sh fm-guard-event.sh fm-path-lib.sh \
    fm-secondmate-parent-lib.sh fm-hook-host-lib.sh fm-session-lock-lib.sh \
    fm-claude-fast-lock-lib.sh fm-proc-chain.py fm-proc-info.py \
    fm-cursor-lib.sh fm-timeout-lib.sh fm-dsh-lib.sh; do
    cp "$ROOT/bin/$f" "$dir/bin/$f"
  done
  cp -R "$ROOT/docs/supervision-protocols" "$dir/docs/supervision-protocols"
  chmod +x "$dir/bin/fm-turnend-guard.sh" "$dir/bin/fm-turnend-guard-cursor.sh" \
    "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-hold-release.sh" \
    "$dir/bin/fm-lock.sh" "$dir/bin/fm-afk-contract.sh" \
    "$dir/bin/fm-claude-fast-lock-lib.sh" "$dir/bin/fm-proc-chain.py" \
    "$dir/bin/fm-operational-input.sh" "$dir/bin/fm-supervision-instructions.sh" \
    "$dir/bin/fm-harness.sh"
  : > "$dir/state/task1.meta"
  printf '%s\n' "$dir"
}

write_stub_watch_arm() {
  local dir=$1
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  exit 0
fi
printf 'armed\n' >> "$FM_HOME/state/arm-ran"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

test_non_supervisor_sessions_stand_down_in_turnend_guard() {
  local dir log busy_log writer out rc big_msg

  dir=$(make_primary_fixture "$TMP_ROOT/primary-nonsup")
  log="$dir/events.jsonl"
  busy_log="$dir/busy-writer.log"
  writer="$dir/busy-writer.sh"
  cat > "$writer" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$busy_log"
EOF
  chmod +x "$writer"
  printf 'writer=%s\nstate=%s\nid=sm-1\ngen=g1\n' "$writer" "$dir/state" > "$dir/.fm-busy-stop"

  rc=0
  out=$(printf '{"stop_hook_active":false}' \
    | env -u FM_SUPERVISOR -u FM_NON_SUPERVISOR CLAUDE_BG_SESSION_CREDENTIAL=env-login \
      FM_HOME="$dir" FM_GUARD_EVENT_LOG="$log" bash "$dir/bin/fm-turnend-guard.sh" 2>&1) || rc=$?
  expect_code 0 "$rc" "default turnend guard must exit 0 for CLAUDE_BG_SESSION_CREDENTIAL=env-login"
  [ -z "$out" ] || fail "default turnend stand-down must be silent, got: $out"

  rc=0
  out=$(printf '{"stop_hook_active":false,"session_id":"bg-1","last_assistant_message":"needs input: should I proceed?"}' \
    | env -u FM_SUPERVISOR -u FM_NON_SUPERVISOR CLAUDE_BG_SESSION_CREDENTIAL=env-login CLAUDECODE=1 \
      FM_HOME="$dir" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 FM_GUARD_EVENT_LOG="$log" \
      bash "$dir/bin/fm-turnend-guard.sh" --claude 2>&1) || rc=$?
  expect_code 0 "$rc" "--claude turnend guard must exit 0 for CLAUDE_BG_SESSION_CREDENTIAL=env-login"
  [ -z "$out" ] || fail "--claude turnend stand-down must be silent, got: $out"
  assert_absent "$busy_log" "non-supervisor background session must not overwrite parent .fm-busy-stop state"
  assert_absent "$log" "non-supervisor stand-down must not append guard telemetry"

  big_msg=$(python3 -c 'import json; print(json.dumps({"stop_hook_active": False, "session_id": "bg-big", "last_assistant_message": "x" * 200000}))')
  rc=0
  out=$(set -o pipefail; printf '%s\n' "$big_msg" \
    | env -u FM_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL FM_NON_SUPERVISOR=1 CLAUDECODE=1 \
      FM_HOME="$dir" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 FM_GUARD_EVENT_LOG="$log" \
      bash "$dir/bin/fm-turnend-guard.sh" --claude 2>&1) || rc=$?
  expect_code 0 "$rc" "FM_NON_SUPERVISOR=1 with 200KB piped payload must exit 0 without SIGPIPE"
  [ -z "$out" ] || fail "FM_NON_SUPERVISOR=1 stand-down must be silent, got: $out"
  assert_absent "$busy_log" "FM_NON_SUPERVISOR=1 must not write .fm-busy-stop"

  pass "fm-turnend-guard: CLAUDE_BG_SESSION_CREDENTIAL and FM_NON_SUPERVISOR=1 stand down cleanly"
}

test_normal_and_supervisor_override_still_block_unsupervised_stop() {
  local dir log out rc

  dir=$(make_primary_fixture "$TMP_ROOT/primary-enforced")
  log="$dir/events.jsonl"

  rc=0
  out=$(printf '{"stop_hook_active":false}' \
    | env -u FM_SUPERVISOR CLAUDE_BG_SESSION_CREDENTIAL='' FM_NON_SUPERVISOR=0 \
      FM_HOME="$dir" FM_GUARD_EVENT_LOG="$log" bash "$dir/bin/fm-turnend-guard.sh" 2>&1) || rc=$?
  expect_code 2 "$rc" "normal unsupervised stop must block with exit 2"
  assert_contains "$out" "TURN WOULD END BLIND - SUPERVISION IS OFF" "normal block banner missing"

  rc=0
  out=$(printf '{"stop_hook_active":false,"session_id":"sup-override","last_assistant_message":"Completed check."}' \
    | env FM_SUPERVISOR=1 CLAUDE_BG_SESSION_CREDENTIAL=env-login FM_NON_SUPERVISOR=1 CLAUDECODE=1 \
      FM_HOME="$dir" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 FM_GUARD_EVENT_LOG="$log" \
      bash "$dir/bin/fm-turnend-guard.sh" --claude 2>&1) || rc=$?
  expect_code 2 "$rc" "FM_SUPERVISOR=1 must override background markers and block unsupervised stop"
  assert_contains "$out" "TURN WOULD END BLIND - SUPERVISION IS OFF" "FM_SUPERVISOR=1 override block banner missing"

  pass "fm-turnend-guard: normal sessions and FM_SUPERVISOR=1 overrides enforce supervision"
}

test_claude_stop_autoarm_and_cursor_stop_preserve_stale_lock_for_non_supervisors() {
  local dir out rc expected_owner actual_owner

  dir=$(make_primary_fixture "$TMP_ROOT/autoarm-nonsup")
  write_stub_watch_arm "$dir"
  printf '9999999\n' > "$dir/state/.lock"

  # 1. CLAUDE_BG_SESSION_CREDENTIAL=tok: fm-claude-stop-autoarm.sh exits 0 without touching stale .lock or arming.
  rc=0
  # shellcheck disable=SC2016 # Expand inside FAKE_CLAUDE child process.
  out=$(printf '%s\n' '{"session_id":"bg-tok","stop_hook_active":false}' \
    | env -u FM_SUPERVISOR -u FM_NON_SUPERVISOR CLAUDE_BG_SESSION_CREDENTIAL=tok \
      FM_HOME="$dir" "$FAKE_CLAUDE" -c '"$1/bin/fm-claude-stop-autoarm.sh"' _ "$dir" 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-claude-stop-autoarm.sh must exit 0 under CLAUDE_BG_SESSION_CREDENTIAL=tok"
  [ -z "$out" ] || fail "fm-claude-stop-autoarm.sh stand-down must be silent, got: $out"
  assert_equals "9999999" "$(cat "$dir/state/.lock")" "CLAUDE_BG_SESSION_CREDENTIAL=tok must leave stale .lock untouched"
  assert_absent "$dir/state/arm-ran" "CLAUDE_BG_SESSION_CREDENTIAL=tok must not arm supervision"
  assert_absent "$dir/state/.claude-autoarm-epoch" "CLAUDE_BG_SESSION_CREDENTIAL=tok must not write autoarm epoch"

  # 2. FM_NON_SUPERVISOR=1: both fm-claude-stop-autoarm.sh and fm-turnend-guard-cursor.sh leave stale .lock untouched.
  rc=0
  # shellcheck disable=SC2016 # Expand inside FAKE_CLAUDE child process.
  out=$(printf '%s\n' '{"session_id":"nonsup-1","stop_hook_active":false}' \
    | env -u FM_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL FM_NON_SUPERVISOR=1 \
      FM_HOME="$dir" "$FAKE_CLAUDE" -c '"$1/bin/fm-claude-stop-autoarm.sh"' _ "$dir" 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-claude-stop-autoarm.sh must exit 0 under FM_NON_SUPERVISOR=1"
  assert_equals "9999999" "$(cat "$dir/state/.lock")" "FM_NON_SUPERVISOR=1 must leave stale .lock untouched"
  assert_absent "$dir/state/arm-ran" "FM_NON_SUPERVISOR=1 must not arm supervision"

  rc=0
  out=$(printf '%s\n' '{"session_id":"cursor-nonsup","loop_count":0}' \
    | env -u FM_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL FM_NON_SUPERVISOR=1 CURSOR_AGENT=1 \
      FM_HOME="$dir" bash "$dir/bin/fm-turnend-guard-cursor.sh" 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-turnend-guard-cursor.sh must exit 0 under FM_NON_SUPERVISOR=1"
  [ -z "$out" ] || fail "fm-turnend-guard-cursor.sh stand-down must be silent, got: $out"
  assert_equals "9999999" "$(cat "$dir/state/.lock")" "Cursor non-supervisor stop must leave stale .lock untouched"
  assert_absent "$dir/state/arm-ran" "Cursor non-supervisor stop must not arm supervision"

  rc=0
  out=$(printf '%s\n' '{"session_id":"nonsup-retired","stop_hook_active":false}' \
    | env -u FM_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL FM_NON_SUPERVISOR=1 \
      FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/retired-state" bash "$dir/bin/fm-claude-stop-autoarm.sh" 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-claude-stop-autoarm.sh must exit 0 for a non-supervisor with no state directory"
  [ -z "$out" ] || fail "stand-down without a state directory must be silent, got: $out"
  assert_absent "$dir/retired-state" "non-supervisor Stop auto-arm must not create the state directory"

  # 3. FM_SUPERVISOR=1 overrides CLAUDE_BG_SESSION_CREDENTIAL=tok and FM_NON_SUPERVISOR=1, reclaiming stale .lock and arming.
  rc=0
  # shellcheck disable=SC2016 # Expand inside FAKE_CLAUDE child process; trailing : prevents bash -c tail-exec replacing claude argv[0].
  out=$(printf '%s\n' '{"session_id":"sup-autoarm","stop_hook_active":false}' \
    | env FM_SUPERVISOR=1 CLAUDE_BG_SESSION_CREDENTIAL=tok FM_NON_SUPERVISOR=1 \
      FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/expected-owner"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
        rc=$?; :; exit "$rc"
      ' 2>&1) || rc=$?
  expect_code 2 "$rc" "FM_SUPERVISOR=1 must override background markers in fm-claude-stop-autoarm.sh and rewake: $out"
  expected_owner=$(cat "$dir/state/expected-owner")
  actual_owner=$(cat "$dir/state/.lock")
  assert_equals "$expected_owner" "$actual_owner" "FM_SUPERVISOR=1 must reclaim stale .lock to current harness owner"
  assert_present "$dir/state/arm-ran" "FM_SUPERVISOR=1 must arm supervision after reclaiming stale .lock"

  pass "fm-claude-stop-autoarm and cursor stop: non-supervisors leave stale locks untouched while FM_SUPERVISOR=1 reclaims and arms"
}

test_non_supervisor_child_of_the_primary_takes_no_supervision_surface() {
  local dir out rc
  dir="$TMP_ROOT/child-surfaces"
  mkdir -p "$dir/state" "$dir/config" "$dir/data"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/config/supervision-host"
  ln -s "$ROOT/bin" "$dir/bin"
  printf 'held\n' > "$dir/state/.main-eligible-rows.held"

  rc=0
  # shellcheck disable=SC2016 # Expand inside FAKE_CLAUDE child process.
  out=$(env -u FM_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL -u CURSOR_AGENT FM_HOME="$dir" "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      export FM_NON_SUPERVISOR=1
      for event in UserPromptSubmit Stop; do
        printf "{\"hook_event_name\":\"%s\",\"prompt\":\"child\",\"last_assistant_message\":\"child\"}" "$event" \
          | "$FM_HOME/bin/fm-host-mirror.sh" hook claude || exit 1
      done
      printf "{}" | "$FM_HOME/bin/fm-claude-hold-release.sh" || exit 1
      printf "{}" | "$FM_HOME/bin/fm-procevent-posttool-check.sh" || exit 1
      :' 2>&1) || rc=$?
  expect_code 0 "$rc" "non-supervisor child hooks must exit 0: $out"
  [ -z "$out" ] || fail "non-supervisor child hooks must be silent, got: $out"
  assert_absent "$dir/state/.host-mirror.jsonl" "a non-supervisor child must not append dialog to the primary mirror"
  assert_equals "held" "$(cat "$dir/state/.main-eligible-rows.held")" "a non-supervisor child must not release the primary's hold"

  rm -f "$dir/state/.lock" "$dir/state/.main-eligible-rows.held"
  rc=0
  # shellcheck disable=SC2016 # Expand inside FAKE_CLAUDE child process.
  out=$(env -u FM_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL FM_NON_SUPERVISOR=1 FM_HOME="$dir" \
    "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-session-start.sh"; rc=$?; :; exit "$rc"' 2>&1) || rc=$?
  expect_code 0 "$rc" "a direct non-supervisor session start must still print its digest: $out"
  assert_contains "$out" "READ-ONLY SESSION" "a direct non-supervisor session start must be read-only"
  assert_absent "$dir/state/.lock" "a direct non-supervisor session start must not take the fleet lock"

  pass "non-supervisor sessions take no mirror, hold, or session-lock surface from the primary"
}

fm_test_run_cases \
  test_non_supervisor_child_of_the_primary_takes_no_supervision_surface \
  test_non_supervisor_sessions_stand_down_in_turnend_guard \
  test_normal_and_supervisor_override_still_block_unsupervised_stop \
  test_claude_stop_autoarm_and_cursor_stop_preserve_stale_lock_for_non_supervisors \
  -- "$@"
