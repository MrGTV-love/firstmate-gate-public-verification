#!/usr/bin/env bash
# Teardown nested pool slot cross-device, gate-409, and rerun tests (split from tests/fm-teardown-pool.test.sh).
set -u

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"

# The return-pending record is written by renaming over its path, which
# replaces a link, not the link's target. A link to a regular file inside the
# state directory is therefore accepted and the target keeps its bytes; a
# dangling link, a link to a directory and a link to a regular file outside the
# state directory refuse before any mutation, and the target is unchanged.
test_nested_return_pending_link_shapes() {
  local shape form case_dir rc label marker target
  for shape in plain enclosing; do
    for form in inside dangling directory outside; do
      label="nested-return-pending-link-$form-$shape"
      nested_fixture "$label" "$shape" mine landed
      case_dir=$NESTED_CASE
      held_plain_get_slot "$case_dir" "$NESTED_SLOT"
      marker=$case_dir/state/task-x1.teardown-return-pending
      case "$form" in
        inside) target=$case_dir/state/return-pending-sentinel; printf 'sentinel\n' > "$target" ;;
        dangling) target=$case_dir/state/no-such-record ;;
        directory) target=$case_dir/state/return-pending-dir; mkdir "$target" ;;
        outside) target=$case_dir/outside-sentinel; printf 'sentinel\n' > "$target" ;;
      esac
      ln -s "$target" "$marker"
      nested_snapshot "$case_dir" "$case_dir/snapshot.before"
      rc=0
      nested_run "$case_dir" || rc=$?
      if [ "$form" = inside ]; then
        expect_code 0 "$rc" "$label: a link to a regular file in the state directory must close: $(tail -3 "$case_dir/stderr")"
        assert_nested_closed "$case_dir" "$label"
        assert_equals sentinel "$(cat "$target")" "$label: the link target changed"
      else
        assert_nested_refused_untouched "$case_dir" "$rc" "$label" "return-pending record path $marker cannot take"
        assert_absent "$case_dir/lease.log" "$label: the refused close took a lease"
        [ -L "$marker" ] || fail "$label: the refusal replaced the link"
        [ "$form" != outside ] || assert_equals sentinel "$(cat "$target")" "$label: the outside target changed"
        rm -f "$marker"
        rc=0
        nested_run "$case_dir" || rc=$?
        expect_code 0 "$rc" "$label: the retry after the link is removed must close: $(tail -3 "$case_dir/stderr")"
        assert_nested_closed "$case_dir" "$label"
      fi
    done
  done
  pass "a return-pending link to a regular file in the state directory closes with its target unchanged; dangling, directory and outside links refuse before any mutation, and each retry without the link closes"
}

# A forced drop whose slot lease fails at the reservation refuses with the
# captain's drop record still absent: the words are written only after the
# preflight and the reservation, just before the first discard. Once the lease
# works, the same forced teardown closes and retains the words.
test_nested_forced_drop_record_follows_the_reservation() {
  local shape case_dir rc label
  for shape in plain enclosing; do
    label="nested-forced-drop-after-reservation-$shape"
    nested_fixture "$label" "$shape" mine landed
    case_dir=$NESTED_CASE
    held_plain_get_slot "$case_dir" "$NESTED_SLOT"
    : > "$case_dir/lease-fails"
    rc=0
    nested_run "$case_dir" --force || rc=$?
    expect_code 1 "$rc" "$label: a failed lease must refuse: $(tail -3 "$case_dir/stderr")"
    assert_absent "$case_dir/data/task-x1/captain-drop.md" "$label: the refused close wrote the drop record"
    assert_present "$NESTED_COPY/.git" "$label: the refused close removed the nested copy"
    assert_present "$case_dir/state/task-x1.meta" "$label: the refused close retired the task record"
    rm -f "$case_dir/lease-fails"
    rc=0
    nested_run "$case_dir" --force || rc=$?
    expect_code 0 "$rc" "$label: the retry with a working lease must close: $(tail -3 "$case_dir/stderr")"
    assert_nested_closed "$case_dir" "$label"
    cmp -s "$FM_TEST_DROP_WORDS" "$case_dir/data/task-x1/captain-drop.md" || fail "$label: the closing run did not retain the captain's words"
  done
  pass "a forced plain or prior-shape nested close whose lease fails leaves no drop record, and the working retry retains the words and closes"
}

# A record whose worktree= is an alias (a link outside the slot to the nested
# copy) must recover exactly like one that names the copy's own path. The first
# teardown removes the copy and then stops at the slot's late work; with that
# work committed but not landed, a re-run proves the slot again and refuses,
# keeping the record, the claim and the return-pending record and returning
# nothing - with or without a recorded merged PR, which proves the copy but not
# the slot; once the work lands, a re-run returns the slot and retires both.
test_nested_alias_worktree_recovers_like_its_physical_path() {
  local case_dir rc lock pr label alias
  for pr in none merged; do
    label="nested-alias-rerun-$pr"
    nested_fixture "$label" plain mine landed
    case_dir=$NESTED_CASE
    alias=$case_dir/alias-copy
    ln -s "$NESTED_COPY" "$alias"
    sed -i.bak "s#^worktree=.*#worktree=$alias#" "$case_dir/state/task-x1.meta"
    rm -f "$case_dir/state/task-x1.meta.bak"
    if [ "$pr" = merged ]; then
      printf '%s\n' 'pr=https://github.com/example/repo/pull/7' "pr_head=$(git -C "$NESTED_COPY" rev-parse HEAD)" >> "$case_dir/state/task-x1.meta"
      add_gh_pr_merged_for_head "$case_dir" "$(git -C "$NESTED_COPY" rev-parse HEAD)"
    fi
    stale_lock_late_work_treehouse "$case_dir"
    lock=$(git_index_lock_path "$NESTED_SLOT")
    : > "$lock"
    touch -t 200001010000 "$lock"
    rc=0
    FM_HOME="$case_dir/home" FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "$label: the first teardown must stop at the slot's late work: $(cat "$case_dir/stderr")"
    assert_absent "$NESTED_COPY" "$label: the first teardown had not yet removed the nested copy"
    assert_present "$case_dir/state/task-x1.teardown-return-pending" "$label: the first teardown left no return-pending record"

    git -C "$NESTED_SLOT" add late.txt
    git -C "$NESTED_SLOT" commit -qm "late slot work"
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
    expect_code 1 "$rc" "$label: a re-run must prove the slot again: $(cat "$case_dir/stderr2")"
    assert_grep "claimed pool slot $NESTED_SLOT" "$case_dir/stderr2" "$label: the re-run refusal did not name the slot"
    assert_present "$case_dir/state/task-x1.meta" "$label: the re-run retired the record with the slot unproved"
    assert_present "$case_dir/state/task-x1.teardown-return-pending" "$label: the re-run retired the return-pending record"
    assert_present "$case_dir/pool/1/.fm-slot-owner" "$label: the re-run dropped the slot claim"
    assert_absent "$case_dir/treehouse.log" "$label: the re-run returned the unproved slot"

    git -C "$NESTED_SLOT" push -q origin HEAD:main
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout3" 2> "$case_dir/stderr3" || rc=$?
    expect_code 0 "$rc" "$label: a re-run with the slot's work landed must finish: $(cat "$case_dir/stderr3")"
    assert_grep "return --force $NESTED_SLOT" "$case_dir/treehouse.log" "$label: the landed slot was not returned"
    assert_absent "$case_dir/pool/1/.fm-slot-owner" "$label: the slot claim survived the task"
    assert_absent "$case_dir/state/task-x1.meta" "$label: the task record was not removed"
    assert_absent "$case_dir/state/task-x1.teardown-return-pending" "$label: the return-pending record survived"
  done
  pass "a record naming the nested copy through an alias recovers like its physical path, with and without a recorded merged PR"
}

# The shared status manifest is rewritten when the task's status is retired,
# after the endpoint close; a manifest that is a directory is decidable at entry
# and refuses before any lease, removal, marker write or endpoint close, for
# both record shapes; once it is removed the same teardown closes.
test_nested_status_manifest_directory_refuses_at_entry() {
  local shape case_dir rc label manifest
  for shape in plain enclosing; do
    label="nested-status-manifest-directory-$shape"
    nested_fixture "$label" "$shape" mine landed
    case_dir=$NESTED_CASE
    held_plain_get_slot "$case_dir" "$NESTED_SLOT"
    nested_place_leftovers "$case_dir"
    manifest=$case_dir/state/.status-presentation-cursor
    mkdir "$manifest"
    nested_snapshot "$case_dir" "$case_dir/snapshot.before"
    rc=0
    nested_run "$case_dir" || rc=$?
    assert_nested_refused_untouched "$case_dir" "$rc" "$label" "shared status manifest $manifest cannot be retired"
    assert_absent "$case_dir/lease.log" "$label: the refused close took a lease"
    assert_absent "$case_dir/endpoint.log" "$label: the refused close closed the endpoint"
    rmdir "$manifest"
    rc=0
    nested_run "$case_dir" || rc=$?
    expect_code 0 "$rc" "$label: the retry after the directory is removed must close: $(tail -3 "$case_dir/stderr")"
    assert_nested_closed "$case_dir" "$label"
  done
  pass "a shared status manifest that is a directory refuses a plain and a prior-shape nested close before any mutation, and the retry closes"
}

# The private run directory must share a filesystem with the pool only when
# this task's claim is handed to a peer. With the pool on another filesystem, a
# prior-shape task whose peer still works in the slot removes its own copy when
# the claim names the peer, and refuses at entry, changing nothing, when the
# claim names this task and would be handed over.
# A clean, landed, unlocked nested copy in the task's own slot has no writer
# that renames into the task's data folder, so a data folder on another
# filesystem does not stop its close, for the plain and the prior record shapes.
test_cross_device_data_does_not_stop_a_clean_nested_close() {
  local shape case_dir rc label
  for shape in plain enclosing; do
    label="xdev-clean-nested-$shape"
    nested_fixture "$label" "$shape" mine landed
    case_dir=$NESTED_CASE
    teardown_test_fake_other_device "$case_dir/fakebin" "$case_dir/data"
    rc=0
    nested_run "$case_dir" || rc=$?
    expect_code 0 "$rc" "$label: a clean nested close with no data writer must complete: $(tail -3 "$case_dir/stderr")"
    assert_nested_closed "$case_dir" "$label"
  done
  pass "a data folder on another filesystem does not stop a clean nested close that writes nothing there"
}

test_cross_device_pool_is_checked_only_for_a_claim_handoff() {
  local claim case_dir rc label peer
  for claim in peer mine; do
    label="xdev-pool-claim-$claim"
    nested_fixture "$label" enclosing mine landed
    case_dir=$NESTED_CASE
    peer="$NESTED_SLOT/.claude/worktrees/peer"
    git -C "$case_dir/project" worktree add -q -b fm/peer "$peer" main
    fm_write_meta "$case_dir/state/peer.meta" \
      "window=firstmate:fm-peer" "endpoint_task_id=peer" \
      "worktree=$peer" "branch=fm/peer" "project=$case_dir/project" \
      "kind=ship" "spawn_gen=peer-gen" "prior_worktree=$NESTED_SLOT"
    [ "$claim" = mine ] || printf 'task=peer\nhome=%s\n' "$case_dir/home" > "$case_dir/pool/1/.fm-slot-owner"
    teardown_test_fake_other_device "$case_dir/fakebin" "$(cd "$case_dir/pool" && pwd -P)"
    nested_snapshot "$case_dir" "$case_dir/before"
    rc=0
    nested_run "$case_dir" || rc=$?
    if [ "$claim" = peer ]; then
      expect_code 0 "$rc" "$label: a claim naming the peer needs no rename into the pool: $(tail -3 "$case_dir/stderr")"
      assert_absent "$NESTED_COPY" "$label: the task's own copy survived"
      assert_absent "$case_dir/state/task-x1.meta" "$label: the task record survived"
      assert_present "$peer/.git" "$label: the peer's copy was removed"
      grep -Fxq "task=peer" "$case_dir/pool/1/.fm-slot-owner" || fail "$label: the peer's claim changed"
    else
      expect_code 1 "$rc" "$label: a claim handoff across filesystems must refuse"
      assert_grep "are not on one filesystem" "$case_dir/stderr" "$label: the refusal did not name the filesystem split"
      nested_snapshot "$case_dir" "$case_dir/after"
      cmp -s "$case_dir/before" "$case_dir/after" \
        || fail "$label: the refusal changed the world: $(diff "$case_dir/before" "$case_dir/after" | head -10)"
      [ -z "$(find "$case_dir/state" -maxdepth 1 -name '.teardown-run.*')" ] || fail "$label: the refusal left its private run directory"
    fi
  done
  pass "with the pool on another filesystem, a teardown routes when the claim names the peer and refuses at entry when it must hand its own claim over"
}

# With no busy generation recorded or armed, retire_busy_state removes nothing,
# so a directory at the busy-state path does not stop a prior-shape ship or a
# scout: both close, as on the base.
test_inactive_busy_state_path_does_not_refuse() {
  local kind case_dir rc label
  for kind in ship scout; do
    label="inactive-busy-state-$kind"
    nested_fixture "$label" enclosing mine landed
    case_dir=$NESTED_CASE
    if [ "$kind" = scout ]; then
      sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/state/task-x1.meta"
      rm -f "$case_dir/state/task-x1.meta.bak"
      prepare_scout_teardown "$case_dir"
    fi
    mkdir "$case_dir/state/task-x1.busy-state"
    rc=0
    nested_run "$case_dir" || rc=$?
    expect_code 0 "$rc" "$label: an inactive busy-state path must not refuse: $(tail -3 "$case_dir/stderr")"
    assert_absent "$case_dir/state/task-x1.meta" "$label: the task record was not removed"
  done
  pass "a busy-state path with no generation does not stop a prior-shape ship or a scout"
}

# A return-pending record from an earlier run that names a pool slot the task
# still claims is never retired with the task record while that slot stays
# claimed: here the record's copy is gone and its worktree= no longer leads to
# the slot, and a recorded merged PR proves the copy, so nothing in this run
# would return the slot. The teardown refuses and keeps the record, the
# return-pending record and the claim, whether that record is a regular file or
# a symbolic link to one, which does not prove the slot settled. Plain record
# only; it checks those records and the claim, not a full snapshot.
test_owed_return_pending_slot_is_never_retired() {
  local case_dir rc label head form
  for form in regular link; do
    label="owed-return-pending-slot-$form"
    nested_fixture "$label" plain mine landed
    case_dir=$NESTED_CASE
    head=$(git -C "$NESTED_COPY" rev-parse HEAD)
    git -C "$case_dir/project" worktree remove --force "$NESTED_COPY"
    sed -i.bak "s#^worktree=.*#worktree=$case_dir/elsewhere/gone-copy#" "$case_dir/state/task-x1.meta"
    rm -f "$case_dir/state/task-x1.meta.bak"
    printf '%s\n' 'pr=https://github.com/example/repo/pull/7' "pr_head=$head" >> "$case_dir/state/task-x1.meta"
    add_gh_pr_merged_for_head "$case_dir" "$head"
    if [ "$form" = regular ]; then
      printf 'spawn_gen=teardown-test-task-x1\nslot=%s\n' "$NESTED_SLOT" > "$case_dir/state/task-x1.teardown-return-pending"
    else
      printf 'spawn_gen=teardown-test-task-x1\nslot=%s\n' "$NESTED_SLOT" > "$case_dir/state/return-pending-target"
      ln -s return-pending-target "$case_dir/state/task-x1.teardown-return-pending"
    fi
    rc=0
    nested_run "$case_dir" || rc=$?
    expect_code 1 "$rc" "$label: a slot still owed its return must refuse: $(tail -3 "$case_dir/stderr")"
    assert_grep "names pool slot $NESTED_SLOT, which task task-x1 still claims" "$case_dir/stderr" "$label: the refusal did not name the owed slot"
    [ "$form" = regular ] || assert_grep "is a symbolic link, which does not prove the slot settled" "$case_dir/stderr" "$label: the refusal did not name the linked record"
    assert_present "$case_dir/state/task-x1.meta" "$label: the task record was retired"
    { [ -e "$case_dir/state/task-x1.teardown-return-pending" ] || [ -L "$case_dir/state/task-x1.teardown-return-pending" ]; } \
      || fail "$label: the return-pending record was retired"
    assert_present "$case_dir/pool/1/.fm-slot-owner" "$label: the slot claim was dropped"
    assert_absent "$case_dir/treehouse.log" "$label: the slot was returned"
  done
  pass "a return-pending record, regular or a link, naming a slot the task still claims is kept with the task record when no route returns that slot"
}


# The plain shape gets the prior shape's disposition for every claim state and
# fixture: the same exit class, the same removals, the same number of slot
# returns and the same markers.
test_plain_nested_disposition_equals_the_prior_shape() {
  local spec name claim variant mode shape case_dir rc obs_enclosing obs_plain mismatches=
  for spec in a:other:landed:normal b:none:landed:normal c:mine:slot-unlanded:normal \
      d:mine:copy-dirty:normal e:mine:landed:force f:other:copy-unlanded:normal; do
    IFS=: read -r name claim variant mode <<< "$spec"
    for shape in enclosing plain; do
      nested_fixture "nested-pair-$name-$shape" "$shape" "$claim" "$variant"
      case_dir=$NESTED_CASE
      rc=0
      if [ "$mode" = force ]; then nested_run "$case_dir" --force || rc=$?; else nested_run "$case_dir" || rc=$?; fi
      if [ "$shape" = plain ]; then obs_plain=$(nested_observe "$case_dir" "$rc"); else obs_enclosing=$(nested_observe "$case_dir" "$rc"); fi
    done
    [ "$obs_enclosing" = "$obs_plain" ] || mismatches="$mismatches $name"
  done
  [ -z "$mismatches" ] || fail "the plain shape differs from the prior shape in fixture(s):$mismatches"
  pass "a plain nested record gets the prior shape's result for every claim state and fixture"
}

# A scout's teardown is outside the plain nested route: the same plain nested
# path, claim and clean landed copies leave a scout on the route it has without
# this change - ordinary copy cleanup, which retires the record, keeps the claim
# and returns no pool slot, only the nested copy itself.
test_scout_with_a_plain_nested_copy_keeps_its_own_route() {
  local case_dir rc=0 observed
  nested_fixture nested-scout plain mine landed
  case_dir=$NESTED_CASE
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.meta.bak"
  grep -q '^kind=scout$' "$case_dir/state/task-x1.meta" || fail "nested-scout: the record is not a scout"
  prepare_scout_teardown "$case_dir"
  nested_run "$case_dir" || rc=$?
  observed=$(nested_observe "$case_dir" "$rc")
  case "$observed" in
    "exit=0 copy=kept claim=kept record=removed "*" returns=1 "*) ;;
    *) fail "nested-scout: a scout with a plain nested copy must keep the route it had: $observed" ;;
  esac
  ! grep -qxF "return --force $NESTED_SLOT" "$case_dir/treehouse.log" || fail "nested-scout: the scout returned the pool slot"
  grep -qxF "return --force $NESTED_COPY" "$case_dir/treehouse.log" || fail "nested-scout: the scout did not take ordinary copy cleanup"
  pass "a scout with a plain nested copy in its claimed slot keeps its own route: ordinary copy cleanup, claim kept, no slot returned"
}

# The recorded gate-409 case: a Herdr-backed ship whose current copy is nested
# in a slot it claims, with no prior_worktree= line, and the backlog-close and
# teardown-return-pending files (empty slot=) an earlier failed forced teardown
# left. With the slot root and copy landed, the forced teardown completes and
# clears both files; with the slot root's HEAD neither landed nor held, it
# refuses naming the slot and HEAD and changes nothing, those files included.
gate_409_case() {  # <landed|slot-unlanded>
  nested_fixture "gate-409-$1" plain mine "$1" .claude/worktrees/task-x1-v2
  configure_flat_herdr_teardown_case "$NESTED_CASE"
  : > "$NESTED_CASE/herdr.log"
  nested_place_leftovers "$NESTED_CASE"
  assert_present "$NESTED_CASE/state/task-x1.backlog-close" "gate-409-$1: the leftover backlog-close file was not placed"
  assert_present "$NESTED_CASE/state/task-x1.teardown-return-pending" "gate-409-$1: the leftover return-pending file was not placed"
  nested_snapshot "$NESTED_CASE" "$NESTED_CASE/snapshot.before"
}

test_gate_409_recorded_case_tears_down() {
  local case_dir rc=0
  gate_409_case landed
  case_dir=$NESTED_CASE
  nested_run "$case_dir" --force || rc=$?
  expect_code 0 "$rc" "gate-409-landed: the recorded case must tear down: $(tail -3 "$case_dir/stderr")"
  assert_nested_closed "$case_dir" gate-409-landed
  assert_present "$case_dir/herdr-closed" "gate-409-landed: the pane was not closed"
  pass "the recorded gate-409 case tears down, returns the slot and clears both leftover files"
}

test_gate_409_recorded_case_refuses_untouched_when_the_slot_is_unlanded() {
  local case_dir rc=0 slot_head
  gate_409_case slot-unlanded
  case_dir=$NESTED_CASE
  slot_head=$(git -C "$NESTED_SLOT" rev-parse HEAD)
  nested_run "$case_dir" --force || rc=$?
  assert_nested_refused_untouched "$case_dir" "$rc" gate-409-slot-unlanded \
    "claimed pool slot $NESTED_SLOT, whose HEAD $slot_head"
  assert_present "$case_dir/state/task-x1.backlog-close" "gate-409-slot-unlanded: the leftover backlog-close file was removed"
  assert_present "$case_dir/state/task-x1.teardown-return-pending" "gate-409-slot-unlanded: the leftover return-pending file was removed"
  assert_absent "$case_dir/herdr-closed" "gate-409-slot-unlanded: the pane was closed before the refusal"
  pass "the recorded gate-409 case refuses naming the slot root and its HEAD, with every file left as it was"
}

# A removed nested copy whose branch ref is gone too leaves no ref to measure.
# The forge's word on the recorded PR then settles it, as it does for any
# missing worktree: a merged recorded PR finishes with a plain re-run, returns
# the enclosing slot and records the ship as landed, never as dropped. With no
# recorded PR, or one the forge does not report merged, it still refuses and
# changes nothing.
test_nested_rerun_gone_copy_and_branch_uses_recorded_merged_pr() {
  local case_dir rc shape label
  for shape in merged no-pr not-merged; do
    label="nested-gone-branch-pr-$shape"
    make_nested_slot_case "$label" enclosing .claude/worktrees/x
    case_dir=$NESTED_CASE
    seed_backlog_in_flight "$case_dir"
    printf 'gone ship work\n' > "$NESTED_COPY/ship.txt"
    git -C "$NESTED_COPY" add ship.txt
    git -C "$NESTED_COPY" -c user.email=t@t -c user.name=t commit -qm "gone ship work"
    git -C "$case_dir/project" worktree remove --force "$NESTED_COPY"
    git -C "$case_dir/project" branch -D fm/task-x1-v2 >/dev/null
    assert_absent "$NESTED_COPY" "$label: setup did not remove the nested copy"
    if git -C "$case_dir/project" rev-parse --verify --quiet refs/heads/fm/task-x1-v2 >/dev/null; then
      fail "$label: setup did not delete the branch"
    fi
    case "$shape" in
      merged)
        append_pr_meta_url "$case_dir"
        add_gh_pr_merged_for_head "$case_dir" "$(git -C "$case_dir/project" rev-parse HEAD)"
        ;;
      not-merged) append_pr_meta_url "$case_dir" ;;
    esac
    cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$shape" = merged ]; then
      expect_code 0 "$rc" "$label: a merged recorded PR must finish with a plain re-run: $(cat "$case_dir/stderr")"
      assert_no_grep "get the captain's own words" "$case_dir/stderr" "$label: the re-run asked for captain words for landed work"
      assert_grep "return --force $NESTED_SLOT" "$case_dir/treehouse.log" "$label: the slot was not returned"
      assert_absent "$case_dir/pool/1/.fm-slot-owner" "$label: the slot claim survived the task"
      assert_absent "$case_dir/state/task-x1.meta" "$label: the task record was not removed"
      assert_absent "$case_dir/data/task-x1/captain-drop.md" "$label: landed work was recorded as a captain drop"
      grep -F "[x] task-x1" "$case_dir/data/backlog.md" >/dev/null || fail "$label: the backlog row was not closed"
      assert_no_grep "dropped" "$case_dir/data/backlog.md" "$label: landed work was recorded as dropped"
      assert_grep "pull/7" "$case_dir/data/backlog.md" "$label: the row does not record the merged PR"
    else
      expect_code 1 "$rc" "$label: a removed copy with no merged PR must still refuse: $(cat "$case_dir/stderr")"
      assert_grep "is already removed and its branch is not landed" "$case_dir/stderr" "$label: the refusal did not name the reason"
      cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" || fail "$label: the refusal changed the task record"
      assert_present "$case_dir/pool/1/.fm-slot-owner" "$label: the refusal dropped the slot claim"
      assert_absent "$case_dir/treehouse.log" "$label: the refusal returned the slot"
    fi
  done
  pass "a removed nested copy whose branch is gone is settled by its recorded PR: merged finishes as landed, otherwise it refuses"
}

# The landed-work test of a nested copy an earlier teardown already removed
# reads its branch ref from the project. An unlanded branch is refused and
# changes nothing, so the project's own HEAD is never mistaken for the copy's;
# the same branch passes once its content landed through a squash commit with a
# different SHA, with a plain re-run and no recorded PR.
test_nested_rerun_gone_copy_needs_its_branch_landed() {
  local case_dir rc label=nested-gone-branch
  make_nested_slot_case "$label" enclosing .claude/worktrees/x
  case_dir=$NESTED_CASE
  printf 'gone ship work\n' > "$NESTED_COPY/ship.txt"
  git -C "$NESTED_COPY" add ship.txt
  git -C "$NESTED_COPY" -c user.email=t@t -c user.name=t commit -qm "gone ship work"
  git -C "$case_dir/project" worktree remove --force "$NESTED_COPY"
  assert_absent "$NESTED_COPY" "$label: setup did not remove the nested copy"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "$label: an unlanded branch of a removed copy must refuse: $(cat "$case_dir/stderr")"
  assert_grep "is already removed and its branch is not landed" "$case_dir/stderr" "$label: the refusal did not name the reason"
  assert_present "$case_dir/state/task-x1.meta" "$label: the refusal deleted the task record"
  assert_present "$case_dir/pool/1/.fm-slot-owner" "$label: the refusal dropped the slot claim"
  assert_absent "$case_dir/treehouse.log" "$label: the refusal returned the slot"

  land_on_origin_main "$case_dir" ship.txt "gone ship work"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "$label: a branch whose content landed must finish with a plain re-run: $(cat "$case_dir/stderr2")"
  assert_grep "return --force $NESTED_SLOT" "$case_dir/treehouse.log" "$label: the slot was not returned"
  assert_absent "$case_dir/pool/1/.fm-slot-owner" "$label: the slot claim survived the task"
  assert_absent "$case_dir/state/task-x1.meta" "$label: the task record was not removed"
  pass "a removed nested copy is judged by its own branch ref: unlanded refuses, content landed by squash passes"
}

# Endpoint closure refuses before the reserved slot or nested copy is removed.
# A plain retry finishes once the endpoint closes, returns the slot exactly
# once and records the landed ship as landed rather than an authorized drop.
test_nested_rerun_after_endpoint_refusal_records_landed() {
  local case_dir rc mode label returns
  for mode in local-only no-mistakes; do
    label="nested-after-endpoint-refusal-$mode"
    make_nested_slot_case "$label" enclosing .claude/worktrees/x "$mode"
    case_dir=$NESTED_CASE
    seed_backlog_in_flight "$case_dir"
    stuck_endpoint_tmux "$case_dir"
    printf 'nested ship work\n' > "$NESTED_COPY/ship.txt"
    git -C "$NESTED_COPY" add ship.txt
    git -C "$NESTED_COPY" -c user.email=t@t -c user.name=t commit -qm "nested ship work"
    if [ "$mode" = local-only ]; then
      git -C "$case_dir/project" merge -q --ff-only fm/task-x1-v2
    else
      land_on_origin_main "$case_dir" ship.txt "nested ship work"
    fi
    : > "$case_dir/endpoint-stuck"
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "$label: the first teardown must stop at the endpoint close: $(cat "$case_dir/stderr")"
    assert_absent "$case_dir/treehouse.log" "$label: the slot was returned while its endpoint could still hold it"
    assert_present "$case_dir/pool/1/.fm-slot-owner" "$label: the reserved slot lost its claim"
    assert_present "$NESTED_COPY" "$label: the nested copy was removed before its endpoint closed"
    jq -e '.worktrees[0].leased == true' "$case_dir/pool/treehouse-state.json" >/dev/null \
      || fail "$label: the refused endpoint close left its slot allocatable"
    assert_present "$case_dir/state/task-x1.meta" "$label: the failed teardown deleted the record"

    rm -f "$case_dir/endpoint-stuck"
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
    expect_code 0 "$rc" "$label: a plain re-run must finish: $(cat "$case_dir/stderr2")"
    assert_absent "$case_dir/state/task-x1.meta" "$label: the task record was not removed"
    assert_absent "$NESTED_COPY" "$label: the retry left the nested copy in place"
    assert_absent "$case_dir/pool/1/.fm-slot-owner" "$label: the returned slot is still claimed"
    assert_absent "$case_dir/data/task-x1/captain-drop.md" "$label: landed work was recorded as a captain drop"
    grep -F "[x] task-x1" "$case_dir/data/backlog.md" >/dev/null || fail "$label: the backlog row was not closed"
    assert_no_grep "dropped" "$case_dir/data/backlog.md" "$label: landed work was recorded as dropped"
    returns=$(grep -c "^return --force $NESTED_SLOT\$" "$case_dir/treehouse.log" || true)
    assert_equals 1 "$returns" "$label: the retry must return the reserved slot exactly once"
  done
  pass "an endpoint-refused retry keeps the reservation until closure and records the nested ship landed"
}

# The stale-lock proof covers the enclosing slot only. Nested copies teardown
# itself already removed, here two of them, are not proved again, so the stale
# lock's cleanup returns the slot instead of refusing over a copy that is gone.
test_nested_post_lock_reprove_skips_removed_nested_priors() {
  local case_dir rc lock label=nested-post-lock-priors nested_y
  make_nested_slot_case "$label" enclosing .claude/worktrees/x
  case_dir=$NESTED_CASE
  nested_y="$NESTED_SLOT/.claude/worktrees/y"
  git -C "$case_dir/project" worktree add -q -b fm/task-x1-y "$nested_y" main
  printf 'prior_worktree=%s\n' "$nested_y" >> "$case_dir/state/task-x1.meta"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = return ] || exit 0
wt=\${@: -1}
lock=\$(git -C "\$wt" rev-parse --path-format=absolute --git-path index.lock 2>/dev/null || true)
if [ -n "\$lock" ] && [ -e "\$lock" ]; then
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
  FM_HOME="$case_dir/home" FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "$label: the slot must be returned after the stale lock is cleared: $(cat "$case_dir/stderr")"
  assert_grep "removed provably-stale git lock" "$case_dir/stderr" "$label: the stale lock was not cleaned up"
  assert_grep "return --force $NESTED_SLOT" "$case_dir/treehouse.log" "$label: the slot was not returned"
  assert_absent "$NESTED_COPY" "$label: the nested copy survived"
  assert_absent "$nested_y" "$label: the second nested copy survived"
  assert_absent "$case_dir/pool/1/.fm-slot-owner" "$label: the slot claim survived the task"
  assert_absent "$case_dir/state/task-x1.meta" "$label: the task record was not removed"
  pass "the post-lock proof does not refuse over nested copies teardown itself already removed"
}

teardown_test_cases=(
test_nested_return_pending_link_shapes
test_nested_forced_drop_record_follows_the_reservation
test_nested_alias_worktree_recovers_like_its_physical_path
test_nested_status_manifest_directory_refuses_at_entry
test_inactive_busy_state_path_does_not_refuse
test_cross_device_pool_is_checked_only_for_a_claim_handoff
test_cross_device_data_does_not_stop_a_clean_nested_close
test_owed_return_pending_slot_is_never_retired
test_plain_nested_disposition_equals_the_prior_shape
test_scout_with_a_plain_nested_copy_keeps_its_own_route
test_gate_409_recorded_case_tears_down
test_gate_409_recorded_case_refuses_untouched_when_the_slot_is_unlanded
test_nested_rerun_gone_copy_needs_its_branch_landed
test_nested_rerun_gone_copy_and_branch_uses_recorded_merged_pr
test_nested_rerun_after_endpoint_refusal_records_landed
test_nested_post_lock_reprove_skips_removed_nested_priors
)

set -e
fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
