#!/usr/bin/env bash
# Inactive terminal-outcome reconciliation against a live endpoint: a busy agent,
# or an idle one on a newer incarnation than the last status line, withholds
# the terminal verdict, while an idle finished or dead agent keeps it, and a
# stalled liveness read stays inside the scan budget
# (bin/fm-inactive-reconcile.sh task_holds_live_work).
set -u

# shellcheck source=tests/fm-inactive-reconcile-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-inactive-reconcile-helpers.sh"

arm_claude_busy() { # <home> <id> <busy|idle>
  local home=$1 id=$2 state=$3
  sed 's/^harness=.*/harness=claude/' "$home/state/$id.meta" > "$home/state/$id.meta.new"
  mv "$home/state/$id.meta.new" "$home/state/$id.meta"
  printf 'g1\n' > "$home/state/$id.busy-gen"
  printf 'v1 gen=g1 seq=1 state=%s source=claude-hook event=test ts=%s\n' "$state" "$(date +%s)" > "$home/state/$id.busy-state"
}

run_live_child() { # <world> <busy|idle> <spawn-epoch-offset> [rewrite-meta]
  local status_epoch=$(( $(date +%s) - 600 ))
  make_world "$1"
  write_child "$MAIN" child "done[at=$status_epoch]: PR https://example.test/owner/repo/pull/1 checks green" "s$((status_epoch + $3)).1.1"
  arm_claude_busy "$MAIN" child "$2"
  age "$MAIN/state/child.meta" "$MAIN/state/child.status"
  [ -z "${4:-}" ] || set_mtime "$(( $(date +%s) - 90 ))" "$MAIN/state/child.meta"
  FM_FAKE_CREW_STATE='done' FM_FAKE_PANE_CMD=claude FM_FAKE_TASK_ID=child run_reconcile "$MAIN" --startup
}

assert_withheld() {
  [ "$(outcome_count "$MAIN" pending)" = 0 ] || fail "$1: terminal outcome record written"
  ! grep -q inactive-outcome: "$MAIN/state/.wake-queue" 2>/dev/null || fail "$1: supervisor woke"
}

test_busy_agent_withholds_terminal_outcome() {
  run_live_child busy-agent busy -10
  assert_withheld "busy agent"
  pass "busy agent withholds the terminal outcome"
}

test_relaunched_idle_agent_withholds_terminal_outcome() {
  run_live_child relaunched-agent idle 10
  assert_withheld "relaunched agent"
  pass "idle agent on a newer incarnation withholds the terminal outcome"
}

test_idle_finished_agent_keeps_terminal_outcome() {
  run_live_child idle-agent idle -10
  [ "$(outcome_count "$MAIN" pending)" = 1 ] || fail "idle finished agent lost its terminal outcome"
  [ "$(wake_count "$MAIN" 'inactive-outcome:')" = 1 ] || fail "idle finished agent did not wake the supervisor"
  pass "idle finished agent keeps the terminal outcome"
}

test_idle_agent_with_rewritten_meta_keeps_terminal_outcome() {
  run_live_child rewritten-meta idle -10 rewrite
  [ "$(outcome_count "$MAIN" pending)" = 1 ] || fail "rewritten meta withheld the terminal outcome"
  pass "idle finished agent with rewritten meta keeps the terminal outcome"
}

test_dead_agent_keeps_terminal_outcome() {
  make_world dead-agent; write_child "$MAIN" child 'done: PR https://example.test/owner/repo/pull/1 checks green'
  FM_FAKE_CREW_STATE='done' FM_FAKE_PANE_CMD=zsh FM_FAKE_TASK_ID=child run_reconcile "$MAIN" --startup
  [ "$(outcome_count "$MAIN" pending)" = 1 ] || fail "dead agent lost its terminal outcome"
  [ "$(wake_count "$MAIN" 'inactive-outcome:')" = 1 ] || fail "dead agent did not wake the supervisor"
  pass "dead agent keeps the terminal outcome"
}

test_stalled_liveness_read_is_bounded_and_scan_progresses() {
  make_world bounded-liveness
  write_child "$MAIN" a 'working: liveness read will stall'
  age "$MAIN/state/a.meta" "$MAIN/state/a.status"
  cat > "$WORLD/fakebin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
if [ "$1" = a ]; then
  sleep 1
  printf 'state: failed · source: fake\n'
else
  printf 'state: done · source: fake\n'
fi
SH
  # The read stalls until the test lifts it, so the scan returning at all proves
  # its budget; a stub that reaches its leak cap records that and fails the case.
  cat > "$WORLD/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
dir=$(dirname "$0") polls=0
while [ -e "$dir/stall" ]; do
  [ "$polls" -lt "$(( ${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120} * 5 ))" ] || { : > "$dir/stall-capped"; exit 0; }  # fixed-wait: pacing - stub leak cap; reaching it is recorded and fails the case
  sleep 0.2
  polls=$((polls + 1))
done
SH
  : > "$WORLD/fakebin/stall"
  chmod +x "$WORLD/fakebin/fm-crew-state.sh" "$WORLD/fakebin/tmux"

  FM_INACTIVE_RECONCILE_BUDGET_SECS=2 run_reconcile "$MAIN" --startup
  [ ! -e "$WORLD/fakebin/stall-capped" ] || fail "stalled liveness read held the scan past its aggregate budget"

  rm -f "$WORLD/fakebin/stall"
  write_child "$MAIN" b 'done: green'
  FM_INACTIVE_RECONCILE_BUDGET_SECS=2 run_reconcile "$MAIN" --startup
  grep -Fq 'child=b state=done' "$MAIN/state/.wake-queue" \
    || fail "next bounded scan did not resume with the following child"
  pass "stalled liveness reads are bounded without starving later children"
}

test_busy_agent_withholds_terminal_outcome
test_relaunched_idle_agent_withholds_terminal_outcome
test_idle_finished_agent_keeps_terminal_outcome
test_idle_agent_with_rewritten_meta_keeps_terminal_outcome
test_dead_agent_keeps_terminal_outcome
test_stalled_liveness_read_is_bounded_and_scan_progresses
