#!/usr/bin/env bash
# Refuse-before-signal cases for bin/fm-teardown.sh, split from
# tests/fm-teardown-cleanup.test.sh and tests/fm-teardown-pool.test.sh: a grace
# child that left its parent, an in-copy no-mistakes launch agent no record
# proves the task's, nested-copy retire supports that expire, and the
# pool, retained-copy and secondmate cases whose proofs are now decided before
# any close. Shared fixtures: tests/fm-teardown-helpers.sh and
# tests/fm-teardown-ownership-helpers.sh.
# Usage: bash tests/fm-teardown-reaper-refusals.test.sh [test_function_name ...]

set -u

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"
# shellcheck source=tests/fm-teardown-ownership-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-ownership-helpers.sh"

test_forced_secondmate_teardown_holds_descendant_lifecycle_locks() {
  local case_dir home lock ready release holder_pid rc child
  case_dir=$(make_case descendant-locks)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_tmux_children "$case_dir"
  home="$case_dir/secondmate-home"
  : > "$case_dir/kill.log"
  : > "$case_dir/treehouse.log"
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$case_dir/pane-rows" ]; then cat "$case_dir/pane-rows"; elif [ -f "$case_dir/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$case_dir/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
printf '%s\n' "\$*" >> "$case_dir/kill.log"
exit 0
SH
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux" "$case_dir/fakebin/treehouse"

  lock="$home/state/.control-child-b.lock"
  ready="$case_dir/lock-ready"
  release="$case_dir/lock-release"
  ROOT="$ROOT" LOCK="$lock" READY="$ready" RELEASE="$release" \
    HOME_STATE="$home/state" OWNER_PID="$$" bash -c '
    export FM_STATE_OVERRIDE="$HOME_STATE"
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$LOCK" || exit 1
    : > "$READY"
    while [ ! -e "$RELEASE" ] && kill -0 "$OWNER_PID" 2>/dev/null; do sleep 0.1; done
    fm_lock_release "$LOCK"
  ' &
  holder_pid=$!
  fm_test_wait_until --while-alive "$holder_pid" -- test -e "$ready" \
    || fail "descendant-locks: the contending lifecycle action never acquired its lock"

  rc=0
  run_teardown "$case_dir" --force --drop-file "$(fm_test_drop_file)" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if [ "$rc" -eq 0 ]; then
    : > "$release"
    wait "$holder_pid" 2>/dev/null || true
    fail "descendant-locks: forced teardown ignored a descendant lifecycle lock"
  fi
  assert_grep "descendant task child-b has a lifecycle action in flight" "$case_dir/stderr" \
    "descendant-locks: refusal did not name the contended descendant"
  [ ! -e "$home/state/.control-child-a.lock" ] \
    && [ ! -e "$home/state/.meta-child-a.lock" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal leaked earlier descendant locks"; }
  [ ! -s "$case_dir/kill.log" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal killed an endpoint"; }
  [ ! -s "$case_dir/treehouse.log" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal returned a worktree"; }
  [ -e "$case_dir/state/task-x1.meta" ] && [ -d "$home" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal removed parent state"; }
  for child in child-a child-b; do
    [ -e "$home/state/$child.meta" ] && [ -d "$case_dir/$child-wt" ] \
      || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal removed $child state or worktree"; }
  done

  : > "$release"
  wait "$holder_pid" 2>/dev/null || true
  rc=0
  run_teardown "$case_dir" --force --drop-file "$(fm_test_drop_file)" > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" || rc=$?
  expect_code 0 "$rc" "descendant-locks: uncontended retry should complete"
  [ ! -e "$case_dir/state/task-x1.meta" ] && [ ! -d "$home" ] \
    || fail "descendant-locks: uncontended retry retained retired task state"
  [ -s "$case_dir/kill.log" ] && [ -s "$case_dir/treehouse.log" ] \
    || fail "descendant-locks: uncontended retry did not perform endpoint and worktree cleanup"
  pass "forced secondmate teardown holds every descendant lifecycle and metadata lock"
}

test_process_spawned_during_grace_after_its_parent_exits_is_refused() {
  local case_dir rc pid child_file child_pid="" parent_survived=0 child_survived=0
  case_dir=$(make_case grace-spawn-refusal)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  child_file="$case_dir/child.pid"

  teardown_fixture_start "$case_dir/wt" HUP perl -e "$(cat <<'PERL'
      use POSIX qw(SIG_BLOCK SIG_SETMASK SIGTERM SIGHUP SIGINT SIGQUIT);
      require $ENV{FM_TEARDOWN_FIXTURE_HELPERS};
      my ($file, $ready) = @ARGV;
      my ($child, $leave_child);
      END {
        if (defined $child && $child > 0 && !$leave_child) {
          kill "KILL", $child;
          waitpid($child, 0);
        }
      }
      $SIG{HUP} = sub {
        exit 0;
      };
      $SIG{TERM} = sub {
        return if defined $child;
        my $old = POSIX::SigSet->new;
        my $blocked = POSIX::SigSet->new(SIGTERM, SIGHUP, SIGINT, SIGQUIT);
        POSIX::sigprocmask(SIG_BLOCK, $blocked, $old) or die "block signals";
        $child = fork();
        die "fork" unless defined $child;
        if (!$child) {
          $SIG{TERM} = $SIG{HUP} = $SIG{INT} = $SIG{QUIT} = "DEFAULT";
          POSIX::sigprocmask(SIG_SETMASK, $old) or die "restore signals";
          exec "sleep", "300"; die "exec";
        }
        fixture_track($child);
        open my $fh, ">", $file or die "open";
        print {$fh} "$child\n";
        close $fh or die "close";
        POSIX::sigprocmask(SIG_SETMASK, $old) or die "restore signals";
        $leave_child = 1;
        exit 0;
      };
      open my $fh, ">", $ready or die "ready"; close $fh;
      sleep 300;
PERL
    )" "$child_file" "$case_dir/ready"
  pid=$TEARDOWN_FIXTURE_PID
  fm_test_wait_until --while-alive "$pid" -- test -e "$case_dir/ready" || fail "grace-spawn-refusal: parent not ready"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if [ -f "$child_file" ]; then child_pid=$(cat "$child_file"); fi
  if [ -n "$child_pid" ] && kill -0 "$child_pid" 2>/dev/null; then
    child_survived=1
    teardown_fixture_stop "$child_pid"
  fi
  if kill -0 "$pid" 2>/dev/null; then
    parent_survived=1
    teardown_fixture_stop "$pid"
  fi
  # The parent exited after forking, so the child's group holds no live process
  # proved the task's: a group id can be reused once its proved members are gone,
  # so the child is unproven and the later pass refuses without signalling it.
  expect_code 1 "$rc" "grace-spawn-refusal: teardown must refuse the child it can no longer prove"
  assert_present "$child_file" "grace-spawn-refusal: TERM handler did not spawn a child"
  [ "$child_survived" -eq 1 ] || fail "grace-spawn-refusal: the unproven child was signalled"
  [ "$parent_survived" -eq 0 ] || fail "grace-spawn-refusal: original process survived"
  ownership_assert_unsignalled "$case_dir" "$child_pid" grace-spawn-refusal
  grep -Eq "REFUSED: process $child_pid .*nothing proves it belongs to task-x1" "$case_dir/stderr" \
    || fail "grace-spawn-refusal: the refusal did not name the child: $(tail -3 "$case_dir/stderr")"
  pass "a child spawned during grace whose proved parent then exits is refused unsignalled on the later pass"
}

# The incident: a worker's private no-mistakes home ran as a launchd agent whose
# daemon held a directory inside the task copy. A root inside the copy does not
# prove the task created the agent (an independently managed service could have
# it), and no record names the agents a task created, so teardown refuses before
# any bootout or signal and leaves the agent, its plist and its daemon running.
test_in_copy_nm_launch_agent_refuses_without_a_creation_record() {
  local case_dir rc pid label shared_state
  case_dir=$(make_case private-nm-agent)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  add_fake_launchctl "$case_dir"
  shared_state="$case_dir/shared-daemon-state"
  printf '%s\n' running > "$shared_state"
  mkdir -p "$case_dir/wt/.no-mistakes/h"
  teardown_fixture_start "$case_dir/wt/.no-mistakes/h" KILL sleep 300
  pid=$TEARDOWN_FIXTURE_PID
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "private-nm-agent: setup daemon did not start"
  label="$NM_AGENT_PREFIX.3baa54c9"
  add_nm_launch_agent "$case_dir" 3baa54c9 "$(cd "$case_dir/wt" && pwd -P)/.no-mistakes/h" "$pid"

  rc=0
  FM_FAKE_NM_SHARED_DAEMON_STATE="$shared_state" FM_LAUNCH_AGENTS_DIR="$case_dir/launchagents" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  kill -0 "$pid" 2>/dev/null || fail "private-nm-agent: teardown signalled the agent's daemon"
  teardown_fixture_stop "$pid"
  expect_code 1 "$rc" "private-nm-agent: teardown must refuse an in-copy agent no record proves the task's"
  assert_no_grep "bootout" "$case_dir/launchctl-calls" "private-nm-agent: teardown booted out an unproven agent"
  assert_present "$case_dir/launchctl-loaded/$label" "private-nm-agent: the agent was unloaded"
  assert_present "$case_dir/launchagents/$label.plist" "private-nm-agent: the plist was moved"
  assert_absent "$case_dir/data/task-x1/launchagent-backup" "private-nm-agent: something was archived"
  assert_present "$case_dir/wt" "private-nm-agent: the copy was removed"
  assert_present "$case_dir/state/task-x1.meta" "private-nm-agent: the task record was removed"
  grep -Eq "REFUSED: no-mistakes launch agent $label .*no record of task-x1 proves the task created it" "$case_dir/stderr" \
    || fail "private-nm-agent: the refusal did not name the agent: $(tail -3 "$case_dir/stderr")"
  [ "$(cat "$shared_state")" = running ] || fail "private-nm-agent: teardown stopped the shared daemon"
  pass "an in-copy no-mistakes launch agent no record proves the task's refuses teardown with nothing booted out, archived or signalled"
}

test_in_copy_nm_launch_agent_equivalent_roots_refuse() {
  local spelling case_dir wt root pid label rc
  for spelling in dot separators parent symlink; do
    case_dir=$(make_case "private-nm-agent-$spelling")
    write_meta "$case_dir" no-mistakes ship
    land_shippable_commit "$case_dir"
    add_fake_launchctl "$case_dir"
    wt=$(cd "$case_dir/wt" && pwd -P)
    mkdir -p "$wt/.no-mistakes/h" "$wt/.no-mistakes/staging"
    ln -s "$wt/.no-mistakes/h" "$case_dir/private-home"
    case "$spelling" in
      dot) root="$wt/./.no-mistakes/h" ;;
      separators) root="$wt//.no-mistakes//h/" ;;
      parent) root="$wt/.no-mistakes/staging/../h" ;;
      symlink) root="$case_dir/private-home" ;;
    esac
    teardown_fixture_start "$wt/.no-mistakes/h" KILL sleep 300
    pid=$TEARDOWN_FIXTURE_PID
    label="$NM_AGENT_PREFIX.3baa54c9"
    add_nm_launch_agent "$case_dir" 3baa54c9 "$root" "$pid"

    rc=0
    FM_LAUNCH_AGENTS_DIR="$case_dir/launchagents" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    kill -0 "$pid" 2>/dev/null || fail "private-nm-agent-$spelling: the agent's daemon was signalled"
    teardown_fixture_stop "$pid"
    expect_code 1 "$rc" "private-nm-agent-$spelling: teardown must refuse"
    assert_present "$case_dir/launchctl-loaded/$label" "private-nm-agent-$spelling: the agent was unloaded"
    assert_present "$case_dir/launchagents/$label.plist" "private-nm-agent-$spelling: the plist was moved"
    assert_present "$case_dir/state/task-x1.meta" "private-nm-agent-$spelling: the task record was removed"
  done
  pass "every equivalent spelling of an in-copy agent root is recognized and refuses with the agent left loaded"
}

# --force does not make an unproven in-copy agent the task's.
test_in_copy_nm_launch_agent_refuses_even_with_force() {
  local case_dir rc pid label
  case_dir=$(make_case private-nm-agent-forced)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  add_fake_launchctl "$case_dir"
  mkdir -p "$case_dir/wt/.no-mistakes/h"
  teardown_fixture_start "$case_dir/wt/.no-mistakes/h" KILL sleep 300
  pid=$TEARDOWN_FIXTURE_PID
  sleep 0.3
  label="$NM_AGENT_PREFIX.3baa54c9"
  add_nm_launch_agent "$case_dir" 3baa54c9 "$(cd "$case_dir/wt" && pwd -P)/.no-mistakes/h" "$pid"

  rc=0
  FM_LAUNCH_AGENTS_DIR="$case_dir/launchagents" \
    run_teardown "$case_dir" --force --drop-file "$(fm_test_drop_file)" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  kill -0 "$pid" 2>/dev/null || { teardown_fixture_stop "$pid"; fail "private-nm-agent-forced: process was signalled around an unproven agent"; }
  teardown_fixture_stop "$pid"
  expect_code 1 "$rc" "private-nm-agent-forced: forced teardown must still refuse"
  assert_no_grep "bootout" "$case_dir/launchctl-calls" "private-nm-agent-forced: the agent was booted out"
  assert_present "$case_dir/launchagents/$label.plist" "private-nm-agent-forced: plist removed"
  assert_present "$case_dir/state/task-x1.meta" "private-nm-agent-forced: task record removed"
  assert_present "$case_dir/wt" "private-nm-agent-forced: task copy removed"
  pass "a forced teardown still refuses an in-copy agent no record proves the task's"
}

# A symlinked plist is read through its target: one whose agent is rooted in
# the copy refuses like any in-copy agent, and one whose target cannot be read
# or parsed refuses too, never skipped silently. Nothing is booted out or moved.
test_symlinked_nm_launch_agent_plist_is_judged_through_its_target() {
  local shape case_dir rc label wt
  for shape in in-copy mismatched dangling; do
    case_dir=$(make_case "symlinked-nm-agent-$shape")
    write_meta "$case_dir" no-mistakes ship
    land_shippable_commit "$case_dir"
    add_fake_launchctl "$case_dir"
    wt=$(cd "$case_dir/wt" && pwd -P)
    label="$NM_AGENT_PREFIX.5e11a1ed"
    mkdir -p "$case_dir/launchagents" "$case_dir/plist-store"
    if [ "$shape" = in-copy ] || [ "$shape" = mismatched ]; then
      add_nm_launch_agent "$case_dir" 5e11a1ed "$wt/.no-mistakes/h"
      mv "$case_dir/launchagents/$label.plist" "$case_dir/plist-store/$label.plist"
      # The mismatched link's name names another label than its target's.
      [ "$shape" = in-copy ] || label="$NM_AGENT_PREFIX.0dd0babe"
      ln -s "$case_dir/plist-store/$NM_AGENT_PREFIX.5e11a1ed.plist" "$case_dir/launchagents/$label.plist"
      : > "$case_dir/launchctl-loaded/$NM_AGENT_PREFIX.5e11a1ed"
    else
      ln -s "$case_dir/plist-store/missing.plist" "$case_dir/launchagents/$label.plist"
    fi
    rc=0
    FM_LAUNCH_AGENTS_DIR="$case_dir/launchagents" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "symlinked-nm-agent-$shape: teardown must refuse: $(tail -3 "$case_dir/stderr")"
    [ -L "$case_dir/launchagents/$label.plist" ] || fail "symlinked-nm-agent-$shape: the symlinked plist was moved"
    assert_no_grep bootout "$case_dir/launchctl-calls" "symlinked-nm-agent-$shape: an agent was booted out"
    assert_absent "$case_dir/data/task-x1/launchagent-backup" "symlinked-nm-agent-$shape: something was archived"
    assert_present "$case_dir/state/task-x1.meta" "symlinked-nm-agent-$shape: the task record was removed"
    if [ "$shape" != dangling ]; then
      assert_present "$case_dir/launchctl-loaded/$NM_AGENT_PREFIX.5e11a1ed" "symlinked-nm-agent-$shape: the agent was unloaded"
      grep -Eq "REFUSED: no-mistakes launch agent $NM_AGENT_PREFIX.5e11a1ed .*no record of task-x1 proves the task created it" "$case_dir/stderr" \
        || fail "symlinked-nm-agent-$shape: the refusal did not name the agent: $(tail -3 "$case_dir/stderr")"
    else
      assert_grep "REFUSED: no-mistakes launch agent plist $case_dir/launchagents/$label.plist is a symbolic link to $case_dir/plist-store/missing.plist whose target cannot be read or parsed" "$case_dir/stderr" \
        "symlinked-nm-agent-dangling: the refusal did not name the link and its target"
      assert_grep "Repair or remove the link $case_dir/launchagents/$label.plist, then rerun teardown." "$case_dir/stderr" \
        "symlinked-nm-agent-dangling: the refusal did not say to repair or remove that link"
    fi
  done
  pass "a symlinked plist is judged through its target: rooted in the copy or unreadable, it refuses with nothing booted out or moved"
}

# A plist with no loaded service is no more proven than a loaded one: moving it
# would break its owner's service at next login, so it refuses too.
test_in_copy_nm_launch_agent_not_loaded_refuses() {
  local case_dir rc label wt root hash=0
  case_dir=$(make_case private-nm-agent-unloaded)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  add_fake_launchctl "$case_dir"
  wt=$(cd "$case_dir/wt" && pwd -P)
  for root in "$wt/.no-mistakes/h" "$wt/./.no-mistakes/h" "$wt//.no-mistakes//h/" \
    "$wt/missing/../.no-mistakes/h" "$wt/missing/./h" "$wt/missing/h/.." "$wt/."; do
    hash=$((hash + 1))
    add_nm_launch_agent "$case_dir" "$hash" "$root"
  done

  rc=0
  FM_LAUNCH_AGENTS_DIR="$case_dir/launchagents" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "private-nm-agent-unloaded: teardown must refuse"
  for hash in 1 2 3 4 5 6 7; do
    label="$NM_AGENT_PREFIX.$hash"
    assert_present "$case_dir/launchagents/$label.plist" "private-nm-agent-unloaded: plist moved"
  done
  assert_absent "$case_dir/data/task-x1/launchagent-backup" "private-nm-agent-unloaded: a plist was archived"
  pass "an in-copy plist with no loaded service refuses with every plist left installed"
}

test_an_ordinary_close_never_turns_into_a_held_close_during_the_project_lock_wait() {
  local rc lock holder actor late actor_rc
  make_own_locked_copy_case route-flip-wait enclosing
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$FOREIGN_CASE/state/task-x1.meta"
  add_gh_pr_merged_for_head "$FOREIGN_CASE" "$(git -C "$FOREIGN_CASE/project" rev-parse main)"
  seed_backlog_in_flight "$FOREIGN_CASE"
  lock=$(FM_HOME="$FOREIGN_CASE/home" FM_STATE_OVERRIDE="$FOREIGN_CASE/state" \
    bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$ROOT" "$FOREIGN_CASE/project") \
    || fail "route-flip-wait: cannot resolve the shared Treehouse project lock"
  late=$FOREIGN_SLOT/.claude/worktrees/fc-late
  cat > "$FOREIGN_CASE/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$FOREIGN_CASE/pane-rows" ]; then cat "$FOREIGN_CASE/pane-rows"; elif [ -f "$FOREIGN_CASE/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$FOREIGN_CASE/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$FOREIGN_CASE/pane-rows" ]; then cut -d'|' -f1 "$FOREIGN_CASE/pane-rows" | sort -u; elif [ -f "$FOREIGN_CASE/pane-pid" ]; then echo fm-task-x1; fi ;; esac
case "\${1:-}" in
  kill-window)
    : > "$FOREIGN_CASE/closing"
    until [ -f "$FOREIGN_CASE/project-held" ]; do sleep 0.05; done
    ;;
esac
exit 0
SH
  chmod +x "$FOREIGN_CASE/fakebin/tmux"
  (
    run_foreign_teardown actor_rc FM_PROJECT_LOCK_POLL_SECS=0.05
    printf '%s' "$actor_rc" > "$FOREIGN_CASE/actor.rc"
  ) &
  actor=$!
  fm_test_wait_until --while-alive "$actor" -- test -f "$FOREIGN_CASE/closing" \
    || { kill "$actor" 2>/dev/null || true; fail "route-flip-wait: teardown did not reach the endpoint close: $(cat "$FOREIGN_CASE/stderr")"; }
  hold_project_lock_until_release "$FOREIGN_CASE" "$lock" &
  holder=$!
  fm_test_wait_until --while-alive "$actor" -- tickets_at_least "$lock" 1 || {
    : > "$FOREIGN_CASE/release"; wait "$holder" || true; wait "$actor" || true
    fail "route-flip-wait: teardown exited instead of waiting for the project lock: $(cat "$FOREIGN_CASE/stderr")"
  }
  git -C "$FOREIGN_CASE/project" worktree add -q -b fm/late-lane "$late" main
  held_ignored_file "$late"
  held_snapshot "$FOREIGN_CASE" "$late"
  : > "$FOREIGN_CASE/release"
  wait "$holder" || fail "route-flip-wait: the project lock holder could not release"
  wait "$actor" || true
  rc=$(cat "$FOREIGN_CASE/actor.rc")
  expect_code 1 "$rc" "route-flip-wait: a foreign copy that appeared during the wait must stop the close: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "a foreign copy in pool slot $FOREIGN_SLOT changed since the slot was proved, so the slot is not returned" "$FOREIGN_CASE/stderr" \
    "route-flip-wait: the refusal did not say the route changed"
  assert_present "$FOREIGN_COPY" "route-flip-wait: the own nested copy was removed before the refusal"
  assert_present "$FOREIGN_CASE/state/task-x1.meta" "route-flip-wait: the task record was removed"
  assert_absent "$FOREIGN_CASE/data/held-foreign-copies.log" "route-flip-wait: a refused close wrote a held-copy record"
  git -C "$FOREIGN_CASE/project" rev-parse --verify --quiet refs/heads/fm/task-x1-v2 >/dev/null \
    || fail "route-flip-wait: the own copy's branch was deleted"
  held_assert_untouched route-flip-wait "$FOREIGN_CASE" "$late"
  assert_present "$late/unique.dat" "route-flip-wait: the late foreign copy's unique file is gone"
  pass "an ordinary close whose slot gains a copy holding unique ignored files during the project-lock wait refuses with nothing removed"
}

# A cwd at the slot root does not make a process teardown's own for the nested
# copy rule either: a detached daemon there, descended from no task process, is
# not an ownership anchor, so its child, the copy's lock launcher, is never
# signalled, and the daemon is refused by Fix 2 rather than reaped.
test_a_detached_process_at_the_slot_root_does_not_make_its_child_teardowns_own() {
  local rc
  start_foreign_session_case foreign-detached-anchor detached
  run_foreign_teardown rc
  kill -0 "$FOREIGN_LAUNCHER" 2>/dev/null || fail "detached-anchor: the daemon's child launcher was signalled"
  kill -0 "$FOREIGN_AGENT" 2>/dev/null || fail "detached-anchor: the detached daemon at the slot root was signalled"
  expect_code 1 "$rc" "detached-anchor: teardown must refuse: $(tail -3 "$FOREIGN_CASE/stderr")"
  [ ! -f "$FOREIGN_CASE/state/task-x1.teardown-processes" ] \
    || assert_no_grep "	TERM	$FOREIGN_LAUNCHER	" "$FOREIGN_CASE/state/task-x1.teardown-processes" \
      "detached-anchor: teardown audited a signal for the daemon's child"
  assert_foreign_copy_untouched detached-anchor
  teardown_fixture_stop "$FOREIGN_LAUNCHER"
  teardown_fixture_stop "$FOREIGN_AGENT"
  pass "a detached daemon at the slot root is no ownership anchor: its child launcher is not signalled and the copy is kept"
}

# Every scan decides before the first signal: with an unproven daemon at the
# slot root beside a proved process whose child is the nested copy's lock
# launcher, teardown refuses with nothing signalled, the proved launcher
# included.
test_a_mixed_slot_refuses_before_signalling_the_proved_nested_launcher() {
  local rc
  start_foreign_session_case foreign-mixed-anchor child
  ownership_detached "$FOREIGN_SLOT" setsid
  cat > "$FOREIGN_CASE/fakebin/lsof" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -d cwd "*)
    if kill -0 $FOREIGN_AGENT 2>/dev/null; then printf 'p%s\nfcwd\nn%s\n' $FOREIGN_AGENT '$FOREIGN_SLOT'; fi
    if kill -0 $OWN_DETACHED_PID 2>/dev/null; then printf 'p%s\nfcwd\nn%s\n' $OWN_DETACHED_PID '$FOREIGN_SLOT'; fi
    exit 0 ;;
esac
exit 1
SH
  run_foreign_teardown rc
  kill -0 "$OWN_DETACHED_PID" 2>/dev/null || fail "mixed-anchor: the unproven daemon was signalled"
  kill -0 "$FOREIGN_LAUNCHER" 2>/dev/null || fail "mixed-anchor: the proved launcher was signalled before the refusal"
  kill -0 "$FOREIGN_AGENT" 2>/dev/null || fail "mixed-anchor: the proved session was signalled before the refusal"
  expect_code 1 "$rc" "mixed-anchor: teardown must refuse: $(tail -3 "$FOREIGN_CASE/stderr")"
  [ ! -f "$FOREIGN_CASE/state/task-x1.teardown-processes" ] \
    || fail "mixed-anchor: teardown audited a signal: $(cat "$FOREIGN_CASE/state/task-x1.teardown-processes")"
  grep -Eq "REFUSED: process $OWN_DETACHED_PID .*nothing proves it belongs to task-x1" "$FOREIGN_CASE/stderr" \
    || fail "mixed-anchor: the refusal did not name the daemon: $(tail -3 "$FOREIGN_CASE/stderr")"
  assert_foreign_copy_untouched mixed-anchor
  teardown_fixture_stop "$OWN_DETACHED_PID"
  kill "$FOREIGN_LAUNCHER" 2>/dev/null || true
  pass "an unproven daemon at the slot root beside a proved nested launcher refuses with nothing signalled"
}

# The nested retire step rechecks, right before each signal, the support its
# target's ownership rests on: it counts only as a chain-proved record whose pid
# still has the recorded birth identity, read live, or as a support this same
# step signalled under that pid and birth identity. Two supports fail and the
# queued descendant D is never signalled, nothing further is, and the step
# refuses:
#   group    A shares a process group with chain-proved M but was never itself
#            chain-proved (M, queued first on its own proof, is signalled);
#   reused   A's record in TASK_OWNED names a birth identity its pid no longer
#            has, as when the support exited and its pid was reused.
# One holds:
#   exited   A is chain-proved and queued first: the step's own signal ends it,
#            so when D's turn comes the live read fails, but A is the support
#            the step itself signalled, so D is signalled too and nothing refuses.
test_nested_retire_stops_when_a_support_proof_expires() {
  local tmp m a d rc _ shape first
  for shape in group reused exited; do
    tmp=$(fm_test_tmproot "nested-support-$shape")
    mkdir -p "$tmp/state" "$tmp/copy"
    # M is detached (reparented to init, so its exit is reaped at once) and leads
    # group G; its child A stays in G.
    # shellcheck disable=SC2016 # perl, not the shell, expands these variables.
    perl -MPOSIX -e '
      my ($out) = @ARGV;
      my $first = fork(); die "fork" unless defined $first;
      if ($first) { waitpid($first, 0); exit 0; }
      my $second = fork(); die "fork" unless defined $second;
      POSIX::_exit(0) if $second;
      setpgrp(0, 0) or die "setpgrp";
      open STDIN, "<", "/dev/null"; open STDOUT, ">", "/dev/null"; open STDERR, ">", "/dev/null";
      $SIG{CHLD} = "IGNORE";
      my $a = fork(); die "fork" unless defined $a;
      if (!$a) { exec "sleep", "300"; }
      open my $fh, ">", "$out.tmp" or die "open"; print {$fh} "$$ $a\n"; close $fh; rename "$out.tmp", $out or die "rename";
      sleep 300 while 1;' "$tmp/ma.pid"
    fm_test_wait_until --progress-file "$tmp/ma.pid" -- test -s "$tmp/ma.pid" || fail "support-$shape: setup did not start"
    read -r m a < "$tmp/ma.pid" || fail "support-$shape: setup did not start"
    teardown_fixture_track "$m" KILL
    teardown_fixture_track "$a" KILL
    teardown_fixture_start "$tmp/copy" KILL sleep 300
    d=$TEARDOWN_FIXTURE_PID
    sleep 0.3
    python3 -I - "$ROOT/bin/fm-teardown.sh" "$tmp/reaper.sh" <<'PY' || fail "support-$shape: the reaper functions could not be extracted"
import pathlib, sys
source = pathlib.Path(sys.argv[1]).read_text()
start = source.index("pids_with_cwd_under() {")
end = source.index("\n}\n", source.index("reap_task_worktree_processes() {", start)) + 3
pathlib.Path(sys.argv[2]).write_text(source[start:end])
PY
    rc=0
    SHAPE=$shape TAB=$'\t' TMPX=$tmp ROOT=$ROOT M=$m A=$a D=$d bash -c '
  set +e
  for l in fm-tasks-axi-lib fm-backlog-transition-lib fm-task-copy-lib fm-lock-lib fm-refuse-lib fm-teardown-nested-lib; do . "$ROOT/bin/$l.sh" || exit 9; done
  STATE=$TMPX/state ID=support-expiry
  . "$TMPX/reaper.sh"
  mid=$(task_process_identity "$M") && aid=$(task_process_identity "$A") && did=$(task_process_identity "$D") || exit 8
  case "$SHAPE" in
    group)
      TASK_OWNED=("$M""$TAB""$mid")
      first=$M firstid=$mid
      ;;
    reused)
      aid="lstart=Thu Jan  1 00:00:00 1970"
      TASK_OWNED=("$M""$TAB""$mid" "$A""$TAB""$aid")
      first=$M firstid=$mid
      ;;
    exited)
      TASK_OWNED=("$A""$TAB""$aid")
      first=$A firstid=$aid
      ;;
  esac
  # first is queued on its own proof; D rests on A.
  TEARDOWN_FOREIGN_PROCS=("$first""$TAB""$firstid""$TAB""$TMPX/copy""$TAB""$first""$TAB""$firstid" "$D""$TAB""$did""$TAB""$TMPX/copy""$TAB""$A""$TAB""$aid")
  # The ancestry proof before the first signal is not under test here.
  teardown_pid_is_task_own() { return 0; }
  # Signal delivery is made synchronous for the first target, so its exit lands
  # before the next target is judged, deterministically.
  kill() {
    builtin kill "$@"
    if [ "${2:-}" = "$first" ]; then
      while builtin kill -0 "$first" 2>/dev/null; do sleep 0.05; done
    fi
  }
  teardown_foreign_procs_retire
  ' > "$tmp/stdout" 2> "$tmp/stderr" || rc=$?
    first=$m
    [ "$shape" != exited ] || first=$a
    ownership_wait_dead "$first" || fail "support-$shape: the first target, whose own proof held, was not signalled: $(cat "$tmp/stderr")"
    assert_grep $'\tTERM\t'"$first"$'\t' "$tmp/state/support-expiry.teardown-processes" "support-$shape: the first target's signal was not audited"
    if [ "$shape" = exited ]; then
      ownership_wait_dead "$d" || fail "support-exited: D was not signalled although its support was the step's own target: $(cat "$tmp/stderr")"
      expect_code 0 "$rc" "support-exited: the retire step must complete: $(cat "$tmp/stderr")"
      assert_grep $'\tTERM\t'"$d"$'\t' "$tmp/state/support-expiry.teardown-processes" "support-exited: D's signal was not audited"
      assert_no_grep "REFUSED" "$tmp/stderr" "support-exited: the step refused after its own signal ended the support"
    else
      ownership_alive "$d" || fail "support-$shape: D was signalled although its support no longer proved anything"
      expect_code 1 "$rc" "support-$shape: the retire step must refuse: $(cat "$tmp/stderr")"
      grep -Eq "REFUSED: the proof that process $d .*rested on process $a, whose ownership proof has expired; signalling nothing further" "$tmp/stderr" \
        || fail "support-$shape: the refusal did not name the unproven support: $(cat "$tmp/stderr")"
    fi
    teardown_fixture_stop "$d"
    teardown_fixture_stop "$a"
    teardown_fixture_stop "$m"
  done
  pass "a queued nested process is not signalled when its support is only a shared group or carries a reused pid's stale identity, and is signalled when the step's own signal ended its support"
}

# Reassignment releases the claimant's copy from judgement, not the stale
# task's own delivery: with no merged PR and an unlanded own branch it refuses.
test_reassigned_slot_unlanded_task_refuses() {
  local case_dir slot head rc=0
  case_dir=$(make_case reassigned-unlanded-task)
  wt_commit_file "$case_dir" undelivered.txt 'unlanded task work' 'undelivered task'
  mkdir -p "$case_dir/pool/1" "$case_dir/primary-home/state"
  slot="$case_dir/pool/1/project"
  git -C "$case_dir/project" worktree move "$case_dir/wt" "$slot"
  git -C "$slot" checkout -q -b fm/live-task main
  printf 'claimant untracked work\n' > "$slot/scratch.txt"
  printf '{"worktrees":[{"name":"1","path":"%s","leased":false}]}\n' "$slot" \
    > "$case_dir/pool/treehouse-state.json"
  printf 'task=live-task\nhome=%s\n' "$case_dir/primary-home" > "$case_dir/pool/1/.fm-slot-owner"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
    "worktree=$slot" "project=$case_dir/project" "kind=ship" \
    "mode=no-mistakes" "branch=fm/task-x1" "spawn_gen=unfinished"
  fm_write_meta "$case_dir/state/live-task.meta" \
    "window=firstmate:fm-live-task" "endpoint_task_id=live-task" \
    "worktree=$slot" "project=$case_dir/project" "kind=ship" "spawn_gen=live"
  printf 'unfinished task\n' > "$case_dir/state/task-x1.status"
  cp "$case_dir/state/task-x1.meta" "$case_dir/task-meta.before"
  cp "$case_dir/pool/1/.fm-slot-owner" "$case_dir/claim.before"
  git -C "$case_dir/project" for-each-ref --format='%(refname) %(objectname)' > "$case_dir/refs.before"
  head=$(git -C "$slot" rev-parse HEAD)
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$case_dir/pane-rows" ]; then cat "$case_dir/pane-rows"; elif [ -f "$case_dir/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$case_dir/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
printf '%s\n' "\$*" >> "$case_dir/endpoint.log"
exit 0
SH
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "an unlanded task must not retire just because its slot was reassigned"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "REFUSED: task task-x1's recorded copy $slot was reassigned to task live-task" "$case_dir/stderr" 'refusal did not name the reassigned slot'
  assert_grep 'its own branch fm/task-x1 is not proved landed' "$case_dir/stderr" 'refusal lost its delivery proof boundary'
  cmp -s "$case_dir/task-meta.before" "$case_dir/state/task-x1.meta" || fail 'unlanded task metadata changed'
  [ -f "$case_dir/state/task-x1.status" ] || fail 'unlanded task status was removed'
  assert_absent "$case_dir/endpoint.log" 'refused teardown touched an endpoint'
  assert_absent "$case_dir/treehouse.log" 'refused teardown administered the pool'
  cmp -s "$case_dir/claim.before" "$case_dir/pool/1/.fm-slot-owner" || fail 'claimant slot claim changed'
  [ "$head" = "$(git -C "$slot" rev-parse HEAD)" ] || fail 'claimant HEAD changed'
  git -C "$case_dir/project" for-each-ref --format='%(refname) %(objectname)' | cmp -s - "$case_dir/refs.before" || fail 'refs changed'
  assert_grep 'claimant untracked work' "$slot/scratch.txt" 'claimant untracked work changed'
  pass 'a task on a reassigned slot with no merged PR and an unlanded own branch refuses and keeps its records'
}

# The re-run matrix: a refusal at each phase of the nested slot return, then a
# plain re-run (no --force, no captain words) that finishes. Whatever the phase,
# the task record is never deleted while the enclosing slot is unproved and
# still claimed, and the nested copy is removed only once its phase is reached.
#   prove      the slot has uncommitted work before anything starts
#   retire     a launch agent is rooted in the slot (no record proves it the task's)
#   pre-remove a proved worker process writes late work in the slot on SIGTERM
#   pre-copy   the same, but in the nested copy itself
#   return     the nested copy is gone and treehouse refuses the return
test_nested_rerun_matrix_refusal_at_each_phase() {
  local case_dir rc phase label pid late_file ready_file i
  for phase in prove retire pre-remove pre-copy return; do
    label="nested-matrix-$phase"
    make_nested_slot_case "$label" enclosing .claude/worktrees/x
    case_dir=$NESTED_CASE
    pid=
    case "$phase" in
      prove) printf 'slot scratch\n' > "$NESTED_SLOT/scratch.txt" ;;
      retire)
        add_fake_launchctl "$case_dir"
        mkdir -p "$NESTED_SLOT/.claude/nm/h"
        teardown_fixture_start "$NESTED_SLOT/.claude/nm/h" KILL sleep 300
        pid=$TEARDOWN_FIXTURE_PID
        sleep 0.3
        add_nm_launch_agent "$case_dir" "7a11e0retire" "$NESTED_SLOT/.claude/nm/h" "$pid"
        ;;
      pre-remove|pre-copy)
        late_file="$NESTED_SLOT/late.txt"
        [ "$phase" = pre-remove ] || late_file="$NESTED_COPY/late.txt"
        ready_file="$case_dir/late-trap.ready"
        teardown_fixture_start "$NESTED_COPY" TERM bash -c \
          'child=; trap "printf \"late work\\n\" > \"$1\"; [ -z \"\$child\" ] || kill \"\$child\" 2>/dev/null || true; exit 0" TERM; sleep 300 & child=$!; : > "$2"; wait "$child"' \
          _ "$late_file" "$ready_file"
        pid=$TEARDOWN_FIXTURE_PID
        i=0
        while [ ! -e "$ready_file" ] && [ "$i" -lt 100 ]; do
          sleep 0.05
          i=$((i + 1))
        done
        [ -e "$ready_file" ] || fail "$label: late-work fixture never armed its TERM trap"
        ;;
      return)
        fail_switch_treehouse "$case_dir"
        : > "$case_dir/fail-return"
        ;;
    esac
    rc=0
    case "$phase" in
      retire)
        FM_HOME="$case_dir/home" FM_LAUNCH_AGENTS_DIR="$case_dir/launchagents" \
          run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        ;;
      *)
        FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        ;;
    esac
    expect_code 1 "$rc" "$label: the first teardown must refuse: $(cat "$case_dir/stderr")"
    assert_present "$case_dir/state/task-x1.meta" "$label: the refusal deleted the task record"
    assert_present "$case_dir/pool/1/.fm-slot-owner" "$label: the refusal dropped the slot claim"
    case "$phase" in
      prove|retire|pre-remove|pre-copy)
        assert_present "$NESTED_COPY" "$label: the nested copy was removed before its phase"
        [ ! -e "$case_dir/treehouse.log" ] || fail "$label: the slot was returned"
        ;;
      return)
        assert_absent "$NESTED_COPY" "$label: the nested copy was not removed before the return failed"
        [ ! -e "$case_dir/treehouse.log" ] || fail "$label: the failed return was logged as done"
        ;;
    esac
    case "$phase" in
      prove)
        assert_grep "claimed pool slot $NESTED_SLOT" "$case_dir/stderr" "$label: the refusal did not name the slot"
        git -C "$NESTED_SLOT" add scratch.txt
        git -C "$NESTED_SLOT" -c user.email=t@t -c user.name=t commit -qm "slot scratch"
        git -C "$NESTED_SLOT" push -q origin HEAD:main
        ;;
      retire)
        assert_grep "REFUSED: no-mistakes launch agent $NM_AGENT_PREFIX.7a11e0retire" "$case_dir/stderr" "$label: the refusal did not name the in-slot agent"
        assert_no_grep bootout "$case_dir/launchctl-calls" "$label: the unproven agent was booted out"
        # Its owner unloads it and moves its plist aside, then re-runs.
        rm -f "$case_dir/launchagents/$NM_AGENT_PREFIX.7a11e0retire.plist" "$case_dir/launchctl-loaded/$NM_AGENT_PREFIX.7a11e0retire"
        teardown_fixture_stop "$pid"
        pid=
        ;;
      pre-remove)
        assert_grep "claimed pool slot $NESTED_SLOT" "$case_dir/stderr" "$label: the refusal did not name the slot"
        assert_present "$NESTED_SLOT/late.txt" "$label: the refusal removed the slot's late work"
        git -C "$NESTED_SLOT" add late.txt
        git -C "$NESTED_SLOT" -c user.email=t@t -c user.name=t commit -qm "late slot work"
        git -C "$NESTED_SLOT" push -q origin HEAD:main
        ;;
      pre-copy)
        assert_grep "worktree $NESTED_COPY has uncommitted changes" "$case_dir/stderr" \
          "$label: the refusal did not name the nested copy's work"
        assert_present "$NESTED_COPY/late.txt" "$label: the refusal changed the nested copy"
        rm -f "$NESTED_COPY/late.txt"
        ;;
      return) rm -f "$case_dir/fail-return" ;;
    esac
    rc=0
    FM_HOME="$case_dir/home" FM_LAUNCH_AGENTS_DIR="$case_dir/launchagents" \
      run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
    [ -z "$pid" ] || teardown_fixture_stop "$pid"
    expect_code 0 "$rc" "$label: a plain re-run must finish: $(cat "$case_dir/stderr2")"
    assert_grep "return --force $NESTED_SLOT" "$case_dir/treehouse.log" "$label: the re-run did not return the slot"
    assert_absent "$case_dir/pool/1/.fm-slot-owner" "$label: the slot claim survived the task"
    assert_absent "$case_dir/state/task-x1.meta" "$label: the task record was not removed"
    assert_absent "$NESTED_COPY" "$label: the nested copy survived the task"
  done
  pass "a refusal at the slot proof, the retire step, either proof before removal or the return is safe to re-run with a plain teardown"
}

CASES=(
test_forced_secondmate_teardown_holds_descendant_lifecycle_locks
test_process_spawned_during_grace_after_its_parent_exits_is_refused
test_an_ordinary_close_never_turns_into_a_held_close_during_the_project_lock_wait
test_a_detached_process_at_the_slot_root_does_not_make_its_child_teardowns_own
test_a_mixed_slot_refuses_before_signalling_the_proved_nested_launcher
test_nested_retire_stops_when_a_support_proof_expires
test_in_copy_nm_launch_agent_refuses_without_a_creation_record
test_in_copy_nm_launch_agent_equivalent_roots_refuse
test_in_copy_nm_launch_agent_refuses_even_with_force
test_in_copy_nm_launch_agent_not_loaded_refuses
test_symlinked_nm_launch_agent_plist_is_judged_through_its_target
test_reassigned_slot_unlanded_task_refuses
test_nested_rerun_matrix_refusal_at_each_phase
)

# Every case here ran with errexit on in the original combined run.
errexit_restored=false
fm_test_before_case() {
  if [ "$errexit_restored" = false ] && [ "$1" = test_forced_secondmate_teardown_holds_descendant_lifecycle_locks ]; then
    set -e
    errexit_restored=true
  fi
}
fm_test_run_cases "${CASES[@]}" -- "$@"
