#!/usr/bin/env bash
# Process-reaper ownership proofs for bin/fm-teardown.sh, split from
# tests/fm-teardown-cleanup.test.sh: a process at a task root is signalled only
# when it is proved the task's (the validated endpoint pane shell, its
# descendant by parent chain, or a descendant of a proved process), and the
# endpoint window is decided before any close. A shared daemon, an orphan or a
# recycled group that nothing proves is left running and teardown refuses.
# Shared fixtures: tests/fm-teardown-helpers.sh and
# tests/fm-teardown-ownership-helpers.sh.
# Usage: bash tests/fm-teardown-reaper-ownership.test.sh [test_function_name ...]

set -u

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"
# shellcheck source=tests/fm-teardown-ownership-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-ownership-helpers.sh"

# Case 1 of the ownership plan (the 2026-11-26 incident's shape): a detached,
# session-leading process at the copy root that descends from no task process
# survives teardown, and the copy and the task stay.
test_teardown_spares_a_detached_daemon_at_the_copy_root() {
  local case_dir rc pid
  case_dir=$(make_case ownership-detached-daemon)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  ownership_pane "$case_dir"
  ownership_detached "$case_dir/wt" setsid
  pid=$OWN_DETACHED_PID
  ownership_alive "$pid" || fail "detached-daemon: setup daemon did not start"
  if ownership_descends_from "$pid" "$OWN_PANE_PID" || ownership_descends_from "$pid" "$$"; then
    fail "detached-daemon: setup daemon descends from the pane or the runner (ppid $("$REAL_PS_FOR_TEST" -o ppid= -p "$pid"))"
  fi
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  ownership_alive "$pid" || fail "detached-daemon: teardown killed a process it could not prove was the task's"
  expect_code 1 "$rc" "detached-daemon: teardown must refuse while an unproven process holds the copy root"
  assert_present "$case_dir/wt" "detached-daemon: teardown removed the copy"
  assert_present "$case_dir/state/task-x1.meta" "detached-daemon: teardown removed the task record"
  ownership_assert_unsignalled "$case_dir" "$pid" detached-daemon
  grep -Eq "REFUSED: process $pid .*nothing proves it belongs to task-x1" "$case_dir/stderr" \
    || fail "detached-daemon: the refusal did not name the process: $(tail -3 "$case_dir/stderr")"
  "$REAL_PS_FOR_TEST" -ww -o command= -p "$pid" | grep -F -- "$OWN_CANARY" >/dev/null \
    || fail "detached-daemon: the setup daemon does not carry the secret canary in its arguments"
  assert_no_grep "$OWN_CANARY" "$case_dir/stderr" "detached-daemon: the refusal printed the daemon's arguments"
  assert_no_grep "$OWN_CANARY" "$case_dir/stdout" "detached-daemon: teardown printed the daemon's arguments"
  teardown_fixture_stop "$pid"
  pass "a detached daemon at the copy root that descends from no task process survives teardown, which refuses and keeps the copy without printing its arguments"
}

# Case 2: a leaked child of the task's pane, with its cwd at the copy root, is
# still reaped, and the copy goes.
test_teardown_reaps_a_leaked_child_of_the_task_pane() {
  local case_dir rc pid cmdline digest
  case_dir=$(make_case ownership-pane-child)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  ownership_pane "$case_dir" "$case_dir/wt"
  pid=$OWN_LEAK_PID
  ownership_descends_from "$pid" "$OWN_PANE_PID" || fail "pane-child: setup leak is not the pane's child"
  cmdline=$("$REAL_PS_FOR_TEST" -ww -o command= -p "$pid") || fail "pane-child: the leak's command line cannot be read"
  case "$cmdline" in *"$OWN_CANARY"*) ;; *) fail "pane-child: the leak's command line lacks the canary: $cmdline" ;; esac
  digest=$(printf '%s' "$cmdline" | shasum -a 256 | awk '{print $1}')
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "pane-child: teardown must succeed: $(cat "$case_dir/stderr")"
  ownership_wait_dead "$pid" || fail "pane-child: the task's leaked child survived teardown"
  assert_grep $'\tTERM\t'"$pid"$'\t' "$case_dir/state/task-x1.teardown-processes" \
    "pane-child: the leaked child's signal was not audited"
  assert_grep $'\tTERM\t'"$pid"$'\t' "$case_dir/state/task-x1.teardown-processes" \
    "pane-child: no TERM row for the leak"
  awk -F '\t' -v p="$pid" -v d="cmdline-sha256=$digest" '$2 == "TERM" && $3 == p && $5 == "perl" && $9 == d { found = 1 } END { exit !found }' \
    "$case_dir/state/task-x1.teardown-processes" \
    || fail "pane-child: the audit row does not hold executable perl and the SHA-256 of the leak's known command line ($digest): $(cat "$case_dir/state/task-x1.teardown-processes")"
  assert_no_grep "$OWN_CANARY" "$case_dir/state/task-x1.teardown-processes" \
    "pane-child: the audit recorded the leak's raw arguments"
  assert_no_grep "$OWN_CANARY" "$case_dir/stderr" "pane-child: teardown printed the leak's arguments"
  # The stub treehouse removes nothing; the real-binary suite observes the copy go.
  assert_absent "$case_dir/state/task-x1.meta" "pane-child: the task did not close"
  ownership_alive "$OWN_PANE_PID" || fail "pane-child: teardown signalled the pane shell, whose cwd is not a root"
  pass "a leaked child of the task's pane at the copy root is reaped and the task closes"
}

# Case 3 (fault control): with the old cwd-only verdict injected into the case's
# own copy of bin/, case 1's survival assertion fails for the expected reason -
# the detached daemon is audited and killed.
test_teardown_ownership_fault_control_kills_the_detached_daemon() {
  local case_dir rc pid
  case_dir=$(make_case ownership-fault-control)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  ownership_fault_bin "$case_dir"
  ownership_pane "$case_dir"
  ownership_detached "$case_dir/wt" setsid
  pid=$OWN_DETACHED_PID
  ownership_alive "$pid" || fail "fault-control: setup daemon did not start"
  rc=0
  TEARDOWN=$OWN_FAULT_TEARDOWN run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if ownership_alive "$pid"; then
    teardown_fixture_stop "$pid"
    fail "fault-control: the injected cwd-only verdict did not falsify case 1's survival assertion: $(tail -5 "$case_dir/stderr")"
  fi
  assert_grep $'\tTERM\t'"$pid"$'\t' "$case_dir/state/task-x1.teardown-processes" \
    "fault-control: the daemon died without the cwd-only reap's audited TERM"
  pass "the old cwd-only verdict, injected only into the case's copy, kills the detached daemon, so case 1 discriminates"
}

# A mixed copy refuses before any signal: neither the task's own leak nor the
# unproven daemon beside it is signalled.
test_teardown_mixed_copy_signals_nothing() {
  local case_dir rc leak daemon
  case_dir=$(make_case ownership-mixed)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  ownership_pane "$case_dir" "$case_dir/wt"
  leak=$OWN_LEAK_PID
  ownership_detached "$case_dir/wt" setsid
  daemon=$OWN_DETACHED_PID
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  ownership_alive "$daemon" || fail "mixed: the unproven daemon was killed"
  ownership_alive "$leak" || fail "mixed: the task's leak was signalled although teardown refused"
  expect_code 1 "$rc" "mixed: teardown must refuse"
  assert_present "$case_dir/wt" "mixed: the copy was removed"
  ownership_assert_unsignalled "$case_dir" "$daemon" mixed
  ownership_assert_unsignalled "$case_dir" "$leak" mixed
  teardown_fixture_stop "$daemon"
  teardown_fixture_stop "$leak"
  pass "a copy holding both the task's leak and an unproven daemon refuses before signalling either"
}

# The anchor's absent, forged and dead states prove nothing: a process at the
# root refuses unsignalled. A quiet copy needs no anchor and still closes.
test_teardown_without_a_provable_pane_refuses_a_root_process() {
  local case_dir rc pid state dead
  for state in absent forged dead; do
    case_dir=$(make_case "ownership-anchor-$state")
    write_meta "$case_dir" no-mistakes ship
    land_shippable_commit "$case_dir"
    case "$state" in
      absent) rm -f "$case_dir/pane-pid" ;;
      forged) printf '12x\n' > "$case_dir/pane-pid" ;;
      dead)
        sleep 300 &
        dead=$!
        kill "$dead"; wait "$dead" 2>/dev/null || true
        printf '%s\n' "$dead" > "$case_dir/pane-pid"
        ;;
    esac
    teardown_fixture_start "$case_dir/wt" KILL sleep 300
    pid=$TEARDOWN_FIXTURE_PID
    sleep 0.3
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    ownership_alive "$pid" || fail "anchor-$state: teardown killed a process with no provable pane"
    expect_code 1 "$rc" "anchor-$state: teardown must refuse"
    assert_present "$case_dir/wt" "anchor-$state: the copy was removed"
    ownership_assert_unsignalled "$case_dir" "$pid" "anchor-$state"
    # An absent pane proves nothing, so the process refuses; a forged or dead
    # pane shell is an unreadable endpoint, refused before any close.
    if [ "$state" = absent ]; then
      grep -Eq "REFUSED: process $pid .*no single live pane shell could be read" "$case_dir/stderr" \
        || fail "anchor-$state: the refusal did not say the pane could not be proved: $(tail -3 "$case_dir/stderr")"
    else
      grep -Eq "REFUSED: the endpoint firstmate:fm-task-x1 of task task-x1 cannot be closed safely: .*cannot be read" "$case_dir/stderr" \
        || fail "anchor-$state: the refusal did not say the endpoint cannot be read: $(tail -3 "$case_dir/stderr")"
    fi
    teardown_fixture_stop "$pid"
  done
  case_dir=$(make_case ownership-anchor-quiet)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  rm -f "$case_dir/pane-pid"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "anchor-quiet: a copy nobody holds must close without a pane: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "anchor-quiet: the quiet task did not close"
  pass "an absent, forged or dead pane proves nothing, so a root process refuses unsignalled, while a quiet copy still closes"
}

# A backend with no pane-shell reader (here zellij) can prove no process at a
# task root: the agent still running there refuses unsignalled, and the reason
# names the backend and says to stop that agent and rerun, never that the
# endpoint is absent.
test_teardown_noshell_backend_names_the_backend_when_a_root_process_refuses() {
  local case_dir rc pid
  case_dir=$(make_case ownership-noshell-zellij)
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=zs:3" \
    "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=no-mistakes" \
    "backend=zellij" \
    "zellij_session=zs" \
    "zellij_tab_id=1" \
    "zellij_pane_id=3" \
    "spawn_gen=teardown-test-task-x1"
  land_shippable_commit "$case_dir"
  ownership_detached "$case_dir/wt" setsid
  pid=$OWN_DETACHED_PID
  ownership_alive "$pid" || fail "noshell-zellij: setup agent did not start"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  ownership_alive "$pid" || fail "noshell-zellij: teardown signalled a process no pane could prove"
  expect_code 1 "$rc" "noshell-zellij: teardown must refuse: $(tail -3 "$case_dir/stderr")"
  assert_present "$case_dir/wt" "noshell-zellij: the copy was removed"
  assert_present "$case_dir/state/task-x1.meta" "noshell-zellij: the task record was removed"
  ownership_assert_unsignalled "$case_dir" "$pid" noshell-zellij
  grep -Eq "REFUSED: process $pid .*nothing proves it belongs to task-x1: the zellij backend has no pane-shell reader, so no process can be proved to descend from the pane of the task's endpoint [^ ]+; stop that agent and rerun teardown" "$case_dir/stderr" \
    || fail "noshell-zellij: the refusal did not name the backend and the remedy: $(tail -3 "$case_dir/stderr")"
  assert_no_grep "it is absent" "$case_dir/stderr" "noshell-zellij: the refusal called the endpoint absent"
  teardown_fixture_stop "$pid"
  pass "a backend with no pane-shell reader refuses a root process unsignalled, naming the backend and telling the operator to stop that agent and rerun"
}

# A process proved through the pane keeps its proof after the reap ends the
# shell it descended from: a TERM-ignoring leak in a process group of its own,
# whose parent shell (also at the root) dies in the same pass, is still
# force-killed on its retained pid and birth identity alone.
test_teardown_proof_survives_the_parent_the_reap_ends() {
  local case_dir rc shell leak i
  case_dir=$(make_case ownership-parent-ended)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  # The pane's child shell sits at the root and starts a TERM-ignoring leak there.
  rm -f "$case_dir/leak.pid"
  # shellcheck disable=SC2016 # perl, not the shell, expands these variables.
  teardown_fixture_start "$case_dir" KILL perl -e '
    my ($wt, $out) = @ARGV;
    $SIG{CHLD} = "IGNORE";
    my $shell = fork(); die "fork" unless defined $shell;
    if (!$shell) {
      chdir $wt or die "chdir";
      my $leak = fork(); die "fork" unless defined $leak;
      if (!$leak) { setpgrp(0, 0) or die "setpgrp"; $SIG{TERM} = "IGNORE"; exec "sleep", "300"; }
      open my $fh, ">", "$out.tmp" or die "open"; print {$fh} "$$ $leak\n"; close $fh; rename "$out.tmp", $out or die "rename";
      exec "sleep", "300";
    }
    sleep 300 while 1;' "$case_dir/wt" "$case_dir/leak.pid"
  OWN_PANE_PID=$TEARDOWN_FIXTURE_PID
  printf '%s\n' "$OWN_PANE_PID" > "$case_dir/pane-pid"
  fm_test_wait_until --while-alive "$OWN_PANE_PID" --progress-file "$case_dir/leak.pid" -- test -s "$case_dir/leak.pid" || fail "parent-ended: setup did not start"
  read -r shell leak < "$case_dir/leak.pid" || fail "parent-ended: setup did not start"
  teardown_fixture_track "$shell" KILL
  teardown_fixture_track "$leak" KILL
  sleep 0.3
  # The leak leads its own process group, so only its retained pid and birth
  # identity, never a shared group, can keep its proof after its parent dies.
  [ "$("$REAL_PS_FOR_TEST" -o pgid= -p "$leak" | tr -d ' ')" = "$leak" ] \
    && [ "$("$REAL_PS_FOR_TEST" -o pgid= -p "$shell" | tr -d ' ')" != "$leak" ] \
    || fail "parent-ended: setup leak does not lead a process group of its own"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "parent-ended: teardown must succeed: $(cat "$case_dir/stderr")"
  ownership_wait_dead "$shell" || fail "parent-ended: the pane's child shell survived"
  ownership_wait_dead "$leak" || fail "parent-ended: the TERM-ignoring leak survived after its parent was ended"
  assert_grep $'\tKILL\t'"$leak"$'\t' "$case_dir/state/task-x1.teardown-processes" \
    "parent-ended: the leak was not force-killed under its kept proof"
  pass "a proved leak keeps its proof after the reap ends its parent shell, and is force-killed"
}

# The endpoint is classified before any close, whether or not any process holds a
# root: with two panes in the recorded window and nothing in the copy or an empty
# tasktmp, teardown refuses with no endpoint closed and both pane processes
# alive, on the owned-copy route and on the tasktmp-only route alike.
test_teardown_ambiguous_window_refuses_before_any_close() {
  local route case_dir rc first second root
  for route in owned tasktmp-only; do
    case_dir=$(make_case "ownership-ambiguous-$route")
    root="$case_dir/tasktmp"
    if [ "$route" = owned ]; then
      write_meta "$case_dir" no-mistakes ship
      land_shippable_commit "$case_dir"
      printf '%s\n' "tasktmp=$root" >> "$case_dir/state/task-x1.meta"
      mkdir -p "$root"
    else
      mkdir -p "$case_dir/home/state"
      write_meta "$case_dir" no-mistakes ship
      wt_commit_file "$case_dir" landed.txt "delivered work" "landed process fixture"
      git -C "$case_dir/wt" push -q origin HEAD:main
      git -C "$case_dir/project" fetch -q origin
      seed_backlog_in_flight "$case_dir"
      mkdir -p "$root" "$case_dir/pool/1"
      git -C "$case_dir/project" worktree move "$case_dir/wt" "$case_dir/pool/1/project"
      ln -s "pool/1/project" "$case_dir/wt"
      printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$case_dir/pool/1/project" > "$case_dir/pool/treehouse-state.json"
      printf 'task=other-task\nhome=%s\n' "$case_dir/other-home" > "$case_dir/pool/1/.fm-slot-owner"
      fm_write_meta "$case_dir/state/task-x1.meta" \
        "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
        "worktree=$case_dir/wt" "project=$case_dir/project" "tasktmp=$root" \
        "kind=ship" "mode=no-mistakes" "spawn_gen=teardown-test-task-x1"
    fi
    ownership_pane "$case_dir"
    first=$OWN_PANE_PID
    ownership_pane "$case_dir"
    second=$OWN_PANE_PID
    printf 'fm-task-x1|%%1|%s\nfm-task-x1|%%2|%s\n' "$first" "$second" > "$case_dir/pane-rows"
    cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) cat "$case_dir/pane-rows" ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
case "\${1:-}" in kill-*) printf '%s\n' "\$*" >> "$case_dir/endpoint-close.log" ;; esac
exit 0
SH
    chmod +x "$case_dir/fakebin/tmux"
    rc=0
    if [ "$route" = owned ]; then
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    else
      FM_HOME="$case_dir/home" run_teardown "$case_dir" --force --drop-file "$(fm_test_drop_file)" \
        > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    fi
    expect_code 1 "$rc" "ambiguous-$route: teardown must refuse: $(tail -3 "$case_dir/stderr")"
    assert_absent "$case_dir/endpoint-close.log" "ambiguous-$route: the endpoint was closed: $(cat "$case_dir/endpoint-close.log" 2>/dev/null)"
    ownership_alive "$first" || fail "ambiguous-$route: the first pane process was signalled"
    ownership_alive "$second" || fail "ambiguous-$route: the second pane process was signalled"
    assert_present "$case_dir/state/task-x1.meta" "ambiguous-$route: the task record was removed"
    [ ! -f "$case_dir/state/task-x1.teardown-processes" ] \
      || fail "ambiguous-$route: a signal was audited: $(cat "$case_dir/state/task-x1.teardown-processes")"
    grep -Eq "REFUSED: the endpoint firstmate:fm-task-x1 of task task-x1 cannot be closed safely: .*several panes" "$case_dir/stderr" \
      || fail "ambiguous-$route: the refusal did not name the ambiguous endpoint: $(tail -3 "$case_dir/stderr")"
  done
  pass "two panes in the recorded window refuse before any close, with nothing in the roots, on the owned and the tasktmp-only route"
}

# Absence is decided only by the tmux backend's own inventory: an answer that is
# not definitive, such as a socket the user cannot open, is an unreadable
# endpoint and refuses before any close, even with nothing in the roots.
test_teardown_unreadable_tmux_socket_refuses_before_any_close() {
  local case_dir rc
  case_dir=$(make_case ownership-tmux-unreadable)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\${1:-}" in kill-*) printf '%s\n' "\$*" >> "$case_dir/endpoint-close.log"; exit 0 ;; esac
case "\${1:-}" in list-*) echo "error connecting to /private/tmp/tmux-501/default (Permission denied)" >&2; exit 1 ;; esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "tmux-unreadable: teardown must refuse: $(tail -3 "$case_dir/stderr")"
  assert_absent "$case_dir/endpoint-close.log" "tmux-unreadable: the endpoint was closed: $(cat "$case_dir/endpoint-close.log" 2>/dev/null)"
  assert_present "$case_dir/state/task-x1.meta" "tmux-unreadable: the task record was removed"
  grep -Eq "REFUSED: the endpoint firstmate:fm-task-x1 of task task-x1 cannot be closed safely: .*cannot be read" "$case_dir/stderr" \
    || fail "tmux-unreadable: the refusal did not name the unreadable endpoint: $(tail -3 "$case_dir/stderr")"
  pass "a tmux socket that cannot be opened is an unreadable endpoint and refuses with nothing closed"
}

# Window membership is an exact comparison with each listed name: a listed
# window whose name only starts or ends with the recorded one (recorded
# fm-task-x1 beside fm-task-x10 or prefix-fm-task-x1) leaves the recorded window
# absent, so a teardown with nothing in its roots proceeds and closes it; the
# exact name is present, and two panes in it still refuse.
test_teardown_window_membership_is_exact() {
  local shape case_dir rc first second
  for shape in prefix suffix glob exact; do
    case_dir=$(make_case "ownership-window-$shape")
    write_meta "$case_dir" no-mistakes ship
    land_shippable_commit "$case_dir"
    ownership_pane "$case_dir"
    first=$OWN_PANE_PID
    ownership_pane "$case_dir"
    second=$OWN_PANE_PID
    case "$shape" in
      prefix) printf 'fm-task-x10|%%1|%s\nfm-task-x10|%%2|%s\n' "$first" "$second" > "$case_dir/pane-rows" ;;
      suffix) printf 'prefix-fm-task-x1|%%1|%s\nprefix-fm-task-x1|%%2|%s\n' "$first" "$second" > "$case_dir/pane-rows" ;;
      # A listed name that is a glob pattern matching the recorded one.
      glob) printf 'fm-task-*|%%1|%s\nfm-task-*|%%2|%s\n' "$first" "$second" > "$case_dir/pane-rows" ;;
      exact) printf 'fm-task-x1|%%1|%s\nfm-task-x1|%%2|%s\n' "$first" "$second" > "$case_dir/pane-rows" ;;
    esac
    cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) cat "$case_dir/pane-rows" ;; esac
case "\${1:-}" in list-windows) cut -d'|' -f1 "$case_dir/pane-rows" | sort -u ;; esac
case "\${1:-}" in kill-*) printf '%s\n' "\$*" >> "$case_dir/endpoint-close.log" ;; esac
exit 0
SH
    chmod +x "$case_dir/fakebin/tmux"
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    ownership_alive "$first" || fail "window-$shape: a pane process was signalled"
    ownership_alive "$second" || fail "window-$shape: a pane process was signalled"
    if [ "$shape" = exact ]; then
      expect_code 1 "$rc" "window-exact: two panes in the recorded window must refuse: $(tail -3 "$case_dir/stderr")"
      assert_absent "$case_dir/endpoint-close.log" "window-exact: the endpoint was closed"
      grep -Eq "REFUSED: the endpoint firstmate:fm-task-x1 of task task-x1 cannot be closed safely: .*several panes" "$case_dir/stderr" \
        || fail "window-exact: the refusal did not name the ambiguous endpoint: $(tail -3 "$case_dir/stderr")"
    else
      expect_code 0 "$rc" "window-$shape: a recorded window absent from the listing must proceed: $(tail -3 "$case_dir/stderr")"
      assert_absent "$case_dir/state/task-x1.meta" "window-$shape: the task did not close"
      if grep -q "cannot be closed safely" "$case_dir/stderr"; then
        fail "window-$shape: a name that only shares a prefix or suffix was read as the recorded window"
      fi
    fi
    teardown_fixture_stop "$first"
    teardown_fixture_stop "$second"
  done
  pass "window membership is an exact literal name match: a prefix, suffix or glob-pattern lookalike leaves the recorded window absent, the exact name is present"
}

# The endpoint read matches the recorded window name literally, in memory: the
# endpoint validator only admits fm-<id> names, so this drives the classifier
# itself. A recorded fm-task-* beside a listed fm-task-x1 is absent (its glob
# characters are literal), a listed fm-task-* never matches a recorded
# fm-task-x1, the exact name is proven, and a failed inventory read is
# unreadable.
test_endpoint_window_name_is_matched_literally() {
  local tmp got shape window listed want
  tmp=$(fm_test_tmproot endpoint-literal)
  mkdir -p "$tmp/fakebin"
  python3 -I - "$ROOT/bin/fm-teardown.sh" "$tmp/fn.sh" <<'PY' || fail "endpoint-literal: the classifier could not be extracted"
import pathlib, sys
source = pathlib.Path(sys.argv[1]).read_text()
start = source.index("task_endpoint_shell_pid() {")
end = source.index("\n}\n", start) + 3
pathlib.Path(sys.argv[2]).write_text(source[start:end])
PY
  cat > "$tmp/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
[ -z "${FAKE_TMUX_FAIL:-}" ] || { echo "error connecting to /tmp/x (Permission denied)" >&2; exit 1; }
case "${1:-}" in
  list-windows) printf '%s\n' control "$FAKE_TMUX_LISTED" ;;
  list-panes)
    # Render the caller's -F format; as tmux does under LC_ALL=C, turn a tab into '_'.
    for row in "control 1111" "$FAKE_TMUX_LISTED 2222"; do
      line=${!#}
      line=${line//'#{window_name}'/"${row% *}"}
      line=${line//'#{pane_id}'/%1}
      line=${line//'#{pane_pid}'/"${row##* }"}
      [ "${LC_ALL:-}" != C ] || line=${line//$'\t'/_}
      printf '%s\n' "$line"
    done
    ;;
esac
SH
  chmod +x "$tmp/fakebin/tmux"
  for shape in recorded-glob listed-glob exact unreadable; do
    case "$shape" in
      recorded-glob) window='fm-task-*' listed=fm-task-x1 want=absent ;;
      listed-glob) window=fm-task-x1 listed='fm-task-*' want=absent ;;
      exact) window=fm-task-x1 listed=fm-task-x1 want='proven 2222' ;;
      unreadable) window=fm-task-x1 listed=fm-task-x1 want=unreadable ;;
    esac
    got=$(FAKE_TMUX_LISTED=$listed FAKE_TMUX_FAIL=$([ "$shape" = unreadable ] && echo 1 || true) \
      PATH="$tmp/fakebin:$PATH" ROOT=$ROOT F="$tmp/fn.sh" W="$window" LC_ALL=C bash -c '
      . "$ROOT/bin/fm-backend.sh" >/dev/null 2>&1
      fm_backend_source tmux >/dev/null 2>&1 || exit 9
      . "$F"
      BACKEND=tmux T="firstmate:$W" task_endpoint_shell_pid')
    assert_equals "$want" "$got" "endpoint-literal-$shape: the endpoint was classified wrongly"
  done
  pass "the recorded window name is matched literally in memory: glob lookalikes either way are absent, the exact name is proven, a failed read is unreadable"
}

# The process-group proof does not reach a process that leaves the group: a
# child a proved process forks during the grace period and that calls setsid
# before its parent exits (a daemon detaching) refuses unsignalled.
test_teardown_grace_child_that_leaves_the_group_is_refused() {
  local case_dir rc pid child i
  case_dir=$(make_case ownership-grace-setsid)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  # shellcheck disable=SC2016 # perl, not the shell, expands these variables.
  teardown_fixture_start "$case_dir/wt" KILL perl -MPOSIX -e '
    my ($out) = @ARGV;
    $SIG{TERM} = sub {
      my $child = fork(); die "fork" unless defined $child;
      if (!$child) {
        POSIX::setsid();
        open STDIN, "<", "/dev/null"; open STDOUT, ">", "/dev/null"; open STDERR, ">", "/dev/null";
        exec "sleep", "300";
      }
      open my $fh, ">", "$out.tmp" or die "open"; print {$fh} "$child\n"; close $fh; rename "$out.tmp", $out or die "rename";
      POSIX::_exit(0);
    };
    sleep 300 while 1;' "$case_dir/child.pid"
  pid=$TEARDOWN_FIXTURE_PID
  sleep 0.3
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  fm_test_wait_until --while-alive "$pid" --progress-file "$case_dir/child.pid" -- test -s "$case_dir/child.pid" || fail "grace-setsid: the parent never forked its detaching child"
  child=$(cat "$case_dir/child.pid" 2>/dev/null) || fail "grace-setsid: the parent never forked its detaching child"
  teardown_fixture_track "$child" KILL
  ownership_alive "$child" || fail "grace-setsid: teardown killed a child that left the task's process group"
  expect_code 1 "$rc" "grace-setsid: teardown must refuse: $(tail -3 "$case_dir/stderr")"
  ownership_assert_unsignalled "$case_dir" "$child" grace-setsid
  grep -Eq "REFUSED: process $child .*nothing proves it belongs to task-x1" "$case_dir/stderr" \
    || fail "grace-setsid: the refusal did not name the detached child: $(tail -3 "$case_dir/stderr")"
  teardown_fixture_stop "$child"
  pass "a child forked during the grace period that leaves the task's process group refuses unsignalled"
}

# The legitimate counterpart of the refused grace child: a proved process that
# survives TERM and forks a child at the root meanwhile keeps that child its own
# descendant, so the later pass proves it by parent chain and reaps it.
test_process_spawned_during_grace_by_a_live_parent_is_reaped() {
  local case_dir rc pid child i
  case_dir=$(make_case grace-spawn-live-parent)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  # shellcheck disable=SC2016 # perl, not the shell, expands these variables.
  teardown_fixture_start "$case_dir/wt" KILL perl -e '
    my ($out) = @ARGV;
    $SIG{CHLD} = "IGNORE";
    $SIG{TERM} = sub {
      return if -e $out;
      my $child = fork(); die "fork" unless defined $child;
      if (!$child) { $SIG{TERM} = "DEFAULT"; exec "sleep", "300"; }
      open my $fh, ">", "$out.tmp" or die "open"; print {$fh} "$child\n"; close $fh; rename "$out.tmp", $out or die "rename";
    };
    sleep 300 while 1;' "$case_dir/child.pid"
  pid=$TEARDOWN_FIXTURE_PID
  sleep 0.3
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  fm_test_wait_until --while-alive "$pid" --progress-file "$case_dir/child.pid" -- test -s "$case_dir/child.pid" || fail "grace-live-parent: the parent never forked"
  child=$(cat "$case_dir/child.pid" 2>/dev/null) || fail "grace-live-parent: the parent never forked"
  if kill -0 "$child" 2>/dev/null; then teardown_fixture_track "$child" KILL; fi
  expect_code 0 "$rc" "grace-live-parent: teardown must converge: $(tail -3 "$case_dir/stderr")"
  ownership_wait_dead "$pid" || fail "grace-live-parent: the proved parent survived"
  fm_test_wait_until --while-alive "$child" -- teardown_pid_gone "$child" || fail "grace-live-parent: the live parent's child survived"
  assert_grep $'\tTERM\t'"$child"$'\t' "$case_dir/state/task-x1.teardown-processes" \
    "grace-live-parent: the child's signal was not audited"
  pass "a child forked during grace by a still-live proved parent is proved by parent chain and reaped"
}

# The tmux anchor is the only pane of the exact recorded window: an absent
# window (tmux would answer a selector from the active window) or a second
# pane in the recorded window proves nothing, so a leak under the pane
# refuses unsignalled.
test_teardown_tmux_anchor_needs_the_one_recorded_pane() {
  local shape case_dir rc pid
  for shape in absent second; do
    case_dir=$(make_case "ownership-tmux-$shape")
    write_meta "$case_dir" no-mistakes ship
    land_shippable_commit "$case_dir"
    ownership_pane "$case_dir" "$case_dir/wt"
    pid=$OWN_LEAK_PID
    case "$shape" in
      absent) printf 'fm-other-task|%%7|%s\n' "$OWN_PANE_PID" > "$case_dir/pane-rows" ;;
      second) printf 'fm-task-x1|%%1|%s\nfm-task-x1|%%2|%s\n' "$$" "$OWN_PANE_PID" > "$case_dir/pane-rows" ;;
    esac
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    ownership_alive "$pid" || fail "tmux-$shape: teardown signalled a leak under a pane it could not prove"
    expect_code 1 "$rc" "tmux-$shape: teardown must refuse"
    ownership_assert_unsignalled "$case_dir" "$pid" "tmux-$shape"
    ownership_assert_unsignalled "$case_dir" "$OWN_PANE_PID" "tmux-$shape"
    # An absent window proves nothing, so the leak refuses; a second pane makes
    # the endpoint ambiguous, refused before any close.
    if [ "$shape" = absent ]; then
      grep -Eq "REFUSED: process $pid .*no single live pane shell could be read" "$case_dir/stderr" \
        || fail "tmux-$shape: the refusal did not say the pane could not be read: $(tail -3 "$case_dir/stderr")"
    else
      grep -Eq "REFUSED: the endpoint firstmate:fm-task-x1 of task task-x1 cannot be closed safely: .*several panes" "$case_dir/stderr" \
        || fail "tmux-$shape: the refusal did not name the ambiguous endpoint: $(tail -3 "$case_dir/stderr")"
    fi
    teardown_fixture_stop "$pid"
  done
  pass "an absent recorded tmux window, or a second pane in it, proves nothing and the leak refuses unsignalled"
}

# A group proof holds only while the group still holds a live chain-proved
# process. Here the proved leak, alone in its own group, forks a setsid child on
# TERM and exits; the fixture's ps reports the child in the leak's old group, as
# a recycled group id would. The child is refused unsignalled.
test_teardown_recycled_group_proves_nothing() {
  local case_dir rc pid child group i
  case_dir=$(make_case ownership-recycled-group)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  # shellcheck disable=SC2016 # perl, not the shell, expands these variables.
  teardown_fixture_start "$case_dir/wt" KILL perl -MPOSIX -e '
    my ($out) = @ARGV;
    setpgrp(0, 0) or die "setpgrp";
    $SIG{TERM} = sub {
      my $child = fork(); die "fork" unless defined $child;
      if (!$child) {
        POSIX::setsid();
        open STDIN, "<", "/dev/null"; open STDOUT, ">", "/dev/null"; open STDERR, ">", "/dev/null";
        exec "sleep", "300";
      }
      open my $fh, ">", "$out.tmp" or die "open"; print {$fh} "$child\n"; close $fh; rename "$out.tmp", $out or die "rename";
      POSIX::_exit(0);
    };
    sleep 300 while 1;' "$case_dir/child.pid"
  pid=$TEARDOWN_FIXTURE_PID
  sleep 0.3
  group=$("$REAL_PS_FOR_TEST" -o pgid= -p "$pid" | tr -d ' ')
  [ "$group" = "$pid" ] || fail "recycled-group: setup leak does not lead its own group"
  printf '%s\n' "$group" > "$case_dir/recycled-group"
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
# The detached child reads as a member of the proved leak's old group.
child=$(cat "$FM_FAKE_RECYCLED_CHILD_FILE" 2>/dev/null || true)
group=$(cat "$FM_FAKE_RECYCLED_GROUP_FILE")
out=$("$REAL_PS_FOR_TEST" "$@") || exit $?
[ -n "$child" ] || { printf '%s\n' "$out"; exit 0; }
case " $* " in
  *" pid=,ppid=,pgid= "*) printf '%s\n' "$out" | awk -v c="$child" -v g="$group" '$1 == c { $3 = g } { print }' ;;
  *" pgid= "*) case " $* " in *" -p $child "*) printf '%s\n' "$group" ;; *) printf '%s\n' "$out" ;; esac ;;
  *) printf '%s\n' "$out" ;;
esac
SH
  chmod +x "$case_dir/fakebin/ps"
  rc=0
  FM_FAKE_RECYCLED_CHILD_FILE="$case_dir/child.pid" FM_FAKE_RECYCLED_GROUP_FILE="$case_dir/recycled-group" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  fm_test_wait_until --while-alive "$pid" --progress-file "$case_dir/child.pid" -- test -s "$case_dir/child.pid" || fail "recycled-group: the leak never forked"
  child=$(cat "$case_dir/child.pid" 2>/dev/null) || fail "recycled-group: the leak never forked"
  teardown_fixture_track "$child" KILL
  ownership_alive "$child" || fail "recycled-group: teardown signalled a process proved only by a recycled group"
  expect_code 1 "$rc" "recycled-group: teardown must refuse: $(tail -3 "$case_dir/stderr")"
  ownership_assert_unsignalled "$case_dir" "$child" recycled-group
  grep -Eq "REFUSED: process $child .*nothing proves it belongs to task-x1" "$case_dir/stderr" \
    || fail "recycled-group: the refusal did not name the child: $(tail -3 "$case_dir/stderr")"
  teardown_fixture_stop "$child"
  pass "a process in a group whose proved members are gone is unproven and refuses unsignalled"
}

# The tasktmp-only route (the task no longer owns its copy): an unproven holder
# of the tasktmp root is named and left running, teardown continues and closes
# the task, and a proved leak there is still reaped. A sweep refusal that is not
# an unproven holder (audit: the signal audit cannot be written) stops teardown
# with the records kept, although a fresh scan would prove the holder.
test_tasktmp_only_route_names_an_unproven_holder_and_continues() {
  local shape case_dir rc pid root first_pane
  for shape in unproven proved ambiguous audit; do
    case_dir=$(make_case "tasktmp-only-$shape")
    mkdir -p "$case_dir/home/state"
    write_meta "$case_dir" no-mistakes ship
    wt_commit_file "$case_dir" landed.txt "delivered work" "landed process fixture"
    git -C "$case_dir/wt" push -q origin HEAD:main
    git -C "$case_dir/project" fetch -q origin
    seed_backlog_in_flight "$case_dir"
    root="$case_dir/tasktmp"
    mkdir -p "$root" "$case_dir/pool/1"
    git -C "$case_dir/project" worktree move "$case_dir/wt" "$case_dir/pool/1/project"
    ln -s "pool/1/project" "$case_dir/wt"
    printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' \
      "$case_dir/pool/1/project" > "$case_dir/pool/treehouse-state.json"
    printf 'task=other-task\nhome=%s\n' "$case_dir/other-home" > "$case_dir/pool/1/.fm-slot-owner"
    fm_write_meta "$case_dir/state/task-x1.meta" \
      "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
      "worktree=$case_dir/wt" "project=$case_dir/project" "tasktmp=$root" \
      "kind=ship" "mode=no-mistakes" "spawn_gen=teardown-test-task-x1"
    if [ "$shape" = ambiguous ]; then
      # Two panes in the recorded window: the anchor is unprovable. The second
      # pane's own child holds tasktmp, so closing the window would end it.
      ownership_pane "$case_dir"
      first_pane=$OWN_PANE_PID
      ownership_pane "$case_dir" "$root"
      pid=$OWN_LEAK_PID
      printf 'fm-task-x1|%%1|%s\nfm-task-x1|%%2|%s\n' "$first_pane" "$OWN_PANE_PID" > "$case_dir/pane-rows"
      cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) cat "$case_dir/pane-rows" ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
case "\${1:-}" in kill-*) printf '%s\n' "\$*" >> "$case_dir/endpoint-close.log" ;; esac
exit 0
SH
      chmod +x "$case_dir/fakebin/tmux"
    elif [ "$shape" = unproven ]; then
      ownership_pane "$case_dir"
      ownership_detached "$root" setsid
      pid=$OWN_DETACHED_PID
    else
      [ "$shape" != audit ] || mkdir "$case_dir/state/task-x1.teardown-processes"
      teardown_fixture_start "$root" KILL sleep 300
      pid=$TEARDOWN_FIXTURE_PID
      sleep 0.3
    fi
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" --force --drop-file "$(fm_test_drop_file)" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$shape" = audit ]; then
      expect_code 1 "$rc" "tasktmp-only-audit: a failed signal audit must refuse: $(tail -3 "$case_dir/stderr")"
      ownership_alive "$pid" || fail "tasktmp-only-audit: the proved holder was signalled without an audit"
      assert_present "$case_dir/state/task-x1.meta" "tasktmp-only-audit: the task record was removed"
      assert_grep "cannot durably record leaked process $pid identity" "$case_dir/stderr" \
        "tasktmp-only-audit: the refusal did not name the audit failure"
      assert_no_grep "leaving the tasktmp process(es) named above running" "$case_dir/stderr" \
        "tasktmp-only-audit: teardown continued past a refusal that was not an unproven holder"
      teardown_fixture_stop "$pid"
      continue
    fi
    if [ "$shape" = ambiguous ]; then
      expect_code 1 "$rc" "tasktmp-only-ambiguous: an unprovable anchor must refuse: $(tail -3 "$case_dir/stderr")"
      assert_absent "$case_dir/endpoint-close.log" "tasktmp-only-ambiguous: the endpoint was closed: $(cat "$case_dir/endpoint-close.log" 2>/dev/null)"
      ownership_alive "$first_pane" || fail "tasktmp-only-ambiguous: the first pane process was signalled"
      ownership_alive "$OWN_PANE_PID" || fail "tasktmp-only-ambiguous: the second pane process was signalled"
      ownership_alive "$pid" || fail "tasktmp-only-ambiguous: the tasktmp holder was signalled"
      ownership_assert_unsignalled "$case_dir" "$pid" tasktmp-only-ambiguous
      assert_present "$case_dir/state/task-x1.meta" "tasktmp-only-ambiguous: the task record was removed"
      grep -Eq "REFUSED: the endpoint firstmate:fm-task-x1 of task task-x1 cannot be closed safely: .*several panes" "$case_dir/stderr" \
        || fail "tasktmp-only-ambiguous: the refusal did not name the unprovable anchor: $(tail -3 "$case_dir/stderr")"
      teardown_fixture_stop "$pid"
      continue
    fi
    expect_code 0 "$rc" "tasktmp-only-$shape: teardown must continue: $(tail -3 "$case_dir/stderr")"
    assert_grep "reassigned" "$case_dir/stderr" "tasktmp-only-$shape: the tasktmp-only route was not taken"
    assert_absent "$case_dir/state/task-x1.meta" "tasktmp-only-$shape: the task did not close"
    if [ "$shape" = unproven ]; then
      ownership_alive "$pid" || fail "tasktmp-only-unproven: the unproven holder was signalled"
      ownership_assert_unsignalled "$case_dir" "$pid" tasktmp-only-unproven
      grep -Eq "REFUSED: process $pid .*nothing proves it belongs to task-x1" "$case_dir/stderr" \
        || fail "tasktmp-only-unproven: the holder was not named: $(tail -3 "$case_dir/stderr")"
      assert_grep "leaving the tasktmp process(es) named above running" "$case_dir/stderr" \
        "tasktmp-only-unproven: teardown did not say it left the holder and continued"
      teardown_fixture_stop "$pid"
    else
      ownership_wait_dead "$pid" || fail "tasktmp-only-proved: the proved tasktmp leak survived"
      assert_grep $'\tTERM\t'"$pid"$'\t' "$case_dir/state/task-x1.teardown-processes" \
        "tasktmp-only-proved: the leak's signal was not audited"
    fi
  done
  pass "the tasktmp-only route names and leaves an unproven tasktmp holder and continues, still reaps a proved leak, refuses with no endpoint closed when the anchor itself is unprovable, and refuses when its sweep fails for another reason"
}

# The narrowed claim: an orphan reparented to init that never left its session
# is not provably the task's either, so it refuses unsignalled, as does an
# unproven daemon at the task's tasktmp root.
test_teardown_refuses_an_orphan_it_cannot_prove() {
  local case_dir rc pid root
  for root in wt tasktmp; do
    case_dir=$(make_case "ownership-orphan-$root")
    write_meta "$case_dir" no-mistakes ship
    printf '%s\n' "tasktmp=$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
    mkdir -p "$case_dir/tasktmp"
    land_shippable_commit "$case_dir"
    ownership_pane "$case_dir"
    if [ "$root" = wt ]; then ownership_detached "$case_dir/$root"; else ownership_detached "$case_dir/$root" setsid; fi
    pid=$OWN_DETACHED_PID
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    ownership_alive "$pid" || fail "orphan-$root: teardown killed an orphan it could not prove"
    expect_code 1 "$rc" "orphan-$root: teardown must refuse"
    assert_present "$case_dir/wt" "orphan-$root: the copy was removed"
    ownership_assert_unsignalled "$case_dir" "$pid" "orphan-$root"
    assert_grep "REFUSED: process $pid " "$case_dir/stderr" "orphan-$root: the refusal did not name the orphan"
    teardown_fixture_stop "$pid"
  done
  pass "an orphan reparented to init at the copy root, and an unproven daemon at the tasktmp root, refuse unsignalled"
}

CASES=(
test_teardown_spares_a_detached_daemon_at_the_copy_root
test_teardown_reaps_a_leaked_child_of_the_task_pane
test_teardown_ownership_fault_control_kills_the_detached_daemon
test_teardown_mixed_copy_signals_nothing
test_teardown_without_a_provable_pane_refuses_a_root_process
test_teardown_noshell_backend_names_the_backend_when_a_root_process_refuses
test_teardown_proof_survives_the_parent_the_reap_ends
test_teardown_refuses_an_orphan_it_cannot_prove
test_teardown_grace_child_that_leaves_the_group_is_refused
test_teardown_tmux_anchor_needs_the_one_recorded_pane
test_teardown_recycled_group_proves_nothing
test_tasktmp_only_route_names_an_unproven_holder_and_continues
test_teardown_ambiguous_window_refuses_before_any_close
test_teardown_unreadable_tmux_socket_refuses_before_any_close
test_teardown_window_membership_is_exact
test_endpoint_window_name_is_matched_literally
test_process_spawned_during_grace_by_a_live_parent_is_reaped
)

# Every case here ran with errexit on in the original combined run.
errexit_restored=false
fm_test_before_case() {
  if [ "$errexit_restored" = false ] && [ "$1" = test_teardown_spares_a_detached_daemon_at_the_copy_root ]; then
    set -e
    errexit_restored=true
  fi
}
fm_test_run_cases "${CASES[@]}" -- "$@"
