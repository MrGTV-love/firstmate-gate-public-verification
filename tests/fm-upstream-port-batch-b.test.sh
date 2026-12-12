#!/usr/bin/env bash
# Behavior tests for Batch B upstream ports:
# - agy 'antigravity' process detection in fm-agent-process-lib.sh and fm-harness.sh (#8941)
# - FM_TASK_ID task-worker stand-down in primary scope, arm-pretool, and turnend-guard (#4331)
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-upstream-port-batch-b)

test_antigravity_process_classified_as_agy_agent() {
  local cls fakebin got
  cls=$(bash -uc ". '$ROOT/bin/fm-agent-process-lib.sh'; fm_agent_process_classify_name antigravity antigravity") \
    || fail "fm_agent_process_classify_name failed on antigravity"
  assert_equals "agent" "$cls" "exact 'antigravity' process name must classify as agent"

  cls=$(bash -uc ". '$ROOT/bin/fm-agent-process-lib.sh'; fm_agent_process_classify_name antigravity-helper antigravity-helper") \
    || fail "fm_agent_process_classify_name failed on unrelated name"
  assert_equals "other" "$cls" "unrelated 'antigravity-helper' must not match agy"

  fakebin=$(fm_fakebin "$TMP_ROOT/agy-harness-detect")
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field" in
  900:comm=) printf '%s\n' antigravity ;;
  900:args=) printf '%s\n' antigravity ;;
  900:ppid=) printf '%s\n' 1 ;;
esac
SH
  chmod +x "$fakebin/ps"
  got=$(PATH="$fakebin:$PATH" bash "$ROOT/bin/fm-harness.sh" ancestry 900) \
    || fail "fm-harness.sh ancestry failed on comm=antigravity"
  assert_equals "comm agy" "$got" "fm-harness.sh ancestry must resolve comm=antigravity to agy"
  pass "agy: antigravity process name is recognized without over-matching"
}

test_primary_hooks_stand_down_under_fm_task_id() {
  local home="$TMP_ROOT/scope-secondmate" rc=0 out
  mkdir -p "$home/bin"
  touch "$home/AGENTS.md"
  printf 'mate-1\n' > "$home/.fm-secondmate-home"
  env -u FM_TASK_ID bash -uc ". '$ROOT/bin/fm-primary-scope-lib.sh'; fm_primary_root_matches '$home'" \
    || fail "fm_primary_root_matches must match a marked secondmate home without FM_TASK_ID"
  FM_TASK_ID=worker-1 bash -uc ". '$ROOT/bin/fm-primary-scope-lib.sh'; fm_primary_root_matches '$home'" || rc=$?
  expect_code 1 "$rc" "fm_primary_root_matches must return 1 when FM_TASK_ID is set"

  rc=0
  out=$(FM_TASK_ID=worker-1 bash "$ROOT/bin/fm-arm-pretool-check.sh" --claude --command "bash bin/fm-watch-arm.sh &" 2>&1) || rc=$?
  expect_code 2 "$rc" "fm-arm-pretool-check.sh must keep the watcher-arm seatbelt active under FM_TASK_ID (got: $out)"
  pass "primary hooks: fm_primary_root_matches stands down under FM_TASK_ID while watcher-arm seatbelt stays active"
}

test_turnend_guard_does_not_write_parent_stop_state_under_fm_task_id() {
  local dir="$TMP_ROOT/turnend-worker-stop" writer="$TMP_ROOT/turnend-worker-stop/fake-writer.sh"
  local log="$TMP_ROOT/turnend-worker-stop/writer.log" rc=0 out
  mkdir -p "$dir/state" "$dir/bin"
  touch "$dir/AGENTS.md"
  printf 'mate-1\n' > "$dir/.fm-secondmate-home"
  cat > "$writer" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
EOF
  chmod +x "$writer"
  cat > "$dir/.fm-busy-stop" <<EOF
writer=$writer
state=$dir/state
id=mate-1
gen=g1
EOF

  out=$(FM_TASK_ID=worker-1 FM_ROOT_OVERRIDE="$dir" FM_HOME="$dir" \
    bash "$ROOT/bin/fm-turnend-guard.sh" --claude <<< '{"stop_hook_active":false}' 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-turnend-guard.sh must exit 0 under FM_TASK_ID (got: $out)"
  assert_equals "" "$out" "fm-turnend-guard.sh must emit no output under FM_TASK_ID"
  assert_absent "$log" "fm-turnend-guard.sh must not invoke the parent .fm-busy-stop writer under FM_TASK_ID"
  pass "fm-turnend-guard: FM_TASK_ID stands down before arming parent-stop EXIT trap"
}

test_worker_stand_down_consumes_stdin_payload() {
  head -c 1048576 /dev/zero | tr '\0' x | FM_TASK_ID=worker-1 bash "$ROOT/bin/fm-turnend-guard.sh" --claude
  assert_equals "0 0 0" "${PIPESTATUS[*]}" "fm-turnend-guard.sh must consume its stdin payload before standing down under FM_TASK_ID"
  pass "primary hooks: fm-turnend-guard FM_TASK_ID stand-down leaves the payload writer unbroken"
}

test_antigravity_process_classified_as_agy_agent
test_worker_stand_down_consumes_stdin_payload
test_primary_hooks_stand_down_under_fm_task_id
test_turnend_guard_does_not_write_parent_stop_state_under_fm_task_id
