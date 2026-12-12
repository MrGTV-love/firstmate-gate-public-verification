#!/usr/bin/env bash
# Teardown pool slot reassignment, reassociation, and prior-copy custody tests.
set -u

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"

test_tasktmp_preserves_current_and_prior_reassociated_copies() {
  local case_dir tmp nested current shape force rc
  for shape in current prior; do
    case_dir=$(make_case "tasktmp-custody-$shape")
    mkdir -p "$case_dir/home/state" "$case_dir/tasktmp"
    tmp=$case_dir/tasktmp
    nested=$tmp/B
    git -C "$case_dir/project" worktree move "$case_dir/wt" "$nested"
    printf 'unlanded B bytes\n' > "$nested/scratch.txt"
    current=$nested
    if [ "$shape" = prior ]; then
      current=$case_dir/C
      git -C "$case_dir/project" worktree add -q -b fm/current-C "$current" main
    fi
    git -C "$case_dir/project" worktree add -q -b fm/prior-A "$case_dir/A" main
    fm_write_meta "$case_dir/state/task-x1.meta" \
      "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
      "worktree=$current" "project=$case_dir/project" "kind=ship" \
      "mode=no-mistakes" "spawn_gen=teardown-test-task-x1" \
      "tasktmp=$tmp" "prior_worktree=$case_dir/A"
    [ "$shape" != prior ] || printf 'prior_worktree=%s\n' "$nested" >> "$case_dir/state/task-x1.meta"
    cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
    cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$case_dir/pane-rows" ]; then cat "$case_dir/pane-rows"; elif [ -f "$case_dir/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$case_dir/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
case "\${1:-}" in kill-*) printf '%s\n' "\$*" >> "$case_dir/kill.log" ;; esac
exit 0
SH
    cat > "$case_dir/fakebin/lsof" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/reap.log"
exit 1
SH
    chmod +x "$case_dir/fakebin/tmux" "$case_dir/fakebin/lsof"
    for force in normal force; do
      rc=0
      if [ "$force" = force ]; then
        FM_HOME="$case_dir/home" run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      else
        FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      fi
      expect_code 1 "$rc" "tasktmp-$shape-$force: overlapping cleanup must refuse"
      assert_grep "cleanup target $tmp" "$case_dir/stderr" "tasktmp refusal missed the destructive root"
      cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" || fail "tasktmp refusal changed custody"
      assert_grep "unlanded B bytes" "$nested/scratch.txt" "tasktmp cleanup destroyed B"
      assert_absent "$case_dir/kill.log" "tasktmp refusal closed an endpoint"
      assert_absent "$case_dir/reap.log" "tasktmp refusal reached process reaping"
    done
  done
  pass "tasktmp admission preserves both the current nested replacement and a nested prior copy before signalling"
}

test_tasktmp_checks_all_other_copy_fields_in_both_directions() {
  local case_dir field direction target recorded rc
  for field in worktree home prior_worktree; do
    for direction in ancestor descendant; do
      case_dir=$(make_case "tasktmp-other-$field-$direction")
      mkdir -p "$case_dir/home/state" "$case_dir/tasktmp/nested"
      write_meta "$case_dir" no-mistakes ship
      target=$case_dir/tasktmp
      if [ "$direction" = ancestor ]; then
        target=$case_dir/tasktmp/nested
        recorded=$case_dir/tasktmp
      else
        recorded=$case_dir/tasktmp/nested
      fi
      printf 'tasktmp=%s\n' "$target" >> "$case_dir/state/task-x1.meta"
      fm_write_meta "$case_dir/home/state/other.meta" "$field=$recorded" "kind=ship"
      printf 'other custody bytes\n' > "$recorded/owned.txt"
      rc=0
      FM_HOME="$case_dir/home" run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      expect_code 1 "$rc" "tasktmp-$field-$direction: foreign custody must refuse"
      assert_grep "task other's recorded $field" "$case_dir/stderr" "foreign tasktmp refusal omitted custody"
      assert_grep "other custody bytes" "$recorded/owned.txt" "foreign tasktmp custody was removed"
      assert_present "$case_dir/state/task-x1.meta" "foreign tasktmp refusal retired the record"
    done
  done
  pass "tasktmp admission counts all cross-home copy fields in both containment directions"
}

test_secondmate_home_preserves_other_tasks_prior_copy() {
  local case_dir home location field force rc
  for location in local peer; do
    for field in worktree home prior_worktree; do
      case_dir=$(make_case "home-other-$location-$field")
      mkdir -p "$case_dir/home/state" "$case_dir/home/data"
      write_meta "$case_dir" local-only secondmate
      home=$case_dir/secondmate-home
      mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
      printf 'task-x1\n' > "$home/.fm-secondmate-home"
      printf 'preserved P bytes\n' > "$home/scratch.txt"
      printf 'home=%s\n' "$home" >> "$case_dir/state/task-x1.meta"
      if [ "$location" = local ]; then
        fm_write_meta "$case_dir/home/state/original.meta" "$field=$home" "kind=ship"
      else
        mkdir -p "$case_dir/peer/state"
        printf '# Secondmates\n- peer - peer charter (home: %s; scope: peer; projects: none; added 2026-10-08)\n' "$case_dir/peer" > "$case_dir/home/data/secondmates.md"
        fm_write_meta "$case_dir/peer/state/original.meta" "$field=$home" "kind=ship"
      fi
      cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
      cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$case_dir/pane-rows" ]; then cat "$case_dir/pane-rows"; elif [ -f "$case_dir/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$case_dir/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
case "\${1:-}" in kill-*) printf '%s\n' "\$*" >> "$case_dir/kill.log" ;; esac
exit 0
SH
      chmod +x "$case_dir/fakebin/tmux"
      for force in normal force; do
        rc=0
        if [ "$force" = force ]; then
          FM_HOME="$case_dir/home" run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        else
          FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        fi
        expect_code 1 "$rc" "secondmate-$location-$field-$force: overlapping custody must refuse"
        assert_grep "task original's recorded $field" "$case_dir/stderr" \
          "secondmate-$location-$field-$force: refusal missed original custody: $(cat "$case_dir/stderr")"
        cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" || fail "secondmate refusal changed its record"
        assert_grep "preserved P bytes" "$home/scratch.txt" "secondmate retirement deleted preserved P"
        assert_absent "$case_dir/kill.log" "secondmate refusal closed an endpoint"
      done
    done
  done
  pass "secondmate retirement preserves original copy custody in this home and registered peer homes"
}

# A stale task's positively reassigned slot belongs to the claimant. Its dirt,
# unlanded commits and live process cannot block records-only retirement.
test_reassigned_dirty_slot_retires_only_finished_task() {
  local case_dir slot delivered head worker rc=0
  case_dir=$(make_case reassigned-dirty-finished)
  wt_commit_file "$case_dir" delivered.txt 'merged task work' 'delivered task'
  delivered=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/wt" push -q origin HEAD:main
  add_gh_pr_merged_for_head "$case_dir" "$delivered" "$delivered"
  git -C "$case_dir/project" branch archive/task-x1-pipeline-0b0b0b06 "$delivered"
  mkdir -p "$case_dir/pool/1" "$case_dir/primary-home/state"
  slot="$case_dir/pool/1/project"
  git -C "$case_dir/project" worktree move "$case_dir/wt" "$slot"
  git -C "$slot" checkout -q -b fm/live-task
  printf 'claimant committed work\n' > "$slot/live.txt"
  git -C "$slot" add live.txt
  git -C "$slot" commit -qm 'unlanded claimant work'
  printf 'claimant tracked edit\n' >> "$slot/live.txt"
  printf 'claimant untracked work\n' > "$slot/scratch.txt"
  mkdir -p "$slot/.claude"
  printf 'claimant hook bytes\n' > "$slot/.claude/settings.local.json"
  printf '{"worktrees":[{"name":"1","path":"%s","leased":false}]}\n' "$slot" \
    > "$case_dir/pool/treehouse-state.json"
  printf 'task=live-task\nhome=%s\n' "$case_dir/primary-home" > "$case_dir/pool/1/.fm-slot-owner"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
    "worktree=$slot" "project=$case_dir/project" "kind=ship" \
    "mode=no-mistakes" "branch=fm/task-x1" "spawn_gen=finished" \
    "pr=https://github.com/example/repo/pull/7" "pr_head=$delivered"
  fm_write_meta "$case_dir/state/live-task.meta" \
    "window=firstmate:fm-live-task" "endpoint_task_id=live-task" \
    "worktree=$slot" "project=$case_dir/project" "kind=ship" "spawn_gen=live"
  printf 'finished task\n' > "$case_dir/state/task-x1.status"
  printf 'live task\n' > "$case_dir/state/live-task.status"
  cp "$case_dir/state/live-task.meta" "$case_dir/live-meta.before"
  cp "$case_dir/state/live-task.status" "$case_dir/live-status.before"
  cp "$case_dir/pool/1/.fm-slot-owner" "$case_dir/claim.before"
  cp "$case_dir/pool/treehouse-state.json" "$case_dir/lease.before"
  git -C "$slot" status --porcelain --untracked-files=all > "$case_dir/copy-status.before"
  git -C "$slot" symbolic-ref HEAD > "$case_dir/branch.before"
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
  teardown_fixture_start "$slot" KILL sleep 300
  worker=$TEARDOWN_FIXTURE_PID
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "a finished task must retire without judging the reassigned claimant copy"$'\n'"$(cat "$case_dir/stderr")"
  kill -0 "$worker" 2>/dev/null || fail 'records-only cleanup killed the claimant process'
  teardown_fixture_stop "$worker"
  assert_absent "$case_dir/state/task-x1.meta" 'finished metadata survived'
  assert_absent "$case_dir/state/task-x1.status" 'finished status survived'
  assert_grep 'kill-window -t =firstmate:=fm-task-x1' "$case_dir/endpoint.log" 'finished endpoint was not closed'
  assert_no_grep 'kill-window -t =firstmate:=fm-live-task' "$case_dir/endpoint.log" 'claimant endpoint was closed'
  assert_absent "$case_dir/treehouse.log" 'records-only cleanup administered the pool'
  cmp -s "$case_dir/live-meta.before" "$case_dir/state/live-task.meta" || fail 'claimant metadata changed'
  cmp -s "$case_dir/live-status.before" "$case_dir/state/live-task.status" || fail 'claimant status changed'
  cmp -s "$case_dir/claim.before" "$case_dir/pool/1/.fm-slot-owner" || fail 'claimant slot claim changed'
  cmp -s "$case_dir/lease.before" "$case_dir/pool/treehouse-state.json" || fail 'claimant pool lease changed'
  [ "$head" = "$(git -C "$slot" rev-parse HEAD)" ] || fail 'claimant HEAD changed'
  git -C "$slot" symbolic-ref HEAD | cmp -s - "$case_dir/branch.before" || fail 'claimant branch changed'
  git -C "$slot" status --porcelain --untracked-files=all | cmp -s - "$case_dir/copy-status.before" || fail 'claimant copy status changed'
  git -C "$case_dir/project" for-each-ref --format='%(refname) %(objectname)' | cmp -s - "$case_dir/refs.before" || fail 'claimant refs changed'
  assert_grep 'claimant tracked edit' "$slot/live.txt" 'claimant tracked work changed'
  assert_grep 'claimant untracked work' "$slot/scratch.txt" 'claimant untracked work changed'
  assert_grep 'claimant hook bytes' "$slot/.claude/settings.local.json" 'claimant hook changed'
  pass 'a finished task on a dirty reassigned slot retires only its own records and endpoint, preserving claimant work and processes'
}


# A fresh spawn that allocates the lapsed slot between the early ownership
# proof and the reservation re-check claims the slot for itself. The retiring
# task then completes records-only: the reaper finishes it with no refusal
# memo, and the new owner's claim, lease, record and copy bytes survive.
test_reservation_window_reassignment_retires_records_only() {
  local case_dir slot rc=0 alloc_rc=0
  make_lease_modeling_pool_case pool-window-reassigned-root ''
  case_dir=$POOL_CASE
  slot=$POOL_SLOT
  fm_write_meta "$case_dir/live-task.meta.new" \
    "window=firstmate:fm-live-task" "endpoint_task_id=live-task" \
    "worktree=$slot" "project=$case_dir/project" "kind=ship" "spawn_gen=live"
  printf 'live task\n' > "$case_dir/live-task.status.new"
  printf 'spawn_gen=%s\nslot=%s\n' 'teardown-test-task-x1' "$slot" \
    > "$case_dir/state/task-x1.teardown-return-pending"
  printf 'g1.1.1\n' > "$case_dir/state/task-x1.busy-gen"
  printf 'v1 gen=g1.1.1 seq=1 state=idle source=claude-hook event=Stop ts=%s\n' "$(date +%s)" \
    > "$case_dir/state/task-x1.busy-state"
  git -C "$slot" rev-parse HEAD > "$case_dir/head.before"
  git -C "$slot" symbolic-ref HEAD > "$case_dir/branch.before"
  git -C "$slot" status --porcelain --untracked-files=all > "$case_dir/copy-status.before"
  git -C "$case_dir/project" for-each-ref --format='%(refname) %(objectname)' > "$case_dir/refs.before"
  add_window_swap_git_shim "$case_dir"
  start_window_fresh_allocator "$case_dir" "$POOL_LOCK" "$slot"
  FM_HOME="$case_dir/primary-home" FM_ROOT_OVERRIDE="$case_dir/code-root" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" NM_HOME="$case_dir/nm" FM_POOL_CASE="$case_dir" \
    PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-idle-session-reap.sh" reap > "$case_dir/reap.out" 2>&1 || rc=$?
  alloc_rc=0
  wait "$WINDOW_ALLOCATOR_PID" || alloc_rc=$?
  [ "$alloc_rc" = 0 ] || fail "window-reassigned-root: the fresh allocator failed"
  [ "$rc" = 0 ] || fail "window-reassigned-root: the reaper run failed: $(cat "$case_dir/reap.out")"
  assert_equals 1 "$(cat "$case_dir/holds-at-swap" 2>/dev/null || true)" \
    "window-reassigned-root: the swap did not land after the early ownership proof"
  [ "$(awk -F'\t' '$2 == "task-x1" { print $1 }' "$case_dir/reap.out")" = reaped ] \
    || fail "window-reassigned-root: the retiring task was not completed records-only: $(cat "$case_dir/reap.out")"
  assert_absent "$case_dir/state/.idle-reap/task-x1.refused" \
    "window-reassigned-root: the reassigned slot parked its record behind a refusal memo"
  assert_absent "$case_dir/state/task-x1.meta" "window-reassigned-root: the retiring record survived"
  assert_absent "$case_dir/state/task-x1.status" "window-reassigned-root: the retiring status survived"
  assert_absent "$case_dir/state/task-x1.teardown-return-pending" \
    "window-reassigned-root: the retiring return-pending record survived"
  assert_absent "$case_dir/treehouse.log" "window-reassigned-root: the retiring task administered the pool"
  cmp -s "$case_dir/claim.after-swap" "${slot%/*}/.fm-slot-owner" \
    || fail "window-reassigned-root: the new owner claim changed"
  jq -e '.worktrees[0].leased == true and .worktrees[0].lease_holder == "live-task"' \
    "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail "window-reassigned-root: the new owner lease changed: $(cat "$case_dir/pool/treehouse-state.json")"
  cmp -s "$case_dir/live-meta.before" "$case_dir/state/live-task.meta" \
    || fail "window-reassigned-root: the new owner record changed"
  cmp -s "$case_dir/live-status.before" "$case_dir/state/live-task.status" \
    || fail "window-reassigned-root: the new owner status changed"
  git -C "$slot" rev-parse HEAD | cmp -s - "$case_dir/head.before" || fail "window-reassigned-root: the claimant HEAD changed"
  git -C "$slot" symbolic-ref HEAD | cmp -s - "$case_dir/branch.before" || fail "window-reassigned-root: the claimant branch changed"
  git -C "$slot" status --porcelain --untracked-files=all | cmp -s - "$case_dir/copy-status.before" \
    || fail "window-reassigned-root: the claimant copy status changed"
  git -C "$case_dir/project" for-each-ref --format='%(refname) %(objectname)' | cmp -s - "$case_dir/refs.before" \
    || fail "window-reassigned-root: the claimant refs changed"
  pass 'a fresh allocation in the reservation window retires only the retiring record, preserving the new owner'
}

# The same window when the fresh allocator has already reset the slot to a
# landed tip: the owned-copy proof read the claimant's copy, so the retiring
# task is proved again from its own record. With its own branch unlanded and no
# merged PR it refuses and keeps its records; with a merged recorded PR it
# completes records-only and its backlog row records that PR, not local main.
test_reservation_window_reassignment_reproves_own_landing() {
  local shape case_dir slot own rc alloc_rc label
  for shape in unlanded merged-pr; do
    label="window-reproof-$shape"
    make_lease_modeling_pool_case "pool-$label" ''
    case_dir=$POOL_CASE
    slot=$POOL_SLOT
    rm -f "$case_dir/config/backlog-backend"
    seed_backlog_in_flight "$case_dir"
    own="$case_dir/own-copy"
    git -C "$case_dir/project" worktree add -q -b fm/task-x1-own "$own" main
    printf 'undelivered\n' > "$own/undelivered.txt"
    git -C "$own" add undelivered.txt
    git -C "$own" -c user.email=t@t -c user.name=t commit -qm 'undelivered task work'
    git -C "$case_dir/project" worktree remove --force "$own"
    fm_write_meta "$case_dir/state/task-x1.meta" \
      'window=firstmate:fm-task-x1' 'endpoint_task_id=task-x1' \
      "worktree=$slot" "project=$case_dir/project" 'kind=ship' 'mode=local-only' \
      'spawn_gen=teardown-test-task-x1' 'branch=fm/task-x1-own'
    if [ "$shape" = merged-pr ]; then
      append_pr_meta_url "$case_dir"
      add_gh_pr_merged_for_head "$case_dir" "$(git -C "$case_dir/project" rev-parse fm/task-x1-own)"
    fi
    printf 'unfinished task\n' > "$case_dir/state/task-x1.status"
    cp "$case_dir/state/task-x1.meta" "$case_dir/task-meta.before"
    cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$case_dir/pane-rows" ]; then cat "$case_dir/pane-rows"; elif [ -f "$case_dir/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$case_dir/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
printf '%s\n' "\$*" >> "$case_dir/endpoint.log"
exit 0
SH
    chmod +x "$case_dir/fakebin/tmux"
    fm_write_meta "$case_dir/live-task.meta.new" \
      "window=firstmate:fm-live-task" "endpoint_task_id=live-task" \
      "worktree=$slot" "project=$case_dir/project" "kind=ship" "spawn_gen=live"
    printf 'live task\n' > "$case_dir/live-task.status.new"
    git -C "$slot" rev-parse HEAD > "$case_dir/head.before"
    git -C "$slot" symbolic-ref HEAD > "$case_dir/branch.before"
    git -C "$slot" status --porcelain --untracked-files=all > "$case_dir/copy-status.before"
    git -C "$case_dir/project" for-each-ref --format='%(refname) %(objectname)' > "$case_dir/refs.before"
    add_window_swap_git_shim "$case_dir"
    start_window_fresh_allocator "$case_dir" "$POOL_LOCK" "$slot"
    rc=0
    FM_POOL_CASE="$case_dir" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    alloc_rc=0
    wait "$WINDOW_ALLOCATOR_PID" || alloc_rc=$?
    [ "$alloc_rc" = 0 ] || fail "$label: the fresh allocator failed"
    assert_equals 1 "$(cat "$case_dir/holds-at-swap" 2>/dev/null || true)" \
      "$label: the swap did not land after the early ownership proof"
    if [ "$shape" = unlanded ]; then
      expect_code 1 "$rc" "$label: an unlanded task must not retire records-only on a slot reassigned in the window"$'\n'"$(cat "$case_dir/stderr")"
      assert_grep "REFUSED: task task-x1's recorded copy $slot was reassigned to task live-task" "$case_dir/stderr" \
        "$label: the refusal did not name the reassigned slot"
      assert_grep 'its own branch fm/task-x1-own is not proved landed' "$case_dir/stderr" \
        "$label: the refusal lost its delivery proof boundary"
      cmp -s "$case_dir/task-meta.before" "$case_dir/state/task-x1.meta" || fail "$label: the retiring record changed"
      assert_present "$case_dir/state/task-x1.status" "$label: the retiring status was removed"
      assert_absent "$case_dir/state/task-x1.backlog-close" "$label: a pending backlog close was published"
      assert_absent "$case_dir/endpoint.log" "$label: the refused teardown touched an endpoint"
      [ "$(backlog_row_state "$case_dir")" = in_flight ] || fail "$label: the backlog row left In flight"
    else
      expect_code 0 "$rc" "$label: a merged recorded PR must complete records-only: $(cat "$case_dir/stderr")"
      assert_absent "$case_dir/state/task-x1.meta" "$label: the retiring record survived"
      grep -F "[x] task-x1" "$case_dir/data/backlog.md" >/dev/null || fail "$label: the backlog row was not closed"
      assert_grep 'https://github.com/example/repo/pull/7' "$case_dir/data/backlog.md" \
        "$label: the closed row does not record the merged PR"
      assert_no_grep 'local main' "$case_dir/data/backlog.md" \
        "$label: the closed row certifies a local-main landing read from the claimant copy"
    fi
    assert_absent "$case_dir/treehouse.log" "$label: the retiring task administered the pool"
    cmp -s "$case_dir/claim.after-swap" "${slot%/*}/.fm-slot-owner" || fail "$label: the new owner claim changed"
    jq -e '.worktrees[0].leased == true and .worktrees[0].lease_holder == "live-task"' \
      "$case_dir/pool/treehouse-state.json" >/dev/null \
      || fail "$label: the new owner lease changed: $(cat "$case_dir/pool/treehouse-state.json")"
    cmp -s "$case_dir/live-meta.before" "$case_dir/state/live-task.meta" || fail "$label: the new owner record changed"
    cmp -s "$case_dir/live-status.before" "$case_dir/state/live-task.status" || fail "$label: the new owner status changed"
    git -C "$slot" rev-parse HEAD | cmp -s - "$case_dir/head.before" || fail "$label: the claimant HEAD changed"
    git -C "$slot" symbolic-ref HEAD | cmp -s - "$case_dir/branch.before" || fail "$label: the claimant branch changed"
    git -C "$slot" status --porcelain --untracked-files=all | cmp -s - "$case_dir/copy-status.before" \
      || fail "$label: the claimant copy status changed"
    git -C "$case_dir/project" for-each-ref --format='%(refname) %(objectname)' | cmp -s - "$case_dir/refs.before" \
      || fail "$label: the refs changed"
  done
  pass 'a slot reassigned in the reservation window is proved again from the retiring record, never from the claimant copy'
}

# The enclosing-slot variant of the same window: the fresh spawn claims the
# slot the retiring task's nested copy sits in. The retiring task keeps its own
# reassociated copy in place and returns nothing; the new owner's claim, lease,
# record and slot bytes survive, and the reaper parks no refusal memo.
test_enclosing_reservation_window_reassignment_leaves_claimant_slot() {
  local case_dir slot copy lock rc=0 alloc_rc=0 worker own_alive=0
  make_nested_slot_case pool-window-reassigned-enclosing enclosing .claude/worktrees/x
  case_dir=$NESTED_CASE
  slot=$NESTED_SLOT
  copy=$NESTED_COPY
  printf '{"worktrees":[{"name":"1","path":"%s","leased":false}]}\n' "$slot" \
    > "$case_dir/pool/treehouse-state.json"
  fm_write_meta "$case_dir/live-task.meta.new" \
    "window=firstmate:fm-live-task" "endpoint_task_id=live-task" \
    "worktree=$slot" "project=$case_dir/project" "kind=ship" "spawn_gen=live"
  printf 'live task\n' > "$case_dir/live-task.status.new"
  printf 'spawn_gen=%s\nslot=%s\n' 'teardown-test-task-x1' "$slot" \
    > "$case_dir/state/task-x1.teardown-return-pending"
  printf 'g1.1.1\n' > "$case_dir/state/task-x1.busy-gen"
  printf 'v1 gen=g1.1.1 seq=1 state=idle source=claude-hook event=Stop ts=%s\n' "$(date +%s)" \
    > "$case_dir/state/task-x1.busy-state"
  git -C "$slot" rev-parse HEAD > "$case_dir/slot-head.before"
  git -C "$slot" symbolic-ref HEAD > "$case_dir/slot-branch.before"
  git -C "$slot" status --porcelain --untracked-files=all > "$case_dir/slot-status.before"
  git -C "$copy" rev-parse HEAD > "$case_dir/copy-head.before"
  git -C "$copy" symbolic-ref HEAD > "$case_dir/copy-branch.before"
  git -C "$case_dir/project" for-each-ref --format='%(refname) %(objectname)' > "$case_dir/refs.before"
  lock=$(FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' \
    _ "$ROOT" "$case_dir/project") \
    || fail "window-reassigned-enclosing: cannot resolve the shared Treehouse project lock"
  teardown_fixture_start "$copy" KILL sleep 300
  worker=$TEARDOWN_FIXTURE_PID
  sleep 0.3
  add_window_swap_git_shim "$case_dir"
  start_window_fresh_allocator "$case_dir" "$lock" "$slot"
  FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/code-root" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" NM_HOME="$case_dir/nm" FM_POOL_CASE="$case_dir" \
    PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-idle-session-reap.sh" reap > "$case_dir/reap.out" 2>&1 || rc=$?
  alloc_rc=0
  wait "$WINDOW_ALLOCATOR_PID" || alloc_rc=$?
  kill -0 "$worker" 2>/dev/null && own_alive=1
  teardown_fixture_stop "$worker"
  [ "$alloc_rc" = 0 ] || fail "window-reassigned-enclosing: the fresh allocator failed"
  [ "$own_alive" = 0 ] || fail "window-reassigned-enclosing: the retiring copy's leaked process survived"
  [ "$rc" = 0 ] || fail "window-reassigned-enclosing: the reaper run failed: $(cat "$case_dir/reap.out")"
  assert_equals 1 "$(cat "$case_dir/holds-at-swap" 2>/dev/null || true)" \
    "window-reassigned-enclosing: the swap did not land after the early ownership proof"
  [ "$(awk -F'\t' '$2 == "task-x1" { print $1 }' "$case_dir/reap.out")" = reaped ] \
    || fail "window-reassigned-enclosing: the retiring task was not completed records-only: $(cat "$case_dir/reap.out")"
  assert_absent "$case_dir/state/.idle-reap/task-x1.refused" \
    "window-reassigned-enclosing: the reassigned slot parked its record behind a refusal memo"
  assert_absent "$case_dir/state/task-x1.meta" "window-reassigned-enclosing: the retiring record survived"
  assert_absent "$case_dir/state/task-x1.status" "window-reassigned-enclosing: the retiring status survived"
  assert_absent "$case_dir/state/task-x1.teardown-return-pending" \
    "window-reassigned-enclosing: the retiring return-pending record survived"
  assert_absent "$case_dir/treehouse.log" "window-reassigned-enclosing: the retiring task administered the pool"
  [ -d "$copy" ] || fail "window-reassigned-enclosing: the retiring reassociated copy was removed"
  cmp -s "$case_dir/claim.after-swap" "${slot%/*}/.fm-slot-owner" \
    || fail "window-reassigned-enclosing: the new owner claim changed"
  jq -e '.worktrees[0].leased == true and .worktrees[0].lease_holder == "live-task"' \
    "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail "window-reassigned-enclosing: the new owner lease changed: $(cat "$case_dir/pool/treehouse-state.json")"
  cmp -s "$case_dir/live-meta.before" "$case_dir/state/live-task.meta" \
    || fail "window-reassigned-enclosing: the new owner record changed"
  cmp -s "$case_dir/live-status.before" "$case_dir/state/live-task.status" \
    || fail "window-reassigned-enclosing: the new owner status changed"
  git -C "$slot" rev-parse HEAD | cmp -s - "$case_dir/slot-head.before" \
    || fail "window-reassigned-enclosing: the claimant slot HEAD changed"
  git -C "$slot" symbolic-ref HEAD | cmp -s - "$case_dir/slot-branch.before" \
    || fail "window-reassigned-enclosing: the claimant slot branch changed"
  git -C "$slot" status --porcelain --untracked-files=all | cmp -s - "$case_dir/slot-status.before" \
    || fail "window-reassigned-enclosing: the claimant slot status changed"
  git -C "$copy" rev-parse HEAD | cmp -s - "$case_dir/copy-head.before" \
    || fail "window-reassigned-enclosing: the retiring copy HEAD changed"
  git -C "$copy" symbolic-ref HEAD | cmp -s - "$case_dir/copy-branch.before" \
    || fail "window-reassigned-enclosing: the retiring copy branch changed"
  git -C "$case_dir/project" for-each-ref --format='%(refname) %(objectname)' | cmp -s - "$case_dir/refs.before" \
    || fail "window-reassigned-enclosing: the claimant refs changed"
  pass 'a fresh allocation in the enclosing-slot window leaves the claimant slot and the retiring copy untouched'
}

test_slot_claim_and_copy_ownership_table() {
  local claimant shape landing label case_dir slot copy rc own_pid claimant_pid
  local own_owned own_alive claimant_alive head
  for claimant in this visible unregistered; do
    for shape in root nested; do
      for landing in landed unlanded; do
        label="ownership-$claimant-$shape-$landing"
        make_ownership_table_case "$label" "$claimant" "$shape" "$landing"
        case_dir=$OWN_TABLE_CASE
        slot=$OWN_TABLE_SLOT
        copy=$OWN_TABLE_COPY
        own_owned=1
        [ "$claimant" = this ] || [ "$shape" = nested ] || own_owned=0
        teardown_fixture_start "$copy" KILL sleep 300
        own_pid=$TEARDOWN_FIXTURE_PID
        claimant_pid=
        if [ "$claimant" != this ] && [ "$shape" = nested ]; then
          teardown_fixture_start "$slot" KILL sleep 300
          claimant_pid=$TEARDOWN_FIXTURE_PID
        fi
        sleep 0.3
        head=$(git -C "$copy" rev-parse HEAD)
        cp "$case_dir/state/task-x1.meta" "$case_dir/task-meta.before"
        cp "$case_dir/pool/1/.fm-slot-owner" "$case_dir/claim.before"
        cp "$case_dir/pool/treehouse-state.json" "$case_dir/lease.before"
        git -C "$slot" rev-parse HEAD > "$case_dir/slot-head.before"
        git -C "$slot" symbolic-ref -q HEAD > "$case_dir/slot-branch.before" || : > "$case_dir/slot-branch.before"
        git -C "$case_dir/project" for-each-ref --format='%(refname) %(objectname)' > "$case_dir/refs.before"
        rc=0
        FM_HOME="$case_dir/home" \
        FM_FAKE_AXI_STATUS="$(parked_axi_status_toon "$OWN_TABLE_BRANCH" "$head")" \
        FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
          run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        own_alive=0
        claimant_alive=0
        kill -0 "$own_pid" 2>/dev/null && own_alive=1
        [ -z "$claimant_pid" ] || ! kill -0 "$claimant_pid" 2>/dev/null || claimant_alive=1
        teardown_fixture_stop "$own_pid"
        [ -z "$claimant_pid" ] || teardown_fixture_stop "$claimant_pid"
        if [ "$landing" = landed ]; then
          expect_code 0 "$rc" "$label: a landed task must finish: $(cat "$case_dir/stderr")"
          assert_absent "$case_dir/state/task-x1.meta" "$label: the finished record survived"
          grep -F "[x] task-x1" "$case_dir/data/backlog.md" >/dev/null \
            || fail "$label: the backlog row was not closed"
          if [ "$own_owned" = 1 ]; then
            [ "$own_alive" = 0 ] || fail "$label: the retiring task's own leaked process survived"
          else
            [ "$own_alive" = 1 ] || fail "$label: the claimant's process was reaped"
            assert_absent "$case_dir/nm-abort.log" "$label: a run on the claimant's slot was aborted"
          fi
        else
          expect_code 1 "$rc" "$label: an unlanded task must refuse: $(cat "$case_dir/stderr")"
          cmp -s "$case_dir/task-meta.before" "$case_dir/state/task-x1.meta" \
            || fail "$label: the refusal changed the retiring record"
          assert_present "$case_dir/state/task-x1.status" "$label: the refusal removed the status"
          [ "$(backlog_row_state "$case_dir")" = in_flight ] \
            || fail "$label: the refused task's backlog row left In flight"
          assert_absent "$case_dir/endpoint.log" "$label: the refusal touched an endpoint"
          assert_absent "$case_dir/nm-abort.log" "$label: the refusal aborted a run"
          [ "$own_alive" = 1 ] || fail "$label: the refusal reaped a process before proving landing"
          assert_present "$case_dir/pool/1/.fm-slot-owner" "$label: the refusal dropped the slot claim"
          git -C "$case_dir/project" cat-file -e "$OWN_TABLE_BRANCH:undelivered.txt" \
            || fail "$label: the refusal lost the unlanded work"
        fi
        if [ "$claimant" = this ] && [ "$landing" = landed ]; then
          assert_grep "return --force $slot" "$case_dir/treehouse.log" "$label: the finished task's slot was not returned"
          assert_absent "$case_dir/pool/1/.fm-slot-owner" "$label: the finished task's claim survived"
          [ "$shape" != nested ] || assert_absent "$copy" "$label: the nested copy was not removed"
        else
          assert_absent "$case_dir/treehouse.log" "$label: the slot was administered without an owning claim or a finished record"
          cmp -s "$case_dir/claim.before" "$case_dir/pool/1/.fm-slot-owner" || fail "$label: the slot claim changed"
          cmp -s "$case_dir/lease.before" "$case_dir/pool/treehouse-state.json" || fail "$label: the pool lease changed"
          git -C "$slot" rev-parse HEAD | cmp -s - "$case_dir/slot-head.before" || fail "$label: the slot HEAD changed"
          [ "$claimant" = this ] || {
            git -C "$slot" symbolic-ref -q HEAD | cmp -s - "$case_dir/slot-branch.before" \
              || fail "$label: the claimant branch changed"
            assert_grep 'claimant untracked work' "$slot/scratch.txt" "$label: the claimant's work changed"
          }
          [ "$shape" != nested ] || assert_present "$copy/.git" "$label: the nested copy was removed"
          [ -z "$claimant_pid" ] || [ "$claimant_alive" = 1 ] || fail "$label: the claimant's process was reaped"
          git -C "$case_dir/project" for-each-ref --format='%(refname) %(objectname)' | cmp -s - "$case_dir/refs.before" \
            || fail "$label: refs changed"
        fi
      done
    done
  done
  pass 'a slot claim decides slot administration while the retiring copy decides runtime retirement, for every claimant and copy shape'
}

# A record re-pointed by bin/fm-control.sh reassociate names its earlier copies
# in prior_worktree=. Teardown still runs the landed-work test on the current
# copy, but leaves a current copy that is not a pool slot - and every prior
# copy - exactly as it is: no Treehouse return, no branch deletion.
test_reassociated_copies_are_left_in_place() {
  local case_dir rc old_fp
  case_dir=$(make_case reassociated-keep)
  mkdir -p "$case_dir/home/state"
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  git -C "$case_dir/project" worktree add -q -b fm/task-x1-old "$case_dir/old" main
  printf 'preserved scratch\n' > "$case_dir/old/scratch.txt"
  printf 'prior_worktree=%s\n' "$case_dir/old" >> "$case_dir/state/task-x1.meta"
  old_fp=$(git -C "$case_dir/old" rev-parse HEAD; git -C "$case_dir/old" status --porcelain --untracked-files=all)
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "reassociated-keep: a landed reassociated task should tear down"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "reassociated worktree $case_dir/wt left in place" "$case_dir/stdout" \
    "reassociated-keep: teardown did not report the current copy left in place"
  assert_grep "prior copy $case_dir/old (from a reassociation) was left untouched" "$case_dir/stdout" \
    "reassociated-keep: teardown did not report the preserved prior copy"
  assert_absent "$case_dir/treehouse.log" "reassociated-keep: teardown returned a copy it does not own"
  git -C "$case_dir/wt" symbolic-ref --quiet HEAD >/dev/null \
    || fail "reassociated-keep: the current copy's branch was detached"
  git -C "$case_dir/project" rev-parse --verify --quiet refs/heads/fm/task-x1 >/dev/null \
    || fail "reassociated-keep: the current copy's branch was deleted"
  [ "$old_fp" = "$(git -C "$case_dir/old" rev-parse HEAD; git -C "$case_dir/old" status --porcelain --untracked-files=all)" ] \
    || fail "reassociated-keep: the prior copy changed"
  assert_absent "$case_dir/state/task-x1.meta" "reassociated-keep: the task record was not removed"
  pass "teardown of a reassociated record keeps the non-pool current copy and every prior copy untouched"
}

# A record whose earlier pool slot was released by reassociate names it only as
# released_worktree=: still a reassociated record, so its non-pool current copy
# is left in place, but the released slot is no preserved custody to report.
test_released_slot_record_keeps_current_copy() {
  local case_dir rc
  case_dir=$(make_case reassociated-released)
  mkdir -p "$case_dir/home/state"
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  printf 'released_worktree=%s\n' "$case_dir/released-slot" >> "$case_dir/state/task-x1.meta"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "reassociated-released: a landed reassociated task should tear down"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "reassociated worktree $case_dir/wt left in place" "$case_dir/stdout" \
    "reassociated-released: teardown did not leave the non-pool current copy in place"
  assert_no_grep "prior copy" "$case_dir/stdout" "reassociated-released: a released slot was reported as preserved custody"
  assert_absent "$case_dir/treehouse.log" "reassociated-released: teardown returned a copy it does not own"
  git -C "$case_dir/project" rev-parse --verify --quiet refs/heads/fm/task-x1 >/dev/null \
    || fail "reassociated-released: the current copy's branch was deleted"
  assert_absent "$case_dir/state/task-x1.meta" "reassociated-released: the task record was not removed"
  pass "teardown of a record whose old slot was released keeps the non-pool current copy"
}

test_reassociated_unlanded_copy_still_refuses() {
  local case_dir rc
  case_dir=$(make_case reassociated-unlanded)
  mkdir -p "$case_dir/home/state"
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" unlanded.txt "unlanded work"
  git -C "$case_dir/project" worktree add -q -b fm/task-x1-old "$case_dir/old" main
  printf 'prior_worktree=%s\n' "$case_dir/old" >> "$case_dir/state/task-x1.meta"
  cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "reassociated-unlanded: unlanded work in the current copy must still refuse"
  cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" \
    || fail "reassociated-unlanded: the refusal changed the task record"
  pass "teardown of a reassociated record still refuses unlanded work in the current copy"
}

# Another task's preserved prior copy is live custody: a teardown whose pool slot
# some record still names in prior_worktree= refuses rather than returning it.
test_slot_named_as_another_prior_copy_refuses() {
  local case_dir rc slot
  case_dir=$(make_case prior-copy-collision)
  mkdir -p "$case_dir/home/state" "$case_dir/pool/1"
  git -C "$case_dir/project" worktree move "$case_dir/wt" "$case_dir/pool/1/project"
  printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"task-x1"}]}\n' \
    "$case_dir/pool/1/project" > "$case_dir/pool/treehouse-state.json"
  slot=$(cd "$case_dir/pool/1/project" && pwd -P)
  wt_commit_at() { git -C "$slot" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "$1"; }
  wt_commit_at "shippable work"
  git -C "$slot" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
    "worktree=$slot" "project=$case_dir/project" \
    "kind=ship" "mode=no-mistakes" "spawn_gen=teardown-test-task-x1"
  mkdir -p "$case_dir/elsewhere"
  fm_write_meta "$case_dir/state/other.meta" "worktree=$case_dir/elsewhere" \
    "prior_worktree=$slot" "kind=ship"
  cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "prior-copy-collision: teardown must refuse a slot another record preserves"
  assert_grep "is also task other's recorded prior_worktree" "$case_dir/stderr" \
    "prior-copy-collision: the refusal did not name the preserving record"
  cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" \
    || fail "prior-copy-collision: the refusal changed the task record"
  assert_present "$slot" "prior-copy-collision: the slot was removed"
  pass "teardown refuses to return a pool slot another record preserves as a prior copy"
}

# A task's own prior copies never refuse its own teardown outright. A prior
# copy nested in a pool slot the return sweeps away must be proved disposable,
# and a plain directory cannot be: those cases refuse and change nothing, with
# or without --force. A prior copy that IS the slot (reached through a symlink)
# or that encloses it loses nothing beyond the current copy the landed-work test
# covers, so teardown returns the slot and leaves an enclosing prior untouched.
# A non-pool current copy is never returned, so no prior copy blocks it.
test_own_prior_copies_block_only_an_unproven_pool_return() {
  local case_dir rc slot prior shape force pool label
  for pool in ordinary pool; do
    for shape in return ancestor descendant; do
      for force in normal force; do
        label="nested-prior-$pool-$shape-$force"
        case_dir=$(make_case "$label")
        mkdir -p "$case_dir/home/state"
        slot=$case_dir/wt
        cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
        if [ "$pool" = pool ]; then
          mkdir -p "$case_dir/pool/1"
          git -C "$case_dir/project" worktree move "$slot" "$case_dir/pool/1/project"
          printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"task-x1"}]}\n' \
    "$case_dir/pool/1/project" > "$case_dir/pool/treehouse-state.json"
          slot=$case_dir/pool/1/project
        fi
        ln -s "$slot" "$case_dir/copy-A"
        case "$shape" in
          return) prior=$case_dir/copy-A ;;
          ancestor) prior=${slot%/*} ;;
          descendant)
            mkdir -p "$slot/nested-B"
            printf 'preserved B work\n' > "$slot/nested-B/scratch.txt"
            prior=$case_dir/copy-A/nested-B
            ;;
        esac
        fm_write_meta "$case_dir/state/task-x1.meta" \
          "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
          "worktree=$slot" "project=$case_dir/project" \
          "kind=ship" "mode=no-mistakes" "spawn_gen=teardown-test-task-x1" \
          "prior_worktree=$prior"
        cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
        rc=0
        if [ "$force" = force ]; then
          FM_HOME="$case_dir/home" \
            run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        else
          FM_HOME="$case_dir/home" \
            run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        fi
        if [ "$shape" = descendant ]; then
          assert_absent "$case_dir/treehouse.log" "$label: cleanup returned a copy"
          assert_grep "preserved B work" "$slot/nested-B/scratch.txt" "$label: nested prior content changed"
          if [ "$pool" = ordinary ] && [ "$force" = force ]; then
            expect_code 0 "$rc" "$label: a teardown that returns nothing must not be blocked by its own prior copy: $(cat "$case_dir/stderr")"
            assert_grep "reassociated worktree $slot left in place" "$case_dir/stdout" \
              "$label: the current copy was not left in place"
            assert_absent "$case_dir/state/task-x1.meta" "$label: the task record was not removed"
            continue
          fi
          expect_code 1 "$rc" "$label: unproven work must refuse cleanup"
          if [ "$pool" = pool ]; then
            assert_grep "recorded prior_worktree" "$case_dir/stderr" "$label: refusal did not identify the prior copy"
            assert_grep "not a Git worktree root" "$case_dir/stderr" "$label: refusal did not name the reason"
          else
            assert_grep "has uncommitted changes" "$case_dir/stderr" \
              "$label: the landed-work test did not report the untracked prior work"
          fi
          cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" || fail "$label: task metadata changed"
          continue
        fi
        expect_code 0 "$rc" "$label: an own prior copy the return does not sweep must not block teardown: $(cat "$case_dir/stderr")"
        assert_absent "$case_dir/state/task-x1.meta" "$label: the task record was not removed"
        if [ "$pool" = pool ]; then
          assert_grep "return --force $slot" "$case_dir/treehouse.log" "$label: the pool slot was not returned"
        else
          assert_absent "$case_dir/treehouse.log" "$label: a non-pool copy was returned"
          assert_grep "reassociated worktree $slot left in place" "$case_dir/stdout" \
            "$label: the current copy was not left in place"
        fi
        if [ "$shape" = ancestor ]; then
          assert_grep "prior copy $prior (from a reassociation) was left untouched" "$case_dir/stdout" \
            "$label: the enclosing prior copy was not named as left untouched"
          assert_present "$prior" "$label: the enclosing prior copy was removed"
        elif [ "$pool" = pool ]; then
          assert_no_grep "prior copy" "$case_dir/stdout" "$label: the returned slot was still reported as a prior copy"
        fi
      done
    done
  done
  pass "own prior copies refuse only a pool return that cannot prove them landed; a prior that is or encloses the slot does not block it, with or without --force"
}

# The reverse nested shape whose prior copy is not under .claude/: the slot is
# the current copy, and its landed-work test must not count the task's own
# nested prior copy as the slot's dirt. Teardown proves the nested copy,
# removes it, and returns the slot.
test_reverse_nested_prior_outside_claude_tears_down() {
  local case_dir rc
  make_nested_slot_case reverse-nested-plain reverse nested-v2
  case_dir=$NESTED_CASE
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "reverse-nested-plain: a landed slot with its own landed nested prior copy must tear down: $(cat "$case_dir/stderr")"
  assert_no_grep "uncommitted changes" "$case_dir/stderr" "reverse-nested-plain: the nested prior copy was counted as the slot's dirt"
  assert_absent "$NESTED_COPY" "reverse-nested-plain: the nested prior copy was not removed before the return"
  assert_grep "return --force $NESTED_SLOT" "$case_dir/treehouse.log" "reverse-nested-plain: the slot was not returned"
  assert_absent "$case_dir/pool/1/.fm-slot-owner" "reverse-nested-plain: the slot claim survived the task"
  git -C "$case_dir/project" rev-parse --verify --quiet refs/heads/fm/task-x1-v2 >/dev/null \
    || fail "reverse-nested-plain: the nested prior copy's branch was deleted"
  assert_absent "$case_dir/state/task-x1.meta" "reverse-nested-plain: the task record was not removed"
  pass "the reverse nested shape with a prior copy outside .claude/ proves and removes it, then returns the slot"
}

# A stale index.lock in the enclosing slot makes the first return fail; while
# teardown waits, the slot gains work. Once the stale lock is removed the slot is
# proved again before the reset, with or without --force, so the late work stops
# teardown, nothing is returned, and the slot keeps it.
test_nested_slot_stale_lock_cleanup_reproves_the_slot() {
  local case_dir rc lock force label
  for force in normal force; do
    label="nested-stale-lock-$force"
    make_nested_slot_case "$label" enclosing .claude/worktrees/x
    case_dir=$NESTED_CASE
    cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = return ] || exit 0
wt=\${@: -1}
lock=\$(git -C "\$wt" rev-parse --path-format=absolute --git-path index.lock 2>/dev/null || true)
if [ -n "\$lock" ] && [ -e "\$lock" ]; then
  printf 'late slot work\n' > "\$wt/late.txt"
  echo "fatal: Unable to create '\$lock': File exists." >&2
  exit 128
fi
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
    chmod +x "$case_dir/fakebin/treehouse"
    add_lsof_no_holder "$case_dir"
    lock=$(git_index_lock_path "$NESTED_SLOT")
    : > "$lock"
    touch -t 200001010000 "$lock"
    rc=0
    if [ "$force" = force ]; then
      FM_HOME="$case_dir/home" FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
        run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    else
      FM_HOME="$case_dir/home" FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
        run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    fi
    expect_code 1 "$rc" "$label: the slot's late work must stop the reset: $(cat "$case_dir/stderr")"
    assert_grep "removed provably-stale git lock" "$case_dir/stderr" "$label: the stale lock was not cleaned up"
    assert_grep "claimed pool slot $NESTED_SLOT, which has uncommitted or untracked-unignored changes" "$case_dir/stderr" \
      "$label: the refusal did not name the slot and the reason"
    assert_absent "$case_dir/treehouse.log" "$label: the slot was returned"
    assert_grep "late slot work" "$NESTED_SLOT/late.txt" "$label: the slot lost its late work"
    assert_present "$case_dir/state/task-x1.meta" "$label: the task record was removed"
  done
  pass "a stale-lock cleanup in the enclosing slot proves it again before the reset, with or without --force"
}

# A refusal at the enclosing slot's post-lock proof comes after the nested
# current copy was already removed. A re-run must still find the slot - through
# the task's own prior copy, or for a record with no prior_worktree= line
# through where the removed copy was - prove it again, and return it only once
# its work is landed or anchored, never retire the record and leave the slot
# claimed but unproved. --force does not waive that proof.
test_nested_slot_reproof_refusal_is_rerunnable() {
  local case_dir rc lock shape label
  for shape in enclosing plain; do
    label="nested-reproof-rerun-$shape"
    nested_fixture "$label" "$shape" mine landed
    case_dir=$NESTED_CASE
    stale_lock_late_work_treehouse "$case_dir"
    lock=$(git_index_lock_path "$NESTED_SLOT")
    : > "$lock"
    touch -t 200001010000 "$lock"
    rc=0
    FM_HOME="$case_dir/home" FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "$label: the first teardown must stop at the slot's late work: $(cat "$case_dir/stderr")"
    assert_absent "$NESTED_COPY" "$label: the first teardown had not yet removed the nested copy"
    assert_no_grep "nothing was changed" "$case_dir/stderr" "$label: the post-lock refusal claimed nothing was changed"

    git -C "$NESTED_SLOT" add late.txt
    git -C "$NESTED_SLOT" commit -qm "late slot work"
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
    expect_code 1 "$rc" "$label: a plain re-run must prove the slot again: $(cat "$case_dir/stderr2")"
    assert_grep "claimed pool slot $NESTED_SLOT" "$case_dir/stderr2" "$label: the re-run refusal did not name the slot"
    assert_grep "neither landed nor held" "$case_dir/stderr2" "$label: the re-run refusal did not name the reason"
    assert_present "$case_dir/state/task-x1.meta" "$label: the re-run retired the record with the slot unproved"
    assert_present "$case_dir/pool/1/.fm-slot-owner" "$label: the re-run dropped the slot claim"
    assert_absent "$case_dir/treehouse.log" "$label: the re-run returned the unproved slot"

    git -C "$NESTED_SLOT" push -q origin HEAD:main
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout3" 2> "$case_dir/stderr3" || rc=$?
    expect_code 0 "$rc" "$label: a plain re-run with the slot's work landed must finish: $(cat "$case_dir/stderr3")"
    assert_grep "return --force $NESTED_SLOT" "$case_dir/treehouse.log" "$label: the landed slot was not returned"
    assert_absent "$case_dir/pool/1/.fm-slot-owner" "$label: the slot claim survived the task"
    assert_absent "$case_dir/state/task-x1.meta" "$label: the task record was not removed"
    assert_absent "$case_dir/state/task-x1.backlog-close" "$label: the backlog-close marker survived"
    assert_absent "$case_dir/state/task-x1.teardown-return-pending" "$label: the return-pending marker survived"
  done
  pass "a plain re-run after the post-lock refusal proves the enclosing slot again and returns it once its work lands, for a prior and a plain record"
}

# Defect 7: the nested copy is removed before the slot's post-lock proof, so a
# re-run has no copy left to test for landed work. A local-only ship with no
# recorded PR must still finish with a plain re-run, recorded as landed on local
# main and never as dropped, with no --force and no captain words.
test_nested_rerun_local_only_ship_is_recorded_landed() {
  local case_dir rc lock label=nested-rerun-local-only
  make_nested_slot_case "$label" enclosing .claude/worktrees/x local-only
  case_dir=$NESTED_CASE
  seed_backlog_in_flight "$case_dir"
  stale_lock_late_work_treehouse "$case_dir"
  printf 'nested ship work\n' > "$NESTED_COPY/ship.txt"
  git -C "$NESTED_COPY" add ship.txt
  git -C "$NESTED_COPY" -c user.email=t@t -c user.name=t commit -qm "nested ship work"
  git -C "$case_dir/project" merge -q --ff-only fm/task-x1-v2
  lock=$(git_index_lock_path "$NESTED_SLOT")
  : > "$lock"
  touch -t 200001010000 "$lock"
  rc=0
  FM_HOME="$case_dir/home" FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "$label: the first teardown must stop at the slot's late work: $(cat "$case_dir/stderr")"
  assert_absent "$NESTED_COPY" "$label: the nested copy was not removed by the first teardown"

  git -C "$NESTED_SLOT" add late.txt
  git -C "$NESTED_SLOT" -c user.email=t@t -c user.name=t commit -qm "late slot work"
  git -C "$case_dir/project" -c user.email=t@t -c user.name=t merge -q --no-edit "$(git -C "$NESTED_SLOT" rev-parse HEAD)"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "$label: a plain re-run of a landed local-only ship must finish: $(cat "$case_dir/stderr2")"
  assert_no_grep "get the captain's own words" "$case_dir/stderr2" "$label: the re-run asked for captain words for landed work"
  assert_grep "return --force $NESTED_SLOT" "$case_dir/treehouse.log" "$label: the landed slot was not returned"
  assert_absent "$case_dir/state/task-x1.meta" "$label: the task record was not removed"
  assert_absent "$case_dir/data/task-x1/captain-drop.md" "$label: landed work was recorded as a captain drop"
  grep -F "[x] task-x1" "$case_dir/data/backlog.md" >/dev/null || fail "$label: the backlog row was not closed"
  assert_no_grep "dropped" "$case_dir/data/backlog.md" "$label: landed work was recorded as dropped"
  assert_grep "local main" "$case_dir/data/backlog.md" "$label: the row does not record the local-main landing"
  pass "a plain re-run of a landed local-only nested ship is recorded as landed, not dropped"
}

teardown_test_cases=(
test_reassigned_dirty_slot_retires_only_finished_task
test_reservation_window_reassignment_retires_records_only
test_reservation_window_reassignment_reproves_own_landing
test_enclosing_reservation_window_reassignment_leaves_claimant_slot
test_slot_claim_and_copy_ownership_table
test_reassociated_copies_are_left_in_place
test_reassociated_unlanded_copy_still_refuses
test_released_slot_record_keeps_current_copy
test_slot_named_as_another_prior_copy_refuses
test_own_prior_copies_block_only_an_unproven_pool_return
test_reverse_nested_prior_outside_claude_tears_down
test_nested_slot_stale_lock_cleanup_reproves_the_slot
test_nested_slot_reproof_refusal_is_rerunnable
test_nested_rerun_local_only_ship_is_recorded_landed
test_tasktmp_preserves_current_and_prior_reassociated_copies
test_tasktmp_checks_all_other_copy_fields_in_both_directions
test_secondmate_home_preserves_other_tasks_prior_copy
)

set -e
fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
