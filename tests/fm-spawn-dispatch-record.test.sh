#!/usr/bin/env bash
# Behavior tests binding an fm-spawn.sh crewmate spawn to the dispatch decision
# bin/fm-dispatch-resolve.sh recorded for the task (data/<id>/dispatch-resolution.json).
#
# These tests drive fm-spawn through meta writing and launch construction with a
# fake tmux pane and a real isolated git worktree. The fake tmux captures the
# literal launch command sent with `tmux send-keys -l`; Claude assertions execute
# that captured command with model-free probes to inspect delivered argv/env.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-dispatch-record)
unset LAVISH_AXI_HOST

make_spawn_pi_probe() {
  local fakebin=$1 tool=$2
  cat > "$fakebin/$tool" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = --help ]; then
  # Mirror real Pi help advertising: 0.82.0 has --approve but not --tui-mode;
  # 0.50.0 is a synthetic pre-approve probe; current defaults advertise both.
  case "${FM_FAKE_PI_VERSION:-0.84.0}" in
  0.50.0) printf '%s\n' 'Pi 0.50.0' 'Options: --help' ;;
  0.82.0) printf '%s\n' 'Pi 0.82.0' 'Options: --help --approve' ;;
  *) printf '%s\n' "Pi ${FM_FAKE_PI_VERSION:-0.84.0}" 'Options: --help --tui-mode <mode> --approve' ;;
  esac
fi
exit 0
SH
  chmod +x "$fakebin/$tool"
}

make_spawn_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_test_make_spawn_fakebin "$dir")
  cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" != -k ] || shift 2
shift
exec "$@"
SH
  cat > "$fakebin/cursor-agent" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --list-models ]; then
  [ "${FM_FAKE_CURSOR_LIST_STATUS:-0}" -eq 0 ] || exit "${FM_FAKE_CURSOR_LIST_STATUS}"
  printf '%b\n' "${FM_FAKE_CURSOR_MODELS:-Available models\ncursor-grok-4.5-high - Grok 4.5 High}"
fi
exit 0
SH
  chmod +x "$fakebin/timeout" "$fakebin/cursor-agent"
  make_spawn_pi_probe "$fakebin" pi
  make_spawn_pi_probe "$fakebin" pi-signed
  printf '%s\n' "$fakebin"
}

make_spawn_case() {
  local name=$1 harness=$2 case_dir home proj wt fakebin launchlog id
  shift 2
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" "$harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  for id in "$@"; do
    fm_test_spawn_brief "$home" "$id"
  done
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$launchlog"
}

enable_dispatch_profile() {
  local home=$1
  printf '%s\n' '{"rules":[{"when":"current events","use":{"harness":"grok","model":"grok-4","effort":"high"}}],"default":{"harness":"codex","model":"gpt-5","effort":"medium"}}' \
    > "$home/config/crew-dispatch.json"
}

run_spawn() {
  local home=$1 wt=$2 fakebin=$3 launchlog=$4
  shift 4
  : > "$launchlog"
  # CLAUDE_CONFIG_DIR is forwarded onto claude launches by fm-spawn, so pin it
  # explicitly (empty by default) instead of leaking the invoking shell's value,
  # which would make launch assertions depend on the developer's environment.
  # A test opts in to the set case via FM_TEST_CLAUDE_CONFIG_DIR.
  # XDG_CONFIG_HOME and TEAMCLAUDE_CONFIG are handed to a TeamClaude launch's
  # own teamclaude calls, so they are pinned for the same reason.
  CLAUDE_CONFIG_DIR="${FM_TEST_CLAUDE_CONFIG_DIR:-}" \
    XDG_CONFIG_HOME="${FM_TEST_XDG_CONFIG_HOME:-}" \
    TEAMCLAUDE_CONFIG="${FM_TEST_TEAMCLAUDE_CONFIG:-}" \
    FM_FAKE_TEAMCLAUDE_STATUS="${FM_TEST_TEAMCLAUDE_STATUS:-0}" \
    FM_FAKE_LAUNCH_LOG="$launchlog" FM_FAKE_PANE_LOG="${FM_TEST_PANE_LOG:-}" \
    FM_FAKE_PI_VERSION="${FM_TEST_PI_VERSION:-0.84.0}" \
    FM_FAKE_CURSOR_MODELS="${FM_TEST_CURSOR_MODELS:-}" \
    FM_FAKE_CURSOR_LIST_STATUS="${FM_TEST_CURSOR_LIST_STATUS:-0}" \
    GROK_HOME="$home/grok-home" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$@"
}

# Ship spawns carry an explicit delivery contract (AGENTS.md section 7); these
# tests are about profile resolution, so they pass a fixed valid one.
run_ship_spawn() {
  run_spawn "$@" --mode no-mistakes --yolo off
}

read_case_record() {
  IFS='|' read -r _ HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG <<EOF
$1
EOF
}

assert_meta_profile() {
  local meta=$1 harness=$2 model=$3 effort=$4
  assert_grep "harness=$harness" "$meta" "meta missing harness=$harness"
  assert_grep "model=$model" "$meta" "meta missing model=$model"
  assert_grep "effort=$effort" "$meta" "meta missing effort=$effort"
}

test_non_clear_record_accepts_manual_flags() {
  local rec id out status
  id=record-ambiguous-z13
  rec=$(make_spawn_case record-ambiguous claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  fm_test_record_dispatch "$HOME_DIR" "$id" ambiguous

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "a non-clear record should accept explicit flags: $out"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
  pass "a non-clear dispatch record accepts the explicit flags of the manual intake"
}

test_recorded_dispatch_selection_refuses_conflicting_flags() {
  local rec id out status
  id=profile-selected-conflict-z13
  rec=$(make_spawn_case profile-selected-conflict claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  fm_test_record_dispatch "$HOME_DIR" "$id" clear claude opus high

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 1 "$status" "flags that differ from the recorded selection should be refused"
  assert_contains "$out" 'launch flags do not match the clear dispatch selection --harness claude --model opus --effort high' "spawn did not name the recorded selection"
  assert_absent "$HOME_DIR/state/$id.meta" "selection mismatch should refuse before task publication"
  assert_equals '' "$(cat "$LAUNCH_LOG")" "selection mismatch must not create a worker"
  pass "a recorded dispatch selection refuses conflicting explicit launch flags"
}

test_recorded_dispatch_selection_allows_matching_flags() {
  local rec id out status
  id=profile-selected-match-z13
  rec=$(make_spawn_case profile-selected-match claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  fm_test_record_dispatch "$HOME_DIR" "$id" clear codex gpt-5 high

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "flags equal to the recorded selection should launch: $out"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
  assert_no_grep 'dispatch_override=' "$HOME_DIR/state/$id.meta" "a matching launch should record no override"
  pass "a recorded dispatch selection allows the matching launch flags"
}

test_recorded_dispatch_selection_allows_recorded_override() {
  local rec id out status
  id=profile-selected-override-z13
  rec=$(make_spawn_case profile-selected-override claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  fm_test_record_dispatch "$HOME_DIR" "$id" clear claude opus high

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high \
    --dispatch-override 'authorized account test')
  status=$?
  expect_code 0 "$status" "a recorded task override should permit a different launch: $out"
  assert_contains "$out" "spawned $id harness=codex" "spawn did not report the overridden Codex launch"
  assert_grep 'dispatch_override=authorized account test' "$HOME_DIR/state/$id.meta" "task record omitted the override reason"
  pass "a task override with its reason permits a different launch and is recorded"
}

test_recorded_dispatch_selection_leaves_unset_effort_unbound() {
  local rec id out status
  id=profile-selected-fallback-z13
  rec=$(make_spawn_case profile-selected-fallback claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  fm_test_record_dispatch "$HOME_DIR" "$id" clear codex gpt-5 ''

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort low)
  status=$?
  expect_code 0 "$status" "a fallback effort beside a selection with no effort should launch: $out"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 low
  assert_no_grep 'dispatch_override=' "$HOME_DIR/state/$id.meta" "the documented effort fallback should need no override"
  pass "an effort the clear selection leaves unset is not bound"
}

# A raw command keeps its own options, so matching --harness/--model/--effort
# beside it proves nothing about what the worker runs.
test_recorded_dispatch_selection_refuses_raw_launch_without_override() {
  local rec id out status
  id=profile-selected-raw-z13
  rec=$(make_spawn_case profile-selected-raw claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  fm_test_record_dispatch "$HOME_DIR" "$id" clear claude haiku low

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "custom-agent --model opus --effort high" --model haiku --effort low)
  status=$?
  expect_code 1 "$status" "a raw command under a clear selection should be refused without an override"
  assert_contains "$out" 'launch flags do not match the clear dispatch selection --harness claude --model haiku --effort low' "spawn did not name the recorded selection"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused raw launch should not publish the task"
  assert_equals '' "$(cat "$LAUNCH_LOG")" "a refused raw launch must not create a worker"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "custom-agent --model opus --effort high" --dispatch-override 'captain asked for opus')
  status=$?
  expect_code 0 "$status" "a raw command with a recorded task override should launch: $out"
  assert_grep 'dispatch_override=captain asked for opus' "$HOME_DIR/state/$id.meta" "task record omitted the override reason"
  pass "a clear dispatch selection refuses a raw launch command unless a task override is recorded"
}

test_active_dispatch_without_task_record_is_refused() {
  local rec id out status
  id=profile-unrecorded-z13
  rec=$(make_spawn_case profile-unrecorded claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(FM_TEST_DISPATCH_RECORD_AUTO=0 run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 1 "$status" "an active dispatch spawn with no task record should be refused"
  assert_contains "$out" "has no recorded dispatch resolution; run bin/fm-dispatch-resolve.sh" "refusal did not name the resolver command"
  assert_absent "$HOME_DIR/state/$id.meta" "an unrecorded dispatch should refuse before task publication"
  assert_equals '' "$(cat "$LAUNCH_LOG")" "an unrecorded dispatch must not create a worker"

  printf '%s\n' '{"task":"another-task","status":"off","profile":null}' > "$HOME_DIR/data/$id/dispatch-resolution.json"
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 1 "$status" "a record naming another task should be refused"
  assert_contains "$out" "malformed dispatch resolution" "refusal did not name the malformed record"
  assert_absent "$HOME_DIR/state/$id.meta" "a malformed record should refuse before task publication"
  pass "active dispatch refuses a spawn whose task has no valid recorded resolution"
}

test_batch_checks_each_task_against_its_own_record() {
  local rec id1 id2 out status
  id1=profile-batch-own-a-z13
  id2=profile-batch-own-b-z13
  rec=$(make_spawn_case profile-batch-own claude "$id1" "$id2")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  fm_test_record_dispatch "$HOME_DIR" "$id1" clear codex gpt-5 high
  fm_test_record_dispatch "$HOME_DIR" "$id2" clear claude opus high

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id1=$PROJ_DIR" "$id2=$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 1 "$status" "a batch with one conflicting task record should report failure"
  assert_meta_profile "$HOME_DIR/state/$id1.meta" codex gpt-5 high
  assert_absent "$HOME_DIR/state/$id2.meta" "the task whose record selects claude must not launch codex"
  assert_contains "$out" "batch: FAILED to spawn $id2" "batch did not name the refused task"
  pass "batch dispatch checks each task against its own recorded selection"
}

test_non_clear_record_accepts_manual_flags
test_recorded_dispatch_selection_refuses_conflicting_flags
test_recorded_dispatch_selection_allows_matching_flags
test_recorded_dispatch_selection_allows_recorded_override
test_recorded_dispatch_selection_leaves_unset_effort_unbound
test_recorded_dispatch_selection_refuses_raw_launch_without_override
test_active_dispatch_without_task_record_is_refused
test_batch_checks_each_task_against_its_own_record
