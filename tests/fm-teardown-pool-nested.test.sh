#!/usr/bin/env bash
# Pool slots, leases, custody, and returns for bin/fm-teardown.sh, split from
# tests/fm-teardown-pool.test.sh: skipped copies that stay leased or are
# released, return-pending records and their retries, the nested re-run matrix,
# project-custody waits, and subordinate cleanup custody.
# docs/fm-test-portable-shards.md#teardown-groups maps the other teardown groups.
# Shared fixtures: tests/fm-teardown-helpers.sh.
# Usage: bash tests/fm-teardown-pool-nested.test.sh [test_function_name ...]

set -u

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"


# Returning the enclosing slot sweeps more than the nested current copy, so the
# safety steps run on every copy swept: a launch agent rooted in the slot, which
# no record proves the task's, refuses before any run is aborted or process
# signalled, and once its owner has removed it a re-run aborts the run parked on
# the slot's own branch before the return.
test_nested_slot_return_concludes_runs_and_agents_on_the_slot() {
  local case_dir rc pid label agent_root slot_head
  make_nested_slot_case nested-slot-safety enclosing .claude/worktrees/x
  case_dir=$NESTED_CASE
  add_fake_launchctl "$case_dir"
  agent_root="$NESTED_SLOT/.claude/nm/h"
  mkdir -p "$agent_root"
  teardown_fixture_start "$agent_root" KILL sleep 300
  pid=$TEARDOWN_FIXTURE_PID
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "nested-slot-safety: setup daemon did not start"
  label="$NM_AGENT_PREFIX.5107aa11"
  add_nm_launch_agent "$case_dir" 5107aa11 "$agent_root" "$pid"
  slot_head=$(git -C "$NESTED_SLOT" rev-parse HEAD)
  rc=0
  FM_HOME="$case_dir/home" FM_LAUNCH_AGENTS_DIR="$case_dir/launchagents" \
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$slot_head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  kill -0 "$pid" 2>/dev/null || fail "nested-slot-safety: the agent's daemon was signalled"
  expect_code 1 "$rc" "nested-slot-safety: an in-slot agent must refuse: $(tail -3 "$case_dir/stderr")"
  assert_grep "REFUSED: no-mistakes launch agent $label" "$case_dir/stderr" "nested-slot-safety: the refusal did not name the agent"
  assert_absent "$case_dir/nm-abort.log" "nested-slot-safety: a run was aborted before the refusal"
  assert_no_grep bootout "$case_dir/launchctl-calls" "nested-slot-safety: the unproven agent was booted out"
  assert_present "$case_dir/launchagents/$label.plist" "nested-slot-safety: the plist was moved"
  assert_present "$NESTED_COPY" "nested-slot-safety: the nested copy was removed"
  [ ! -e "$case_dir/treehouse.log" ] || fail "nested-slot-safety: the slot was returned"
  # The agent's owner unloads it and moves its plist aside.
  rm -f "$case_dir/launchagents/$label.plist" "$case_dir/launchctl-loaded/$label"
  teardown_fixture_stop "$pid"
  rc=0
  FM_HOME="$case_dir/home" FM_LAUNCH_AGENTS_DIR="$case_dir/launchagents" \
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$slot_head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "nested-slot-safety: the re-run must finish: $(tail -3 "$case_dir/stderr2")"
  assert_absent "$NESTED_COPY" "nested-slot-safety: the nested copy was not removed"
  assert_grep "return --force $NESTED_SLOT" "$case_dir/treehouse.log" "nested-slot-safety: the slot was not returned"
  pass "an in-slot launch agent refuses before any signal, and once removed the re-run removes the nested copy and returns the slot"
}

test_shared_nested_copy_concludes_only_its_own_runtime() {
  local ownership case_dir head rc worker_pid root_pid root_label own_survived root_survived late
  for ownership in duplicate own foreign late; do
    make_nested_slot_case "shared-nested-runtime-$ownership" enclosing .claude/worktrees/x
    case_dir=$NESTED_CASE
    printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"parked"}]}\n' "$NESTED_SLOT" > "$case_dir/pool/treehouse-state.json"
    fm_write_meta "$case_dir/state/parked.meta" "worktree=$NESTED_SLOT" "kind=ship"
    cp "$case_dir/state/parked.meta" "$case_dir/parked.before"
    add_fake_launchctl "$case_dir"
    mkdir -p "$NESTED_SLOT/.claude/nm/h"
    if [ "$ownership" = late ]; then
      local ready_file="$case_dir/late-trap.ready" i=0
      late="$NESTED_COPY/late.txt"
      teardown_fixture_start "$NESTED_COPY" TERM bash -c \
        'child=; trap "printf \"late work\\n\" > \"$1\"; [ -z \"\$child\" ] || kill \"\$child\" 2>/dev/null || true; exit 0" TERM; sleep 300 & child=$!; : > "$2"; wait "$child"' \
        _ "$late" "$ready_file"
      worker_pid=$TEARDOWN_FIXTURE_PID
      while [ ! -e "$ready_file" ] && [ "$i" -lt 100 ]; do
        sleep 0.05
        i=$((i + 1))
      done
      [ -e "$ready_file" ] || fail "shared-nested-runtime-late: late-work fixture never armed its TERM trap"
      cp "$case_dir/state/task-x1.meta" "$case_dir/own.before"
    else
      teardown_fixture_start "$NESTED_COPY" KILL perl -e 'sleep'
      worker_pid=$TEARDOWN_FIXTURE_PID
    fi
    teardown_fixture_start "$NESTED_SLOT/.claude/nm/h" KILL perl -e 'sleep'
    root_pid=$TEARDOWN_FIXTURE_PID
    root_label="$NM_AGENT_PREFIX.5a11c002"
    add_nm_launch_agent "$case_dir" 5a11c002 "$NESTED_SLOT/.claude/nm/h" "$root_pid"
    if [ "$ownership" = duplicate ]; then
      fm_write_meta "$case_dir/state/other-nested.meta" "worktree=$NESTED_COPY" "kind=ship"
      cp "$case_dir/state/other-nested.meta" "$case_dir/other.before"
      cp "$case_dir/state/task-x1.meta" "$case_dir/own.before"
    fi
    late=
    if [ "$ownership" = late ]; then
      :
    fi
    head=$(git -C "$NESTED_COPY" rev-parse HEAD)
    rc=0
    FM_HOME="$case_dir/home" FM_LAUNCH_AGENTS_DIR="$case_dir/launchagents" \
      FM_FAKE_AXI_STATUS="$(parked_axi_status_toon "$([ "$ownership" = foreign ] && printf fm/foreign || printf fm/task-x1-v2)" "$head")" \
      FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" FM_FAKE_NM_ABORT_WRITES="$late" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    own_survived=0
    root_survived=0
    kill -0 "$worker_pid" 2>/dev/null && own_survived=1
    kill -0 "$root_pid" 2>/dev/null && root_survived=1
    teardown_fixture_stop "$worker_pid"
    teardown_fixture_stop "$root_pid"
    if [ "$ownership" = duplicate ]; then
      expect_code 1 "$rc" "duplicate nested custody must refuse before any runtime cleanup: $(cat "$case_dir/stderr")"
      assert_grep 'other-nested' "$case_dir/stderr" 'the refusal must name the other nested owner'
      [ "$own_survived$root_survived" = 11 ] || fail 'duplicate-copy refusal signalled a live process'
      assert_absent "$case_dir/nm-abort.log" 'duplicate-copy refusal aborted the parked run'
      assert_absent "$case_dir/state/task-x1.teardown-processes" 'duplicate-copy refusal recorded signal targets'
      assert_present "$case_dir/launchagents/$root_label.plist" 'duplicate-copy refusal removed the root launch agent'
      assert_no_grep 'bootout' "$case_dir/launchctl-calls" 'duplicate-copy refusal unloaded a launch agent'
      cmp -s "$case_dir/own.before" "$case_dir/state/task-x1.meta" || fail 'duplicate-copy refusal changed its own record'
      cmp -s "$case_dir/other.before" "$case_dir/state/other-nested.meta" || fail 'duplicate-copy refusal changed the other nested record'
      cmp -s "$case_dir/parked.before" "$case_dir/state/parked.meta" || fail 'duplicate-copy refusal changed the parked root record'
      assert_present "$NESTED_COPY" 'duplicate-copy refusal removed the nested copy'
      assert_absent "$case_dir/treehouse.log" 'duplicate-copy refusal returned the slot'
      continue
    fi
    if [ "$ownership" = late ]; then
      expect_code 1 "$rc" "late work in the own nested copy must keep its custody: $(cat "$case_dir/stderr")"
      assert_grep "worktree $NESTED_COPY has uncommitted changes" "$case_dir/stderr" 'the refusal did not name the late work'
      assert_present "$NESTED_COPY/late.txt" 'the refusal lost the late work'
      cmp -s "$case_dir/own.before" "$case_dir/state/task-x1.meta" || fail 'late-work refusal retired or changed its own record'
      assert_grep 'task=task-x1' "$case_dir/pool/1/.fm-slot-owner" 'late-work refusal released the shared-slot claim'
      cmp -s "$case_dir/parked.before" "$case_dir/state/parked.meta" || fail 'late-work refusal changed the parked root record'
      [ "$root_survived" = 1 ] || fail "late-work refusal killed the parked root's daemon"
      assert_absent "$case_dir/treehouse.log" 'late-work refusal returned the slot'
      continue
    fi
    expect_code 0 "$rc" "$ownership: shared nested cleanup must succeed: $(cat "$case_dir/stderr")"
    [ "$own_survived" = 0 ] || fail "$ownership: the retiring task's own process survived"
    [ "$root_survived" = 1 ] || fail "$ownership: the parked root's daemon was killed"
    assert_absent "$case_dir/nm-abort.log" 'retired no-mistakes abort was invoked'
    assert_present "$case_dir/launchagents/$root_label.plist" 'the parked root launch agent was removed'
    assert_no_grep "bootout gui/$(id -u)/$root_label" "$case_dir/launchctl-calls" 'the parked root launch agent was unloaded'
    assert_present "$NESTED_COPY" 'shared cleanup removed the own nested copy'
    assert_absent "$case_dir/treehouse.log" 'shared cleanup returned the slot'
    assert_absent "$case_dir/state/task-x1.meta" 'the finished task record survived'
    cmp -s "$case_dir/parked.before" "$case_dir/state/parked.meta" || fail 'shared cleanup changed the parked record'
  done
  pass 'shared nested cleanup concludes an owned run and reaps its process, preserving the parked root, its launch agent, foreign runs and late work'
}

test_other_record_copy_overlap_is_component_aware() {
  local case_dir field direction rc recorded proceeds
  for field in worktree home prior_worktree; do
    for direction in ancestor descendant sibling exact; do
      case_dir=$(make_case "other-overlap-$field-$direction")
      mkdir -p "$case_dir/home/state" "$case_dir/wt/nested" "$case_dir/wt-sibling"
      write_meta "$case_dir" no-mistakes ship
      land_shippable_commit "$case_dir"
      ln -s "$case_dir/wt" "$case_dir/copy"
      cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
      case "$direction" in
        ancestor) recorded=$case_dir ;;
        descendant) recorded=$case_dir/copy/nested ;;
        sibling) recorded=$case_dir/wt-sibling ;;
        exact) recorded=$case_dir/wt ;;
      esac
      # Another task's current worktree= is refused only on an exact path match,
      # as on origin/main; home= and prior_worktree= keep the component-aware
      # overlap, so a copy nested inside or around the target still refuses.
      proceeds=0
      case "$direction" in
        sibling) proceeds=1 ;;
        ancestor|descendant) [ "$field" != worktree ] || proceeds=1 ;;
      esac
      fm_write_meta "$case_dir/state/other.meta" "$field=$recorded" "kind=ship"
      cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
      rc=0
      FM_HOME="$case_dir/home" FM_TEST_TREEHOUSE_LOG="$case_dir/treehouse.log" \
        run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      if [ "$proceeds" = 1 ]; then
        expect_code 0 "$rc" "other-overlap-$field-$direction: this custody must not block cleanup"
        assert_absent "$case_dir/state/task-x1.meta" "other-overlap-$field-$direction: task was not retired"
      else
        expect_code 1 "$rc" "other-overlap-$field-$direction: overlapping custody must refuse cleanup"
        assert_grep "is also task other's recorded $field" "$case_dir/stderr" \
          "other-overlap-$field-$direction: refusal did not identify the conflicting field"
        cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" \
          || fail "other-overlap-$field-$direction: refusal changed metadata"
        assert_absent "$case_dir/treehouse.log" "other-overlap-$field-$direction: cleanup returned a copy"
      fi
      assert_present "$case_dir/state/other.meta" "other-overlap-$field-$direction: other record changed"
    done
  done
  pass "other home and prior custody overlap refuses in both directions, another task's worktree only on an exact match, and siblings never"
}

test_forced_descendant_preserved_copy_refuses_before_cleanup() {
  local case_dir home prior where rc
  for where in child home; do
    case_dir=$(make_case "descendant-prior-$where")
    write_meta "$case_dir" local-only secondmate
    configure_secondmate_with_tmux_children "$case_dir"
    home=$case_dir/secondmate-home
    if [ "$where" = child ]; then
      prior=$case_dir/child-b-wt/prior
    else
      prior=$home/preserved-copy
    fi
    mkdir -p "$prior"
    printf 'preserved child work\n' > "$prior/scratch.txt"
    printf 'prior_worktree=%s\n' "$prior" >> "$home/state/child-b.meta"
    cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
    cp "$home/state/child-b.meta" "$case_dir/child.before"
    cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
    rc=0
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "descendant-prior-$where: cascade must preserve child prior custody"
    assert_grep "preserved prior_worktree" "$case_dir/stderr" \
      "descendant-prior-$where: refusal did not identify preserved custody"
    cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" \
      || fail "descendant-prior-$where: parent metadata changed"
    cmp -s "$case_dir/child.before" "$home/state/child-b.meta" \
      || fail "descendant-prior-$where: child metadata changed"
    assert_present "$home/state/child-a.meta" "descendant-prior-$where: earlier child was retired"
    assert_absent "$case_dir/treehouse.log" "descendant-prior-$where: earlier child copy was returned"
    assert_grep "preserved child work" "$prior/scratch.txt" "descendant-prior-$where: prior work changed"
  done
  pass "forced descendant admission preserves prior copies inside child worktrees and retiring homes before any cascade cleanup"
}

test_forced_nested_secondmate_admits_only_locked_current_copies() {
  local shape case_dir home child_home wt sibling_wt rc field owner_home owner_meta slot_head
  for shape in admitted prior external-worktree external-home external-prior_worktree unavailable reassigned-root reassigned-peer reassigned-inside; do
    case_dir=$(make_case "nested-home-admission-$shape")
    home="$case_dir/secondmate-home"
    child_home="$case_dir/disjoint-child-home"
    wt="$child_home/pool/1/project"
    case "$shape" in
      reassigned-root|reassigned-peer) wt="$case_dir/external-pool/1/project" ;;
    esac
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" \
      "$child_home/state" "$child_home/data" "$child_home/config" "$child_home/projects"
    mkdir -p "$case_dir/home/state" "$case_dir/home/data" "$case_dir/test-root"
    ln -s "$ROOT/bin" "$case_dir/test-root/bin"
    printf 'task-x1\n' > "$home/.fm-secondmate-home"
    printf 'nested-sm\n' > "$child_home/.fm-secondmate-home"
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$case_dir/home" > "$home/.fm-secondmate-parent"
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$home" > "$child_home/.fm-secondmate-parent"
    printf '# Secondmates\n- task-x1 - parent fixture (home: %s; scope: fixture; projects: alpha; added 2026-10-08)\n' \
      "$home" > "$case_dir/home/data/secondmates.md"
    printf '# Secondmates\n- nested-sm - child fixture (home: %s; scope: fixture; projects: alpha; added 2026-10-08)\n' \
      "$child_home" > "$home/data/secondmates.md"
    fm_write_meta "$case_dir/state/task-x1.meta" \
      "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
      "worktree=$home" "project=$case_dir/project" "kind=secondmate" "mode=local-only"
    printf 'home=%s\n' "$home" >> "$case_dir/state/task-x1.meta"
    fm_write_meta "$home/state/nested-sm.meta" \
      "window=firstmate:fm-nested-sm" "endpoint_task_id=nested-sm" \
      "worktree=$child_home" "home=$child_home" "project=$case_dir/project" \
      "kind=secondmate" "mode=local-only"
    mkdir -p "${wt%/*}"
    git -C "$case_dir/project" worktree add -q -b fm/grandchild "$wt" main
    printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"grandchild"}]}\n' \
      "$wt" > "${wt%/*/*}/treehouse-state.json"
    printf 'task=grandchild\nhome=%s\n' "$child_home" > "${wt%/*}/.fm-slot-owner"
    fm_write_meta "$child_home/state/grandchild.meta" \
      "window=firstmate:fm-grandchild" "endpoint_task_id=grandchild" \
      "worktree=$wt" "project=$case_dir/project" "kind=ship" "mode=local-only"
    sibling_wt="$case_dir/sibling-wt"
    git -C "$case_dir/project" worktree add -q -b fm/z-sibling "$sibling_wt" main
    fm_write_meta "$home/state/z-sibling.meta" \
      "window=firstmate:fm-z-sibling" "endpoint_task_id=z-sibling" \
      "worktree=$sibling_wt" "project=$case_dir/project" "kind=ship" "mode=local-only"
    case "$shape" in
      prior) printf 'prior_worktree=%s\n' "$wt" >> "$child_home/state/grandchild.meta" ;;
      unavailable)
        printf -- '- unavailable - unrelated fixture (home: %s; scope: fixture; projects: alpha; added 2026-10-08)\n' \
          "$case_dir/missing-home" >> "$case_dir/home/data/secondmates.md"
        ;;
      external-*)
        field=${shape#external-}
        fm_write_meta "$case_dir/home/state/external.meta" "$field=$wt" "kind=ship"
        ;;
      reassigned-*)
        owner_home="$case_dir/home"
        if [ "$shape" = reassigned-peer ]; then
          owner_home="$case_dir/peer-home"
          mkdir -p "$owner_home/state" "$owner_home/data"
          printf -- '- peer-sm - peer fixture (home: %s; scope: fixture; projects: alpha; added 2026-10-08)\n' \
            "$owner_home" >> "$case_dir/home/data/secondmates.md"
        fi
        owner_meta="$owner_home/state/external.meta"
        fm_write_meta "$owner_meta" "worktree=$wt" "project=$case_dir/project" "kind=ship"
        printf 'task=external\nhome=%s\n' "$owner_home" > "${wt%/*}/.fm-slot-owner"
        cp "$owner_meta" "$case_dir/owner-meta.before"
        cp "${wt%/*}/.fm-slot-owner" "$case_dir/slot-owner.before"
        slot_head=$(git -C "$wt" rev-parse HEAD)
        mkdir -p "$wt/.claude"
        printf 'claimant hook bytes\n' > "$wt/.claude/settings.local.json"
        printf 'claimant uncommitted work\n' > "$wt/scratch.txt"
        ;;
    esac
    printf 'retained bytes\n' > "$child_home/retained.txt"
    cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$case_dir/pane-rows" ]; then cat "$case_dir/pane-rows"; elif [ -f "$case_dir/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$case_dir/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
case "\${1:-}" in
  kill-*)
    printf '%s\n' "\$*" >> "$case_dir/kill.log"
    if [ "\${3:-}" = '=firstmate:=fm-z-sibling' ]; then
      cp "$home/data/secondmates.md" "$case_dir/registry-after-child.md"
    fi
    ;;
esac
exit 0
SH
    cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
    rc=0
    FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/test-root" \
      FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/home/data" \
      FM_CONFIG_OVERRIDE="$case_dir/config" PATH="$case_dir/fakebin:$PATH" \
      "$TEARDOWN" task-x1 --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$shape" = admitted ] || [ "$shape" = reassigned-root ] || [ "$shape" = reassigned-peer ]; then
      expect_code 0 "$rc" "locked nested home cleanup should complete: $(cat "$case_dir/stderr")"
      assert_absent "$home" "nested cleanup retained its parent home"
      assert_absent "$child_home" "nested cleanup retained its disjoint child home"
      assert_absent "$case_dir/state/task-x1.meta" "nested cleanup retained the parent record"
      assert_grep "kill-window -t =firstmate:=fm-grandchild" "$case_dir/kill.log" "nested cleanup did not close the admitted task: $(cat "$case_dir/kill.log")"
      if [ "$shape" = admitted ]; then
        assert_grep "$wt" "$case_dir/treehouse.log" "nested cleanup did not return the admitted pool copy"
      else
        assert_no_grep "$wt" "$case_dir/treehouse.log" "nested cleanup returned the reassigned pool copy"
        cmp -s "$case_dir/slot-owner.before" "${wt%/*}/.fm-slot-owner" || fail "nested cleanup changed the claimant's slot owner"
        cmp -s "$case_dir/owner-meta.before" "$owner_meta" || fail "nested cleanup changed the claimant's record"
        [ "$slot_head" = "$(git -C "$wt" rev-parse HEAD)" ] || fail "nested cleanup changed the claimant's HEAD"
        assert_grep 'claimant uncommitted work' "$wt/scratch.txt" "nested cleanup changed the claimant's work"
        assert_grep 'claimant hook bytes' "$wt/.claude/settings.local.json" "nested cleanup removed the claimant's hooks"
      fi
      assert_grep "kill-window -t =firstmate:=fm-z-sibling" "$case_dir/kill.log" "nested cleanup stopped before the later sibling"
      assert_grep "$sibling_wt" "$case_dir/treehouse.log" "nested cleanup did not return the later sibling copy"
      assert_present "$case_dir/registry-after-child.md" "later sibling did not observe the owning registry"
      assert_no_grep '- nested-sm ' "$case_dir/registry-after-child.md" "removed child retained its owning registration"
      assert_no_grep '- task-x1 ' "$case_dir/home/data/secondmates.md" "removed parent retained its owning registration"
      cp "$case_dir/kill.log" "$case_dir/kill.before-retry"
      cp "$case_dir/treehouse.log" "$case_dir/treehouse.before-retry"
      rc=0
      FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/test-root" \
        FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/home/data" \
        FM_CONFIG_OVERRIDE="$case_dir/config" PATH="$case_dir/fakebin:$PATH" \
        "$TEARDOWN" task-x1 --force > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" || rc=$?
      expect_code 1 "$rc" "retry must report the already-retired task rather than stale custody"
      assert_grep 'task record is not a regular file' "$case_dir/retry.stderr" "retry encountered incomplete retirement"
      cmp -s "$case_dir/kill.before-retry" "$case_dir/kill.log" || fail "retry closed another endpoint"
      cmp -s "$case_dir/treehouse.before-retry" "$case_dir/treehouse.log" || fail "retry returned another copy"
    else
      expect_code 1 "$rc" "preserved nested custody must refuse: $shape"
      if [ "$shape" = unavailable ]; then
        assert_grep 'registered local Firstmate home is unavailable' "$case_dir/stderr" "cleanup skipped an unrelated unavailable home"
      else
        assert_grep 'custody overlaps' "$case_dir/stderr" "nested refusal missed preserved custody"
      fi
      assert_grep 'retained bytes' "$child_home/retained.txt" "nested refusal removed preserved home bytes"
      assert_present "$home/state/nested-sm.meta" "nested refusal removed the child record"
      assert_present "$child_home/state/grandchild.meta" "nested refusal removed the grandchild record"
      assert_absent "$case_dir/kill.log" "nested refusal closed an endpoint"
      assert_absent "$case_dir/treehouse.log" "nested refusal returned a copy"
    fi
  done
  pass "recursive retirement admits locked copies, preserves reassigned external slots, and refuses overlapping home custody"
}

test_forced_descendant_reassociated_copy_preserves_checkout_and_storage() {
  local shape case_dir home project storage current prior current_head prior_head current_branch prior_branch common rc hook
  for shape in prior-storage current-storage home-storage prior-storage-in-sibling current-inside-home outside; do
    case_dir=$(make_case "descendant-reassociated-$shape")
    write_meta "$case_dir" local-only secondmate
    configure_secondmate_with_tmux_children "$case_dir"
    home=$case_dir/secondmate-home
    project=$case_dir/project
    current=$case_dir/child-b-wt
    prior=$case_dir/prior-A
    storage=$home/P
    [ "$shape" != prior-storage-in-sibling ] || storage=$case_dir/child-a-wt/P
    if [ "$shape" = prior-storage ] || [ "$shape" = current-storage ] || [ "$shape" = home-storage ] || [ "$shape" = prior-storage-in-sibling ]; then
      git clone -q "$case_dir/origin.git" "$storage"
    fi
    if [ "$shape" = prior-storage ] || [ "$shape" = prior-storage-in-sibling ]; then
      git -C "$storage" worktree add -q -b fm/prior-A "$prior" main
    else
      git -C "$project" worktree add -q -b fm/prior-A "$prior" main
    fi
    if [ "$shape" = current-storage ]; then
      project=$storage
      current=$case_dir/current-B
      git -C "$project" worktree add -q -b fm/current-B "$current" main
    elif [ "$shape" = current-inside-home ]; then
      current=$home/current-B
      git -C "$project" worktree move "$case_dir/child-b-wt" "$current"
    fi
    fm_write_meta "$home/state/child-b.meta" \
      "window=firstmate:fm-child-b" "endpoint_task_id=child-b" \
      "worktree=$current" "project=$project" "kind=ship" "mode=local-only" \
      "prior_worktree=$prior"
    if [ "$shape" = home-storage ]; then
      git -C "$storage" worktree add -q -b fm/copy-home "$case_dir/copy-home" main
      printf 'home=%s\n' "$case_dir/copy-home" >> "$home/state/child-b.meta"
    fi
    mkdir -p "$current/.claude" "$current/.opencode/plugins" "$case_dir/hooks.before"
    for hook in .claude/settings.local.json .opencode/plugins/fm-turn-end.js \
      .opencode/plugins/fm-busy-state.js .fm-grok-turnend .fm-kimi-turnend; do
      printf 'preserved B hook %s\n' "$hook" > "$current/$hook"
      cp "$current/$hook" "$case_dir/hooks.before/${hook##*/}"
    done
    printf 'unlanded B bytes\n' > "$current/scratch.txt"
    printf 'unlanded A bytes\n' > "$prior/scratch.txt"
    current_head=$(git -C "$current" rev-parse HEAD)
    prior_head=$(git -C "$prior" rev-parse HEAD)
    current_branch=$(git -C "$current" symbolic-ref HEAD)
    prior_branch=$(git -C "$prior" symbolic-ref HEAD)
    git -C "$prior" update-ref refs/fm/reassociation/preserved-A "$prior_head"
    git -C "$current" status --porcelain --untracked-files=all > "$case_dir/current-status.before"
    git -C "$prior" status --porcelain --untracked-files=all > "$case_dir/prior-status.before"
    cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
    cp "$home/state/child-b.meta" "$case_dir/child.before"
    cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$case_dir/pane-rows" ]; then cat "$case_dir/pane-rows"; elif [ -f "$case_dir/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$case_dir/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
case "\${1:-}" in kill-*) printf '%s\n' "\$*" >> "$case_dir/kill.log" ;; esac
exit 0
SH
    cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
    rc=0
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$shape" = outside ]; then
      expect_code 0 "$rc" "disjoint reassociated child retirement must succeed: $(cat "$case_dir/stderr")"
      assert_absent "$home" "reassociated retirement retained the safe home"
      assert_absent "$case_dir/state/task-x1.meta" "reassociated retirement retained the parent record"
      assert_grep 'kill-window -t =firstmate:=fm-child-b' "$case_dir/kill.log" "reassociated child endpoint was not retired"
      assert_grep "$case_dir/child-a-wt" "$case_dir/treehouse.log" "ordinary sibling copy was not returned"
      assert_no_grep "$current" "$case_dir/treehouse.log" "reassociated current was returned"
      assert_no_grep "$prior" "$case_dir/treehouse.log" "reassociated prior was returned"
    else
      expect_code 1 "$rc" "forced home cleanup must refuse preserved $shape custody"
      assert_grep 'custody overlaps' "$case_dir/stderr" "reassociated refusal omitted custody"
      if [ "$shape" != current-inside-home ]; then
        common=$(cd "$storage/.git" && pwd -P)
        assert_grep "Git common-dir storage $common" "$case_dir/stderr" "refusal did not protect shared Git storage"
      else
        assert_grep 'recorded worktree' "$case_dir/stderr" "retiring record's preserved current was skipped"
      fi
      cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" || fail "storage refusal changed parent metadata"
      cmp -s "$case_dir/child.before" "$home/state/child-b.meta" || fail "storage refusal changed child metadata"
      assert_present "$home/state/child-a.meta" "storage refusal retired an earlier child"
      assert_absent "$case_dir/kill.log" "storage refusal closed an endpoint"
      assert_absent "$case_dir/treehouse.log" "storage refusal returned a copy"
    fi
    [ "$current_head" = "$(git -C "$current" rev-parse HEAD)" ] || fail "retirement changed B HEAD"
    [ "$prior_head" = "$(git -C "$prior" rev-parse HEAD)" ] || fail "retirement changed A HEAD"
    [ "$current_branch" = "$(git -C "$current" symbolic-ref HEAD)" ] || fail "retirement detached B branch"
    [ "$prior_branch" = "$(git -C "$prior" symbolic-ref HEAD)" ] || fail "retirement detached A branch"
    [ "$prior_head" = "$(git -C "$prior" rev-parse refs/fm/reassociation/preserved-A)" ] || fail "retirement deleted the prior anchor"
    git -C "$current" status --porcelain --untracked-files=all > "$case_dir/current-status.after"
    git -C "$prior" status --porcelain --untracked-files=all > "$case_dir/prior-status.after"
    cmp -s "$case_dir/current-status.before" "$case_dir/current-status.after" || fail "retirement changed B status"
    cmp -s "$case_dir/prior-status.before" "$case_dir/prior-status.after" || fail "retirement changed A status"
    for hook in .claude/settings.local.json .opencode/plugins/fm-turn-end.js \
      .opencode/plugins/fm-busy-state.js .fm-grok-turnend .fm-kimi-turnend; do
      cmp -s "$case_dir/hooks.before/${hook##*/}" "$current/$hook" || fail "retirement changed B hook $hook"
    done
    assert_grep 'unlanded B bytes' "$current/scratch.txt" "retirement lost B work"
    assert_grep 'unlanded A bytes' "$prior/scratch.txt" "retirement lost A work"
  done
  pass "forced retirement preserves reassociated non-pool copies and refuses their checkout or shared-storage destruction before mutation"
}

test_cleanup_roots_preserve_foreign_copy_git_storage() {
  local root field location case_dir target copy state common rc
  for root in home worktree tasktmp; do
    for field in worktree home prior_worktree; do
      for location in local peer; do
        case_dir=$(make_case "foreign-storage-$root-$field-$location")
        mkdir -p "$case_dir/home/state" "$case_dir/home/data"
        if [ "$root" = home ]; then
          write_meta "$case_dir" local-only secondmate
          target=$case_dir/secondmate-home
          mkdir -p "$target/state" "$target/data" "$target/config" "$target/projects"
          printf 'task-x1\n' > "$target/.fm-secondmate-home"
          printf 'home=%s\n' "$target" >> "$case_dir/state/task-x1.meta"
        else
          write_meta "$case_dir" local-only ship
          if [ "$root" = tasktmp ]; then
            target=$case_dir/tasktmp
            mkdir -p "$target"
            printf 'tasktmp=%s\n' "$target" >> "$case_dir/state/task-x1.meta"
          else
            target=$case_dir/wt
          fi
        fi
        git clone -q "$case_dir/origin.git" "$target/P"
        copy=$case_dir/foreign-copy
        git -C "$target/P" worktree add -q -b fm/foreign "$copy" main
        printf 'foreign work bytes\n' > "$copy/scratch.txt"
        ln -s "$copy" "$case_dir/foreign-alias"
        state=$case_dir/home/state
        if [ "$location" = peer ]; then
          state=$case_dir/peer/state
          mkdir -p "$state"
          printf '# Secondmates\n- peer - peer fixture (home: %s; scope: fixture; projects: none; added 2026-10-08)\n' \
            "$case_dir/peer" > "$case_dir/home/data/secondmates.md"
        fi
        fm_write_meta "$state/foreign.meta" "$field=$case_dir/foreign-alias" "kind=ship"
        cp "$state/foreign.meta" "$case_dir/foreign.before"
        cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
        common=$(cd "$target/P/.git" && pwd -P)
        cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$case_dir/pane-rows" ]; then cat "$case_dir/pane-rows"; elif [ -f "$case_dir/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$case_dir/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
case "\${1:-}" in kill-*) printf '%s\n' "\$*" >> "$case_dir/kill.log" ;; esac
exit 0
SH
        cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
        rc=0
        FM_HOME="$case_dir/home" run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" \
          > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        expect_code 1 "$rc" "$root cleanup must preserve $location foreign $field Git storage"
        assert_grep "Git common-dir storage $common" "$case_dir/stderr" "foreign refusal missed shared Git storage: $(cat "$case_dir/stderr")"
        assert_grep "task foreign's recorded $field" "$case_dir/stderr" "foreign refusal missed the preserving field"
        cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" || fail "foreign storage refusal changed retiring metadata"
        cmp -s "$case_dir/foreign.before" "$state/foreign.meta" || fail "foreign storage refusal changed foreign metadata"
        assert_grep 'foreign work bytes' "$copy/scratch.txt" "foreign storage refusal lost copy bytes"
        git -C "$copy" rev-parse --verify HEAD >/dev/null || fail "foreign storage refusal destroyed Git storage"
        assert_absent "$case_dir/kill.log" "foreign storage refusal closed an endpoint"
        assert_absent "$case_dir/treehouse.log" "foreign storage refusal returned a copy"
      done
    done
  done
  pass "home, worktree, and tasktmp roots preserve Git storage of every foreign copy field in local and peer homes"
}

test_tasktmp_preserves_reassociated_copy_git_storage() {
  local shape case_dir tmp current prior project common force rc
  for shape in current prior; do
    case_dir=$(make_case "tasktmp-reassociated-storage-$shape")
    mkdir -p "$case_dir/home/state" "$case_dir/tasktmp"
    tmp=$case_dir/tasktmp
    git clone -q "$case_dir/origin.git" "$tmp/P"
    current=$case_dir/wt
    prior=$case_dir/prior-A
    project=$case_dir/project
    if [ "$shape" = current ]; then
      current=$case_dir/current-B
      project=$tmp/P
      git -C "$project" worktree add -q -b fm/current-B "$current" main
      git -C "$case_dir/project" worktree add -q -b fm/prior-A "$prior" main
    else
      git -C "$tmp/P" worktree add -q -b fm/prior-A "$prior" main
    fi
    fm_write_meta "$case_dir/state/task-x1.meta" \
      "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
      "worktree=$current" "project=$project" "kind=ship" "mode=local-only" \
      "spawn_gen=teardown-test-task-x1" "tasktmp=$tmp" "prior_worktree=$prior"
    cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
    common=$(cd "$tmp/P/.git" && pwd -P)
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
    chmod +x "$case_dir/fakebin/lsof"
    for force in normal force; do
      rc=0
      if [ "$force" = force ]; then
        FM_HOME="$case_dir/home" run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      else
        FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      fi
      expect_code 1 "$rc" "tasktmp must preserve reassociated $shape Git storage under $force cleanup"
      assert_grep "Git common-dir storage $common" "$case_dir/stderr" "tasktmp refusal missed shared Git storage"
      cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" || fail "tasktmp storage refusal changed metadata"
      git -C "$current" rev-parse --verify HEAD >/dev/null || fail "tasktmp storage refusal destroyed B"
      git -C "$prior" rev-parse --verify HEAD >/dev/null || fail "tasktmp storage refusal destroyed A"
      assert_absent "$case_dir/kill.log" "tasktmp storage refusal closed an endpoint"
      assert_absent "$case_dir/reap.log" "tasktmp storage refusal reached process reaping"
    done
  done
  pass "tasktmp protects external reassociated current and prior copies' Git storage before endpoint or copy mutation"
}

test_subordinate_slot_cleanup_preserves_ancestor_custody() {
  local shape case_dir home parent slot owner rc
  for shape in admitted prior unvalidated shared-storage; do
    case_dir=$(make_case "subordinate-cleanup-$shape")
    home=$case_dir
    parent="$TMP_ROOT/subordinate-parent-$shape"
    mkdir -p "$home/data" "$home/config" "$parent/state" "$parent/data"
    printf 'mate\n' > "$home/.fm-secondmate-home"
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$home/.fm-secondmate-parent"
    printf -- '- mate - mate (home: %s; scope: fixture; projects: P; added 2026-10-08)\n' "$home" > "$parent/data/secondmates.md"
    owner="$parent/state/mate.meta"
    fm_write_meta "$owner" "kind=secondmate" "home=$home" "worktree=$home"
    land_shippable_commit "$case_dir"
    slot="$home/pool/1/project"
    if [ "$shape" = shared-storage ]; then
      git init -q "$home"
      slot="$home/.git/pool/1/project"
    fi
    mkdir -p "${slot%/*}"
    git -C "$case_dir/project" worktree move "$case_dir/wt" "$slot"
    printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"task-x1"}]}\n' \
      "$slot" > "${slot%/*/*}/treehouse-state.json"
    fm_write_meta "$case_dir/state/task-x1.meta" \
      "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
      "worktree=$slot" "project=$case_dir/project" "kind=ship" "mode=no-mistakes" \
      "spawn_gen=teardown-test-task-x1"
    case "$shape" in
      prior) printf 'prior_worktree=%s\n' "$slot" >> "$owner" ;;
      # The registered mate record stays, so the parent binding resolves and
      # the unregistered impostor naming the same home is what must refuse.
      unvalidated) cp "$owner" "$parent/state/impostor.meta"; owner="$parent/state/impostor.meta" ;;
    esac
    cp "$owner" "$case_dir/owner.before"
    cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
    cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
    rc=0
    FM_HOME="$home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$shape" = admitted ]; then
      expect_code 0 "$rc" "validated ancestor should allow ordinary child slot cleanup: $(cat "$case_dir/stderr")"
      assert_absent "$case_dir/state/task-x1.meta" "subordinate teardown did not retire the child"
      assert_grep "return --force $slot" "$case_dir/treehouse.log" "subordinate teardown did not return its slot"
    else
      expect_code 1 "$rc" "protected ancestor custody should refuse $shape cleanup"
      case "$shape" in
        prior) assert_grep "task mate's recorded prior_worktree" "$case_dir/stderr" "cleanup skipped ancestor prior custody" ;;
        unvalidated) assert_grep "task impostor's recorded worktree" "$case_dir/stderr" "cleanup exempted an unvalidated record" ;;
        shared-storage) assert_grep "Git common-dir storage $home/.git" "$case_dir/stderr" "cleanup skipped ancestor Git storage" ;;
      esac
      cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" || fail "custody refusal retired the child"
      assert_absent "$case_dir/treehouse.log" "custody refusal returned a slot"
      assert_present "$slot" "custody refusal removed the slot"
    fi
    cmp -s "$case_dir/owner.before" "$owner" || fail "child cleanup changed the owning ancestor"
  done
  pass "ordinary subordinate cleanup admits validated ancestors but preserves their priors and Git storage"
}

# A provider return still sweeps nested copies when its pool inventory is absent.
# Introduce a copy at each return boundary, not during earlier custody scans.
test_non_pool_returns_recheck_registered_copies() {
  local phase case_dir nested lock rc
  for phase in initial retry stale; do
    case_dir=$(make_case "non-pool-registered-$phase")
    write_meta "$case_dir" no-mistakes ship
    nested="$case_dir/wt/.claude/worktrees/parked"
    lock=$(git_index_lock_path "$case_dir/wt")
    if [ "$phase" = initial ]; then
      git -C "$case_dir/project" worktree add -q --detach "$nested" main
    fi
    cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
if [ ! -e "$case_dir/attempted" ]; then
  touch "$case_dir/attempted"
  if [ "$phase" = retry ]; then
    git -C "$case_dir/project" worktree add -q --detach "$nested" main || exit 2
  elif [ "$phase" = stale ]; then
    touch "$lock"
    touch -t 200001010000 "$lock"
  fi
  echo "fatal: Unable to create '$lock': File exists." >&2
  exit 128
fi
exit 0
SH
    if [ "$phase" = stale ]; then
      cat > "$case_dir/fakebin/rm" <<SH
#!/usr/bin/env bash
/bin/rm "\$@" || exit
for arg in "\$@"; do
  if [ "\$arg" = "$lock" ]; then
    git -C "$case_dir/project" worktree add -q --detach "$nested" main || exit 2
  fi
done
SH
      chmod +x "$case_dir/fakebin/rm"
      add_lsof_no_holder "$case_dir"
    fi
    rc=0
    FM_TREEHOUSE_RETURN_LOCK_RETRIES=$([ "$phase" = stale ] && printf 0 || printf 1) \
    FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
      run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "$phase: an unproven registered copy must stop the return: $(cat "$case_dir/stderr")"
    assert_grep "contains registered copy $nested" "$case_dir/stderr" "$phase: missing custody refusal"
    assert_present "$nested/.git" "$phase: parked copy was lost"
    assert_present "$case_dir/state/task-x1.meta" "$phase: task record was retired"
    if [ "$phase" = initial ]; then
      assert_absent "$case_dir/treehouse.log" 'initial: provider was called despite the parked copy'
      assert_grep 'FM_HOME=/path/to/owning-home bin/fm-control.sh <owning-task> reassociate' \
        "$case_dir/stderr" 'recovery command omitted the owning home'
    else
      assert_equals 1 "$(wc -l < "$case_dir/treehouse.log" | tr -d ' ')" "$phase: provider retried despite the parked copy"
    fi
    if [ "$phase" = stale ]; then
      assert_grep 'removed provably-stale git lock' "$case_dir/stderr" 'stale cleanup boundary was not reached'
    fi
  done
  pass 'every forced return checks registered copies without pool inventory, and recovery names the owning home'
}

# A provider may lose its target between attempts; refusal must explain why.
test_return_missing_slot_reports_canonicalization_refusal() {
  local case_dir rc=0
  case_dir=$(make_case return-missing-slot)
  write_meta "$case_dir" no-mistakes ship
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
mv "$case_dir/wt" "$case_dir/retained-copy" || exit 2
echo "fatal: Unable to create 'index.lock': File exists." >&2
exit 128
SH
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=1 FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 \
    run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "missing slot must stop the retry: $(cat "$case_dir/stderr")"
  assert_grep "REFUSED: cannot canonicalize pool slot $case_dir/wt" "$case_dir/stderr" 'missing slot refusal did not identify the path'
  assert_equals 1 "$(wc -l < "$case_dir/treehouse.log" | tr -d ' ')" 'provider retried an unresolvable slot'
  assert_present "$case_dir/state/task-x1.meta" 'missing-slot refusal retired the task record'
  assert_present "$case_dir/retained-copy/.git" 'missing-slot refusal lost the retained copy'
  pass 'an uncanonicalizable return target reports an explicit refusal and preserves its record'
}

test_child_return_custody_refusal_keeps_non_pool_worktree() {
  local case_dir home nested rc=0
  case_dir=$(make_case child-return-custody)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_tmux_children "$case_dir"
  home="$case_dir/secondmate-home"
  nested="$case_dir/child-a-wt/.claude/worktrees/parked"
  git -C "$case_dir/project" worktree add -q --detach "$nested" main
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$case_dir/pane-rows" ]; then cat "$case_dir/pane-rows"; elif [ -f "$case_dir/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$case_dir/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
exit 0
SH
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux" "$case_dir/fakebin/treehouse"
  run_teardown "$case_dir" --force --drop-file "$(fm_test_drop_file)" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 5 "$rc" "child custody refusal must stop teardown: $(cat "$case_dir/stderr")"
  assert_grep "contains registered copy $nested" "$case_dir/stderr" 'child custody refusal was not reported'
  assert_present "$nested/.git" 'child custody refusal lost the parked copy'
  assert_present "$case_dir/child-a-wt/.git" 'child custody refusal removed the child worktree'
  assert_present "$home/state/child-a.meta" 'child custody refusal retired the child record'
  assert_present "$case_dir/state/task-x1.meta" 'child custody refusal retired the parent record'
  assert_absent "$case_dir/treehouse.log" 'provider was called despite the parked copy'
  pass 'a custody refusal at a non-pool child return keeps the child worktree and its parked copy'
}

test_unverified_pool_reservation_preserves_processes() {
  local case_dir pid rc=0
  make_nested_slot_case unverified-pool-reservation enclosing .claude/worktrees/x
  case_dir=$NESTED_CASE
  printf '{"worktrees":[{"name":"1","path":"%s","leased":false}]}\n' "$NESTED_SLOT" \
    > "$case_dir/pool/treehouse-state.json"
  # This provider has the lease command and acknowledges it but never changes
  # state. A successful command is not evidence that this slot became
  # nonallocatable. Its status lists the slot in the current pool.
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = lease ] && [ "\${2:-}" = --help ]; then
  printf 'Usage:\n  treehouse lease <name> [flags]\n\nFlags:\n      --lease-holder string   Optional label recorded as the lease holder\n'
  exit 0
fi
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
[ "\${1:-}" != status ] || printf '[{"name":"1","path":"%s"}]\n' "$NESTED_SLOT"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  teardown_fixture_start "$NESTED_COPY" KILL sleep 300
  pid=$TEARDOWN_FIXTURE_PID
  FM_HOME="$case_dir/home" run_teardown "$case_dir" --force --drop-file "$(fm_test_drop_file)" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if ! kill -0 "$pid" 2>/dev/null; then
    fail 'an unverified reservation killed the worker before protecting its slot'
  fi
  teardown_fixture_stop "$pid"
  expect_code 1 "$rc" "unverified reservation must stop cleanup: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/state/task-x1.meta" 'unverified reservation removed task identity'
  assert_present "$case_dir/pool/1/.fm-slot-owner" 'unverified reservation dropped slot ownership'
  assert_present "$NESTED_COPY" 'unverified reservation removed its nested copy'
  assert_no_grep '^return ' "$case_dir/treehouse.log" 'unverified reservation returned the pool slot'
  pass 'a lease command without durable state proof cannot reap processes or return the slot, even with authorized discard'
}

test_pool_return_rechecks_work_after_waiting_for_project_custody() {
  local shape case_dir slot lock actor holder rc head
  for shape in dirty committed; do
    case_dir=$(make_case "pool-late-work-$shape")
    slot="$case_dir/pool/1/project"
    mkdir -p "${slot%/*}" "$case_dir/primary-home/state"
    git -C "$case_dir/project" worktree add -q -b fm/late-root "$slot" main
    printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"task-x1"}]}\n' \
      "$slot" > "$case_dir/pool/treehouse-state.json"
    printf 'task=task-x1\nhome=%s\n' "$case_dir/primary-home" > "${slot%/*}/.fm-slot-owner"
    fm_write_meta "$case_dir/state/task-x1.meta" \
      'window=firstmate:fm-task-x1' 'endpoint_task_id=task-x1' \
      "worktree=$slot" "project=$case_dir/project" 'kind=ship' 'mode=local-only' \
      'spawn_gen=teardown-test-task-x1' 'branch=fm/late-root'
    printf 'manual\n' > "$case_dir/config/backlog-backend"
    cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *'#{window_name}|#{pane_id}|#{pane_pid}'*)
    [ -f "$FM_LATE_CASE/closed" ] || printf 'fm-task-x1|%%1|%s\n' "$(cat "$FM_LATE_CASE/pane-pid")"
    exit 0 ;;
esac
case "${1:-}" in
  list-windows)
    [ -f "$FM_LATE_CASE/closed" ] || printf '%s\n' fm-task-x1
    exit 0
    ;;
  kill-window)
    : > "$FM_LATE_CASE/closing"
    until [ -f "$FM_LATE_CASE/project-held" ]; do sleep 0.05; done
    : > "$FM_LATE_CASE/closed"
    ;;
esac
SH
    cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in pool-dir|status) exit 0 ;; esac
printf '%s\n' "$*" >> "$FM_LATE_CASE/treehouse.log"
SH
    chmod +x "$case_dir/fakebin/tmux" "$case_dir/fakebin/treehouse"
    lock=$(FM_HOME="$case_dir/primary-home" FM_STATE_OVERRIDE="$case_dir/state" \
      bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' \
      _ "$ROOT" "$case_dir/project")
    FM_HOME="$case_dir/primary-home" FM_LATE_CASE="$case_dir" FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" &
    actor=$!
    fm_test_wait_until --while-alive "$actor" --progress-file "$case_dir/stderr" -- test -f "$case_dir/closing" \
      || fail "$shape: teardown did not reach endpoint closure: $(cat "$case_dir/stderr" "$case_dir/stdout")"
    FM_HOME="$case_dir/primary-home" FM_STATE_OVERRIDE="$case_dir/state" \
      bash -c '
        . "$1/bin/fm-wake-lib.sh"
        fm_lock_try_acquire "$2" || exit 1
        trap '\''fm_lock_release "$2"'\'' EXIT
        : > "$3/project-held"
        while [ ! -f "$3/release" ]; do sleep 0.05; done
      ' _ "$ROOT" "$lock" "$case_dir" &
    holder=$!
    fm_test_wait_until --while-alive "$actor" -- tickets_at_least "$lock" 1 || {
      : > "$case_dir/release"; wait "$holder" || true; wait "$actor" || true
      fail "$shape: teardown never queued for final project custody: $(cat "$case_dir/stderr")"
    }
    printf 'work produced while return waits\n' > "$slot/late.txt"
    if [ "$shape" = committed ]; then
      git -C "$slot" add late.txt
      git -C "$slot" -c user.email=t@t -c user.name=t commit -qm 'late unlanded work'
    fi
    head=$(git -C "$slot" rev-parse HEAD)
    : > "$case_dir/release"
    wait "$holder" || fail "$shape: project holder could not release"
    rc=0; wait "$actor" || rc=$?
    [ "$rc" -ne 0 ] || fail "$shape: teardown returned a slot whose work changed while project custody was queued"
    assert_present "$case_dir/state/task-x1.meta" "$shape: refused return erased its record"
    assert_present "${slot%/*}/.fm-slot-owner" "$shape: refused return dropped its claim"
    assert_absent "$case_dir/treehouse.log" "$shape: late work reached a destructive provider call"
    assert_equals "$head" "$(git -C "$slot" rev-parse HEAD)" "$shape: late HEAD was changed"
    assert_grep 'work produced while return waits' "$slot/late.txt" "$shape: late bytes were changed"
    jq -e '.worktrees[0].leased == true' "$case_dir/pool/treehouse-state.json" >/dev/null \
      || fail "$shape: refused return released its durable reservation"
    jq -se '([.[] | select(.guard == "teardown-unlanded" and .decision == "deny")] | length > 0)
      and ([.[] | select(.guard == "teardown-unlanded" and .decision == "allow")] | length == 0)' \
      "$case_dir/guard-events.jsonl" >/dev/null \
      || fail "$shape: a teardown refused at its final recheck recorded a landed-work allow: $(cat "$case_dir/guard-events.jsonl" 2>/dev/null)"
  done
  pass 'ordinary pool return preserves dirt and new commits produced while final project custody is queued'
}

# A completed ship teardown records one landed-work allow; a forced one records
# its escape and no allow.
test_completed_teardown_records_one_landed_work_allow() {
  local case_dir rc=0
  case_dir=$(make_case landed-work-allow)
  write_meta "$case_dir" local-only ship
  FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "landed-work-allow: a landed teardown should complete: $(cat "$case_dir/stderr")"
  jq -se '[.[] | select(.guard == "teardown-unlanded")] | length == 1 and .[0].decision == "allow"
    and .[0].rule == "landed-work" and .[0].task == "task-x1" and .[0].override == false' \
    "$case_dir/guard-events.jsonl" >/dev/null \
    || fail "a completed teardown did not record exactly one landed-work allow: $(cat "$case_dir/guard-events.jsonl" 2>/dev/null)"

  case_dir=$(make_case landed-work-forced)
  write_meta "$case_dir" local-only ship
  rc=0
  FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" run_teardown "$case_dir" --force --drop-file "$(fm_test_drop_file)" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "landed-work-forced: a forced teardown should complete: $(cat "$case_dir/stderr")"
  jq -se '[.[] | select(.guard == "teardown-unlanded")] | length == 1 and .[0].decision == "bypass" and .[0].override == true' \
    "$case_dir/guard-events.jsonl" >/dev/null \
    || fail "a forced teardown did not record only its escape: $(cat "$case_dir/guard-events.jsonl" 2>/dev/null)"
  pass "a completed teardown records one landed-work allow and a forced one only its escape"
}

# A "not ready yet" refusal must leave Treehouse state exactly as it found it.
# The reservation is taken only after every non-destructive check has passed,
# so a later reassociation never strands a state-only lease on the old slot.
test_refusal_before_cleanup_takes_no_pool_reservation() {
  local case_dir slot rc=0
  make_lease_modeling_pool_case pool-refusal-no-reservation ''
  case_dir=$POOL_CASE
  slot=$POOL_SLOT
  printf 'unfinished\n' > "$slot/unfinished.txt"
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown accepted a slot with uncommitted work"
  assert_present "$case_dir/state/task-x1.meta" 'the refusal removed the task record'
  assert_present "$slot/unfinished.txt" 'the refusal changed the slot contents'
  jq -e '.worktrees[0].leased == false and (.worktrees[0] | has("lease_holder") | not)' \
    "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail "a refusal before cleanup left a durable lease: $(cat "$case_dir/pool/treehouse-state.json")"

  rm -f "$slot/unfinished.txt"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "the clean retry must finish: $(cat "$case_dir/stderr2")"
  assert_absent "$case_dir/state/task-x1.meta" 'the clean retry kept the task record'
  jq -e '.worktrees[0].leased == false' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'the completed teardown left its slot leased'
  pass 'a refusal before cleanup leaves the pool slot unreserved, and the clean retry still returns it'
}

# Treehouse state that can be neither proved held nor leased never blocks
# cleanup: teardown names the state, keeps project custody from the
# reservation point through the return, and finishes as before.
test_unprovable_pool_state_keeps_project_custody_through_return() {
  local shape state logged case_dir slot rc returns recovered
  recovered="recovered: state file was corrupt or truncated; verify before reuse"
  for shape in recovered conflicting unreadable; do
    logged=$shape
    case "$shape" in
      recovered) state='{"worktrees":[{"name":"1","path":"@SLOT@","leased":true,"lease_holder":"'"$recovered"'"}]}' ;;
      conflicting) state='{"worktrees":[{"name":"1","path":"@SLOT@","leased":false},{"name":"1","path":"@SLOT@","leased":true,"lease_holder":"task-x1"}]}' ;;
      unreadable) state='{"worktrees": ['; logged=unknown ;;
    esac
    make_lease_modeling_pool_case "pool-legacy-$shape" "$state"
    case_dir=$POOL_CASE
    slot=$POOL_SLOT
    cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *'#{window_name}|#{pane_id}|#{pane_pid}'*)
    [ -f "$FM_POOL_CASE/closed" ] || printf 'fm-task-x1|%%1|%s\n' "$(cat "$FM_POOL_CASE/pane-pid")"
    exit 0 ;;
esac
case "${1:-}" in
  list-windows)
    [ -f "$FM_POOL_CASE/closed" ] || printf '%s\n' fm-task-x1
    ;;
  kill-window)
    if FM_STATE_OVERRIDE="$FM_POOL_CASE/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 1; fm_lock_release "$2"' \
        _ "$FM_POOL_ROOT" "$FM_POOL_LOCK" 2>/dev/null; then
      printf 'free\n' > "$FM_POOL_CASE/lock-at-close"
    else
      printf 'held\n' > "$FM_POOL_CASE/lock-at-close"
    fi
    : > "$FM_POOL_CASE/closed"
    ;;
esac
exit 0
SH
    chmod +x "$case_dir/fakebin/tmux"
    rc=0
    FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_ROOT="$ROOT" FM_POOL_LOCK="$POOL_LOCK" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "$shape: an unprovable slot state must not refuse cleanup: $(cat "$case_dir/stderr")"
    assert_grep "'$logged'" "$case_dir/stderr" "$shape: teardown did not log the slot's Treehouse state"
    [ "$(cat "$case_dir/lock-at-close" 2>/dev/null)" = held ] \
      || fail "$shape: project custody was released while the unreserved slot's endpoint was closing"
    assert_absent "$case_dir/state/task-x1.meta" "$shape: teardown kept the task record"
    assert_absent "${slot%/*}/.fm-slot-owner" "$shape: teardown kept the slot claim"
    returns=$(grep -c "^return --force $slot\$" "$case_dir/treehouse.log" || true)
    assert_equals 1 "$returns" "$shape: the slot must be returned exactly once"
    assert_no_log_line '^lease ' "$case_dir/treehouse.log" "$shape: teardown tried to lease a slot it could not prove unleased"
    [ ! -e "$POOL_LOCK" ] || fail "$shape: teardown left the project lock held"
  done
  pass 'recovered, conflicting and unreadable slot states fall back to whole-cleanup project custody and return the slot'
}

# Whether teardown may narrow project custody follows the installed Treehouse:
# one with the lease command reserves the unleased slot and closes the endpoint
# outside the lock, while one that predates it cannot reserve anything, so the
# endpoint closes and the slot is returned under whole-cleanup project custody
# with no lease attempted, and the cleanup still finishes instead of refusing.
test_teardown_follows_the_installed_treehouse_lease_support() {
  local shape case_dir slot rc returns leases no_lease want_custody
  for shape in capable leaseless; do
    make_lease_modeling_pool_case "pool-lease-support-$shape" ''
    case_dir=$POOL_CASE
    slot=$POOL_SLOT
    cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *'#{window_name}|#{pane_id}|#{pane_pid}'*)
    [ -f "$FM_POOL_CASE/closed" ] || printf 'fm-task-x1|%%1|%s\n' "$(cat "$FM_POOL_CASE/pane-pid")"
    exit 0 ;;
esac
case "${1:-}" in
  list-windows)
    [ -f "$FM_POOL_CASE/closed" ] || printf '%s\n' fm-task-x1
    ;;
  kill-window)
    if FM_STATE_OVERRIDE="$FM_POOL_CASE/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 1; fm_lock_release "$2"' \
        _ "$FM_POOL_ROOT" "$FM_POOL_LOCK" 2>/dev/null; then
      printf 'free\n' > "$FM_POOL_CASE/lock-at-close"
    else
      printf 'held\n' > "$FM_POOL_CASE/lock-at-close"
    fi
    : > "$FM_POOL_CASE/closed"
    ;;
esac
exit 0
SH
    chmod +x "$case_dir/fakebin/tmux"
    no_lease=
    want_custody=free
    if [ "$shape" = leaseless ]; then
      no_lease=1
      want_custody=held
    fi
    rc=0
    FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_ROOT="$ROOT" FM_POOL_LOCK="$POOL_LOCK" \
      FM_POOL_NO_LEASE="$no_lease" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "$shape: teardown must finish: $(cat "$case_dir/stderr")"
    assert_equals "$want_custody" "$(cat "$case_dir/lock-at-close" 2>/dev/null)" \
      "$shape: the project lock was in the wrong state while the endpoint closed"
    assert_absent "$case_dir/state/task-x1.meta" "$shape: teardown kept the task record"
    assert_absent "${slot%/*}/.fm-slot-owner" "$shape: teardown kept the slot claim"
    returns=$(grep -c "^return --force $slot\$" "$case_dir/treehouse.log" || true)
    assert_equals 1 "$returns" "$shape: the slot must be returned exactly once"
    leases=$(grep -c '^lease ' "$case_dir/treehouse.log" || true)
    if [ "$shape" = leaseless ]; then
      assert_equals 0 "$leases" "$shape: teardown tried a lease command the installed Treehouse lacks"
      assert_grep 'no lease command' "$case_dir/stderr" "$shape: teardown did not say why it kept project custody"
    else
      assert_equals 1 "$leases" "$shape: the slot must be reserved exactly once"
      assert_equals 1 "$(grep -c '^lease 1 --lease-holder task-x1$' "$case_dir/treehouse.log" || true)" \
        "$shape: the slot was reserved for the wrong holder"
    fi
    [ ! -e "$POOL_LOCK" ] || fail "$shape: teardown left the project lock held"
  done
  pass 'an unleased pool slot is reserved only when the installed Treehouse has a lease command, else project custody covers the return'
}

# Treehouse derives a project's pool folder from its origin URL, so a repointed
# origin leaves earlier copies in an older folder while `treehouse lease` takes
# a slot NAME and resolves it in the current pool only. Teardown acts on the
# slot whose PATH is the recorded copy: it never leases, returns or judges a
# same-named slot of the current pool, and returns the old-folder copy by path.
test_superseded_pool_copy_tears_down_without_touching_the_current_pool() {
  local shape state case_dir rc returns
  for shape in free held; do
    state='{"worktrees":[{"name":"1","path":"@SLOT1@","leased":false},{"name":"2","path":"@SLOT2@","leased":false}]}'
    [ "$shape" = free ] || state='{"worktrees":[{"name":"1","path":"@SLOT1@","leased":true,"lease_holder":"other-task"},{"name":"2","path":"@SLOT2@","leased":false}]}'
    make_superseded_pool_case "pool-superseded-$shape" "$state"
    case_dir=$SUPER_CASE
    cp "$SUPER_NEW_STATE" "$case_dir/current.before"
    rc=0
    FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_CURRENT_STATE="$SUPER_NEW_STATE" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "$shape: a landed copy in a superseded pool folder must tear down: $(cat "$case_dir/stderr")"
    assert_no_log_line '^lease ' "$case_dir/treehouse.log" "$shape: teardown leased a slot by name"
    cmp -s "$case_dir/current.before" "$SUPER_NEW_STATE" \
      || fail "$shape: teardown changed the current pool's state: $(cat "$SUPER_NEW_STATE")"
    returns=$(grep -c "^return --force $SUPER_SLOT\$" "$case_dir/treehouse.log" || true)
    assert_equals 1 "$returns" "$shape: the recorded copy must be returned once, by its own path"
    assert_no_grep "current-pool" "$case_dir/treehouse.log" "$shape: teardown returned a slot of the current pool"
    assert_absent "$case_dir/state/task-x1.meta" "$shape: teardown kept the task record"
    jq -e '.worktrees[0].leased == false' "$case_dir/pool/treehouse-state.json" >/dev/null \
      || fail "$shape: the old folder still records the copy as leased"
    [ ! -e "$POOL_LOCK" ] || fail "$shape: teardown left the project lock held"
  done
  pass 'a copy in a superseded pool folder is returned by path and no slot of the current pool is leased, returned or changed'
}

# A reservation that an earlier teardown made by name leased a different copy
# of the current pool for this task. The next teardown releases that lease and
# only that lease: its holder is this task, the return is the conditional one
# (never forced), and a slot another task holds, claims, or has working in it,
# or that holds a registered copy or a copy a task record names, stays exactly
# as it was.
test_wrong_lease_from_an_earlier_teardown_is_released_only_when_it_is_this_tasks() {
  local shape state case_dir rc returns
  for shape in own other claimed busy nested record; do
    state='{"worktrees":[{"name":"1","path":"@SLOT1@","leased":true,"lease_holder":"task-x1"},{"name":"2","path":"@SLOT2@","leased":false}]}'
    [ "$shape" != other ] || state='{"worktrees":[{"name":"1","path":"@SLOT1@","leased":true,"lease_holder":"other-task"},{"name":"2","path":"@SLOT2@","leased":false}]}'
    make_superseded_pool_case "pool-wrong-lease-$shape" "$state"
    case_dir=$SUPER_CASE
    [ "$shape" != claimed ] || printf 'task=other-task\nhome=%s\n' "$case_dir/primary-home" > "$case_dir/current-pool/1/.fm-slot-owner"
    if [ "$shape" = nested ]; then
      mkdir -p "$SUPER_NEW1/.claude/worktrees"
      git -C "$case_dir/project" worktree add -q --detach "$SUPER_NEW1/.claude/worktrees/other" main
    fi
    [ "$shape" != record ] || fm_write_meta "$case_dir/state/other-task.meta" "worktree=$SUPER_NEW1" "kind=ship"
    cp "$SUPER_NEW_STATE" "$case_dir/current.before"
    rc=0
    FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_CURRENT_STATE="$SUPER_NEW_STATE" \
      FM_POOL_BUSY_SLOT="$([ "$shape" = busy ] && echo "$SUPER_NEW1")" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "$shape: teardown must finish: $(cat "$case_dir/stderr")"
    assert_no_log_line '^lease ' "$case_dir/treehouse.log" "$shape: teardown leased a slot by name"
    assert_no_log_line '^return --force .*current-pool' "$case_dir/treehouse.log" "$shape: teardown forced a return of a current-pool slot"
    returns=$(grep -c "^return --force $SUPER_SLOT\$" "$case_dir/treehouse.log" || true)
    assert_equals 1 "$returns" "$shape: the recorded copy must be returned once, by its own path"
    if [ "$shape" = own ]; then
      assert_equals 1 "$(grep -c "^return $SUPER_NEW1 --if-lease-holder task-x1\$" "$case_dir/treehouse.log" || true)" \
        "$shape: the wrong lease was not released through the conditional return"
      jq -e '.worktrees[0].leased == false' "$SUPER_NEW_STATE" >/dev/null \
        || fail "$shape: the wrong lease is still held: $(cat "$SUPER_NEW_STATE")"
    else
      cmp -s "$case_dir/current.before" "$SUPER_NEW_STATE" \
        || fail "$shape: teardown changed a current-pool slot that is not this task's to release: $(cat "$SUPER_NEW_STATE")"
      assert_no_grep "current-pool" "$case_dir/treehouse.log" "$shape: teardown returned a slot of the current pool"
      case "$shape" in
        nested|record) assert_grep "leaving $SUPER_NEW1 leased to task-x1" "$case_dir/stderr" "$shape: teardown did not report the lease it left" ;;
      esac
    fi
    assert_absent "$case_dir/state/task-x1.meta" "$shape: teardown kept the task record"
  done
  pass 'a lease this task took on a same-named slot of the current pool is released by the conditional return, and no other holder is touched'
}

# The misdirected lease is the one an earlier teardown took with the recorded
# slot's NAME. Another reservation of the current pool that this task also
# holds, under a different name, is not that lease: it stays exactly as it was.
test_wrong_lease_repair_releases_only_the_same_named_slot() {
  local case_dir rc
  make_superseded_pool_case pool-wrong-lease-two-own \
    '{"worktrees":[{"name":"1","path":"@SLOT1@","leased":true,"lease_holder":"task-x1"},{"name":"2","path":"@SLOT2@","leased":true,"lease_holder":"task-x1"}]}'
  case_dir=$SUPER_CASE
  jq -c '.worktrees[1]' "$SUPER_NEW_STATE" > "$case_dir/slot2.before"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_CURRENT_STATE="$SUPER_NEW_STATE" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "teardown must finish: $(cat "$case_dir/stderr")"
  assert_equals 1 "$(grep -c "^return $SUPER_NEW1 --if-lease-holder task-x1\$" "$case_dir/treehouse.log" || true)" \
    'the same-named misdirected lease was not released through the conditional return'
  assert_no_grep "$SUPER_NEW2" "$case_dir/treehouse.log" 'teardown acted on a reservation that does not share the recorded slot name'
  jq -e '.worktrees[0].leased == false' "$SUPER_NEW_STATE" >/dev/null \
    || fail "the same-named misdirected lease is still held: $(cat "$SUPER_NEW_STATE")"
  jq -c '.worktrees[1]' "$SUPER_NEW_STATE" | cmp -s "$case_dir/slot2.before" - \
    || fail "teardown changed the other reservation this task holds: $(cat "$SUPER_NEW_STATE")"
  assert_absent "$case_dir/state/task-x1.meta" 'teardown kept the task record'
  pass 'only the current-pool slot that shares the recorded slot name is released; another lease this task holds stays byte-identical'
}

# The route for a copy in an older pool folder is ordinary teardown: the
# landed-work test runs first, unchanged, and only a copy it proves landed
# reaches a return or a lease release. A copy holding unique unlanded work is
# refused before either, so the copy, both pool folders' state and this task's
# misdirected lease stay byte-identical.
test_unlanded_work_in_an_older_pool_folder_is_refused_before_any_return() {
  local case_dir rc
  make_superseded_pool_case pool-superseded-unique-work \
    '{"worktrees":[{"name":"1","path":"@SLOT1@","leased":true,"lease_holder":"task-x1"},{"name":"2","path":"@SLOT2@","leased":false}]}'
  case_dir=$SUPER_CASE
  printf 'unique work\n' > "$SUPER_SLOT/unique.txt"
  git -C "$SUPER_SLOT" add unique.txt
  git -C "$SUPER_SLOT" -c user.email=t@t -c user.name=t commit -q -m 'unique unlanded work'
  printf 'unsaved edit\n' > "$SUPER_SLOT/unsaved.txt"
  superseded_copy_snapshot "$SUPER_SLOT" > "$case_dir/copy.before"
  cp "$SUPER_NEW_STATE" "$case_dir/current.before"
  cp "$case_dir/pool/treehouse-state.json" "$case_dir/old.before"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_CURRENT_STATE="$SUPER_NEW_STATE" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail 'ordinary teardown accepted unique unlanded work in an older pool folder'
  assert_no_log_line '^(lease|return) ' "$case_dir/treehouse.log" 'the refusal leased, returned or released a slot'
  superseded_copy_snapshot "$SUPER_SLOT" | cmp -s "$case_dir/copy.before" - \
    || fail 'the refusal changed the copy holding unlanded work'
  cmp -s "$case_dir/current.before" "$SUPER_NEW_STATE" || fail "the refusal changed the current pool: $(cat "$SUPER_NEW_STATE")"
  cmp -s "$case_dir/old.before" "$case_dir/pool/treehouse-state.json" || fail 'the refusal changed the older pool folder state'
  assert_present "$case_dir/state/task-x1.meta" 'the refusal removed the task record'
  pass 'unique unlanded work in an older pool folder is refused before any return or lease release, and every byte stays as it was'
}

# The landed-work test is unchanged for a copy in a superseded pool folder:
# dirt or an unlanded commit refuses with nothing leased, returned or removed,
# and the clean retry then finishes through the same path-exact return.
test_unlanded_superseded_pool_copy_is_refused_and_the_landed_retry_finishes() {
  local shape case_dir rc returns
  for shape in dirty commit; do
    make_superseded_pool_case "pool-superseded-unlanded-$shape" \
      '{"worktrees":[{"name":"1","path":"@SLOT1@","leased":false},{"name":"2","path":"@SLOT2@","leased":false}]}'
    case_dir=$SUPER_CASE
    cp "$SUPER_NEW_STATE" "$case_dir/current.before"
    if [ "$shape" = dirty ]; then
      printf 'unfinished\n' > "$SUPER_SLOT/unfinished.txt"
    else
      printf 'unlanded work\n' > "$SUPER_SLOT/unlanded.txt"
      git -C "$SUPER_SLOT" add unlanded.txt
      git -C "$SUPER_SLOT" -c user.email=t@t -c user.name=t commit -q -m 'unlanded work'
    fi
    rc=0
    FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_CURRENT_STATE="$SUPER_NEW_STATE" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    [ "$rc" -ne 0 ] || fail "$shape: teardown accepted an unlanded copy in a superseded pool folder"
    assert_present "$case_dir/state/task-x1.meta" "$shape: the refusal removed the task record"
    assert_no_log_line '^(lease|return) ' "$case_dir/treehouse.log" "$shape: the refusal leased or returned a slot"
    cmp -s "$case_dir/current.before" "$SUPER_NEW_STATE" || fail "$shape: the refusal changed the current pool"
    if [ "$shape" = dirty ]; then
      assert_present "$SUPER_SLOT/unfinished.txt" "$shape: the refusal removed the dirt"
      rm -f "$SUPER_SLOT/unfinished.txt"
    else
      git -C "$case_dir/project" merge -q --ff-only fm/pool-root
    fi
    rc=0
    FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_CURRENT_STATE="$SUPER_NEW_STATE" \
      run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
    expect_code 0 "$rc" "$shape: the landed retry must finish: $(cat "$case_dir/stderr2")"
    assert_no_log_line '^lease ' "$case_dir/treehouse.log" "$shape: the retry leased a slot by name"
    returns=$(grep -c "^return --force $SUPER_SLOT\$" "$case_dir/treehouse.log" || true)
    assert_equals 1 "$returns" "$shape: the recorded copy must be returned once, by its own path"
    cmp -s "$case_dir/current.before" "$SUPER_NEW_STATE" || fail "$shape: the retry changed the current pool"
    assert_absent "$case_dir/state/task-x1.meta" "$shape: the retry kept the task record"
  done
  pass 'an unlanded copy in a superseded pool folder is refused without touching any pool, and the landed retry returns it by path'
}

# When Treehouse's status cannot be read, whether a slot belongs to the current
# pool is unproved, so teardown never leases by name: project custody covers the
# path-exact return, as for any slot whose lease state cannot be proved.
test_unreadable_pool_status_never_leases_by_name() {
  local case_dir rc returns
  make_superseded_pool_case pool-status-unreadable \
    '{"worktrees":[{"name":"1","path":"@SLOT1@","leased":false},{"name":"2","path":"@SLOT2@","leased":false}]}'
  case_dir=$SUPER_CASE
  cp "$SUPER_NEW_STATE" "$case_dir/current.before"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_CURRENT_STATE="$SUPER_NEW_STATE" \
    FM_POOL_STATUS_FAILS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "an unreadable pool status must not refuse cleanup: $(cat "$case_dir/stderr")"
  assert_grep 'because treehouse status cannot be read, so it is not leased by slot name' "$case_dir/stderr" 'teardown did not say it left the slot unleased by name'
  assert_no_log_line '^lease ' "$case_dir/treehouse.log" 'teardown leased a slot it could not place in the current pool'
  returns=$(grep -c "^return --force $SUPER_SLOT\$" "$case_dir/treehouse.log" || true)
  assert_equals 1 "$returns" 'the recorded copy must be returned once, by its own path'
  cmp -s "$case_dir/current.before" "$SUPER_NEW_STATE" || fail 'teardown changed the current pool'
  pass 'an unreadable Treehouse status keeps project custody and never leases a slot by name'
}

# Treehouse says where the current pool is: a copy whose pool folder is the
# directory treehouse pool-dir prints is reserved by name and returned with no
# treehouse status listing under the project lock. The same folder name under
# another root is not that directory, so teardown returns that copy by path and
# never leases the same-named slot of the current pool.
test_current_pool_copy_tears_down_without_a_status_listing() {
  local shape case_dir rc new_pool
  for shape in current-pool old-root; do
    make_lease_modeling_pool_case "pool-dir-$shape" ''
    case_dir=$POOL_CASE
    rc=0
    if [ "$shape" = current-pool ]; then
      FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_DIR="${POOL_SLOT%/*/*}" \
        run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    else
      new_pool=$case_dir/newroot/.treehouse/${POOL_SLOT%/*/*}
      new_pool=$case_dir/newroot/.treehouse/${new_pool##*/}
      mkdir -p "$new_pool/1/project"
      printf '{"worktrees":[{"name":"1","path":"%s","leased":false}]}\n' "$new_pool/1/project" > "$new_pool/treehouse-state.json"
      cp "$new_pool/treehouse-state.json" "$case_dir/current.before"
      FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_DIR="$new_pool" \
        FM_POOL_CURRENT_STATE="$new_pool/treehouse-state.json" \
        run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    fi
    expect_code 0 "$rc" "$shape: a landed copy must tear down: $(cat "$case_dir/stderr")"
    if [ "$shape" = current-pool ]; then
      assert_no_log_line '^status' "$case_dir/treehouse.log" "$shape: the common teardown read a treehouse status listing"
      assert_equals 1 "$(grep -c '^lease 1 --lease-holder task-x1$' "$case_dir/treehouse.log" || true)" \
        "$shape: the current-pool slot was not reserved by its name exactly once"
    else
      assert_no_log_line '^lease ' "$case_dir/treehouse.log" "$shape: teardown leased a slot by name"
      assert_equals 1 "$(grep -c '^status' "$case_dir/treehouse.log" || true)" \
        "$shape: the listing for this task's misdirected leases was not read exactly once"
      cmp -s "$case_dir/current.before" "$new_pool/treehouse-state.json" \
        || fail "$shape: teardown changed the current pool's state: $(cat "$new_pool/treehouse-state.json")"
    fi
    assert_equals 1 "$(grep -c "^return --force $POOL_SLOT\$" "$case_dir/treehouse.log" || true)" \
      "$shape: the recorded copy must be returned once, by its own path"
    assert_absent "$case_dir/state/task-x1.meta" "$shape: teardown kept the task record"
    [ ! -e "$POOL_LOCK" ] || fail "$shape: teardown left the project lock held"
  done
  pass 'a copy in the pool folder treehouse pool-dir names is reserved by name with no listing, and the same folder name under another root is returned by path'
}

# The current-pool proof asks Treehouse and copies none of its rules. When
# treehouse pool-dir prints one absolute directory, that directory alone decides,
# wherever it is and whatever TREEHOUSE_ROOT or $HOME say, with no status
# listing. When pool-dir is missing or its output is not one absolute path, the
# path-exact status listing decides, read once per project in one process, as
# one forced teardown reads it across its descendants.
test_current_pool_proof_asks_treehouse() {
  local dir shape out expect repo other cur old fast home
  dir="$TMP_ROOT/pool-dir-proof"
  repo=$dir/repo other=$dir/other/repo cur=$dir/cur/.treehouse/repo-abc old=$dir/old/.treehouse/repo-abc
  fast=$dir/Volumes/fast/.treehouse/repo-abc home=$dir/home/.treehouse/repo-abc
  mkdir -p "$dir/fakebin" "$dir/listed/1/repo" "$cur/1/repo" "$old/1/repo" "$old/2/repo" "$fast/1/repo" "$home/1/repo"
  git init -q "$repo"
  git init -q "$other"
  cat > "$dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s %s\n' "\$PWD" "\$*" >> "$dir/treehouse.log"
case "\${1:-}" in
  pool-dir)
    case "\$(cat "$dir/mode")" in
      unknown) echo 'Error: unknown command "pool-dir" for "treehouse"' >&2; exit 1 ;;
      two-lines) printf '%s\n%s\n' "$cur" "$cur" ;;
      relative) printf 'cur/.treehouse/repo-abc\n' ;;
      *) cat "$dir/mode" ;;
    esac
    ;;
  status) printf '[{"name":"1","path":"%s"}]\n' "$dir/listed/1/repo" ;;
esac
exit 0
SH
  chmod +x "$dir/fakebin/treehouse"
  for shape in current-pool other-volume unknown two-lines relative; do
    : > "$dir/treehouse.log"
    case "$shape" in
      current-pool) printf '%s\n' "$cur" > "$dir/mode"; set -- "$repo" "$cur/1/repo" "$repo" "$old/1/repo"; expect='current superseded' ;;
      other-volume) printf '%s\n' "$fast" > "$dir/mode"; set -- "$repo" "$fast/1/repo" "$repo" "$home/1/repo"; expect='current superseded' ;;
      *) printf '%s\n' "$shape" > "$dir/mode"
        set -- "$repo" "$dir/listed/1/repo" "$repo" "$old/1/repo" "$repo" "$old/2/repo" "$other" "$old/1/repo"
        expect='current superseded superseded superseded' ;;
    esac
    out=$(HOME="$dir/home" TREEHOUSE_ROOT="$dir/home" PATH="$dir/fakebin:$PATH" bash -c '
      . "$1/bin/fm-task-copy-lib.sh"
      shift
      while [ "$#" -gt 0 ]; do
        fm_task_copy_slot_in_current_pool "$1" "$2" 1 || true
        printf "%s " "$FM_TASK_COPY_POOL_CURRENCY"
        shift 2
      done
    ' _ "$ROOT" "$@")
    assert_equals "$expect" "${out% }" "$shape: slots were placed against the wrong pool"
    case "$shape" in
      current-pool|other-volume)
        assert_equals 0 "$(grep -c ' status --json$' "$dir/treehouse.log" || true)" \
          "$shape: the proof read a status listing although pool-dir answered"
        ;;
      *)
        assert_equals 1 "$(grep -c "^$repo status --json\$" "$dir/treehouse.log" || true)" \
          "$shape: the status listing of one project was not read exactly once"
        assert_equals 2 "$(grep -c ' status --json$' "$dir/treehouse.log" || true)" \
          "$shape: each project did not get its own single listing"
        ;;
    esac
  done
  pass 'the current-pool proof follows the directory treehouse pool-dir prints, and otherwise reads one status listing per project'
}

# The idle reaper's teardown never waits before it has closed anything, but
# once the endpoint is gone the task no longer classifies as reap-ready. Its
# return stage therefore waits in the project queue and completes, instead of
# exiting busy and leaving a closed task holding its slot with no retry.
test_idle_reap_return_waits_for_project_custody_after_closure() {
  local case_dir slot holder actor rc returns
  make_idle_reap_pool_case pool-idle-reap-return
  case_dir=$POOL_CASE
  slot=$POOL_SLOT
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_IDLE_REAP_ADMISSION=1 \
    FM_PROJECT_LOCK_POLL_SECS=0.05 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" &
  actor=$!
  fm_test_wait_until --while-alive "$actor" --progress-file "$case_dir/stderr" -- test -f "$case_dir/closing" \
    || { kill "$actor" 2>/dev/null || true; fail "automatic teardown did not reach endpoint closure: $(cat "$case_dir/stderr")"; }
  hold_project_lock_until_release "$case_dir" "$POOL_LOCK" &
  holder=$!
  if ! fm_test_wait_until --while-alive "$actor" -- tickets_at_least "$POOL_LOCK" 1; then
    : > "$case_dir/release"; wait "$holder" || true
    rc=0; wait "$actor" || rc=$?
    fail "automatic teardown exited ($rc) instead of queueing for its return: $(cat "$case_dir/stderr")"
  fi
  jq -e '.worktrees[0].leased == true' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'the closed task lost its reservation while its return queued'
  : > "$case_dir/release"
  wait "$holder" || fail 'the project holder could not release'
  rc=0; wait "$actor" || rc=$?
  expect_code 0 "$rc" "the queued automatic return must finish: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" 'the automatic teardown kept the closed task record'
  returns=$(grep -c "^return --force $slot\$" "$case_dir/treehouse.log" || true)
  assert_equals 1 "$returns" 'the automatic teardown must return the slot exactly once'
  jq -e '.worktrees[0].leased == false' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'the automatic teardown left its returned slot leased'
  pass 'an automatic teardown that has closed its endpoint waits for project custody and returns its slot'
}

# A closed task whose return still cannot obtain project custody within the
# stall bound is neither stranded nor parked behind a refusal memo: its
# durable return-pending record lets the very next sweep select it again
# without a live busy state, and that sweep finishes the return.
test_idle_reap_retries_a_closed_task_whose_return_stalled() {
  local case_dir slot holder actor contender reaper rc out returns
  make_idle_reap_pool_case pool-idle-reap-stalled-return
  case_dir=$POOL_CASE
  slot=$POOL_SLOT
  rm -f "$case_dir/config/backlog-backend"
  seed_backlog_in_flight "$case_dir" scout
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_IDLE_REAP_ADMISSION=1 \
    FM_PROJECT_LOCK_POLL_SECS=0.05 FM_PROJECT_LOCK_SERVICE_SECS=2 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" &
  actor=$!
  fm_test_wait_until --while-alive "$actor" --progress-file "$case_dir/stderr" -- test -f "$case_dir/closing" \
    || { kill "$actor" 2>/dev/null || true; fail "automatic teardown did not reach endpoint closure: $(cat "$case_dir/stderr")"; }
  hold_project_lock_until_release "$case_dir" "$POOL_LOCK" &
  holder=$!
  rc=0; wait "$actor" || rc=$?
  if [ "$rc" != 75 ]; then
    : > "$case_dir/release"; wait "$holder" || true
    fail "a stalled return must exit busy for the next sweep, got $rc: $(cat "$case_dir/stderr")"
  fi
  assert_present "$case_dir/closed" 'the fixture did not close the endpoint before the return stalled'
  assert_present "$case_dir/state/task-x1.meta" 'the stalled return erased the task record'
  assert_present "${slot%/*}/.fm-slot-owner" 'the stalled return dropped the slot claim'
  [ "$(grep -c '^return ' "$case_dir/treehouse.log" || true)" = 0 ] || fail 'the stalled return still returned the slot'
  jq -e '.worktrees[0].leased == true' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'the stalled return left the closed slot allocatable'
  assert_present "$case_dir/state/task-x1.backlog-close" 'the stalled return lost its pending backlog close'
  out=$(PATH="$case_dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/primary-home" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1) || fail "session start failed beside a pending return: $out"
  assert_present "$case_dir/state/task-x1.meta" 'session start retired the record whose slot return is pending'
  assert_present "$case_dir/state/task-x1.backlog-close" 'session start consumed the close the teardown retry owes'
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "session start closed the backlog row before the slot return: $(backlog_row_state "$case_dir")"
  out=$(FM_HOME="$case_dir/primary-home" FM_ROOT_OVERRIDE="$case_dir/code-root" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$case_dir/config" \
    NM_HOME="$case_dir/nm" FM_POOL_CASE="$case_dir" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-idle-session-reap.sh" scan) || fail "the reaper could not scan the closed task: $out"
  [ "$(printf '%s\n' "$out" | awk -F'\t' '$2 == "task-x1" { print $1 }')" = reap ] \
    || fail "the next sweep could not select the closed task again: $out"

  # The retry meets a still-held lock with a live waiter already queued. A
  # nonwaiting admission would refuse behind that waiter on every sweep; the
  # retry must queue behind it and finish once the queue drains.
  FM_PROJECT_LOCK_POLL_SECS=0.05 FM_HOME="$case_dir/primary-home" FM_STATE_OVERRIDE="$case_dir/state" \
    bash -c '
      . "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-project-lock-lib.sh"
      fm_project_lock_acquire "$2" contender || exit 1
      fm_project_lock_release "$2"
    ' _ "$ROOT" "$POOL_LOCK" > "$case_dir/contender.out" 2>&1 &
  contender=$!
  fm_test_wait_until --while-alive "$contender" -- tickets_at_least "$POOL_LOCK" 1 \
    || fail "the contender never queued: $(cat "$case_dir/contender.out")"
  FM_HOME="$case_dir/primary-home" FM_ROOT_OVERRIDE="$case_dir/code-root" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$case_dir/config" \
    NM_HOME="$case_dir/nm" FM_POOL_CASE="$case_dir" PATH="$case_dir/fakebin:$PATH" FM_PROJECT_LOCK_POLL_SECS=0.05 \
    "$ROOT/bin/fm-idle-session-reap.sh" reap > "$case_dir/reap.out" 2>&1 &
  reaper=$!
  fm_test_wait_until --while-alive "$reaper" -- tickets_at_least "$POOL_LOCK" 2 || {
    : > "$case_dir/release"; wait "$holder" || true; wait "$contender" || true; wait "$reaper" || true
    fail "the retry did not queue behind the live waiter: $(cat "$case_dir/reap.out")"
  }
  : > "$case_dir/release"
  wait "$holder" || fail 'the project holder could not release'
  wait "$contender" || fail "the queued contender was not admitted: $(cat "$case_dir/contender.out")"
  wait "$reaper" || fail "the retry sweep failed: $(cat "$case_dir/reap.out")"
  out=$(cat "$case_dir/reap.out")
  [ "$(printf '%s\n' "$out" | awk -F'\t' '$2 == "task-x1" { print $1 }')" = reaped ] \
    || fail "the retry sweep did not finish the closed task: $out"
  assert_absent "$case_dir/state/task-x1.meta" 'the retry kept the closed task record'
  assert_absent "$case_dir/state/task-x1.teardown-return-pending" 'the retry kept the return-pending record'
  returns=$(grep -c "^return --force $slot\$" "$case_dir/treehouse.log" || true)
  assert_equals 1 "$returns" 'the retry must return the slot exactly once'
  jq -e '.worktrees[0].leased == false' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'the retry left the returned slot leased'
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "the retry did not close the backlog row: $(backlog_row_state "$case_dir")"
  pass 'a closed task whose return stalled survives session start and the next sweep finishes it behind a queued waiter'
}

# The shared Treehouse project lock identity is hashed from stdin, but git still
# resolves a repository from the caller's CWD. A caller inside a task copy whose
# git directory is unavailable must still derive the one shared lock path; when
# it could not, teardown refused at the project-lock gate before its pending
# close was published, which is the wrong gate for every pool-slot task.
test_shared_project_lock_path_ignores_unresolvable_git_directory_in_cwd() {
  local case_dir dangling lock healthy
  case_dir=$(make_case project-lock-dangling-cwd)
  mkdir -p "$case_dir/primary-home/state"
  dangling="$case_dir/unresolvable-git-cwd"
  mkdir "$dangling"
  printf 'gitdir: %s\n' "$case_dir/no-such-git-directory" > "$dangling/.git"
  ( cd "$dangling" && git rev-parse --show-toplevel >/dev/null 2>&1 ) \
    && fail "project-lock-cwd: the fixture working directory still resolves a git worktree"

  lock=$( cd "$dangling" && FM_HOME="$case_dir/primary-home" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_treehouse_project_lock_path "$2"
  ' _ "$ROOT" "$case_dir/project" ) || lock=
  [ -n "$lock" ] \
    || fail "project-lock-cwd: the shared project lock path could not be resolved from an unresolvable git directory"
  case "$lock" in
    "$case_dir/primary-home/state/.treehouse-project-"*.lock) ;;
    *) fail "project-lock-cwd: unexpected shared project lock path $lock" ;;
  esac
  healthy=$( cd "$case_dir/project" && FM_HOME="$case_dir/primary-home" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_treehouse_project_lock_path "$2"
  ' _ "$ROOT" "$case_dir/project" ) || healthy=
  [ "$lock" = "$healthy" ] \
    || fail "project-lock-cwd: the shared project lock path depends on the caller working directory: dangling=$lock healthy=$healthy"
  pass "the shared project lock path is the same from an unresolvable git directory and from the recorded project"
}

# An endpoint that refuses to close after the slot was reserved and the
# pending backlog close was published leaves a closed-or-closing task holding
# a durable lease. Session start must not replay that close and retire the
# only record naming the slot; the plain retry returns the slot and closes it.
test_endpoint_refusal_after_reservation_survives_session_start() {
  local case_dir slot rc out returns
  make_lease_modeling_pool_case pool-endpoint-refusal-replay ''
  case_dir=$POOL_CASE
  slot=$POOL_SLOT
  rm -f "$case_dir/config/backlog-backend"
  seed_backlog_in_flight "$case_dir"
  stuck_endpoint_tmux "$case_dir"
  : > "$case_dir/endpoint-stuck"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "the endpoint refusal must stop teardown: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/state/task-x1.backlog-close" 'the refusal came before the pending close was published'
  jq -e '.worktrees[0].leased == true' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'the refusal came before the slot was reserved'
  out=$(PATH="$case_dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/primary-home" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1) || fail "session start failed beside a refused endpoint: $out"
  assert_present "$case_dir/state/task-x1.meta" 'session start retired the only record naming the leased slot'
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "session start closed the row while the slot was still leased: $(backlog_row_state "$case_dir")"
  assert_present "${slot%/*}/.fm-slot-owner" 'session start dropped the slot claim'
  jq -e '.worktrees[0].leased == true' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'session start released the reserved slot'

  rm -f "$case_dir/endpoint-stuck"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "the plain retry must finish: $(cat "$case_dir/stderr2")"
  assert_absent "$case_dir/state/task-x1.meta" 'the retry kept the task record'
  assert_absent "$case_dir/state/task-x1.teardown-return-pending" 'the retry kept the return-pending record'
  returns=$(grep -c "^return --force $slot\$" "$case_dir/treehouse.log" || true)
  assert_equals 1 "$returns" 'the retry must return the slot exactly once'
  jq -e '.worktrees[0].leased == false' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'the retry left the slot leased'
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "the retry did not close the backlog row: $(backlog_row_state "$case_dir")"
  pass 'an endpoint refusal after reservation keeps its record through session start and the retry returns the slot'
}

# A project-lock error at the waited return stage is not contention: it keeps
# exit 1, which the idle reaper records as a refusal, instead of the busy exit
# a stall uses for a silent retry.
test_waited_return_lock_error_is_not_reported_as_contention() {
  local case_dir rc
  make_idle_reap_pool_case pool-return-lock-error
  case_dir=$POOL_CASE
  : > "$case_dir/project-held"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *'#{window_name}|#{pane_id}|#{pane_pid}'*)
    [ -f "$FM_POOL_CASE/closed" ] || printf 'fm-task-x1|%%1|%s\n' "$(cat "$FM_POOL_CASE/pane-pid")"
    exit 0 ;;
esac
case "${1:-}" in
  list-windows) [ -f "$FM_POOL_CASE/closed" ] || printf '%s\n' fm-task-x1 ;;
  kill-window)
    mkdir -p "$FM_POOL_LOCK.queue" && printf 'corrupt\n' > "$FM_POOL_LOCK.queue/sequence"
    : > "$FM_POOL_CASE/closed"
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" FM_POOL_LOCK="$POOL_LOCK" FM_IDLE_REAP_ADMISSION=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "a lock error at the waited return must keep its error exit: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/closed" 'the lock error was injected before the endpoint closed'
  assert_present "$case_dir/state/task-x1.meta" 'the lock error erased the task record'
  jq -e '.worktrees[0].leased == true' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'the lock error released the reserved slot'
  pass 'a waited return that meets a project-lock error exits 1, not the contention exit'
}

# A legacy record (no spawn_gen) is stamped only after its slot is reserved.
# The return-pending record must follow that stamp, so an endpoint that refuses
# to close after the stamp still leaves bootstrap unable to replay the close,
# and a plain retry returns the slot once. A stamp rolled back by a failed
# close publication must leave the record matching the unstamped task again.
test_legacy_pool_teardown_keeps_its_return_pending_record_across_the_stamp() {
  local case_dir slot rc out returns
  make_lease_modeling_pool_case pool-legacy-return-pending ''
  case_dir=$POOL_CASE
  slot=$POOL_SLOT
  fm_write_meta "$case_dir/state/task-x1.meta" \
    'window=firstmate:fm-task-x1' 'endpoint_task_id=task-x1' \
    "worktree=$slot" "project=$case_dir/project" 'kind=ship' 'mode=local-only' \
    'harness=codex' 'branch=fm/pool-root'
  rm -f "$case_dir/config/backlog-backend"
  seed_backlog_in_flight "$case_dir"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) [ ! -f "$FM_POOL_CASE/kill-attempted" ] || printf '%s\n' fm-task-x1 ;;
  kill-window) : > "$FM_POOL_CASE/kill-attempted"; exit 1 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" --legacy-record > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "the endpoint refusal must stop the legacy teardown: $(cat "$case_dir/stderr")"
  [ "$(legacy_meta_gen_count "$case_dir")" = 1 ] || fail 'the legacy record was not stamped before the endpoint refusal'
  assert_present "$case_dir/state/task-x1.backlog-close" 'the refusal came before the pending close was published'
  jq -e '.worktrees[0].leased == true' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'the refusal came before the slot was reserved'
  out=$(PATH="$case_dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/primary-home" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1) || fail "session start failed beside a refused legacy endpoint: $out"
  assert_present "$case_dir/state/task-x1.meta" 'session start retired the only record naming the leased slot'
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "session start closed the row while the slot was still leased: $(backlog_row_state "$case_dir")"
  assert_present "${slot%/*}/.fm-slot-owner" 'session start dropped the slot claim'
  jq -e '.worktrees[0].leased == true' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'session start released the reserved slot'

  rm -f "$case_dir/kill-attempted"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" --legacy-record > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "the legacy retry must finish: $(cat "$case_dir/stderr2")"
  assert_absent "$case_dir/state/task-x1.meta" 'the retry kept the task record'
  assert_absent "$case_dir/state/task-x1.teardown-return-pending" 'the retry kept the return-pending record'
  returns=$(grep -c "^return --force $slot\$" "$case_dir/treehouse.log" || true)
  assert_equals 1 "$returns" 'the retry must return the slot exactly once'
  jq -e '.worktrees[0].leased == false' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'the retry left the slot leased'
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "the retry did not close the backlog row: $(backlog_row_state "$case_dir")"
  pass 'an interrupted legacy pool teardown keeps its record through session start and its retry returns the slot once'
}

# The stamp's rollback after a failed close publication leaves the record
# unstamped; the return-pending record written at reservation must then match
# that rolled-back record again, not the stamp that no longer exists.
test_legacy_stamp_rollback_rebinds_the_return_pending_record() {
  local case_dir rc
  make_lease_modeling_pool_case pool-legacy-rollback-pending ''
  case_dir=$POOL_CASE
  # A legacy record is torn down only once its endpoint reads missing.
  rm -f "$case_dir/pane-pid"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    'window=firstmate:fm-task-x1' 'endpoint_task_id=task-x1' \
    "worktree=$POOL_SLOT" "project=$case_dir/project" 'kind=ship' 'mode=local-only' \
    'harness=codex' 'branch=fm/pool-root'
  rm -f "$case_dir/config/backlog-backend"
  seed_backlog_in_flight "$case_dir"
  add_failing_close_publication_mv "$case_dir"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" --legacy-record > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "an unrecordable close must fail the legacy teardown: $(cat "$case_dir/stderr")"
  [ "$(legacy_meta_gen_count "$case_dir")" = 0 ] || fail 'the failed close publication left the legacy stamp in place'
  assert_present "$case_dir/state/task-x1.teardown-return-pending" 'the reserved slot lost its return-pending record'
  jq -e '.worktrees[0].leased == true' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail 'the failed close publication released the reserved slot'
  FM_HOME="$case_dir/primary-home" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_teardown_return_pending "$2" task-x1' \
    _ "$ROOT" "$case_dir/state" \
    || fail 'the rolled-back record no longer matches its return-pending record'
  pass 'a rolled-back legacy stamp leaves its return-pending record bound to the unstamped record'
}

test_return_pending_write_failure_refuses_and_the_retry_finishes() {
  local case_dir slot rc out
  make_lease_modeling_pool_case pool-pending-write-failure ''
  case_dir=$POOL_CASE
  slot=$POOL_SLOT
  rm -f "$case_dir/config/backlog-backend"
  seed_backlog_in_flight "$case_dir"
  recording_endpoint_tmux "$case_dir"
  add_failing_return_pending_mv "$case_dir"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" \
    "pending-write: an unrecordable return-pending record must stop teardown: $(cat "$case_dir/stderr")"
  assert_unrecorded_return_refusal_state "$case_dir" "$slot" pending-write
  rm -f "$case_dir/fakebin/mv"
  out=$(PATH="$case_dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/primary-home" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1) \
    || fail "pending-write: session start failed beside the refused record: $out"
  assert_unrecorded_return_refusal_state "$case_dir" "$slot" pending-write
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "pending-write: the retry must finish: $(cat "$case_dir/stderr2")"
  assert_unrecorded_return_retry_finished "$case_dir" "$slot" pending-write
  pass 'a failed return-pending record write refuses before any destruction and the retry returns the slot once'
}

# assert_return_pending_entry_refusal_state <case-dir> <slot> <label>: a
# return-pending path that cannot take the record is decidable at entry, so the
# refusal comes before the slot lease: the record, backlog row, endpoint, claim
# and slot are as they were, nothing was returned and the slot stays unleased.
assert_return_pending_entry_refusal_state() {  # <case-dir> <slot> <label>
  local case_dir=$1 slot=$2 label=$3
  assert_present "$case_dir/state/task-x1.meta" "$label: the refused teardown retired the task record"
  assert_absent "$case_dir/state/task-x1.backlog-close" "$label: the refused teardown published the backlog close"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "$label: the refused teardown closed the backlog row: $(backlog_row_state "$case_dir")"
  assert_absent "$case_dir/endpoint-closed" "$label: the refused teardown closed the endpoint"
  ! grep -q '^return' "$case_dir/treehouse.log" 2>/dev/null || fail "$label: the refused teardown returned the pool slot"
  ! grep -q '^lease ' "$case_dir/treehouse.log" 2>/dev/null || fail "$label: the refused teardown took a lease"
  jq -e '.worktrees[0].leased == false' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail "$label: the refused teardown left the slot leased: $(cat "$case_dir/pool/treehouse-state.json")"
  assert_present "${slot%/*}/.fm-slot-owner" "$label: the refused teardown dropped the slot claim"
}

test_return_pending_occupied_marker_path_refuses_and_the_retry_finishes() {
  local case_dir slot rc out
  make_lease_modeling_pool_case pool-pending-occupied-path ''
  case_dir=$POOL_CASE
  slot=$POOL_SLOT
  rm -f "$case_dir/config/backlog-backend"
  seed_backlog_in_flight "$case_dir"
  recording_endpoint_tmux "$case_dir"
  mkdir "$case_dir/state/task-x1.teardown-return-pending"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" \
    "pending-path: an unrecordable return-pending record must stop teardown: $(cat "$case_dir/stderr")"
  assert_return_pending_entry_refusal_state "$case_dir" "$slot" pending-path
  rm -rf "$case_dir/state/task-x1.teardown-return-pending"
  out=$(PATH="$case_dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/primary-home" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1) \
    || fail "pending-path: session start failed beside the refused record: $out"
  assert_return_pending_entry_refusal_state "$case_dir" "$slot" pending-path
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "pending-path: the retry must finish: $(cat "$case_dir/stderr2")"
  assert_unrecorded_return_retry_finished "$case_dir" "$slot" pending-path
  pass 'a stale directory at the return-pending path refuses before any lease or destruction and the retry returns the slot once'
}

test_return_pending_unreadable_generation_refuses_and_the_retry_finishes() {
  local case_dir slot rc out
  make_lease_modeling_pool_case pool-pending-unreadable-gen ''
  case_dir=$POOL_CASE
  slot=$POOL_SLOT
  rm -f "$case_dir/config/backlog-backend"
  seed_backlog_in_flight "$case_dir"
  recording_endpoint_tmux "$case_dir"
  add_unreadable_return_pending_gen "$case_dir"
  : > "$case_dir/inject-unreadable-gen"
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" \
    "pending-gen: an unreadable record generation must stop teardown: $(cat "$case_dir/stderr")"
  rm -f "$case_dir/inject-unreadable-gen"
  chmod 644 "$case_dir/state/task-x1.meta"
  assert_unrecorded_return_refusal_state "$case_dir" "$slot" pending-gen
  out=$(PATH="$case_dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/primary-home" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1) \
    || fail "pending-gen: session start failed beside the refused record: $out"
  assert_unrecorded_return_refusal_state "$case_dir" "$slot" pending-gen
  rc=0
  FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
    run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "pending-gen: the retry must finish: $(cat "$case_dir/stderr2")"
  assert_unrecorded_return_retry_finished "$case_dir" "$slot" pending-gen
  pass 'an unreadable return-pending generation refuses before any destruction and the retry returns the slot once'
}

# Task A shares a pool slot with live task B: B holds the durable lease and A's
# claim still sits beside the slot. A's endpoint refuses to close after the
# pending backlog close is published. Session start must not replay that close
# and retire A's record while A's claim still names the slot, because B's own
# teardown would then read the slot as reassigned and never return it. A's plain
# retry releases only its claim; B keeps its lease and later finishes normally.
test_shared_slot_claim_release_survives_endpoint_refusal_and_bootstrap() {
  local case_dir slot delivered rc out returns mode gen; local -a flags
  for mode in plain legacy; do
  flags=()
  gen="spawn_gen=finished"
  if [ "$mode" = legacy ]; then flags=(--legacy-record); gen="harness=codex"; fi
  case_dir=$(make_case "shared-claim-refusal-$mode")
  # A legacy record is torn down only once its endpoint reads missing, so its
  # window lists no pane until the stuck close.
  [ "$mode" != legacy ] || rm -f "$case_dir/pane-pid"
  wt_commit_file "$case_dir" delivered.txt 'merged task work' 'delivered task'
  delivered=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/wt" push -q origin HEAD:main
  add_gh_pr_merged_for_head "$case_dir" "$delivered"
  mkdir -p "$case_dir/pool/1" "$case_dir/primary-home/state"
  slot="$case_dir/pool/1/project"
  git -C "$case_dir/project" worktree move "$case_dir/wt" "$slot"
  slot=$(cd "$slot" && pwd -P)
  printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"live-task"}]}\n' "$slot" \
    > "$case_dir/pool/treehouse-state.json"
  printf 'task=task-x1\nhome=%s\n' "$case_dir/primary-home" > "${slot%/*}/.fm-slot-owner"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
    "worktree=$slot" "project=$case_dir/project" "kind=ship" \
    "mode=no-mistakes" "branch=fm/task-x1" "$gen" \
    "pr=https://github.com/example/repo/pull/7" "pr_head=$delivered"
  fm_write_meta "$case_dir/state/live-task.meta" \
    "window=firstmate:fm-live-task" "endpoint_task_id=live-task" \
    "worktree=$slot" "project=$case_dir/project" "kind=ship" "mode=no-mistakes" \
    "branch=fm/task-x1" "spawn_gen=live" \
    "pr=https://github.com/example/repo/pull/7" "pr_head=$delivered"
  rm -f "$case_dir/config/backlog-backend"
  seed_backlog_in_flight "$case_dir"
  tasks-axi add live-task "sharing task" --kind ship --file "$case_dir/data/backlog.md" >/dev/null
  tasks-axi start live-task --file "$case_dir/data/backlog.md" >/dev/null
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$case_dir/pane-rows" ]; then cat "$case_dir/pane-rows"; elif [ -f "$case_dir/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$case_dir/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
if [ -e "$case_dir/endpoint-stuck" ]; then
  case "\${1:-}" in
    kill-window) : > "$case_dir/kill-attempted"; exit 1 ;;
    list-windows) [ ! -e "$case_dir/kill-attempted" ] || printf '%s\n' fm-task-x1; exit 0 ;;
  esac
fi
exit 0
SH
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux" "$case_dir/fakebin/treehouse"
  cp "$case_dir/pool/treehouse-state.json" "$case_dir/lease.before"
  cp "$case_dir/state/live-task.meta" "$case_dir/live-meta.before"
  : > "$case_dir/endpoint-stuck"

  rc=0
  FM_HOME="$case_dir/primary-home" run_teardown "$case_dir" "${flags[@]+"${flags[@]}"}" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "the endpoint refusal must stop the shared-slot teardown: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/state/task-x1.backlog-close" 'the refusal came before the pending close was published'
  assert_present "$case_dir/state/task-x1.teardown-return-pending" 'the shared claim awaiting release has no return-pending record'

  out=$(PATH="$case_dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/primary-home" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1) || fail "session start failed beside a refused shared endpoint: $out"
  assert_present "$case_dir/state/task-x1.meta" 'session start retired the record whose claim still names the shared slot'
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "session start closed the row before the claim was released: $(backlog_row_state "$case_dir")"
  assert_grep 'task=task-x1' "${slot%/*}/.fm-slot-owner" 'session start changed the slot claim'
  cmp -s "$case_dir/lease.before" "$case_dir/pool/treehouse-state.json" || fail 'session start changed the sharer lease'

  rm -f "$case_dir/endpoint-stuck" "$case_dir/kill-attempted"
  rc=0
  FM_HOME="$case_dir/primary-home" run_teardown "$case_dir" "${flags[@]+"${flags[@]}"}" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "the plain retry must finish: $(cat "$case_dir/stderr2")"
  assert_absent "$case_dir/state/task-x1.meta" 'the retry kept the task record'
  assert_absent "$case_dir/state/task-x1.teardown-return-pending" 'the retry kept the return-pending record'
  assert_absent "${slot%/*}/.fm-slot-owner" "the retry left the finished task's claim beside the shared slot"
  assert_no_grep '^return ' "$case_dir/treehouse.log" 'the retry returned a slot another task still holds'
  cmp -s "$case_dir/lease.before" "$case_dir/pool/treehouse-state.json" || fail 'the retry changed the sharer lease'
  cmp -s "$case_dir/live-meta.before" "$case_dir/state/live-task.meta" || fail 'the retry changed the sharer record'
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "the retry did not close the backlog row: $(backlog_row_state "$case_dir")"

  rc=0
  FM_HOME="$case_dir/primary-home" FM_ROOT_OVERRIDE="$case_dir/code-root" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$case_dir/config" \
    NM_HOME="$case_dir/nm" PATH="$case_dir/fakebin:$PATH" \
    "$TEARDOWN" live-task > "$case_dir/b.stdout" 2> "$case_dir/b.stderr" || rc=$?
  expect_code 0 "$rc" "the sharer's own teardown must finish once the claim is released: $(cat "$case_dir/b.stderr")"
  assert_absent "$case_dir/state/live-task.meta" 'the sharer kept its record'
  returns=$(grep -c "^return --force $slot\$" "$case_dir/treehouse.log" || true)
  assert_equals 1 "$returns" 'the sharer must return the slot exactly once'
  done
  pass 'a shared-slot claim release survives an endpoint refusal and session start, and the sharer then finishes normally'
}

# The deferred pool return of a child shares that rule after its project wait.
test_child_pool_return_custody_refusal_keeps_slot() {
  local case_dir home slot nested lock rc=0
  case_dir=$(make_case child-pool-return-custody)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_tmux_children "$case_dir"
  home="$case_dir/secondmate-home"
  slot="$case_dir/pool/1/project"
  mkdir -p "${slot%/*}" "$case_dir/primary-home/state"
  git -C "$case_dir/project" worktree add -q -b fm/child-pool "$slot" main
  printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"child-a"}]}\n' \
    "$slot" > "$case_dir/pool/treehouse-state.json"
  printf 'task=child-a\nhome=%s\n' "$home" > "${slot%/*}/.fm-slot-owner"
  fm_write_meta "$home/state/child-a.meta" \
    'window=firstmate:fm-child-a' 'endpoint_task_id=child-a' \
    "worktree=$slot" "project=$case_dir/project" 'kind=ship' 'mode=local-only'
  nested="$slot/.claude/worktrees/parked"
  lock=$(git_index_lock_path "$slot")
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) if [ -f "$case_dir/pane-rows" ]; then cat "$case_dir/pane-rows"; elif [ -f "$case_dir/pane-pid" ]; then printf 'fm-task-x1|%%1|%s\n' "\$(cat "$case_dir/pane-pid")"; fi ;; esac
case "\${1:-}" in list-windows) if [ -f "$case_dir/pane-rows" ]; then cut -d'|' -f1 "$case_dir/pane-rows" | sort -u; elif [ -f "$case_dir/pane-pid" ]; then echo fm-task-x1; fi ;; esac
exit 0
SH
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
case "\${1:-}" in pool-dir|status) exit 0 ;; esac
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
if [ ! -e "$case_dir/attempted" ]; then
  touch "$case_dir/attempted"
  git -C "$case_dir/project" worktree add -q --detach "$nested" main || exit 2
  echo "fatal: Unable to create '$lock': File exists." >&2
  exit 128
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux" "$case_dir/fakebin/treehouse"
  FM_HOME="$case_dir/primary-home" FM_TREEHOUSE_RETURN_LOCK_RETRIES=1 FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 \
    run_teardown "$case_dir" --force --drop-file "$(fm_test_drop_file)" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 5 "$rc" "child pool custody refusal must stop teardown: $(cat "$case_dir/stderr")"
  assert_grep "contains registered copy $nested" "$case_dir/stderr" 'child pool custody refusal was not reported'
  assert_present "$nested/.git" 'child pool custody refusal lost the parked copy'
  assert_present "$slot/.git" 'child pool custody refusal removed the child slot'
  assert_present "${slot%/*}/.fm-slot-owner" 'child pool custody refusal dropped the slot claim'
  assert_present "$home/state/child-a.meta" 'child pool custody refusal retired the child record'
  assert_present "$case_dir/state/task-x1.meta" 'child pool custody refusal retired the parent record'
  pass 'a custody refusal at a deferred child pool return keeps the slot, its claim and its parked copy'
}

# Vernant owns the lifecycle format and removal. Fixtures model its public CLI,
# while teardown still runs its real landing, custody and branch-delete path.
test_vernant_slot_manifest_retirement() {
  local variant case_dir common digest records rc head merge orig reason
  local -a sweep
  for variant in orca-forced-unlanded forced-landed success refused error absent unlanded no-record not-merged no-manifest scout local-only no-branch branch-mismatch detached forge-fail slot-entry orca-success orca-refused; do
    case "$variant" in
      orca-*)
        case_dir=$(make_case "vernant-manifest-$variant")
        NESTED_SLOT=$(cd "$case_dir/wt" && pwd -P)
        mkdir -p "$case_dir/home/state"
        fm_write_meta "$case_dir/state/task-x1.meta" \
          'window=fm-task-x1' 'endpoint_task_id=task-x1' "worktree=$NESTED_SLOT" \
          "project=$case_dir/project" 'kind=ship' 'mode=no-mistakes' 'backend=orca' \
          'branch=fm/task-x1' 'spawn_gen=teardown-test-task-x1' 'terminal=fixture-terminal' \
          "orca_worktree_id=$case_dir/project::$NESTED_SLOT"
        printf '#!/usr/bin/env bash\nprintf '\''{"ok":true}\\n'\''\n' > "$case_dir/fakebin/orca"
        chmod +x "$case_dir/fakebin/orca"
        ;;
      local-only)
        make_nested_slot_case "vernant-manifest-$variant" enclosing .claude/worktrees/x local-only
        case_dir=$NESTED_CASE
        ;;
      forced-landed|unlanded|scout|branch-mismatch)
        make_nested_slot_case "vernant-manifest-$variant" enclosing .claude/worktrees/x
        case_dir=$NESTED_CASE
        ;;
      *)
        make_nested_slot_case "vernant-manifest-$variant" slot .claude/worktrees/x
        case_dir=$NESTED_CASE
        ;;
    esac
    [ "$variant" != no-branch ] || perl -ni -e 'print unless /^branch=/' "$case_dir/state/task-x1.meta"
    if [ "$variant" = scout ] || [ "$variant" = no-manifest ]; then
      perl -pi -e 's/^kind=ship$/kind=scout/' "$case_dir/state/task-x1.meta"
      mkdir -p "$case_dir/data/task-x1"
      printf 'scout report\n' > "$case_dir/data/task-x1/report.md"
      FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
        FM_CONFIG_OVERRIDE="$case_dir/config" "$ROOT/bin/fm-captain-hold.sh" complete task-x1 --none >/dev/null \
        || fail 'could not record the scout captain-call inventory'
    fi
    common=$(git -C "$NESTED_SLOT" rev-parse --path-format=absolute --git-common-dir)
    digest=$(printf '%s' "$NESTED_SLOT" | shasum -a 256 | cut -c1-16)
    records=$case_dir/lifecycle
    mkdir -p "$records/worktree-lifecycle" "$common/vernant-worktree-lifecycle" "$case_dir/project/scripts/git-stability"
    jq -n --arg owner task-x1 --arg branch fm/task-x1 --arg slot "$NESTED_SLOT" --arg repo "$case_dir/project" \
      '{owner_id:$owner,branch:$branch,worktree_path:$slot,repo_root:$repo}' > "$records/worktree-lifecycle/$digest.json"
    cp "$records/worktree-lifecycle/$digest.json" "$common/vernant-worktree-lifecycle/$digest.json"
    cp "$records/worktree-lifecycle/$digest.json" "$case_dir/manifest.json"
    if [ "$variant" = no-manifest ]; then
      rm "$records/worktree-lifecycle/$digest.json" "$common/vernant-worktree-lifecycle/$digest.json"
    fi
    head=$(git -C "$NESTED_SLOT" rev-parse HEAD)
    git -C "$case_dir/project" -c user.email=t@t -c user.name=t commit --allow-empty -qm fixture-merge
    merge=$(git -C "$case_dir/project" rev-parse HEAD)
    if [ "$variant" != no-record ]; then
      printf 'pr=https://github.com/test/vernant/pull/42\n' >> "$case_dir/state/task-x1.meta"
    fi
    cat > "$case_dir/fakebin/gh-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$case_dir/gh-axi.log'
if [ "\${1:-}" = api ]; then
  lock=free
  for held in '$case_dir'/*/state/.treehouse-project-*.lock; do
    [ ! -e "\$held/pid" ] || lock=held
  done
  printf '%s\n' "\$lock" >> '$case_dir/forge-lock.log'
  [ '$variant' != forge-fail ] || exit 1
fi
if [ '$variant' = not-merged ]; then
  printf 'merged: false\nhead: $head\nmerge: $merge\nbranch: %s\n' "\${FM_FAKE_PR_BRANCH:-fm/task-x1}"
else
  printf 'merged: true\nhead: $head\nmerge: $merge\nbranch: %s\n' "\${FM_FAKE_PR_BRANCH:-fm/task-x1}"
fi
SH
    chmod +x "$case_dir/fakebin/gh-axi"
    cat > "$case_dir/project/scripts/git-stability/retire_slot_manifest.py" <<PY
import argparse, json, os, pathlib, sys
p=argparse.ArgumentParser()
p.add_argument('action', choices=['retire'])
for key in ['slot-path','repo-root','owner-id','owner-branch','proof-file','state-dir']:
    p.add_argument('--'+key, required=True)
a=p.parse_args()
proof=json.loads(pathlib.Path(a.proof_file).read_text())
assert proof == {'pr_url':'https://github.com/test/vernant/pull/42','merged_pr_head_sha':'$head','merge_commit_sha':'$merge'}
assert a.owner_id == 'task-x1' and a.owner_branch == 'fm/task-x1'
assert a.slot_path == '$NESTED_SLOT' and a.state_dir == '$records'
pathlib.Path('$case_dir/called').write_text(json.dumps(vars(a)))
code={'refused':2,'orca-refused':2,'error':1}.get('$variant',int(os.environ.get('FM_FAKE_RETIRE_EXIT','0')))
if code:
    print(json.dumps({'status':'refused','reason':'fixture_refusal','next_step':'retain_slot'}))
    sys.exit(code)
for path in ['$records/worktree-lifecycle/$digest.json','$common/vernant-worktree-lifecycle/$digest.json']:
    pathlib.Path(path).unlink()
print(json.dumps({'status':'retired'}))
PY
    if [ "$variant" = absent ]; then
      rm "$case_dir/project/scripts/git-stability/retire_slot_manifest.py"
      touch "$case_dir/project/scripts/git-stability/provision_existing_slot.py"
    fi
    if [ "$variant" = slot-entry ]; then
      mkdir -p "$NESTED_SLOT/scripts/git-stability"
      mv "$case_dir/project/scripts/git-stability/retire_slot_manifest.py" "$NESTED_SLOT/scripts/git-stability/"
      printf 'scripts/\n' >> "$common/info/exclude"
    fi
    if [ "$variant" = detached ]; then
      git -C "$NESTED_SLOT" checkout -q --detach
      git -C "$case_dir/project" branch -D fm/task-x1 >/dev/null
    fi
    if [ "$variant" = unlanded ] || [ "$variant" = orca-forced-unlanded ]; then
      printf 'unlanded\n' > "$NESTED_SLOT/unlanded.txt"
      git -C "$NESTED_SLOT" add unlanded.txt
      git -C "$NESTED_SLOT" -c user.email=t@t -c user.name=t commit -qm unlanded
    fi
    case "$variant" in success|orca-success) seed_backlog_in_flight "$case_dir" ;; esac
    rc=0
    case "$variant" in
      *forced*)
        CODEX_HOOK_STATE_DIR="$records" WORKTREE_LIFECYCLE_STORE_DIR="$common/vernant-worktree-lifecycle" \
          FM_HOME="$case_dir/home" run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" > "$case_dir/out" 2> "$case_dir/err" || rc=$?
        ;;
      *)
        CODEX_HOOK_STATE_DIR="$records" WORKTREE_LIFECYCLE_STORE_DIR="$common/vernant-worktree-lifecycle" \
          FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" \
          FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/out" 2> "$case_dir/err" || rc=$?
        ;;
    esac
    if grep -q held "$case_dir/forge-lock.log" 2>/dev/null; then
      fail "$variant asked the forge while holding the project lock"
    fi
    case "$variant" in
      *forced*)
        expect_code 0 "$rc" "authorized forced teardown changed behavior: $(cat "$case_dir/err")"
        assert_absent "$case_dir/called" 'forced teardown called retirement'
        assert_present "$records/worktree-lifecycle/$digest.json" 'forced teardown removed legacy record'
        assert_present "$common/vernant-worktree-lifecycle/$digest.json" 'forced teardown removed durable record'
        if git -C "$case_dir/project" show-ref --verify --quiet refs/heads/fm/task-x1; then
          fail 'forced teardown did not delete its task branch'
        fi
        ;;
      slot-entry)
        expect_code 0 "$rc" "slot-copy entry point: $(cat "$case_dir/err")"
        assert_present "$case_dir/called" 'stale project checkout skipped the slot copy entry point'
        assert_absent "$records/worktree-lifecycle/$digest.json" 'slot-copy entry point left legacy record'
        assert_absent "$common/vernant-worktree-lifecycle/$digest.json" 'slot-copy entry point left durable record'
        ;;
      detached)
        expect_code 0 "$rc" "detached slot rerun: $(cat "$case_dir/err")"
        assert_present "$case_dir/called" 'detached slot rerun did not call the entry point'
        assert_absent "$records/worktree-lifecycle/$digest.json" 'detached slot rerun left legacy record'
        assert_absent "$common/vernant-worktree-lifecycle/$digest.json" 'detached slot rerun left durable record'
        ;;
      success|orca-success)
        expect_code 0 "$rc" "retirement success: $(cat "$case_dir/err")"
        assert_grep free "$case_dir/forge-lock.log" 'retirement built no forge proof'

        assert_present "$case_dir/called" 'entry point was not called'
        assert_absent "$records/worktree-lifecycle/$digest.json" 'legacy record remains'
        assert_absent "$common/vernant-worktree-lifecycle/$digest.json" 'durable record remains'
        cp "$case_dir/manifest.json" "$records/worktree-lifecycle/$digest.json"
        cp "$case_dir/manifest.json" "$common/vernant-worktree-lifecycle/$digest.json"
        jq '.owner_id="unknown-owner"' "$case_dir/manifest.json" > "$common/vernant-worktree-lifecycle/unknown.json"
        rm "$case_dir/called"
        sweep=(env "CODEX_HOOK_STATE_DIR=$records" "WORKTREE_LIFECYCLE_STORE_DIR=$common/vernant-worktree-lifecycle"
          "FM_HOME=$case_dir/home" "FM_DATA_OVERRIDE=$case_dir/data" "FM_CONFIG_OVERRIDE=$case_dir/config"
          "PATH=$case_dir/fakebin:$PATH" python3 "$ROOT/bin/fm-slot-manifest-retire.py"
          --project "$case_dir/project" --firstmate-state "$case_dir/state")
        "${sweep[@]}" > "$case_dir/report"
        expect_code 0 "$?" 'report failed'
        assert_absent "$case_dir/called" 'report invoked retirement'
        cmp "$case_dir/manifest.json" "$records/worktree-lifecycle/$digest.json" || fail 'report changed legacy bytes'
        cmp "$case_dir/manifest.json" "$common/vernant-worktree-lifecycle/$digest.json" || fail 'report changed durable bytes'
        assert_grep 'landing=MERGED recorded_pr=https://github.com/test/vernant/pull/42' "$case_dir/report" 'report omitted proven owner'
        assert_grep 'owner=unknown-owner landing=UNPROVEN' "$case_dir/report" 'report omitted unproven owner'
        orig=$(git -C "$NESTED_SLOT" rev-parse HEAD)
        git -C "$NESTED_SLOT" -c user.email=t@t -c user.name=t commit --allow-empty -qm advanced
        printf 'pr=https://github.com/test/vernant/pull/42\n' > "$case_dir/state/task-x1.meta"
        "${sweep[@]}" --apply > "$case_dir/apply-live" || true
        assert_grep "$digest.json owner=task-x1 slot=$NESTED_SLOT landing=LIVE" "$case_dir/apply-live" 'sweep did not list the live owner'
        assert_absent "$case_dir/called" 'sweep retired a live owner'
        cmp "$case_dir/manifest.json" "$records/worktree-lifecycle/$digest.json" || fail 'sweep changed live legacy bytes'
        cmp "$case_dir/manifest.json" "$common/vernant-worktree-lifecycle/$digest.json" || fail 'sweep changed live durable bytes'
        rm "$case_dir/state/task-x1.meta"
        "${sweep[@]}" --apply > "$case_dir/apply-unlanded" || true
        assert_grep "$digest.json owner=task-x1 slot=$NESTED_SLOT landing=UNLANDED" "$case_dir/apply-unlanded" 'sweep did not list unlanded slot work'
        assert_absent "$case_dir/called" 'sweep retired unlanded slot work'
        assert_present "$records/worktree-lifecycle/$digest.json" 'sweep removed unlanded legacy record'
        assert_present "$common/vernant-worktree-lifecycle/$digest.json" 'sweep removed unlanded durable record'
        git -C "$NESTED_SLOT" checkout -q --detach "$orig"
        FM_FAKE_PR_BRANCH=fm/other "${sweep[@]}" --apply > "$case_dir/apply-branch" || true
        assert_grep "$digest.json owner=task-x1 slot=$NESTED_SLOT landing=MERGED stayed: branch differs" "$case_dir/apply-branch" 'sweep did not keep a record whose PR came from another branch'
        assert_absent "$case_dir/called" 'sweep retired a record whose PR came from another branch'
        assert_present "$records/worktree-lifecycle/$digest.json" 'sweep removed branch-differs legacy record'
        assert_present "$common/vernant-worktree-lifecycle/$digest.json" 'sweep removed branch-differs durable record'
        rc=0
        FM_FAKE_RETIRE_EXIT=2 FM_GUARD_EVENT_LOG="$case_dir/sweep-events.jsonl" "${sweep[@]}" --apply > "$case_dir/apply-refused" || rc=$?
        expect_code 1 "$rc" 'a refused sweep retirement should fail the sweep'
        assert_grep "$digest.json owner=task-x1 slot=$NESTED_SLOT landing=MERGED retire=REFUSED: Vernant retirement exited 2" "$case_dir/apply-refused" 'sweep did not report the entry point refusal'
        assert_grep retain_slot "$case_dir/apply-refused" 'sweep lost the entry point next_step'
        assert_present "$records/worktree-lifecycle/$digest.json" 'refused sweep removed legacy record'
        assert_present "$common/vernant-worktree-lifecycle/$digest.json" 'refused sweep removed durable record'
        [ "$(grep -c '"teardown-unlanded"' "$case_dir/sweep-events.jsonl" 2>/dev/null)" = 1 ] \
          || fail "refused sweep retirement did not write exactly one teardown-unlanded event: $(cat "$case_dir/sweep-events.jsonl" 2>/dev/null)"
        jq -e 'select(.guard == "teardown-unlanded") | .rule == "landed-work" and .task == "task-x1" and .decision == "deny"' "$case_dir/sweep-events.jsonl" >/dev/null \
          || fail "refused sweep retirement lost its rule or owner: $(cat "$case_dir/sweep-events.jsonl")"
        rm "$case_dir/called"
        rc=0
        FM_GUARD_EVENT_LOG="$case_dir/sweep-outer-events.jsonl" python3 "$ROOT/bin/fm-slot-manifest-retire.py" \
          --project "$(mktemp -d)" --firstmate-state "$case_dir/state" > /dev/null 2> "$case_dir/sweep-outer.err" || rc=$?
        expect_code 1 "$rc" 'a sweep outside any repository should refuse'
        assert_grep 'next_step: verify Firstmate landing record' "$case_dir/sweep-outer.err" 'sweep outer refusal not reported'
        [ "$(grep -c '"teardown-unlanded"' "$case_dir/sweep-outer-events.jsonl" 2>/dev/null)" = 1 ] \
          || fail "sweep outer refusal did not write exactly one teardown-unlanded event: $(cat "$case_dir/sweep-outer-events.jsonl" 2>/dev/null)"
        jq -e 'select(.guard == "teardown-unlanded") | .rule == "landed-work" and .decision == "deny"' "$case_dir/sweep-outer-events.jsonl" >/dev/null \
          || fail "sweep outer refusal lost its rule: $(cat "$case_dir/sweep-outer-events.jsonl")"
        rc=0
        "${sweep[@]}" --apply > "$case_dir/apply" || rc=$?
        expect_code 1 "$rc" 'apply should report the unproven owner'
        assert_absent "$records/worktree-lifecycle/$digest.json" 'apply left landed legacy copy'
        assert_absent "$common/vernant-worktree-lifecycle/$digest.json" 'apply left landed durable copy'
        assert_present "$common/vernant-worktree-lifecycle/unknown.json" 'apply touched unproven owner'
        ;;

      no-record|not-merged|scout|local-only|no-branch|branch-mismatch|forge-fail)
        case "$variant" in
          no-record) reason='no Firstmate-recorded PR; landing unproven' ;;
          not-merged) reason='recorded PR is not MERGED; landing unproven' ;;
          scout) reason='scout task records no merged PR' ;;
          local-only) reason='local-only ship records no merged PR' ;;
          no-branch) reason='task records no branch' ;;
          branch-mismatch) reason='record names branch fm/task-x1; task records branch fm/task-x1-v2' ;;
          forge-fail) reason='command failed: gh-axi api' ;;
        esac
        expect_code 0 "$rc" "$variant teardown changed behavior: $(cat "$case_dir/err")"
        assert_absent "$case_dir/called" "$variant called retirement"
        assert_present "$records/worktree-lifecycle/$digest.json" "$variant removed legacy record"
        assert_present "$common/vernant-worktree-lifecycle/$digest.json" "$variant removed durable record"
        assert_grep "$digest.json stayed: $reason" "$case_dir/out" "$variant did not name the kept record and why: $(cat "$case_dir/out")"
        if git -C "$case_dir/project" show-ref --verify --quiet refs/heads/fm/task-x1; then
          fail "$variant teardown did not delete its task branch"
        fi
        ;;
      no-manifest)
        expect_code 0 "$rc" "teardown without a record changed behavior: $(cat "$case_dir/err")"
        assert_absent "$case_dir/called" 'teardown without a record called retirement'
        if grep -q '^api ' "$case_dir/gh-axi.log" 2>/dev/null; then
          fail 'teardown without a record asked the forge for a landing proof'
        fi
        if grep -q 'stayed: ' "$case_dir/out"; then
          fail 'teardown without a record reported a kept record'
        fi
        ;;
      absent)
        expect_code 0 "$rc" 'missing entry point changed teardown behavior'
        assert_grep 'retire_slot_manifest.py; lifecycle records unchanged' "$case_dir/out" 'missing entry point not reported'
        assert_present "$records/worktree-lifecycle/$digest.json" 'missing script removed legacy record'
        ;;
      *)
        [ "$rc" -ne 0 ] || fail "$variant should refuse: $(cat "$case_dir/out" "$case_dir/err")"
        git -C "$case_dir/project" show-ref --verify --quiet refs/heads/fm/task-x1 || fail "$variant deleted branch"
        assert_present "$records/worktree-lifecycle/$digest.json" "$variant removed legacy record"
        if [ "$variant" = refused ] || [ "$variant" = orca-refused ] || [ "$variant" = error ]; then
          assert_grep fixture_refusal "$case_dir/out" 'reason was lost'
          assert_grep retain_slot "$case_dir/out" 'next_step was lost'
          [ "$(grep -c '"teardown-unlanded"' "$case_dir/guard-events.jsonl" 2>/dev/null)" = 1 ] \
            || fail "$variant refused retirement did not write exactly one teardown-unlanded event: $(cat "$case_dir/guard-events.jsonl" 2>/dev/null)"
          jq -e 'select(.guard == "teardown-unlanded") | .rule == "landed-work" and .task == "task-x1" and .decision == "deny"' "$case_dir/guard-events.jsonl" >/dev/null \
            || fail "$variant refused retirement lost its rule or task: $(cat "$case_dir/guard-events.jsonl")"
        else
          assert_absent "$case_dir/called" 'unproven owner called retire'
        fi
        ;;
    esac
  done
  pass 'Vernant retirement honors landing proof, recorded branch, lock-free forge proof, kept records, live owners, both copies, refusals, and old checkouts'
}

# D4 (review of 8c6c20ece): a skipped copy is released only on teardown_landed proof. An anchor makes a commit
# recoverable; it does not make it landed. An ignored file at a path the copy's HEAD would be reset to is work.
test_skipped_copies_with_an_anchor_or_ignored_work_are_kept() {
  local case_dir anchored ignored log rec rc=0 canon sha
  case_dir=$(make_case skipped-copies-keep)
  write_meta "$case_dir" no-mistakes ship
  mkdir -p "$case_dir/data/task-x1"
  anchored="$case_dir/skip-anchored" ignored="$case_dir/skip-ignored"
  for dir in "$anchored" "$ignored"; do
    git -C "$case_dir/project" worktree add -q --detach "$dir" main
  done
  printf 'work only in this copy\n' > "$anchored/only-here.txt"
  git -C "$anchored" add only-here.txt
  git -C "$anchored" -c user.email=t@t -c user.name=t commit -q -m 'work only here'
  sha=$(git -C "$anchored" rev-parse HEAD)
  git -C "$case_dir/project" update-ref "refs/fm/custody/task-x1/$sha" "$sha"
  # The reset target (origin's default branch) tracks notes.local, so the ignored file there is in a return's way (R4-4).
  put_ignored_at_reset_path "$ignored"
  log="$case_dir/treehouse.log"
  rec="$case_dir/data/task-x1/skipped-copies.tsv"
  : > "$rec"; : > "$log"
  {
    printf '['
    sep=
    for dir in "$anchored" "$ignored"; do
      canon=$(cd "$dir" && pwd -P)
      printf '%s{"path": "%s", "lease_holder": "firstmate-skipped:task-x1", "processes": []}' "$sep" "$canon"
      sep=,
      printf '%s\tskipped\tfirstmate-skipped:task-x1\t1\n' "$dir" >> "$rec"
    done
    printf ']\n'
  } > "$case_dir/pool.json"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$log'
case "\${1:-}" in status) cat '$case_dir/pool.json' ;; esac
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "skipped-copies-keep: teardown should complete"$'\n'"$(cat "$case_dir/stderr")"
  for dir in "$anchored" "$ignored"; do
    canon=$(cd "$dir" && pwd -P)
    ! grep -Fq "return $canon" "$log" || fail "skipped-copies-keep: $dir was released although it is anchored-but-unlanded or holds ignored work"
    grep -Fq "$dir" "$rec" || fail "skipped-copies-keep: the record of $dir was dropped"
  done
  grep -Fq 'private ignored bytes' "$ignored/notes.local" || fail "skipped-copies-keep: the ignored bytes changed"
  pass "teardown keeps a skipped copy that is only anchored, and one holding ignored work"
}

# Main 1823 D-C: unknown is never "none". A holder inventory that is missing, null or not a list, or a pool listing
# with a row that cannot be read, leaves every skipped copy leased and its record in place.
# skipped_unknown_custody_case <label> <processes-json | OMIT> [<extra-row-json>]: one clean, landed copy whose pool
# row carries the given processes field. Sets CASE_DIR_X, LOG_X, REC_X and CANON_X; teardown has run.
skipped_unknown_custody_case() {
  local label=$1 processes=$2 extra=${3:-} rc=0 row
  CASE_DIR_X=$(make_case "$label")
  write_meta "$CASE_DIR_X" no-mistakes ship
  mkdir -p "$CASE_DIR_X/data/task-x1"
  git -C "$CASE_DIR_X/project" worktree add -q --detach "$CASE_DIR_X/skip-copy" main
  CANON_X=$(cd "$CASE_DIR_X/skip-copy" && pwd -P)
  # An optional step that shapes the copy (a hidden edit, a vanished directory) before the pool listing is written.
  [ -z "${SKIPPED_CASE_PREP:-}" ] || "$SKIPPED_CASE_PREP" "$CASE_DIR_X/skip-copy"
  LOG_X="$CASE_DIR_X/treehouse.log"
  REC_X="$CASE_DIR_X/data/task-x1/skipped-copies.tsv"
  : > "$LOG_X"
  printf '%s\tskipped\tfirstmate-skipped:task-x1\t1\n' "$CASE_DIR_X/skip-copy" > "$REC_X"
  row="{\"path\": \"$CANON_X\", \"lease_holder\": \"firstmate-skipped:task-x1\""
  [ "$processes" = OMIT ] || row="$row, \"processes\": $processes"
  row="$row}"
  printf '[%s%s]\n' "$row" "${extra:+,$extra}" > "$CASE_DIR_X/pool.json"
  cat > "$CASE_DIR_X/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$LOG_X'
case "\${1:-}" in status) cat '$CASE_DIR_X/pool.json' ;; esac
exit 0
SH
  chmod +x "$CASE_DIR_X/fakebin/treehouse"
  # A private HOME: the user config treehouse reads ($HOME/.config/treehouse/config.toml) never leaks in from the real home.
  mkdir -p "$CASE_DIR_X/user-home"
  HOME="$CASE_DIR_X/user-home" run_teardown "$CASE_DIR_X" > "$CASE_DIR_X/stdout" 2> "$CASE_DIR_X/stderr" || rc=$?
  expect_code 0 "$rc" "$label: teardown should complete"$'\n'"$(cat "$CASE_DIR_X/stderr")"
}

assert_skipped_copy_kept() { # <label>: not returned, record still there
  ! grep -Fq "return $CANON_X" "$LOG_X" || fail "$1: the copy was released on an inventory that does not say nobody is in it"
  grep -Fq "$CASE_DIR_X/skip-copy" "$REC_X" 2>/dev/null || fail "$1: the copy's record was dropped"
}

test_a_skipped_copy_whose_pool_row_has_no_process_list_stays_leased() {
  skipped_unknown_custody_case unknown-missing OMIT
  assert_skipped_copy_kept unknown-missing
  pass "a pool row with no processes field keeps the skipped copy leased and recorded"
}

test_a_skipped_copy_whose_process_list_is_null_stays_leased() {
  skipped_unknown_custody_case unknown-null null
  assert_skipped_copy_kept unknown-null
  pass "a null processes field keeps the skipped copy leased and recorded"
}

test_a_skipped_copy_whose_process_list_is_an_object_stays_leased() {
  skipped_unknown_custody_case unknown-object '{}'
  assert_skipped_copy_kept unknown-object
  pass "a processes field that is not a list keeps the skipped copy leased and recorded"
}

test_a_skipped_copy_stays_leased_when_another_pool_row_has_no_path() {
  skipped_unknown_custody_case unknown-pathless '[]' '{"lease_holder": "someone"}'
  assert_skipped_copy_kept unknown-pathless
  pass "a pool listing with a row that has no path keeps every skipped copy leased and recorded"
}

# The control for the four cases above: an explicit empty list is the one thing that says nobody is in the copy.
test_a_skipped_copy_with_an_explicit_empty_process_list_is_released() {
  skipped_unknown_custody_case unknown-control '[]'
  grep -Fq "return $CANON_X --if-lease-holder firstmate-skipped:task-x1" "$LOG_X" || fail "unknown-control: a clean, landed copy with an explicit empty process list was not released"$'\n'"$(cat "$CASE_DIR_X/stderr")"
  pass "an explicit empty process list still releases a clean, landed skipped copy"
}

# Main 1886 N1: the release runs the same index-flag check the spawn's proof runs (fm_slot_hidden_work). A tracked edit hidden
# from status by assume-unchanged or skip-worktree, by blob or by mode, keeps the copy leased and recorded.
# The fixture's origin baseline is an empty commit, so the copy first lands one tracked file on origin's default branch:
# the copy stays clean and landed, and the hidden edit is the only thing that can keep it.
land_tracked_file() {
  printf 'tracked\n' > "$1/tracked.txt"
  git -C "$1" add tracked.txt
  git -C "$1" -c user.email=t@t -c user.name=t commit -q -m 'tracked file'
  git -C "$1" push -q origin HEAD:main
  git -C "$1" fetch -q origin
}
hide_blob_edit() { land_tracked_file "$1"; git -C "$1" update-index --assume-unchanged tracked.txt; printf 'hidden private edit\n' >> "$1/tracked.txt"; }
hide_skip_worktree_edit() { land_tracked_file "$1"; git -C "$1" update-index --skip-worktree tracked.txt; printf 'hidden private edit\n' >> "$1/tracked.txt"; }
hide_mode_edit() { land_tracked_file "$1"; git -C "$1" update-index --assume-unchanged tracked.txt; chmod +x "$1/tracked.txt"; }
vanish_copy() { rm -rf "$1"; }

test_a_skipped_copy_with_an_assume_unchanged_edit_stays_leased() {
  SKIPPED_CASE_PREP=hide_blob_edit skipped_unknown_custody_case hidden-blob '[]'
  assert_skipped_copy_kept hidden-blob
  pass "an edit hidden by assume-unchanged keeps the skipped copy leased and recorded"
}

test_a_skipped_copy_with_a_skip_worktree_edit_stays_leased() {
  SKIPPED_CASE_PREP=hide_skip_worktree_edit skipped_unknown_custody_case hidden-skipwt '[]'
  assert_skipped_copy_kept hidden-skipwt
  pass "an edit hidden by skip-worktree keeps the skipped copy leased and recorded"
}

test_a_skipped_copy_with_a_hidden_mode_change_stays_leased() {
  SKIPPED_CASE_PREP=hide_mode_edit skipped_unknown_custody_case hidden-mode '[]'
  assert_skipped_copy_kept hidden-mode
  pass "a mode change hidden by an index flag keeps the skipped copy leased and recorded"
}

# Main 1886 N7: a row whose path holds a NUL cannot name a file; the listing is not trusted and every record stays.
test_a_skipped_copy_stays_leased_when_another_pool_row_path_holds_a_nul() {
  skipped_unknown_custody_case unknown-nul '[]' '{"path": "/x\u0000y", "lease_holder": "someone", "processes": []}'
  assert_skipped_copy_kept unknown-nul
  pass "a pool row whose path holds a NUL keeps every skipped copy leased and recorded"
}

# Main 1886 N7: a recorded path that cannot be resolved proves nothing about the lease. The copy stays leased and its record stays.
test_a_skipped_copy_whose_path_cannot_be_resolved_keeps_its_record() {
  SKIPPED_CASE_PREP=vanish_copy skipped_unknown_custody_case unknown-canon '[]'
  ! grep -Fq "return $CANON_X" "$LOG_X" || fail "unknown-canon: a copy whose path cannot be resolved was released"
  grep -Fq "$CASE_DIR_X/skip-copy" "$REC_X" 2>/dev/null || fail "unknown-canon: the record was dropped"
  pass "a path that cannot be resolved keeps the record"
}

# R4-4: ignored files keep a skipped copy only when the tree a return resets to (origin's default branch) tracks a path they
# sit at, inside or above. A .venv-style ignored directory the reset never writes does not keep the copy.
add_venv_only() {
  printf '.venv/\n' >> "$(git -C "$1" rev-parse --path-format=absolute --git-common-dir)/info/exclude"
  mkdir -p "$1/.venv/bin"
  printf 'interpreter\n' > "$1/.venv/bin/python"
}

test_a_skipped_copy_with_only_an_ignored_venv_is_released() {
  SKIPPED_CASE_PREP=add_venv_only skipped_unknown_custody_case venv-only '[]'
  grep -Fq "return $CANON_X --if-lease-holder firstmate-skipped:task-x1" "$LOG_X" || fail "venv-only: a clean, landed copy whose only ignored files sit where the reset writes nothing was kept"$'\n'"$(cat "$CASE_DIR_X/stderr")"
  pass "a skipped copy whose only ignored files are a .venv directory the reset never writes is released"
}

# R4-4 control: an ignored file at a path origin's default branch tracks keeps the copy leased and its bytes unchanged.
put_ignored_at_reset_path() {
  local copy=$1 pub
  pub="$(dirname "$copy")/publisher"
  git clone -q "$(dirname "$copy")/origin.git" "$pub"
  printf 'tracked by the reset target\n' > "$pub/notes.local"
  git -C "$pub" add -f notes.local
  git -C "$pub" -c user.email=t@t -c user.name=t commit -q -m 'track notes.local'
  git -C "$pub" push -q origin HEAD
  git -C "$copy" fetch -q origin
  printf '*.local\n' >> "$(git -C "$copy" rev-parse --path-format=absolute --git-common-dir)/info/exclude"
  printf 'private ignored bytes\n' > "$copy/notes.local"
}

test_a_skipped_copy_with_an_ignored_file_at_a_reset_path_stays_leased() {
  SKIPPED_CASE_PREP=put_ignored_at_reset_path skipped_unknown_custody_case reset-collide '[]'
  assert_skipped_copy_kept reset-collide
  grep -Fq 'private ignored bytes' "$CANON_X/notes.local" || fail "reset-collide: the ignored bytes changed"
  pass "an ignored file at a path the reset target tracks keeps the skipped copy leased and recorded"
}

# R5-1: the reset target is the branch treehouse return resets to, by the rule treehouse owns: its configured base_branch,
# else origin/HEAD, else the main checkout's branch, else init.defaultBranch. A project with no origin/HEAD whose main
# checkout is on its default branch still has a readable target.
# A git that fetches recreates origin/HEAD unless remote.origin.followRemoteHEAD is never, so the case sets it.
drop_origin_head() {
  git -C "$1" config remote.origin.followRemoteHEAD never
  git -C "$1" symbolic-ref --delete refs/remotes/origin/HEAD
}

drop_origin_head_with_venv() {
  drop_origin_head "$(dirname "$1")/project"
  add_venv_only "$1"
}

test_a_skipped_copy_with_only_a_venv_is_released_without_origin_head() {
  SKIPPED_CASE_PREP=drop_origin_head_with_venv skipped_unknown_custody_case no-origin-head-venv '[]'
  grep -Fq "return $CANON_X --if-lease-holder firstmate-skipped:task-x1" "$LOG_X" || fail "no-origin-head-venv: a clean, landed copy holding only a .venv was kept although the main checkout names the reset branch"$'\n'"$(cat "$CASE_DIR_X/stderr")"
  pass "with no origin/HEAD, the main checkout's branch is the reset target and a copy holding only a .venv is released"
}

# R5-1 control: with no origin/HEAD, an ignored file at a path the reset branch tracks still keeps the copy.
drop_origin_head_with_collision() {
  put_ignored_at_reset_path "$1"
  drop_origin_head "$(dirname "$1")/project"
}

test_a_skipped_copy_with_a_collision_stays_leased_without_origin_head() {
  SKIPPED_CASE_PREP=drop_origin_head_with_collision skipped_unknown_custody_case no-origin-head-collide '[]'
  assert_skipped_copy_kept no-origin-head-collide
  grep -Fq 'private ignored bytes' "$CANON_X/notes.local" || fail "no-origin-head-collide: the ignored bytes changed"
  pass "with no origin/HEAD, an ignored file at a path the reset branch tracks keeps the skipped copy leased"
}

# R5-1 control: a treehouse.toml that cannot be parsed hides the configured base_branch, so the reset target is unknown and
# the copy stays leased, even with origin/HEAD absent and a main checkout that names a branch.
make_reset_target_unreadable() {
  local proj
  proj="$(dirname "$1")/project"
  drop_origin_head "$proj"
  printf 'base_branch = [unterminated\n' > "$proj/treehouse.toml"
  add_venv_only "$1"
}

test_a_skipped_copy_stays_leased_when_the_reset_target_is_unreadable() {
  SKIPPED_CASE_PREP=make_reset_target_unreadable skipped_unknown_custody_case unreadable-reset-target '[]'
  assert_skipped_copy_kept unreadable-reset-target
  pass "a reset target that cannot be read keeps the skipped copy leased"
}

# R6-1: a repo treehouse.toml is read alone; treehouse takes no base_branch from the user config then
# (internal/config/config.go:157-187). The user config names a branch that tracks the copy's ignored file; the repo file names
# none, so the reset branch is origin/HEAD's, which does not track it, and the copy is released.
user_base_ignored_under_repo_config() {
  local copy=$1 case_dir proj
  case_dir=$(dirname "$copy")
  proj="$case_dir/project"
  git -C "$proj" checkout -q -b decoy
  printf 'decoy\n' > "$proj/notes.local"
  git -C "$proj" add -f notes.local
  git -C "$proj" -c user.email=t@t -c user.name=t commit -q -m 'decoy tracks notes.local'
  git -C "$proj" checkout -q main
  printf 'max_trees = 4\n' > "$proj/treehouse.toml"
  mkdir -p "$case_dir/user-home/.config/treehouse"
  printf 'base_branch = "decoy"\n' > "$case_dir/user-home/.config/treehouse/config.toml"
  printf '*.local\n' >> "$(git -C "$copy" rev-parse --path-format=absolute --git-common-dir)/info/exclude"
  printf 'private ignored bytes\n' > "$copy/notes.local"
}

test_a_user_config_base_branch_is_ignored_when_the_repo_has_a_treehouse_toml() {
  SKIPPED_CASE_PREP=user_base_ignored_under_repo_config skipped_unknown_custody_case user-base-ignored '[]'
  grep -Fq "return $CANON_X --if-lease-holder firstmate-skipped:task-x1" "$LOG_X" || fail "user-base-ignored: the user config's base_branch was used although the repo has a treehouse.toml"$'\n'"$(cat "$CASE_DIR_X/stderr")"
  pass "a user config base_branch is ignored when the repo has a treehouse.toml, as treehouse does"
}

teardown_test_cases=(
test_vernant_slot_manifest_retirement
test_shared_project_lock_path_ignores_unresolvable_git_directory_in_cwd
test_shared_slot_claim_release_survives_endpoint_refusal_and_bootstrap
test_legacy_pool_teardown_keeps_its_return_pending_record_across_the_stamp
test_legacy_stamp_rollback_rebinds_the_return_pending_record
test_return_pending_write_failure_refuses_and_the_retry_finishes
test_return_pending_occupied_marker_path_refuses_and_the_retry_finishes
test_return_pending_unreadable_generation_refuses_and_the_retry_finishes
test_endpoint_refusal_after_reservation_survives_session_start
test_waited_return_lock_error_is_not_reported_as_contention
test_idle_reap_retries_a_closed_task_whose_return_stalled
test_refusal_before_cleanup_takes_no_pool_reservation
test_unprovable_pool_state_keeps_project_custody_through_return
test_teardown_follows_the_installed_treehouse_lease_support
test_superseded_pool_copy_tears_down_without_touching_the_current_pool
test_wrong_lease_from_an_earlier_teardown_is_released_only_when_it_is_this_tasks
test_wrong_lease_repair_releases_only_the_same_named_slot
test_unlanded_superseded_pool_copy_is_refused_and_the_landed_retry_finishes
test_unlanded_work_in_an_older_pool_folder_is_refused_before_any_return
test_unreadable_pool_status_never_leases_by_name
test_current_pool_copy_tears_down_without_a_status_listing
test_current_pool_proof_asks_treehouse
test_idle_reap_return_waits_for_project_custody_after_closure
test_pool_return_rechecks_work_after_waiting_for_project_custody
test_completed_teardown_records_one_landed_work_allow
test_unverified_pool_reservation_preserves_processes
test_non_pool_returns_recheck_registered_copies
test_return_missing_slot_reports_canonicalization_refusal
test_child_return_custody_refusal_keeps_non_pool_worktree
test_child_pool_return_custody_refusal_keeps_slot
test_nested_slot_return_concludes_runs_and_agents_on_the_slot
test_shared_nested_copy_concludes_only_its_own_runtime
test_other_record_copy_overlap_is_component_aware
test_forced_descendant_preserved_copy_refuses_before_cleanup
test_forced_nested_secondmate_admits_only_locked_current_copies
test_forced_descendant_reassociated_copy_preserves_checkout_and_storage
test_cleanup_roots_preserve_foreign_copy_git_storage
test_tasktmp_preserves_reassociated_copy_git_storage
test_subordinate_slot_cleanup_preserves_ancestor_custody
test_skipped_copies_with_an_anchor_or_ignored_work_are_kept
test_a_skipped_copy_whose_pool_row_has_no_process_list_stays_leased
test_a_skipped_copy_whose_process_list_is_null_stays_leased
test_a_skipped_copy_whose_process_list_is_an_object_stays_leased
test_a_skipped_copy_stays_leased_when_another_pool_row_has_no_path
test_a_skipped_copy_with_an_explicit_empty_process_list_is_released
test_a_skipped_copy_with_an_assume_unchanged_edit_stays_leased
test_a_skipped_copy_with_a_skip_worktree_edit_stays_leased
test_a_skipped_copy_with_a_hidden_mode_change_stays_leased
test_a_skipped_copy_stays_leased_when_another_pool_row_path_holds_a_nul
test_a_skipped_copy_whose_path_cannot_be_resolved_keeps_its_record
test_a_skipped_copy_with_only_an_ignored_venv_is_released
test_a_skipped_copy_with_an_ignored_file_at_a_reset_path_stays_leased
test_a_skipped_copy_with_only_a_venv_is_released_without_origin_head
test_a_skipped_copy_with_a_collision_stays_leased_without_origin_head
test_a_skipped_copy_stays_leased_when_the_reset_target_is_unreadable
test_a_user_config_base_branch_is_ignored_when_the_repo_has_a_treehouse_toml
)

# Restore errexit at the first case the original combined run ran with errexit on.
errexit_restored=false
fm_test_before_case() {
  if [ "$errexit_restored" = false ] && [ "$1" = test_nested_slot_return_concludes_runs_and_agents_on_the_slot ]; then
    set -e
    errexit_restored=true
  fi
}
fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
