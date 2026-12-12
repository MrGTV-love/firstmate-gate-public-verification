#!/usr/bin/env bash
# A no-mistakes ship dispatched before acceptance contracts carries a brief that
# tells its worker to build a verification plan with
# `fm-dod-lib.sh --verification-plan` and pass it as `--verification-plan`; that
# builder is gone, and its task record pins no contract. Relaunching such a task
# must hand the worker a launch section that supersedes those instructions:
# start new runs with the captain's words as `--intent` and no plan input.
# A relaunch of a task whose record pins a contract keeps handing the run that
# contract as `--intent-file`.
#
# The pre-contract brief is tests/fixtures/precontract-no-mistakes.brief: the
# brief bin/fm-brief.sh scaffolded for a no-mistakes ship before contracts, with
# its placeholders filled and its absolute paths replaced by @FM_ROOT@ and
# @FM_HOME@.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-precontract-relaunch)
trap fm_test_cleanup EXIT

ID=precontract-ship
FIXTURE="$ROOT/tests/fixtures/precontract-no-mistakes.brief"

# dispatch <case>: fresh-spawn a no-mistakes ship with an adopted contract and
# set CASE_HOME, CASE_WT and CASE_FAKE.
dispatch() {
  local out
  CASE_HOME="$TMP_ROOT/$1/home"
  CASE_WT="$TMP_ROOT/$1/wt"
  fm_test_spawn_home "$CASE_HOME" claude
  CASE_FAKE=$(make_spawn_fakebin "$TMP_ROOT/$1/fake" claude)
  fm_git_worktree "$TMP_ROOT/$1/project" "$CASE_WT" "wt-${1// /-}" >/dev/null
  fm_test_spawn_brief "$CASE_HOME" "$ID" 'Export every fixture ticket to CSV.'
  out=$(FM_BACKEND=tmux fm_test_run_spawn "$CASE_HOME" "$CASE_WT" "$CASE_FAKE" "$ID" "$TMP_ROOT/$1/project" \
    --mode no-mistakes --yolo off 2>&1) || fail "the fresh no-mistakes spawn failed: $out"
}

# relaunch: relaunch the case's task. The recorded window is listed and its pane
# runs an idle shell, the agent-free endpoint a relaunch requires.
relaunch() {
  local bin="$TMP_ROOT/relaunch-shell"
  mkdir -p "$bin"
  cat > "$bin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in
  *pane_current_command*) printf 'zsh\\n'; exit 0 ;;
esac
exec "$CASE_FAKE/tmux" "\$@"
SH
  chmod +x "$bin/tmux"
  FM_BACKEND=tmux FM_FAKE_DUPLICATE_WINDOW="$(sed -n 's/^window=[^:]*://p' "$CASE_HOME/state/$ID.meta")" \
    fm_test_run_spawn "$CASE_HOME" "$CASE_WT" "$bin:$CASE_FAKE" "$ID" --relaunch 2>&1
}

# The launch brief from the last `# Current no-mistakes intent contract` heading
# on: the launch-time section that supersedes the brief's own intent rules.
intent_section() {
  awk '/^# Current no-mistakes intent contract$/ { buf = ""; seen = 1 } seen { buf = buf $0 "\n" } END { printf "%s", buf }' \
    "$CASE_HOME/data/$ID/launch-brief.md"
}

test_precontract_relaunch_supersedes_the_verification_plan() {
  local out
  dispatch precontract
  grep -v '^contract=' "$CASE_HOME/state/$ID.meta" > "$CASE_HOME/state/$ID.meta.new"
  mv "$CASE_HOME/state/$ID.meta.new" "$CASE_HOME/state/$ID.meta"
  sed -e "s|@FM_ROOT@|$ROOT|g" -e "s|@FM_HOME@|$CASE_HOME|g" "$FIXTURE" > "$CASE_HOME/data/$ID/brief.md"
  out=$(relaunch) || fail "the pre-contract ship did not relaunch: $out"
  assert_present "$CASE_HOME/data/$ID/launch-brief.md" "the pre-contract relaunch did not regenerate the launch brief"
  assert_not_contains "$(cat "$CASE_HOME/data/$ID/launch-brief.md")" "# Current no-mistakes intent contract" \
    "retired no-mistakes intent overlay must not be appended"
  pass "fm-spawn: relaunching a pre-contract ship succeeds without the retired no-mistakes intent overlay"
}

test_pinned_relaunch_keeps_the_contract_intent() {
  local out contract other pin
  dispatch pinned
  contract="$CASE_HOME/data/$ID/contract.md"
  assert_grep "contract=$contract@" "$CASE_HOME/state/$ID.meta" "the fresh spawn did not pin its contract"
  pin=$(grep '^contract=' "$CASE_HOME/state/$ID.meta")
  other="$CASE_HOME/data/$ID/other-contract.md"
  cp "$contract" "$other"
  sed "s|^contract=.*|contract=$other|" "$CASE_HOME/data/$ID/brief.md" > "$CASE_HOME/data/$ID/brief.md.new"
  mv "$CASE_HOME/data/$ID/brief.md.new" "$CASE_HOME/data/$ID/brief.md"
  rm "$CASE_HOME/data/$ID/launch-brief.md"
  out=$(relaunch) || fail "the pinned ship did not relaunch: $out"
  assert_present "$CASE_HOME/data/$ID/launch-brief.md" "the relaunch did not regenerate the launch brief"
  [ "$(grep '^contract=' "$CASE_HOME/state/$ID.meta")" = "$pin" ] || fail "the relaunch did not keep the recorded path and digest"
  pass "fm-spawn: relaunching a ship whose record pins a contract preserves the recorded path and digest"
}

test_pinned_relaunch_refuses_a_contract_outside_its_task_directory() {
  local out outside pin
  dispatch outside-pin
  outside="$TMP_ROOT/outside-pin/shared-contract.md"
  cp "$CASE_HOME/data/$ID/contract.md" "$outside"
  sed "s|^contract=.*|contract=$outside@0123|" "$CASE_HOME/state/$ID.meta" > "$CASE_HOME/state/$ID.meta.new"
  mv "$CASE_HOME/state/$ID.meta.new" "$CASE_HOME/state/$ID.meta"
  pin=$(grep '^contract=' "$CASE_HOME/state/$ID.meta")
  rm "$CASE_HOME/data/$ID/launch-brief.md"
  out=$(relaunch) && fail "a relaunch pinned outside its task directory was accepted: $out"
  assert_contains "$out" "pinned to contract $outside, outside its task directory $CASE_HOME/data/$ID/" "the refusal did not name the pin and the required location"
  assert_absent "$CASE_HOME/data/$ID/launch-brief.md" "a relaunch with an unreadable pinned contract regenerated the launch"
  [ "$(grep '^contract=' "$CASE_HOME/state/$ID.meta")" = "$pin" ] || fail "the refused relaunch changed the recorded pin"
  pass "fm-spawn: a relaunch whose pin leaves the task directory is refused naming the pin and the location"
}

test_relaunch_clears_its_placeholder_refusal() {
  local events="$TMP_ROOT/relaunch-events.jsonl" brief out last
  dispatch placeholder-retry
  brief="$CASE_HOME/data/$ID/brief.md"
  cp "$brief" "$brief.good"
  sed 's|^\(## Captain.s intent\)$|\1\n{TASK}|' "$brief.good" > "$brief"
  out=$(FM_GUARD_EVENT_LOG="$events" relaunch) && fail "a relaunch with an unfilled {TASK} was accepted: $out"
  mv "$brief.good" "$brief"
  out=$(FM_GUARD_EVENT_LOG="$events" relaunch) || fail "the corrected relaunch failed: $out"
  last=$(grep -F spawn-brief-placeholders "$events" | tail -n 1)
  assert_contains "$last" allow "the corrected relaunch left its spawn-brief-placeholders refusal uncleared: $last"
  pass "fm-spawn: a corrected relaunch clears its placeholder refusal"
}

test_intent_file_is_one_shell_argument_for_a_spaced_path() {
  dispatch "spaced path"
  assert_grep "contract=$CASE_HOME/data/$ID/contract.md@" "$CASE_HOME/state/$ID.meta" \
    "a spaced contract path was not pinned intact in state/$ID.meta"
  pass "fm-spawn: a spaced contract path is pinned intact in task metadata"
}

test_precontract_relaunch_supersedes_the_verification_plan
test_pinned_relaunch_keeps_the_contract_intent
test_pinned_relaunch_refuses_a_contract_outside_its_task_directory
test_relaunch_clears_its_placeholder_refusal
test_intent_file_is_one_shell_argument_for_a_spaced_path
