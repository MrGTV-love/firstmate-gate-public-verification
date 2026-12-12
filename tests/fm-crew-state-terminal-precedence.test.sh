#!/usr/bin/env bash
# bin/fm-crew-state.sh no longer consults no-mistakes axi/runs after
# --mode no-mistakes retirement: state comes from pane liveness/busy + status-log.
set -u

# shellcheck source=tests/fm-crew-state-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-crew-state-helpers.sh"

test_ignores_legacy_nm_output_and_reads_status_log() {
  reset_fakes
  local d short out
  d=$(new_case nm-retired-status-log)
  make_repo_on_branch "$d/wt" fm/feat-dql
  short=$(git -C "$d/wt" rev-parse --short=8 HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-dql.meta" "window=fm:fm-feat-dql" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'g1.1.1\n' > "$d/state/feat-dql.busy-gen"
  printf 'v1 gen=g1.1.1 seq=1 state=idle source=claude-hook event=Stop ts=%s\n' "$(date +%s)" > "$d/state/feat-dql.busy-state"
  printf 'blocked: waiting for upstream fix\n' > "$d/state/feat-dql.status"
  FM_FAKE_AXI_STATUS="$(run_failed_with_pr fm/feat-dql https://github.com/o/r/pull/1)"
  FM_FAKE_RUNS_LIST="  failed     fm/feat-dql ${short}  2026-12-01 12:00"
  out=$(run_crew_state "$d" feat-dql)
  assert_contains "$out" "state: blocked" "idle pane with blocked status log must report blocked"
  assert_contains "$out" "source: status-log" "state source must be status-log, not retired run-step"
  assert_not_contains "$out" "state: failed" "legacy no-mistakes failed run must be ignored"
  assert_not_contains "$out" "pull/1" "legacy no-mistakes PR must not surface"
  pass "fm-crew-state.sh ignores legacy no-mistakes run records and reads status-log"
}

test_ignores_legacy_nm_output_and_reads_status_log
echo "# fm-crew-state-terminal-precedence.test.sh: all assertions passed"
