#!/usr/bin/env bash
# Behavior tests for the repair-lane rule:
#   gate-removal PRs: fast local guards, exact-head CI green, merge, no review loop.
#
# Invariant: bin/fm-pr-merge.sh --repair-lane merges an attended gate-removal PR
# once fast local guards pass and exact-head GitHub CI is green without requiring
# a review record, and refuses when fast guards fail, CI is red, away mode is
# active, or the PR is outside gate-removal scope; bin/fm-pr-auto-review.py
# dispatches zero review reads on mode=repair-lane and hands off directly to
# bin/fm-pr-merge.sh --repair-lane.
# Authority: AGENTS.md "Repair-lane rule (captain-set 2026-12-06)".
# Boundary: real bin/fm-pr-merge.sh and bin/fm-pr-auto-review.py driven against
# simulated GitHub views and disposable git checkouts.
set -euo pipefail

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

URL="https://github.com/example/project/pull/632"

setup_repair_worktree() {
  local case_dir=$1 rel_path=$2 fail_guard=${3:-0}
  local wt="$case_dir/wt"
  mkdir -p "$wt/bin" "$(dirname "$wt/$rel_path")"
  cat >"$wt/bin/fm-fast-guards.sh" <<SH
#!/usr/bin/env bash
set -eu
if [ "$fail_guard" -eq 1 ]; then
  echo "FAST_GUARD pr-guards rc=1"
  exit 1
fi
echo "FAST_GUARD pr-guards rc=0"
echo "FAST_GUARDS_SUMMARY checks=1 failed=0 base=main"
SH
  chmod +x "$wt/bin/fm-fast-guards.sh"
  git -C "$wt" add bin/fm-fast-guards.sh
  git -C "$wt" -c user.name=f -c user.email=f@example.invalid commit -q -m "base fast-guards"
  if [ "$rel_path" = "bin/fm-test-size-guard.sh" ]; then
    printf '#!/usr/bin/env bash\necho "size check"\nexit 1\n' >"$wt/$rel_path"
    git -C "$wt" add "$rel_path"
    git -C "$wt" -c user.name=f -c user.email=f@example.invalid commit -q -m "base gate: $rel_path"
  fi
  git -C "$wt" update-ref refs/remotes/origin/main "$(git -C "$wt" rev-parse HEAD)"
  git -C "$wt" rev-parse refs/remotes/origin/main > "$case_dir/github-base"
  if [ "$rel_path" = "bin/fm-test-size-guard.sh" ]; then
    printf '#!/usr/bin/env bash\n# gate removed\n' >"$wt/$rel_path"
  else
    printf 'gate change\n' >"$wt/$rel_path"
  fi
  git -C "$wt" add "$rel_path"
  git -C "$wt" -c user.name=f -c user.email=f@example.invalid commit -q -m "pr change: $rel_path"
  git -C "$wt" update-ref refs/remotes/origin/fm/fixture "$(git -C "$wt" rev-parse HEAD)"
}

test_repair_lane_merges_gate_removal_without_review_loop() {
  local case_dir head out rc=0
  case_dir=$(make_case repair-lane-ok)
  : > "$case_dir/explicit-review"
  setup_repair_worktree "$case_dir" "bin/fm-test-size-guard.sh" 0
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"

  out=$(run_pr_merge "$case_dir" task-x1 "$URL" --repair-lane 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "repair-lane gate-removal PR with green CI and passing fast guards must merge without a review record (rc=$rc): $out"
  assert_logged_gh_merge "$case_dir" 632 example/project --squash
  case "$out" in *"repair-lane: fast local guards passed"*"skipping review loop"*) ;; *) fail "missing repair-lane log: $out" ;; esac
  pass "bin/fm-pr-merge.sh --repair-lane merges a gate-removal PR on exact-head green CI with no review record"
}

test_repair_lane_refuses_failing_fast_guards_and_out_of_scope_and_red_ci_and_away() {
  local case_dir head out rc

  # 1. Failing fast local guards refuse.
  case_dir=$(make_case repair-lane-fast-fail)
  : > "$case_dir/explicit-review"
  setup_repair_worktree "$case_dir" "bin/fm-test-size-guard.sh" 1
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$URL" --repair-lane 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "repair-lane must refuse when fast local guards fail"
  case "$out" in *"fast local guards failed"*) ;; *) fail "expected fast-guard refusal: $out" ;; esac
  ! grep -q '^pr merge ' "$case_dir/gh.log" || fail "failing fast guards must not invoke gh pr merge"

  # 2. Out-of-scope non-gate PR without repair-lane label refuses.
  case_dir=$(make_case repair-lane-scope)
  : > "$case_dir/explicit-review"
  setup_repair_worktree "$case_dir" "src/feature.txt" 0
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$URL" --repair-lane 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "repair-lane must refuse out-of-scope non-gate PR without repair-lane label"
  case "$out" in *"touches no gate/guard/lint/workflow/defaults owner"*) ;; *) fail "expected scope refusal: $out" ;; esac
  ! grep -q '^pr merge ' "$case_dir/gh.log" || fail "out-of-scope PR must not invoke gh pr merge"

  # 3. Red CI still refuses under repair-lane.
  case_dir=$(make_case repair-lane-red)
  : > "$case_dir/explicit-review"
  setup_repair_worktree "$case_dir" "bin/fm-test-size-guard.sh" 0
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" "CI gate"
  rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$URL" --repair-lane 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "repair-lane must refuse red CI"
  ! grep -q '^pr merge ' "$case_dir/gh.log" || fail "red CI must not invoke gh pr merge"

  # 4. Away posture refuses repair-lane.
  case_dir=$(make_case repair-lane-away)
  : > "$case_dir/explicit-review"
  setup_repair_worktree "$case_dir" "bin/fm-test-size-guard.sh" 0
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir"
  rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$URL" --repair-lane 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "repair-lane must refuse while away posture is active"
  case "$out" in *"away-posture record exists"*) ;; *) fail "expected away refusal: $out" ;; esac
  ! grep -q '^pr merge ' "$case_dir/gh.log" || fail "away posture must not invoke gh pr merge"

  pass "repair-lane refuses failing fast guards, out-of-scope diffs, red CI, and away posture"
}

test_auto_review_skips_review_loop_for_repair_lane() {
  local case_dir head
  case_dir=$(auto_case repair-lane-auto)
  setup_repair_worktree "$case_dir" "bin/fm-test-size-guard.sh" 0
  auto_publish_head "$case_dir" h_repair
  head=$(auto_sha "$case_dir" h_repair)
  fm_write_meta "$case_dir/state/task-x1.meta" "window=fm-task-x1" "worktree=$case_dir/wt" \
    "project=$case_dir/project" "kind=ship" "model=gpt-5.1-codex" "branch=fm/fixture" "mode=repair-lane" "pr=$AUTO_URL"
  auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "repair-lane must dispatch zero review reads"
  expect_code 1 "$(auto_merges "$case_dir")" "repair-lane must merge directly once exact-head CI is green"
  expect_code "merged $AUTO_URL" "$(auto_state "$case_dir")" "repair-lane state must transition to merged"
  pass "bin/fm-pr-auto-review.py skips the review loop on mode=repair-lane and merges on green CI"
}

test_auto_review_records_a_refused_repair_lane_merge() {
  local case_dir head
  case_dir=$(auto_case repair-lane-auto-refused)
  # Failing fast local guards make bin/fm-pr-merge.sh --repair-lane refuse the merge.
  setup_repair_worktree "$case_dir" "bin/fm-test-size-guard.sh" 1
  auto_publish_head "$case_dir" h_repair
  head=$(auto_sha "$case_dir" h_repair)
  fm_write_meta "$case_dir/state/task-x1.meta" "window=fm-task-x1" "worktree=$case_dir/wt" \
    "project=$case_dir/project" "kind=ship" "model=gpt-5.1-codex" "branch=fm/fixture" "mode=repair-lane" "pr=$AUTO_URL"
  auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "a refused repair-lane merge must dispatch zero review reads"
  expect_code 0 "$(auto_merges "$case_dir")" "a refused repair-lane merge must not reach gh pr merge"
  case "$(auto_state "$case_dir")" in
    "waiting: repair-lane merge refused: "*) ;;
    *) fail "a refused repair-lane merge must record a waiting state with the refusal: $(auto_state "$case_dir")" ;;
  esac
  grep -rqs '"merge_next"' "$case_dir/state/.pr-auto-review" \
    || fail "a refused repair-lane merge must record its retry time for head ${head:0:12}"
  pass "bin/fm-pr-auto-review.py records a refused repair-lane merge as a waiting retry instead of raising"
}

fm_test_run_cases \
  test_repair_lane_merges_gate_removal_without_review_loop \
  test_repair_lane_refuses_failing_fast_guards_and_out_of_scope_and_red_ci_and_away \
  test_auto_review_skips_review_loop_for_repair_lane \
  test_auto_review_records_a_refused_repair_lane_merge \
  -- "$@"
