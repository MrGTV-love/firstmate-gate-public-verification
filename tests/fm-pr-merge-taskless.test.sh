#!/usr/bin/env bash
# bin/fm-pr-merge.sh's taskless landing: Main's landing home merging its own
# Firstmate repair PR that has no task record, with every merge gate kept.
# The record, authority, and routing cases live in tests/fm-pr-merge.test.sh.
# Shared fixtures: tests/fm-pr-merge-helpers.sh.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

TASKLESS_URL=https://github.com/example/repo/pull/9
TASKLESS_ID=pr-github.com-example-repo-9

# A firstmate repair PR opened by a direct session: Main's primary worktree is
# the landing home, its config/firstmate-role grants maintainer for the PR's
# repository, and no task record exists for the id. Real git attribution runs,
# as in a live merge. Echoes the case directory; the landing home is <case>/wt.
taskless_landing_case() {
  local case_dir main
  case_dir=$(make_case "$1")
  main="$case_dir/wt"
  rm "$case_dir/fakebin/git"
  : > "$case_dir/explicit-review"
  git -C "$main" remote add origin https://github.com/Example/Repo.git
  add_gh_mocks "$case_dir" "$(git -C "$main" rev-parse HEAD)"
  landing_home_config "$main" github.com/example/repo
  printf '%s\n' "$case_dir"
}

# The proof a taskless landing needs. No task record names its builder, so the
# ship author family is unknown and two known reader families must read the
# head: recorded external PASSes from an Anthropic reader and an OpenAI reader.
# Args: case_dir head
taskless_proof() {
  local case_dir=$1 head=$2
  FM_TEST_HOME="$case_dir/wt" FM_TEST_STATE="$case_dir/wt/state" \
    record_review "$case_dir" "$TASKLESS_URL" "$head" --author-groups '{"ship":["unknown"]}' >/dev/null \
    || fail "could not record the first external PASS for the taskless PR"
  FM_TEST_HOME="$case_dir/wt" FM_TEST_STATE="$case_dir/wt/state" \
    record_review "$case_dir" "$TASKLESS_URL" "$head" --reader-model gpt-5.1-codex --author-groups '{"ship":["unknown"]}' >/dev/null \
    || fail "could not record the second external PASS for the taskless PR"
}

run_taskless() {  # <case_dir>: merge the taskless PR from its landing home
  FM_GUARD_EVENT_LOG="$1/guard-events.jsonl" FM_TEST_CODE_ROOT="$1/wt" \
    FM_TEST_HOME="$1/wt" FM_TEST_STATE="$1/wt/state" \
    run_pr_merge "$1" "$TASKLESS_ID" "$TASKLESS_URL" > "$1/stdout" 2> "$1/stderr"
}

test_taskless_firstmate_landing_merges_when_proven() {
  local case_dir main rc=0
  case_dir=$(taskless_landing_case taskless-lands)
  main="$case_dir/wt"
  taskless_proof "$case_dir" "$(cat "$case_dir/github-head")"
  run_taskless "$case_dir" || rc=$?
  expect_code 0 "$rc" "Main lands its own repair PR with no task record: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  assert_grep "merge landed: $TASKLESS_ID $TASKLESS_URL taskless" "$main/state/.wake-queue" \
    'the outcome is recorded under the given id and marked taskless'
  assert_absent "$main/state/$TASKLESS_ID.pr-poll-merge-notified" \
    'a taskless merge leaves no task merge evidence for a later task to inherit'
  assert_guard_rule "$case_dir/guard-events.jsonl" merge-single-owner allow single-owner "$TASKLESS_ID"
  assert_equals taskless "$("$JQ_BIN" -rs '[.[] | select(.guard == "merge-single-owner" and .decision == "allow")][0].cleared_by' \
    "$case_dir/guard-events.jsonl")" 'the routing event marks the landing taskless'
  assert_absent "$main/state/$TASKLESS_ID.meta" 'a taskless merge creates no task record'
  assert_absent "$main/state/$TASKLESS_ID.check.sh" 'a taskless merge arms no task merge poll'
  assert_absent "$main/state/$TASKLESS_ID.merge-authority" 'a taskless merge leaves no poll authority record'
  pass 'a maintainer landing home lands its own repair PR with every proof gate and no task record'
}

test_taskless_landing_keeps_every_proof_gate() {
  local scenario case_dir main head rc reason
  for scenario in red-check unreported-check no-review one-family head-moved captain-hold; do
    case_dir=$(taskless_landing_case "taskless-gate-$scenario")
    main="$case_dir/wt"
    head=$(cat "$case_dir/github-head")
    case "$scenario" in
      red-check)
        taskless_proof "$case_dir" "$head"
        write_github_red_json "$case_dir" "$head" ci
        reason='these checks are not green: ci'
        ;;
      unreported-check)
        taskless_proof "$case_dir" "$head"
        write_github_required "$case_dir" classic:build
        reason='these required checks have not reported: build'
        ;;
      no-review) reason='review record is missing' ;;
      one-family)
        # One known reader cannot prove independence from an unrecorded builder.
        FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" \
          record_review "$case_dir" "$TASKLESS_URL" "$head" --author-groups '{"ship":["unknown"]}' >/dev/null \
          || fail 'one-family: could not record the external PASS'
        reason='uncovered commit group ship, family unknown'
        ;;
      head-moved)
        taskless_proof "$case_dir" "$head"
        printf 'unread\n' > "$main/unread.txt"
        git -C "$main" add unread.txt
        git -C "$main" commit -q -m 'unread change after review'
        write_github_live_json "$case_dir" "$(git -C "$main" rev-parse HEAD)"
        reason='head mismatch'
        ;;
      captain-hold)
        taskless_proof "$case_dir" "$head"
        FM_HOME="$main" FM_STATE_OVERRIDE="$main/state" TASKS_AXI_BACKEND=markdown \
          "$ROOT/bin/fm-captain-hold.sh" hold "$TASKLESS_ID" \
            --title 'Repair landing call' --boundary owner-rule-change --if-no 'Keep the repair unlanded' \
            --reason 'the captain has not chosen the landing yet' >/dev/null \
          || fail 'captain-hold: could not hold the PR identity'
        reason='still held for the captain'
        ;;
    esac
    rc=0
    run_taskless "$case_dir" || rc=$?
    expect_code 1 "$rc" "$scenario: a taskless landing keeps this gate: $(cat "$case_dir/stderr")"
    assert_grep "$reason" "$case_dir/stderr" "$scenario: the refusal names its gate: $(cat "$case_dir/stderr")"
    assert_no_grep 'pr merge ' "$case_dir/gh.log" "$scenario: nothing was handed to the forge"
    assert_absent "$main/state/$TASKLESS_ID.meta" "$scenario: a refused taskless merge creates no task record"
    assert_no_grep 'Attended only, waive' "$case_dir/stderr" "$scenario: no waiver is offered"
  done
  pass 'a taskless landing refuses a red or unreported check, missing or one-family review, a moved head and a captain hold'
}

test_taskless_landing_refuses_a_check_waiver() {
  local option case_dir main head rc
  for option in --allow-red --allow-missing; do
    case_dir=$(taskless_landing_case "taskless-waiver$option")
    main="$case_dir/wt"
    head=$(cat "$case_dir/github-head")
    taskless_proof "$case_dir" "$head"
    case "$option" in
      --allow-red) write_github_red_json "$case_dir" "$head" ci ;;
      --allow-missing) write_github_required "$case_dir" classic:ci ;;
    esac
    rc=0
    FM_TEST_CODE_ROOT="$main" FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" \
      run_pr_merge "$case_dir" "$TASKLESS_ID" "$TASKLESS_URL" "$option" ci \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "$option: a taskless landing waives no check: $(cat "$case_dir/stderr")"
    assert_grep "refuses $option, because a waived check needs a landing-record task" "$case_dir/stderr" \
      "$option: the refusal names the landing-record task: $(cat "$case_dir/stderr")"
    [ ! -s "$case_dir/gh.log" ] || fail "$option: the forge was called: $(cat "$case_dir/gh.log")"
  done
  pass 'a taskless landing refuses --allow-red and --allow-missing before any forge call'
}

test_taskless_selection_refuses_as_today_elsewhere() {
  local scenario case_dir main home url rc
  for scenario in no-role other-scope linked-home secondmate other-repository scope-without-remote gitlab dangling-meta meta-directory; do
    case_dir=$(taskless_landing_case "taskless-elsewhere-$scenario")
    main="$case_dir/wt"
    home=$main
    url=$TASKLESS_URL
    taskless_proof "$case_dir" "$(cat "$case_dir/github-head")"
    case "$scenario" in
      no-role) rm "$main/config/firstmate-role" ;;
      other-scope) printf 'maintainer github.com/other/repo\n' > "$main/config/firstmate-role" ;;
      linked-home)
        home="$case_dir/linked"
        git -C "$main" worktree add -q --detach "$home"
        landing_home_config "$home" github.com/example/repo
        ;;
      secondmate)
        # A secondmate of the granted Main is never the landing home itself.
        fm_git_init_commit "$case_dir/main-home"
        landing_home_config "$case_dir/main-home" github.com/example/repo
        printf 'mate-x\n' > "$main/.fm-secondmate-home"
        printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$case_dir/main-home" \
          > "$main/.fm-secondmate-parent"
        ;;
      other-repository) url=https://github.com/other/thing/pull/4 ;;
      scope-without-remote)
        # The maintainer scope names the PR's repository, but no remote of
        # this code root does, so the repository is not proven Firstmate's own.
        git -C "$main" remote set-url origin https://github.com/example/elsewhere.git
        ;;
      gitlab)
        url=https://gitlab.com/example/repo/-/merge_requests/9
        git -C "$main" remote set-url origin https://gitlab.com/example/repo.git
        landing_home_config "$main" gitlab.com/example/repo
        ;;
      dangling-meta) ln -s "$case_dir/no-such-meta" "$main/state/$TASKLESS_ID.meta" ;;
      meta-directory) mkdir "$main/state/$TASKLESS_ID.meta" ;;
    esac
    rc=0
    FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" FM_TEST_CODE_ROOT="$home" \
      FM_TEST_HOME="$home" FM_TEST_STATE="$home/state" \
      run_pr_merge "$case_dir" "$TASKLESS_ID" "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "$scenario: only Main's landing home may land without a task record"
    assert_equals 'error: task metadata is unavailable' "$(cat "$case_dir/stderr")" \
      "$scenario: the refusal is today's, word for word"
    assert_no_grep 'pr merge ' "$case_dir/gh.log" "$scenario: nothing was handed to the forge"
    [ ! -e "$case_dir/glab.log" ] || [ ! -s "$case_dir/glab.log" ] || fail "$scenario: GitLab was called"
    [ ! -s "$case_dir/guard-events.jsonl" ] || fail "$scenario: the refused selection wrote a guard event"
  done
  pass 'without a task record, every other home, repository and record shape refuses exactly as before'
}

test_taskless_landing_refuses_an_asynchronous_merge() {
  local scenario case_dir main rc extra
  for scenario in auto auto-cancel-as-value merge-queue; do
    case_dir=$(taskless_landing_case "taskless-async-$scenario")
    main="$case_dir/wt"
    taskless_proof "$case_dir" "$(cat "$case_dir/github-head")"
    extra=()
    case "$scenario" in
      auto) extra=(--attended-override -- --auto --squash) ;;
      auto-cancel-as-value) extra=(--attended-override -- --auto --body --disable-auto) ;;
      merge-queue) printf 'merge_method=SQUASH\n' > "$case_dir/github-rules" ;;
    esac
    rc=0
    FM_TEST_CODE_ROOT="$main" FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" \
      run_pr_merge "$case_dir" "$TASKLESS_ID" "$TASKLESS_URL" "${extra[@]+"${extra[@]}"}" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "$scenario: a taskless landing cannot finish later: $(cat "$case_dir/stderr")"
    assert_grep 'a taskless landing needs a direct merge' "$case_dir/stderr" \
      "$scenario: the refusal names the direct merge: $(cat "$case_dir/stderr")"
    assert_no_grep 'pr merge ' "$case_dir/gh.log" "$scenario: nothing was handed to the forge"
    assert_absent "$main/state/$TASKLESS_ID.meta" "$scenario: a refused taskless merge creates no task record"
  done
  pass 'a taskless landing refuses --auto and a merge-queue base before any forge merge'
}

test_taskless_landing_refuses_a_pr_bound_to_a_task() {
  local case_dir main rc=0
  case_dir=$(taskless_landing_case taskless-bound)
  main="$case_dir/wt"
  taskless_proof "$case_dir" "$(cat "$case_dir/github-head")"
  fm_write_meta "$main/state/task-x2.meta" "worktree=$main" 'kind=ship' "pr=$TASKLESS_URL"
  FM_HOME="$main" FM_STATE_OVERRIDE="$main/state" TASKS_AXI_BACKEND=markdown \
    "$ROOT/bin/fm-captain-hold.sh" hold task-x2 \
      --title 'Repair landing call' --boundary owner-rule-change --if-no 'Keep the repair unlanded' \
      --reason 'the captain has not chosen the landing yet' >/dev/null \
    || fail 'could not hold the bound task'
  run_taskless "$case_dir" || rc=$?
  expect_code 1 "$rc" "a task's PR must not land taskless: $(cat "$case_dir/stderr")"
  assert_grep 'is bound to task task-x2; merge the PR through that task' "$case_dir/stderr" \
    "the refusal names the owning task: $(cat "$case_dir/stderr")"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'nothing was handed to the forge'
  pass 'a PR bound to a task refuses a taskless landing under another id'
}

test_taskless_landing_takes_its_id_from_the_pr() {
  local case_dir main rc=0
  case_dir=$(taskless_landing_case taskless-other-id)
  main="$case_dir/wt"
  taskless_proof "$case_dir" "$(cat "$case_dir/github-head")"
  FM_HOME="$main" FM_STATE_OVERRIDE="$main/state" TASKS_AXI_BACKEND=markdown \
    "$ROOT/bin/fm-captain-hold.sh" hold "$TASKLESS_ID" \
      --title 'Repair landing call' --boundary owner-rule-change --if-no 'Keep the repair unlanded' \
      --reason 'the captain has not chosen the landing yet' >/dev/null \
    || fail 'could not hold the PR identity'
  FM_TEST_CODE_ROOT="$main" FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" \
    run_pr_merge "$case_dir" repair-x2 "$TASKLESS_URL" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "another id must not step around the PR's hold: $(cat "$case_dir/stderr")"
  assert_grep "use $TASKLESS_ID, not repair-x2" "$case_dir/stderr" \
    "the refusal names the PR's id: $(cat "$case_dir/stderr")"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'nothing was handed to the forge'
  pass 'a hold on the PR identity cannot be sidestepped with another id'
}

test_taskless_landing_refuses_a_binding_published_before_the_merge_call() {
  local case_dir main rc=0
  case_dir=$(taskless_landing_case taskless-late-binding)
  main="$case_dir/wt"
  taskless_proof "$case_dir" "$(cat "$case_dir/github-head")"
  mv "$case_dir/fakebin/gh" "$case_dir/fakebin/gh-forge"
  cat > "$case_dir/fakebin/gh" <<SH
#!/usr/bin/env bash
case " \$* " in
  *mergeStateStatus*) printf 'kind=ship\npr=%s\n' "$TASKLESS_URL" > "$main/state/task-x2.meta" ;;
esac
exec "$case_dir/fakebin/gh-forge" "\$@"
SH
  chmod +x "$case_dir/fakebin/gh"
  run_taskless "$case_dir" || rc=$?
  expect_code 1 "$rc" "a PR that became task-bound must not land taskless: $(cat "$case_dir/stderr")"
  assert_grep 'is bound to task task-x2; merge the PR through that task' "$case_dir/stderr" \
    "the refusal names the owning task: $(cat "$case_dir/stderr")"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'nothing was handed to the forge'
  pass 'a binding published after selection refuses before the forge merge call'
}

test_taskless_landing_refuses_an_unreadable_task_record() {
  local case_dir main rc=0
  case_dir=$(taskless_landing_case taskless-unreadable)
  main="$case_dir/wt"
  taskless_proof "$case_dir" "$(cat "$case_dir/github-head")"
  fm_write_meta "$main/state/task-x2.meta" "worktree=$main" 'kind=ship' "pr=$TASKLESS_URL"
  chmod 000 "$main/state/task-x2.meta"
  run_taskless "$case_dir" || rc=$?
  chmod 600 "$main/state/task-x2.meta"
  expect_code 1 "$rc" "an unread record may bind the PR: $(cat "$case_dir/stderr")"
  assert_grep 'task-x2.meta cannot be read' "$case_dir/stderr" \
    "the refusal names the unreadable record: $(cat "$case_dir/stderr")"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'nothing was handed to the forge'
  pass 'an unreadable task record refuses a taskless landing'
}

test_taskless_unrecorded_outcome_exits_nonzero() {
  local case_dir main rc=0
  case_dir=$(taskless_landing_case taskless-unrecorded)
  main="$case_dir/wt"
  taskless_proof "$case_dir" "$(cat "$case_dir/github-head")"
  mkdir "$main/state/.wake-queue"
  run_taskless "$case_dir" || rc=$?
  expect_code 1 "$rc" "a merged but unrecorded taskless landing is not a success: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  assert_grep 'could not record the outcome for supervision' "$case_dir/stderr" \
    "the missing outcome is reported: $(cat "$case_dir/stderr")"
  pass 'a taskless merge whose outcome cannot be recorded exits nonzero'
}

test_taskless_queued_readback_exits_nonzero() {
  local case_dir main rc=0
  case_dir=$(taskless_landing_case taskless-queued)
  main="$case_dir/wt"
  taskless_proof "$case_dir" "$(cat "$case_dir/github-head")"
  write_github_outcome "$case_dir" OPEN false true main
  run_taskless "$case_dir" || rc=$?
  expect_code 1 "$rc" "a queued taskless landing is not a success: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  assert_grep 'no outcome will be recorded for taskless landing' "$case_dir/stderr" \
    "the unrecorded result is actionable: $(cat "$case_dir/stderr")"
  assert_absent "$main/state/.wake-queue" 'a queued merge records no landed outcome'
  pass 'a taskless merge that reads back queued exits nonzero'
}

test_taskless_failed_command_records_a_confirmed_merge() {
  local case_dir main rc=0
  case_dir=$(taskless_landing_case taskless-failed-merged)
  main="$case_dir/wt"
  taskless_proof "$case_dir" "$(cat "$case_dir/github-head")"
  printf '1\n' > "$case_dir/github-merge-rc"
  run_taskless "$case_dir" || rc=$?
  expect_code 1 "$rc" "the merge command's failure is preserved: $(cat "$case_dir/stderr")"
  assert_grep 'but the pull request reads back as state=MERGED' "$case_dir/stderr" \
    "the command failure stays reported: $(cat "$case_dir/stderr")"
  assert_grep "merge landed: $TASKLESS_ID $TASKLESS_URL external taskless" "$main/state/.wake-queue" \
    'a confirmed taskless merge records its outcome without claiming its authority'
  pass 'a failed taskless merge command that merged still records the outcome'
}

# A task record created for the id while the taskless merge waits for Main's
# landing lock means the id now names a task, so the taskless decision is stale.
test_taskless_landing_refuses_a_task_record_that_appears_while_waiting() (
  local case_dir main head first='' second='' rc
  case_dir=$(taskless_landing_case taskless-race)
  main="$case_dir/wt"
  head=$(cat "$case_dir/github-head")
  taskless_proof "$case_dir" "$head"
  main_landing_task "$main" task-x2
  FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" \
    record_review "$case_dir" https://github.com/example/repo/pull/10 "$head" >/dev/null \
    || fail 'could not record the first landing review'
  cat > "$case_dir/hold-merge" <<SH
#!/usr/bin/env bash
: > "$case_dir/merge-entered"
while [ ! -e "$case_dir/release-merge" ]; do sleep 0.1; done
SH
  chmod +x "$case_dir/hold-merge"
  trap ': > "$case_dir/release-merge"; [ -z "$first" ] || wait "$first" 2>/dev/null; [ -z "$second" ] || wait "$second" 2>/dev/null' EXIT
  FM_TEST_CODE_ROOT="$main" FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" FM_TEST_AWAY_MUTATE_AT_MERGE="$case_dir/hold-merge" \
    run_pr_merge "$case_dir" task-x2 https://github.com/example/repo/pull/10 \
      > "$case_dir/first.out" 2> "$case_dir/first.err" &
  first=$!
  fm_test_wait_until --while-alive "$first" --progress-file "$case_dir/gh.log" \
    -- test -e "$case_dir/merge-entered" || fail 'the first landing never entered its forge callback'
  run_taskless "$case_dir" &
  second=$!
  fm_test_wait_until --while-alive "$second" --progress-file "$case_dir/guard-events.jsonl" \
    -- landing_waiter_visible "$main/state" || fail 'the taskless landing never waited for the first'
  fm_write_meta "$main/state/$TASKLESS_ID.meta" 'window=fm-repair-x1' "worktree=$main" 'kind=ship' 'model=gpt-5.1-codex'
  : > "$case_dir/release-merge"
  rc=0; wait "$first" || rc=$?; first=
  expect_code 0 "$rc" "the first landing failed: $(cat "$case_dir/first.err")"
  rc=0; wait "$second" || rc=$?; second=
  expect_code 1 "$rc" "a task record that appeared while waiting must refuse the taskless merge"
  assert_grep 'changed while waiting to merge' "$case_dir/stderr" "the refusal names the changed record: $(cat "$case_dir/stderr")"
  assert_no_grep 'pr merge 9 ' "$case_dir/gh.log" 'the stale taskless decision never reached the forge'
  pass 'a task record that appears while a taskless merge waits refuses it'
)

pr_merge_test_cases=(
test_taskless_firstmate_landing_merges_when_proven
test_taskless_landing_keeps_every_proof_gate
test_taskless_landing_refuses_a_check_waiver
test_taskless_selection_refuses_as_today_elsewhere
test_taskless_landing_refuses_an_asynchronous_merge
test_taskless_landing_refuses_a_pr_bound_to_a_task
test_taskless_landing_takes_its_id_from_the_pr
test_taskless_landing_refuses_a_binding_published_before_the_merge_call
test_taskless_landing_refuses_an_unreadable_task_record
test_taskless_unrecorded_outcome_exits_nonzero
test_taskless_queued_readback_exits_nonzero
test_taskless_failed_command_records_a_confirmed_merge
test_taskless_landing_refuses_a_task_record_that_appears_while_waiting
)
pr_merge_run "$@"
