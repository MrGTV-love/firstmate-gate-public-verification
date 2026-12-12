#!/usr/bin/env bash
# Teardown foreign-copy and locked own-nested closeout driver tests.
set -u
unset FM_TASKS_AXI_BIN

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"

# A landing check that could not run is not a copy that is not landed: when
# fetching the default branch fails, the copy is refused, never held, so a
# rerun can check again and release a copy that did land.
test_a_foreign_copy_whose_landing_could_not_be_checked_is_not_held() {
  local rc shape real_git
  real_git=$(command -v git)
  for shape in landed unlanded; do
    make_held_case "held-unchecked-$shape"
    if [ "$shape" = unlanded ]; then
      held_foreign_unlanded "$FOREIGN_COPY"
    fi
    printf '#!/usr/bin/env bash\necho "error: simulated forge outage" >&2\nexit 1\n' > "$FOREIGN_CASE/fakebin/gh"
    cat > "$FOREIGN_CASE/fakebin/git" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = -C ] && [ "\${2:-}" = "$FOREIGN_COPY" ] && [ "\${3:-}" = fetch ]; then
  echo "fatal: unable to access 'origin': simulated outage" >&2
  exit 128
fi
exec "$real_git" "\$@"
SH
    chmod +x "$FOREIGN_CASE/fakebin/git"
    held_snapshot "$FOREIGN_CASE" "$FOREIGN_COPY"
    run_foreign_teardown rc
    expect_code 1 "$rc" "held-unchecked-$shape: a copy whose landing could not be checked must refuse the close: $(cat "$FOREIGN_CASE/stderr")"
    assert_grep "error: foreign copy $FOREIGN_COPY stays in pool slot $FOREIGN_SLOT: its landing could not be checked (" \
      "$FOREIGN_CASE/stderr" "held-unchecked-$shape: the refusal did not say the landing could not be checked: $(cat "$FOREIGN_CASE/stderr")"
    assert_no_grep "is not proved landed" "$FOREIGN_CASE/stderr" "held-unchecked-$shape: the refusal calls an unchecked copy not landed"
    assert_grep "contains registered copy $FOREIGN_COPY" "$FOREIGN_CASE/stderr" "held-unchecked-$shape: the refusal changed"
    assert_present "$FOREIGN_CASE/state/task-x1.meta" "held-unchecked-$shape: the task record was removed"
    [ "$(backlog_row_state "$FOREIGN_CASE")" != "done" ] || fail "held-unchecked-$shape: the backlog item was closed by a refused close"
    assert_absent "$FOREIGN_CASE/data/held-foreign-copies.log" "held-unchecked-$shape: a refused close wrote a held-copy record"
    held_assert_untouched "held-unchecked-$shape" "$FOREIGN_CASE" "$FOREIGN_COPY"
    rm -f "$FOREIGN_CASE/fakebin/git"
    add_gh_pr_merged_for_head "$FOREIGN_CASE" "$(git -C "$FOREIGN_CASE/project" rev-parse main)"
    run_foreign_teardown rc
    if [ "$shape" = landed ]; then
      expect_code 0 "$rc" "held-unchecked-$shape: the rerun must release a copy that did land: $(cat "$FOREIGN_CASE/stderr")"
      assert_absent "$FOREIGN_COPY" "held-unchecked-$shape: the rerun did not release the landed copy"
      assert_grep "return --force $FOREIGN_SLOT" "$FOREIGN_CASE/treehouse.log" "held-unchecked-$shape: the rerun did not return the slot"
    else
      expect_code 0 "$rc" "held-unchecked-$shape: the rerun must hold a copy that really is unlanded: $(cat "$FOREIGN_CASE/stderr")"
      held_assert_closed "held-unchecked-$shape"
      assert_equals 1 "$(wc -l < "$FOREIGN_CASE/data/held-foreign-copies.log" | tr -d ' ')" "held-unchecked-$shape: the rerun did not write one record line"
    fi
  done
  pass "a foreign copy whose landing could not be checked is refused with nothing removed and no record line, and a rerun releases a landed copy and holds an unlanded one"
}

# The held notices and the record are written once the task record and the own
# nested copies are gone, so a later failure, here the backlog close, still
# leaves them.
test_a_failure_after_the_point_of_no_return_still_leaves_the_held_notice_and_record() {
  local rc real_axi
  real_axi=$(command -v tasks-axi)
  make_held_case held-after-no-return
  held_foreign_unlanded "$FOREIGN_COPY"
  cat > "$FOREIGN_CASE/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = done ]; then
  echo "error: simulated backlog failure" >&2
  exit 1
fi
exec "$real_axi" "\$@"
SH
  chmod +x "$FOREIGN_CASE/fakebin/tasks-axi"
  held_snapshot "$FOREIGN_CASE" "$FOREIGN_COPY"
  run_foreign_teardown rc
  expect_code 1 "$rc" "held-after-no-return: a failing backlog close must fail the run: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "its backlog item could not be closed atomically" "$FOREIGN_CASE/stderr" \
    "held-after-no-return: the run did not fail at the backlog close: $(cat "$FOREIGN_CASE/stderr")"
  assert_absent "$FOREIGN_CASE/state/task-x1.meta" "held-after-no-return: the task record survived, so the point of no return was not passed"
  assert_grep "held foreign copy $FOREIGN_COPY stays in pool slot $FOREIGN_SLOT: its HEAD " \
    "$FOREIGN_CASE/stdout" "held-after-no-return: the held notice was lost with the later failure"
  assert_equals 1 "$(wc -l < "$FOREIGN_CASE/data/held-foreign-copies.log" | tr -d ' ')" \
    "held-after-no-return: the record does not hold exactly one line"
  held_assert_untouched "held-after-no-return" "$FOREIGN_CASE" "$FOREIGN_COPY"
  pass "a failure after the task record and own copies are gone still leaves the held notice and one record line, and the foreign copy untouched"
}

test_a_forced_close_never_holds_a_foreign_copy() {
  local rc
  make_held_case held-forced
  held_foreign_unlanded "$FOREIGN_COPY"
  held_snapshot "$FOREIGN_CASE" "$FOREIGN_COPY"
  FOREIGN_TEARDOWN_ARGS=(--force --drop-file "$(fm_test_drop_file)")
  run_foreign_teardown rc
  FOREIGN_TEARDOWN_ARGS=()
  expect_code 1 "$rc" "held-forced: --force must not hold a foreign copy: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "contains registered copy $FOREIGN_COPY" "$FOREIGN_CASE/stderr" "held-forced: the refusal is not the custody refusal"
  assert_present "$FOREIGN_CASE/state/task-x1.meta" "held-forced: the task record was removed"
  assert_absent "$FOREIGN_CASE/data/held-foreign-copies.log" "held-forced: a refused close wrote a held-copy record"
  held_assert_untouched held-forced "$FOREIGN_CASE" "$FOREIGN_COPY"
  pass "--force waives nothing: it never holds a foreign copy and still refuses"
}

test_a_slot_with_no_foreign_copy_closes_and_returns_as_before() {
  local rc
  make_held_case held-none
  git -C "$FOREIGN_CASE/project" worktree remove "$FOREIGN_COPY"
  run_foreign_teardown rc
  expect_code 0 "$rc" "held-none: an ordinary landed close must succeed: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "return --force $FOREIGN_SLOT" "$FOREIGN_CASE/treehouse.log" "held-none: the slot was not returned"
  assert_grep "teardown task-x1 complete (window firstmate:fm-task-x1, worktree $FOREIGN_SLOT)" "$FOREIGN_CASE/stdout" \
    "held-none: the ordinary completion line changed"
  assert_no_grep "deferred" "$FOREIGN_CASE/stdout" "held-none: an ordinary close mentions a deferred slot return"
  assert_absent "$FOREIGN_CASE/data/held-foreign-copies.log" "held-none: an ordinary close wrote a held-copy record"
  assert_absent "$FOREIGN_CASE/state/task-x1.meta" "held-none: the task record survived"
  pass "a slot with no foreign copy closes and returns exactly as before and writes no held-copy record"
}

test_foreign_copy_named_by_an_alias_in_an_active_record_is_refused() {
  local rc
  make_foreign_copy_case foreign-alias-lease
  ln -s "$FOREIGN_COPY" "$FOREIGN_CASE/copy-alias"
  fm_write_meta "$FOREIGN_CASE/state/other.meta" "kind=ship" "worktree=$FOREIGN_CASE/copy-alias"
  run_foreign_teardown rc
  expect_code 1 "$rc" "alias-lease: a copy another active record names must be refused: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "task other's active record names it as its worktree" "$FOREIGN_CASE/stderr" \
    "alias-lease: the refusal did not name the owning record"
  assert_grep "contains registered copy $FOREIGN_COPY" "$FOREIGN_CASE/stderr" "alias-lease: the refusal changed"
  assert_foreign_copy_untouched alias-lease
  pass "a foreign copy that another active record names through a symlink alias is refused"
}

test_half_removed_foreign_copy_is_refused_as_before() {
  local rc
  make_foreign_copy_case foreign-half-removed
  rm -f "$FOREIGN_COPY/.git"
  run_foreign_teardown rc
  expect_code 1 "$rc" "half-removed: a registered remnant without its .git must be refused: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "contains registered copy $FOREIGN_COPY" "$FOREIGN_CASE/stderr" "half-removed: the refusal changed"
  assert_present "$FOREIGN_COPY" "half-removed: the remnant was removed"
  assert_absent "$FOREIGN_CASE/closeout.log" "half-removed: the closeout driver ran"
  assert_absent "$FOREIGN_CASE/treehouse.log" "half-removed: the pool slot was returned"
  pass "a half-removed registered foreign copy refuses with the same custody refusal and nothing changes"
}

test_recycled_launcher_pid_does_not_own_a_foreign_copy() {
  local rc pid admin
  sleep 300 &
  pid=$!
  make_foreign_copy_case foreign-recycled-pid "$pid"
  admin=$(git -C "$FOREIGN_COPY" rev-parse --absolute-git-dir)
  # The lock file is older than the process, so the pid cannot be its launcher.
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$admin/locked"
  run_foreign_teardown rc
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$rc" "recycled-pid: a live but recycled launcher pid must not block release: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "$FOREIGN_SLOT|--cleanup-worktree $FOREIGN_COPY --execute-cleanup" "$(cat "$FOREIGN_CASE/closeout.log")" \
    "recycled-pid: the driver was not run once"
  assert_absent "$FOREIGN_COPY" "recycled-pid: the copy survived"
  pass "a live pid that started after the creation lock was written is a recycled pid and does not own the copy"
}

test_live_launcher_keeps_its_foreign_copy() {
  local rc pid
  sleep 300 &
  pid=$!
  sleep 3
  make_foreign_copy_case foreign-live-launcher "$pid"
  run_foreign_teardown rc
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 1 "$rc" "live-launcher: a launcher that predates its lock must keep the copy: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "creation-lock launcher process $pid may still be running" "$FOREIGN_CASE/stderr" \
    "live-launcher: the refusal did not name the launcher"
  assert_grep "human-only-exit: Is launcher $pid, named in the creation lock on $FOREIGN_COPY, still running, and who owns it?" "$FOREIGN_CASE/stderr" \
    "live-launcher: the question did not name the launcher and the lock"
  assert_foreign_copy_untouched live-launcher
  pass "a live launcher that started before its creation lock keeps its foreign copy"
}

# The creation lock names a launcher pid. Teardown itself ends the task's own
# session, so a launcher that is that session, or runs under it, must not hold
# the copy: retire signals the descendant that the cwd sweep cannot reach.
test_task_own_session_as_lock_launcher_does_not_block_release() {
  local rc shape
  for shape in agent child; do
    start_foreign_session_case "foreign-own-$shape" "$shape"
    run_foreign_teardown rc
    kill "$FOREIGN_LAUNCHER" 2>/dev/null && fail "own-$shape: the launcher survived teardown"
    expect_code 0 "$rc" "own-$shape: the task's own session as launcher must not block release: $(cat "$FOREIGN_CASE/stderr")"
    kill -0 "$FOREIGN_AGENT" 2>/dev/null && fail "own-$shape: the task's session survived teardown"
    assert_equals "$FOREIGN_SLOT|--cleanup-worktree $FOREIGN_COPY --execute-cleanup" "$(cat "$FOREIGN_CASE/closeout.log")" \
      "own-$shape: the driver was not run once"
    assert_absent "$FOREIGN_COPY" "own-$shape: the copy survived"
    assert_grep "return --force $FOREIGN_SLOT" "$FOREIGN_CASE/treehouse.log" "own-$shape: the slot was not returned"
    if [ "$shape" = child ]; then
      assert_grep "	TERM	$FOREIGN_LAUNCHER	" "$FOREIGN_CASE/state/task-x1.teardown-processes" \
        "own-$shape: the descendant launcher's signal was not recorded"
    fi
  done
  pass "a lock launcher that is the task's own session, or a descendant the cwd sweep cannot reach, is ended by retire and released with the slot"
}

# A live launcher outside the task's session keeps its copy untouched. One inside
# it that survives the signal and the bounded wait keeps it too, named by pid,
# after the session itself was ended.
test_unrelated_or_stubborn_lock_launcher_keeps_its_foreign_copy() {
  local rc shape
  for shape in unrelated stubborn; do
    start_foreign_session_case "foreign-held-$shape" "$shape"
    run_foreign_teardown rc
    if [ "$shape" = unrelated ]; then
      kill -0 "$FOREIGN_AGENT" 2>/dev/null || fail "held-$shape: a refused teardown stopped the task's session"
    else
      kill -0 "$FOREIGN_AGENT" 2>/dev/null && fail "held-$shape: the task's session survived retire"
      kill -0 "$FOREIGN_LAUNCHER" 2>/dev/null || fail "held-$shape: the launcher did not ignore TERM"
    fi
    kill -KILL "$FOREIGN_LAUNCHER" 2>/dev/null || true
    wait "$FOREIGN_LAUNCHER" 2>/dev/null || true
    expect_code 1 "$rc" "held-$shape: a live launcher must keep the copy: $(cat "$FOREIGN_CASE/stderr")"
    assert_grep "creation-lock launcher process $FOREIGN_LAUNCHER may still be running" "$FOREIGN_CASE/stderr" \
      "held-$shape: the refusal did not name the launcher"
    assert_foreign_copy_untouched "held-$shape"
  done
  pass "a live lock launcher outside the task's session, or one that outlives retire's signal, keeps its foreign copy and is named by pid"
}

test_process_in_foreign_copy_keeps_it() {
  local rc pid
  make_foreign_copy_case foreign-process-inside
  teardown_fixture_start "$FOREIGN_COPY" KILL sleep 300
  pid=$TEARDOWN_FIXTURE_PID
  cat > "$FOREIGN_CASE/fakebin/lsof" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -d cwd "*) if kill -0 $pid 2>/dev/null; then printf 'p%s\nfcwd\nn%s\n' $pid '$FOREIGN_COPY'; fi; exit 0 ;;
esac
exit 1
SH
  run_foreign_teardown rc
  kill -0 "$pid" 2>/dev/null || fail "process-inside: teardown stopped the process running in the foreign copy"
  expect_code 1 "$rc" "process-inside: a copy with a process outside the task running in it must be refused: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "process $pid is running in it" "$FOREIGN_CASE/stderr" "process-inside: the refusal did not name the process"
  assert_grep "human-only-exit: Which task or person owns process $pid, which is running in $FOREIGN_COPY? Stop it or tell me it is yours." "$FOREIGN_CASE/stderr" \
    "process-inside: the question did not name the process"
  assert_grep "contains registered copy $FOREIGN_COPY" "$FOREIGN_CASE/stderr" "process-inside: the refusal changed"
  assert_foreign_copy_untouched process-inside
  pass "a foreign copy with a process outside the task running in it is refused and the process is left alone"
}

# A process running in a foreign copy keeps it unless it is the task's own: here
# it descends from the task's session, whose cwd is the slot. Retire ends it
# before the sweep, which refuses any process inside a nested copy; one that
# ignores TERM keeps the copy and the session, and is named by pid.
test_task_own_process_inside_foreign_copy_is_ended_and_released() {
  local rc shape agent child pidfile i
  # shellcheck disable=SC2016 # perl, not the shell, expands these variables.
  local script='my $child = fork(); if (!$child) { $SIG{TERM} = "IGNORE" if $ARGV[2]; chdir $ARGV[1]; exec "sleep", "300"; } $SIG{CHLD} = "IGNORE"; open my $fh, ">", $ARGV[0]; print $fh $child; close $fh; sleep 300;'
  for shape in own stubborn; do
    make_foreign_copy_case "foreign-incopy-$shape"
    pidfile=$FOREIGN_CASE/child-pid
    teardown_fixture_start "$FOREIGN_SLOT" KILL perl -e "$script" "$pidfile" "$FOREIGN_COPY" "$([ "$shape" = stubborn ] && echo 1 || true)"
    agent=$TEARDOWN_FIXTURE_PID
    fm_test_wait_until --while-alive "$agent" --progress-file "$pidfile" -- test -s "$pidfile" || fail "incopy-$shape: the session's child did not start"
    child=$(cat "$pidfile")
    cat > "$FOREIGN_CASE/fakebin/lsof" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -d cwd "*)
    if kill -0 $agent 2>/dev/null; then printf 'p%s\nfcwd\nn%s\n' $agent '$FOREIGN_SLOT'; fi
    if kill -0 $child 2>/dev/null; then printf 'p%s\nfcwd\nn%s\n' $child '$FOREIGN_COPY'; fi
    exit 0 ;;
esac
exit 1
SH
    run_foreign_teardown rc
    if [ "$shape" = own ]; then
      expect_code 0 "$rc" "incopy-own: the task's own process inside the copy must not block release: $(cat "$FOREIGN_CASE/stderr")"
      kill -0 "$child" 2>/dev/null && fail "incopy-own: the process inside the copy survived teardown"
      kill -0 "$agent" 2>/dev/null && fail "incopy-own: the task's session survived teardown"
      assert_grep "	TERM	$child	" "$FOREIGN_CASE/state/task-x1.teardown-processes" \
        "incopy-own: the signal to the process inside the copy was not recorded"
      assert_absent "$FOREIGN_COPY" "incopy-own: the copy survived"
      assert_grep "return --force $FOREIGN_SLOT" "$FOREIGN_CASE/treehouse.log" "incopy-own: the slot was not returned"
    else
      kill -0 "$child" 2>/dev/null || fail "incopy-stubborn: the process inside the copy did not ignore TERM"
      kill -0 "$agent" 2>/dev/null || fail "incopy-stubborn: the task's session was signalled although the sweep refused"
      kill -KILL "$child" "$agent" 2>/dev/null || true
      expect_code 1 "$rc" "incopy-stubborn: a process that outlives the signal must keep the copy: $(cat "$FOREIGN_CASE/stderr")"
      assert_grep "process $child" "$FOREIGN_CASE/stderr" "incopy-stubborn: the refusal did not name the process"
      assert_foreign_copy_untouched incopy-stubborn
    fi
  done
  pass "a task-own process running inside a foreign copy is ended by retire and the copy is released, and one that outlives the signal keeps the copy by pid"
}

test_two_foreign_copies_are_released_together_or_not_at_all() {
  local rc second
  dead_launcher_pid
  make_foreign_copy_case foreign-two-copies "$FOREIGN_DEAD_PID"
  second=$FOREIGN_SLOT/.claude/worktrees/fc-two
  git -C "$FOREIGN_CASE/project" worktree add -q -b fm/task-x1-v3 "$second" main
  printf 'edit\n' > "$second/untracked.txt"
  run_foreign_teardown rc
  expect_code 1 "$rc" "two-copies: one unprovable copy must refuse the slot: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "contains registered copy $second" "$FOREIGN_CASE/stderr" "two-copies: the refusal did not name the unprovable copy"
  assert_present "$second/untracked.txt" "two-copies: the unprovable copy lost its file"
  assert_foreign_copy_untouched two-copies
  rm -f "$second/untracked.txt"
  run_foreign_teardown rc
  expect_code 0 "$rc" "two-copies: two landed copies must both be released: $(cat "$FOREIGN_CASE/stderr")"
  assert_absent "$FOREIGN_COPY" "two-copies: the locked copy survived"
  assert_absent "$second" "two-copies: the unlocked copy survived"
  assert_equals "$FOREIGN_SLOT|--cleanup-worktree $FOREIGN_COPY --execute-cleanup" "$(cat "$FOREIGN_CASE/closeout.log")" \
    "two-copies: only the locked copy goes through the driver, once"
  assert_grep "removed landed foreign copy $FOREIGN_COPY from pool slot $FOREIGN_SLOT" "$FOREIGN_CASE/stderr" \
    "two-copies: the locked copy's removal was not reported"
  assert_grep "removed landed foreign copy $second from pool slot $FOREIGN_SLOT" "$FOREIGN_CASE/stderr" \
    "two-copies: the unlocked copy's removal was not reported"
  git -C "$FOREIGN_CASE/project" rev-parse --verify --quiet refs/heads/fm/task-x1-v3 >/dev/null \
    || fail "two-copies: the second copy's branch was deleted"
  assert_grep "return --force $FOREIGN_SLOT" "$FOREIGN_CASE/treehouse.log" "two-copies: the slot was not returned"
  pass "a slot's foreign copies are all proved before any is removed, and then all are released"
}

test_foreign_copy_is_released_before_the_project_lock_wait() {
  local rc lock
  dead_launcher_pid
  make_foreign_copy_case foreign-lock-order "$FOREIGN_DEAD_PID"
  lock=$(FM_HOME="$FOREIGN_CASE/home" FM_STATE_OVERRIDE="$FOREIGN_CASE/state" \
    bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$ROOT" "$FOREIGN_CASE/project") \
    || fail "lock-order: cannot resolve the shared Treehouse project lock"
  cat > "$FOREIGN_CASE/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$FOREIGN_CASE/treehouse.log"
case "\${1:-}" in
  return) if [ -d "$lock" ]; then echo held; else echo free; fi >> "$FOREIGN_CASE/return.lock-state" ;;
esac
exit 0
SH
  run_foreign_teardown rc FM_STUB_LOCK="$lock"
  expect_code 0 "$rc" "lock-order: a landed Vernant-locked copy must be released: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "held" "$(cat "$FOREIGN_CASE/return.lock-state" 2>/dev/null || true)" \
    "lock-order: the slot return did not run under the shared project lock, so the probe proves nothing"
  assert_equals "free" "$(cat "$FOREIGN_CASE/closeout.lock-state" 2>/dev/null || true)" \
    "lock-order: the closeout driver ran while the shared project lock was held"
  assert_absent "$FOREIGN_COPY" "lock-order: the copy survived"
  pass "the closeout driver runs before the shared project lock is taken, and the slot return still runs under it"
}

test_closeout_uses_the_slots_default_interpreter() {
  local rc
  dead_launcher_pid
  make_foreign_copy_case foreign-default-python "$FOREIGN_DEAD_PID"
  mkdir -p "$FOREIGN_SLOT/.venv/bin"
  cp "$FOREIGN_CASE/vernant-python" "$FOREIGN_SLOT/.venv/bin/python"
  run_foreign_teardown rc FM_TEARDOWN_VERNANT_PYTHON=
  expect_code 0 "$rc" "default-python: the slot's own interpreter must run the driver: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "$FOREIGN_SLOT|--cleanup-worktree $FOREIGN_COPY --execute-cleanup" "$(cat "$FOREIGN_CASE/closeout.log")" \
    "default-python: the driver was not run once from the slot with the copy and the execute flag"
  assert_absent "$FOREIGN_COPY" "default-python: the copy survived"
  pass "without FM_TEARDOWN_VERNANT_PYTHON the driver runs under the slot's own .venv interpreter"
}

test_missing_closeout_driver_or_interpreter_leaves_the_copy_in_place() {
  local rc shape
  for shape in driver interpreter; do
    dead_launcher_pid
    make_foreign_copy_case "foreign-missing-$shape" "$FOREIGN_DEAD_PID"
    if [ "$shape" = driver ]; then
      rm -f "$FOREIGN_SLOT/scripts/git-stability/closeout_pr.py"
      run_foreign_teardown rc
    else
      run_foreign_teardown rc FM_TEARDOWN_VERNANT_PYTHON="$FOREIGN_CASE/no-such-python"
    fi
    expect_code 1 "$rc" "missing-$shape: a locked copy with no driver to release it must refuse: $(cat "$FOREIGN_CASE/stderr")"
    assert_grep "foreign copy $FOREIGN_COPY stays in pool slot $FOREIGN_SLOT: Vernant's closeout driver" "$FOREIGN_CASE/stderr" \
      "missing-$shape: the proof did not refuse the copy whose driver cannot start"
    assert_grep "is not available, so it cannot be released" "$FOREIGN_CASE/stderr" "missing-$shape: the refusal did not say what was missing"
    assert_foreign_copy_untouched "missing-$shape"
    assert_absent "$FOREIGN_CASE/state/task-x1.teardown-return-pending" "missing-$shape: a return-pending record was written before the refusal"
  done
  pass "a Vernant-locked copy whose closeout driver or interpreter is missing is refused at entry and stays"
}

test_foreign_copy_nested_in_another_is_removed_first() {
  local rc inner
  make_foreign_copy_case foreign-nested-in-foreign
  inner=$FOREIGN_COPY/.claude/worktrees/fc-inner
  git -C "$FOREIGN_CASE/project" worktree add -q -b fm/task-x1-v3 "$inner" main
  run_foreign_teardown rc
  expect_code 0 "$rc" "nested-in-foreign: a copy inside another foreign copy must not block the removal: $(cat "$FOREIGN_CASE/stderr")"
  assert_absent "$inner" "nested-in-foreign: the inner copy survived"
  assert_absent "$FOREIGN_COPY" "nested-in-foreign: the outer copy survived"
  assert_grep "removed landed foreign copy $inner from pool slot $FOREIGN_SLOT" "$FOREIGN_CASE/stderr" \
    "nested-in-foreign: the inner copy's removal was not reported"
  assert_grep "removed landed foreign copy $FOREIGN_COPY from pool slot $FOREIGN_SLOT" "$FOREIGN_CASE/stderr" \
    "nested-in-foreign: the outer copy's removal was not reported"
  assert_grep "return --force $FOREIGN_SLOT" "$FOREIGN_CASE/treehouse.log" "nested-in-foreign: the slot was not returned"
  pass "a foreign copy nested in another foreign copy is removed before the copy that holds it"
}

test_closeout_refusal_and_foreign_locks_leave_the_copy_in_place() {
  local rc shape
  for shape in driver-refuses human-lock; do
    dead_launcher_pid
    make_foreign_copy_case "foreign-$shape" "$FOREIGN_DEAD_PID"
    if [ "$shape" = human-lock ]; then
      git -C "$FOREIGN_CASE/project" worktree unlock "$FOREIGN_COPY"
      git -C "$FOREIGN_CASE/project" worktree lock --reason 'held by a human' "$FOREIGN_COPY"
      run_foreign_teardown rc
      assert_grep "locked by something other than Vernant's creation lock (held by a human)" "$FOREIGN_CASE/stderr" \
        "$shape: the refusal did not name the foreign lock"
    else
      run_foreign_teardown rc FM_STUB_CLOSEOUT=refuse
      assert_grep "Vernant's closeout driver did not release foreign copy $FOREIGN_COPY (exit 3)" "$FOREIGN_CASE/stderr" \
        "$shape: the driver refusal was not reported"
      assert_grep 'stub_refusal' "$FOREIGN_CASE/stderr" "$shape: the driver's reason was not reported"
      assert_present "$FOREIGN_CASE/closeout.log" "$shape: the driver was not asked"
    fi
    expect_code 1 "$rc" "$shape: must refuse: $(cat "$FOREIGN_CASE/stderr")"
    assert_present "$FOREIGN_COPY/.git" "$shape: the copy was removed"
    assert_absent "$FOREIGN_CASE/treehouse.log" "$shape: the pool slot was returned"
    assert_present "$FOREIGN_CASE/state/task-x1.meta" "$shape: the task record was removed"
  done
  pass "a driver refusal or a lock that is not Vernant's leaves the foreign copy, the slot and the record in place"
}

test_locked_own_nested_copy_is_released_by_the_closeout_driver() {
  local rc shape head
  for shape in enclosing reverse; do
    dead_launcher_pid
    make_own_locked_copy_case "own-locked-$shape" "$shape" "$FOREIGN_DEAD_PID"
    head=$(git -C "$FOREIGN_COPY" rev-parse HEAD)
    run_foreign_teardown rc
    expect_code 0 "$rc" "own-locked-$shape: a landed, clean, Vernant-locked own copy must be released: $(cat "$FOREIGN_CASE/stderr")"
    assert_equals "$FOREIGN_SLOT|--cleanup-worktree $FOREIGN_COPY --execute-cleanup" "$(cat "$FOREIGN_CASE/closeout.log")" \
      "own-locked-$shape: the driver was not run once from the slot with the copy and the execute flag"
    assert_absent "$FOREIGN_COPY" "own-locked-$shape: the copy survived"
    git -C "$FOREIGN_CASE/project" worktree list --porcelain | grep -F "worktree $FOREIGN_COPY" >/dev/null \
      && fail "own-locked-$shape: the copy is still registered"
    assert_equals "$head" "$(git -C "$FOREIGN_CASE/project" rev-parse refs/heads/fm/task-x1-v2)" \
      "own-locked-$shape: the copy's branch moved"
    assert_grep "return --force $FOREIGN_SLOT" "$FOREIGN_CASE/treehouse.log" "own-locked-$shape: the slot was not returned"
    assert_absent "$FOREIGN_CASE/state/task-x1.meta" "own-locked-$shape: the task record survived"
    assert_absent "$FOREIGN_CASE/pool/1/.fm-slot-owner" "own-locked-$shape: the slot claim survived the task"
  done
  pass "a landed, clean own nested copy locked by Vernant is released through the closeout driver, removed, and the slot is returned"
}

test_locked_own_nested_copy_with_a_recycled_launcher_pid_is_released() {
  local rc pid admin
  sleep 300 &
  pid=$!
  make_own_locked_copy_case own-locked-recycled enclosing "$pid"
  admin=$(git -C "$FOREIGN_COPY" rev-parse --absolute-git-dir)
  # The lock file is older than the process, so the pid cannot be its launcher.
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$admin/locked"
  run_foreign_teardown rc
  kill -0 "$pid" 2>/dev/null || fail "own-recycled: teardown ended the unrelated process that holds the recycled pid"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$rc" "own-recycled: a live but recycled launcher pid must not block release: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "$FOREIGN_SLOT|--cleanup-worktree $FOREIGN_COPY --execute-cleanup" "$(cat "$FOREIGN_CASE/closeout.log")" \
    "own-recycled: the driver was not run once"
  assert_absent "$FOREIGN_COPY" "own-recycled: the copy survived"
  assert_grep "return --force $FOREIGN_SLOT" "$FOREIGN_CASE/treehouse.log" "own-recycled: the slot was not returned"
  pass "an own copy whose lock names a pid that started after the lock was written is released by the same driver path"
}

test_live_launcher_outside_the_task_keeps_its_locked_own_copy() {
  local rc pid
  sleep 300 &
  pid=$!
  sleep 3
  make_own_locked_copy_case own-locked-live-launcher enclosing "$pid"
  run_foreign_teardown rc
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 1 "$rc" "own-live-launcher: a launcher outside the task that predates its lock must keep the copy: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "creation-lock launcher process $pid may still be running" "$FOREIGN_CASE/stderr" \
    "own-live-launcher: the refusal did not name the launcher"
  assert_own_locked_copy_untouched own-live-launcher
  pass "a live lock launcher outside the task keeps a locked own copy and is named by pid"
}

test_locked_own_nested_copy_that_is_not_proved_is_refused() {
  local rc shape
  for shape in unlanded dirty human-lock; do
    dead_launcher_pid
    make_own_locked_copy_case "own-locked-$shape" enclosing "$FOREIGN_DEAD_PID"
    case "$shape" in
      unlanded)
        printf 'unlanded\n' > "$FOREIGN_COPY/unlanded.txt"
        git -C "$FOREIGN_COPY" add unlanded.txt
        git -C "$FOREIGN_COPY" -c user.email=t@t -c user.name=t commit -qm 'unlanded own work'
        ;;
      dirty)
        printf 'edit\n' > "$FOREIGN_COPY/untracked.txt"
        ;;
      human-lock)
        git -C "$FOREIGN_CASE/project" worktree unlock "$FOREIGN_COPY"
        git -C "$FOREIGN_CASE/project" worktree lock --reason 'held by a human' "$FOREIGN_COPY"
        ;;
    esac
    run_foreign_teardown rc
    expect_code 1 "$rc" "own-locked-$shape: a locked own copy that is not proved must be refused: $(cat "$FOREIGN_CASE/stderr")"
    case "$shape" in
      human-lock)
        assert_grep "locked by something other than Vernant's creation lock (held by a human)" "$FOREIGN_CASE/stderr" \
          "own-locked-$shape: the refusal did not name the foreign lock"
        ;;
      dirty) assert_present "$FOREIGN_COPY/untracked.txt" "own-locked-$shape: the file was lost" ;;
    esac
    assert_own_locked_copy_untouched "own-locked-$shape"
    assert_equals "" "$(git -C "$FOREIGN_CASE/project" for-each-ref 'refs/fm/custody/')" \
      "own-locked-$shape: a custody ref was written for a copy that was refused"
  done
  pass "a locked own copy with unlanded commits, unsaved files, or a lock that is not Vernant's is refused and nothing changes"
}

test_locked_own_nested_copy_with_unique_ignored_file_is_preserved_and_released() {
  local rc exclude preserved hash sums
  dead_launcher_pid
  make_own_locked_copy_case own-locked-ignored enclosing "$FOREIGN_DEAD_PID"
  exclude=$(git -C "$FOREIGN_COPY" rev-parse --path-format=absolute --git-path info/exclude)
  printf 'unique.dat\n' >> "$exclude"
  printf 'only here\n' > "$FOREIGN_COPY/unique.dat"
  run_foreign_teardown rc
  expect_code 0 "$rc" "own-locked-ignored: a unique ignored file must be preserved rather than refuse: $(cat "$FOREIGN_CASE/stderr")"
  assert_absent "$FOREIGN_COPY" "own-locked-ignored: the copy survived"
  assert_grep "return --force $FOREIGN_SLOT" "$FOREIGN_CASE/treehouse.log" "own-locked-ignored: the slot was not returned"
  preserved=$(find "$FOREIGN_CASE/data/task-x1/nested-copy-preserved" -name unique.dat -type f 2>/dev/null | head -n 1)
  [ -n "$preserved" ] || fail "own-locked-ignored: the ignored file was not preserved in the task data directory"
  assert_equals "only here" "$(cat "$preserved")" "own-locked-ignored: the preserved file changed"
  sums="$(dirname "$(dirname "$preserved")")/meta/SHA256SUMS"
  assert_present "$sums" "own-locked-ignored: no SHA-256 manifest was written"
  hash=$(shasum -a 256 "$preserved" | awk '{print $1}')
  assert_grep "$hash  unique.dat" "$sums" "own-locked-ignored: the manifest does not record the preserved content"
  pass "a locked own copy's unique ignored file is preserved with its SHA-256 and the copy is released"
}

test_locked_own_nested_copy_stays_when_a_foreign_copy_is_refused() {
  local rc second
  dead_launcher_pid
  make_own_locked_copy_case own-locked-foreign-refused enclosing "$FOREIGN_DEAD_PID"
  second=$FOREIGN_SLOT/.claude/worktrees/fc-two
  git -C "$FOREIGN_CASE/project" worktree add -q -b fm/other-lane "$second" main
  fm_write_meta "$FOREIGN_CASE/state/other.meta" "kind=ship" "worktree=$second"
  run_foreign_teardown rc
  expect_code 1 "$rc" "own-foreign-refused: a foreign copy another record owns must refuse the slot: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "task other's active record names it as its worktree" "$FOREIGN_CASE/stderr" \
    "own-foreign-refused: the refusal did not name the owning record"
  assert_grep "contains registered copy $second" "$FOREIGN_CASE/stderr" "own-foreign-refused: the refusal changed"
  assert_present "$second/.git" "own-foreign-refused: the foreign copy was removed"
  assert_own_locked_copy_untouched own-foreign-refused
  pass "a foreign copy that is still refused keeps the locked own copy, the slot and the record in place"
}

test_locked_own_nested_copy_is_released_before_the_project_lock_wait() {
  local rc lock
  dead_launcher_pid
  make_own_locked_copy_case own-lock-order enclosing "$FOREIGN_DEAD_PID"
  lock=$(FM_HOME="$FOREIGN_CASE/home" FM_STATE_OVERRIDE="$FOREIGN_CASE/state" \
    bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$ROOT" "$FOREIGN_CASE/project") \
    || fail "own-lock-order: cannot resolve the shared Treehouse project lock"
  cat > "$FOREIGN_CASE/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$FOREIGN_CASE/treehouse.log"
case "\${1:-}" in
  return) if [ -d "$lock" ]; then echo held; else echo free; fi >> "$FOREIGN_CASE/return.lock-state" ;;
esac
exit 0
SH
  run_foreign_teardown rc FM_STUB_LOCK="$lock"
  expect_code 0 "$rc" "own-lock-order: a landed Vernant-locked own copy must be released: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "held" "$(cat "$FOREIGN_CASE/return.lock-state" 2>/dev/null || true)" \
    "own-lock-order: the slot return did not run under the shared project lock, so the probe proves nothing"
  assert_equals "free" "$(cat "$FOREIGN_CASE/closeout.lock-state" 2>/dev/null || true)" \
    "own-lock-order: the closeout driver ran while the shared project lock was held"
  assert_absent "$FOREIGN_COPY" "own-lock-order: the copy survived"
  pass "the closeout driver releases a locked own copy before the shared project lock is taken, and the slot return still runs under it"
}

test_closeout_refusal_reports_tail_and_preserves_complete_output() {
  local rc ownership length n output_file line log
  for ownership in foreign own; do
    for length in long short; do
      dead_launcher_pid
      if [ "$ownership" = own ]; then
        make_own_locked_copy_case "closeout-output-$ownership-$length" enclosing "$FOREIGN_DEAD_PID"
      else
        make_foreign_copy_case "closeout-output-$ownership-$length" "$FOREIGN_DEAD_PID"
      fi
      if [ "$length" = long ]; then
        printf '.env warning: leading diagnostic must not hide the refusal\n' > "$FOREIGN_CASE/driver-output"
        for n in $(seq 1 40); do
          printf 'warning %s: %0100d\n' "$n" 0 >> "$FOREIGN_CASE/driver-output"
        done
      else
        printf 'short closeout diagnostic\n' > "$FOREIGN_CASE/driver-output"
      fi
      printf 'actual refusal after warnings\n\n' >> "$FOREIGN_CASE/driver-output"
      cp "$FOREIGN_CASE/driver-output" "$FOREIGN_CASE/expected-output"
      printf '%s\n' '{"allowed": false, "reason": "stub_refusal"}' >> "$FOREIGN_CASE/expected-output"
      run_foreign_teardown rc FM_STUB_CLOSEOUT=refuse FM_STUB_CLOSEOUT_OUTPUT="$FOREIGN_CASE/driver-output"
      expect_code 1 "$rc" "$ownership-$length: driver refusal must retain teardown's exit code"
      assert_grep '(exit 3)' "$FOREIGN_CASE/stderr" "$ownership-$length: driver exit code was lost"
      assert_grep 'actual refusal after warnings' "$FOREIGN_CASE/stderr" "$ownership-$length: warning hid the real refusal"
      if [ "$length" = long ]; then
        assert_no_grep '.env warning: leading diagnostic' "$FOREIGN_CASE/stderr" "$ownership-$length: refusal printed the head instead of the tail"
      else
        assert_grep 'short closeout diagnostic' "$FOREIGN_CASE/stderr" "$ownership-$length: short output was truncated"
      fi
      output_file=
      while IFS= read -r line; do
        case "$line" in *'full output: '*) output_file=${line##*full output: } ;; esac
      done < "$FOREIGN_CASE/stderr"
      case "$output_file" in
        "$FOREIGN_CASE/data/task-x1/"*) ;;
        *) fail "$ownership-$length: refusal did not name output in the task's data directory" ;;
      esac
      assert_present "$output_file" "$ownership-$length: named output file is missing"
      cmp -s "$FOREIGN_CASE/expected-output" "$output_file" || fail "$ownership-$length: saved output is not byte-identical to the driver's complete output"
      assert_present "$FOREIGN_COPY/.git" "$ownership-$length: refusal removed the copy"
      assert_present "$FOREIGN_CASE/state/task-x1.meta" "$ownership-$length: refusal removed the task record"
      assert_absent "$FOREIGN_CASE/treehouse.log" "$ownership-$length: refusal returned the slot"
    done
    dead_launcher_pid
    if [ "$ownership" = own ]; then
      make_own_locked_copy_case "closeout-output-$ownership-success" enclosing "$FOREIGN_DEAD_PID"
    else
      make_foreign_copy_case "closeout-output-$ownership-success" "$FOREIGN_DEAD_PID"
    fi
    printf 'successful closeout diagnostic\n' > "$FOREIGN_CASE/driver-output"
    run_foreign_teardown rc FM_STUB_CLOSEOUT_OUTPUT="$FOREIGN_CASE/driver-output"
    expect_code 0 "$rc" "$ownership: successful closeout must still succeed"
    assert_no_grep 'successful closeout diagnostic' "$FOREIGN_CASE/stderr" "$ownership: successful driver output was printed"
    assert_no_grep 'full output:' "$FOREIGN_CASE/stderr" "$ownership: successful closeout printed a refusal log"
    for log in "$FOREIGN_CASE/data/task-x1"/vernant-closeout.*; do
      assert_absent "$log" "$ownership: successful closeout left a durable output file"
    done
  done
  pass 'own and foreign closeout refusals show the tail and save byte-identical full output; short output stays complete and successful output stays silent without a durable log'
}

test_closeout_driver_refusal_leaves_a_locked_own_copy_and_its_records() {
  local rc shape
  for shape in enclosing reverse; do
    dead_launcher_pid
    make_own_locked_copy_case "own-driver-refuses-$shape" "$shape" "$FOREIGN_DEAD_PID"
    run_foreign_teardown rc FM_STUB_CLOSEOUT=refuse
    expect_code 1 "$rc" "own-driver-refuses-$shape: a driver refusal must refuse the teardown: $(cat "$FOREIGN_CASE/stderr")"
    assert_grep "Vernant's closeout driver did not release own nested copy $FOREIGN_COPY (exit 3)" "$FOREIGN_CASE/stderr" \
      "own-driver-refuses-$shape: the driver refusal was not reported"
    assert_grep 'stub_refusal' "$FOREIGN_CASE/stderr" "own-driver-refuses-$shape: the driver's reason was not reported"
    assert_present "$FOREIGN_CASE/closeout.log" "own-driver-refuses-$shape: the driver was not asked"
    assert_present "$FOREIGN_COPY/.git" "own-driver-refuses-$shape: the copy was removed"
    git -C "$FOREIGN_CASE/project" worktree list --porcelain | grep -F "worktree $FOREIGN_COPY" >/dev/null \
      || fail "own-driver-refuses-$shape: the copy is no longer registered"
    git -C "$FOREIGN_CASE/project" worktree list --porcelain | grep -A4 -F "worktree $FOREIGN_COPY" | grep -q '^locked' \
      || fail "own-driver-refuses-$shape: the copy is no longer locked"
    assert_absent "$FOREIGN_CASE/treehouse.log" "own-driver-refuses-$shape: the pool slot was returned"
    assert_present "$FOREIGN_CASE/state/task-x1.meta" "own-driver-refuses-$shape: the task record was removed"
    cmp -s "$FOREIGN_CASE/treehouse-state.before" "$FOREIGN_CASE/pool/treehouse-state.json" \
      || fail "own-driver-refuses-$shape: Treehouse's lease record changed"
    cmp -s "$FOREIGN_CASE/slot-owner.before" "$FOREIGN_CASE/pool/1/.fm-slot-owner" \
      || fail "own-driver-refuses-$shape: the slot claim changed"
  done
  pass "a closeout driver refusal leaves a locked own copy, the slot claim, the lease and the task record in place"
}


# --- Kept own copies (bin/fm-teardown-nested-lib.sh "Kept own copies") -----------------------
#
# When Vernant's closeout driver keeps an own nested copy (exit 3 with
# cleanup_ignored_payload_archived_tree_retained), teardown runs no destructive step on it and
# only (a) proves it landed and clean, (b) proves its unique ignored files saved (the driver's
# verified archive and the task's preserve), (c) writes one record with the driver's answer and
# (d) closes when (a) and (b) hold. The helper-level cases below call the library functions
# directly in a scratch directory (a scratch Git repository stands for the copy) with the
# driver, the creation lock and the landed-work test as controlled stand-ins; the cases after
# them run bin/fm-teardown.sh on the teardown fixture.

teardown_test_cases=(
test_a_foreign_copy_whose_landing_could_not_be_checked_is_not_held
test_a_failure_after_the_point_of_no_return_still_leaves_the_held_notice_and_record
test_a_forced_close_never_holds_a_foreign_copy
test_a_slot_with_no_foreign_copy_closes_and_returns_as_before
test_foreign_copy_named_by_an_alias_in_an_active_record_is_refused
test_half_removed_foreign_copy_is_refused_as_before
test_recycled_launcher_pid_does_not_own_a_foreign_copy
test_live_launcher_keeps_its_foreign_copy
test_task_own_session_as_lock_launcher_does_not_block_release
test_unrelated_or_stubborn_lock_launcher_keeps_its_foreign_copy
test_process_in_foreign_copy_keeps_it
test_task_own_process_inside_foreign_copy_is_ended_and_released
test_two_foreign_copies_are_released_together_or_not_at_all
test_foreign_copy_nested_in_another_is_removed_first
test_foreign_copy_is_released_before_the_project_lock_wait
test_closeout_uses_the_slots_default_interpreter
test_missing_closeout_driver_or_interpreter_leaves_the_copy_in_place
test_closeout_refusal_and_foreign_locks_leave_the_copy_in_place
test_locked_own_nested_copy_is_released_by_the_closeout_driver
test_locked_own_nested_copy_with_a_recycled_launcher_pid_is_released
test_live_launcher_outside_the_task_keeps_its_locked_own_copy
test_locked_own_nested_copy_that_is_not_proved_is_refused
test_locked_own_nested_copy_with_unique_ignored_file_is_preserved_and_released
test_locked_own_nested_copy_stays_when_a_foreign_copy_is_refused
test_locked_own_nested_copy_is_released_before_the_project_lock_wait
test_closeout_refusal_reports_tail_and_preserves_complete_output
test_closeout_driver_refusal_leaves_a_locked_own_copy_and_its_records
)

set -e
fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
