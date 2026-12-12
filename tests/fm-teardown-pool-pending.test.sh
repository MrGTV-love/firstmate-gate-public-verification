#!/usr/bin/env bash
# Teardown nested pool slot pending-close and entry preflight tests (split from tests/fm-teardown-pool.test.sh).
set -u

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"

# A plain nested copy in the task's own claimed slot is removed and the slot
# returned, with and without --force --drop-file (the recorded case's
# invocation): the header's rule for a nested current copy holds whether or not
# the record names a prior_worktree=.
assert_plain_nested_own_slot_closed() {  # <normal|force>
  local case_dir label=plain-nested-own-slot-$1 rc=0
  nested_fixture "$label" plain mine landed
  case_dir=$NESTED_CASE
  if [ "$1" = force ]; then nested_run "$case_dir" --force || rc=$?; else nested_run "$case_dir" || rc=$?; fi
  expect_code 0 "$rc" "$label: a plain nested copy in its own claimed slot must tear down: $(tail -3 "$case_dir/stderr")"
  assert_nested_closed "$case_dir" "$label"
}

test_plain_nested_copy_in_own_slot_is_removed_and_slot_returned() {
  assert_plain_nested_own_slot_closed normal
  pass "a plain nested copy in the task's own claimed slot is removed and the slot returned"
}

test_plain_nested_copy_in_own_slot_is_removed_with_force_and_drop_file() {
  assert_plain_nested_own_slot_closed force
  pass "a plain nested copy in the task's own claimed slot is removed and the slot returned under --force --drop-file"
}

# A refusal decidable from the state at entry removes nothing and writes
# nothing: the slot root's unlanded commit and the nested copy's uncommitted
# change each refuse before the endpoint close, any inbox, status or tasktmp
# removal and any marker write, for both record shapes, and a leftover marker
# pair from an earlier failed run stays byte-identical.
test_nested_entry_refusals_change_nothing() {
  local case_dir shape cause leftovers rc label fragment
  for shape in enclosing plain; do
    for cause in slot-unlanded copy-dirty; do
      for leftovers in none present; do
        label="nested-entry-refusal-$shape-$cause-$leftovers"
        nested_fixture "$label" "$shape" mine "$cause"
        case_dir=$NESTED_CASE
        [ "$leftovers" = none ] || nested_place_leftovers "$case_dir"
        nested_snapshot "$case_dir" "$case_dir/snapshot.before"
        rc=0
        nested_run "$case_dir" || rc=$?
        if [ "$cause" = slot-unlanded ]; then
          fragment="claimed pool slot $NESTED_SLOT, whose HEAD $(git -C "$NESTED_SLOT" rev-parse HEAD)"
        else
          fragment="has uncommitted changes"
        fi
        assert_nested_refused_untouched "$case_dir" "$rc" "$label" "$fragment"
        if [ "$leftovers" = none ]; then
          assert_absent "$case_dir/state/task-x1.backlog-close" "$label: a backlog-close marker was written"
          assert_absent "$case_dir/state/task-x1.teardown-return-pending" "$label: a return-pending marker was written"
        fi
      done
    done
  done
  pass "an entry refusal for the slot root's unlanded commit or the nested copy's dirt changes nothing, for a prior and a plain record"
}

# A pending-close record path that is not a regular file is decidable at entry:
# the later clear of the previous pending-close record always refuses it, so the
# refusal must come before the slot lease and before any marker write, for both
# record shapes, whether the path is a directory or a dangling link. Once the bad
# path is removed, the same teardown closes: the reservation-time marker and the
# late-refusal recovery are untouched (test_nested_slot_reproof_refusal_is_rerunnable).
assert_nested_unusable_pending_close_refused_at_entry() {  # <plain|enclosing> <directory|dangling-link>
  local shape=$1 form=$2 case_dir rc=0 fragment label="nested-pending-close-$2-$1"
  nested_fixture "$label" "$shape" mine landed
  case_dir=$NESTED_CASE
  case "$form" in
    directory) mkdir "$case_dir/state/task-x1.backlog-close"; fragment="is not a regular file" ;;
    dangling-link) ln -s no-such-record "$case_dir/state/task-x1.backlog-close"; fragment="resolves through a different final path" ;;
  esac
  nested_snapshot "$case_dir" "$case_dir/snapshot.before"
  nested_run "$case_dir" || rc=$?
  assert_nested_refused_untouched "$case_dir" "$rc" "$label" "$fragment"
  assert_absent "$case_dir/state/task-x1.teardown-return-pending" "$label: a return-pending marker was written"
  rm -rf "$case_dir/state/task-x1.backlog-close"
  rc=0
  nested_run "$case_dir" || rc=$?
  expect_code 0 "$rc" "$label: the retry after the bad record is removed must close: $(tail -3 "$case_dir/stderr")"
  assert_nested_closed "$case_dir" "$label"
}

test_nested_pending_close_directory_refuses_at_entry_plain() {
  assert_nested_unusable_pending_close_refused_at_entry plain directory
  pass "a pending-close path that is a directory refuses a plain nested close before any lease or marker write, and the retry closes"
}

test_nested_pending_close_directory_refuses_at_entry_enclosing() {
  assert_nested_unusable_pending_close_refused_at_entry enclosing directory
  pass "a pending-close path that is a directory refuses a prior-shape nested close before any lease or marker write, and the retry closes"
}

test_nested_pending_close_dangling_link_refuses_at_entry_plain() {
  assert_nested_unusable_pending_close_refused_at_entry plain dangling-link
  pass "a pending-close path that is a dangling link refuses a plain nested close before any lease or marker write, and the retry closes"
}

test_nested_pending_close_dangling_link_refuses_at_entry_enclosing() {
  assert_nested_unusable_pending_close_refused_at_entry enclosing dangling-link
  pass "a pending-close path that is a dangling link refuses a prior-shape nested close before any lease or marker write, and the retry closes"
}

# Whether this host can make a regular file that rm -f cannot remove with the
# user-immutable flag: not where chflags is missing, and not for root.
pending_close_immutable_supported() {  # <dir>
  local twin=$1/immutable-twin removed=0
  command -v chflags >/dev/null 2>&1 || return 1
  printf 'twin\n' > "$twin"
  chflags uchg "$twin" 2>/dev/null || { rm -f "$twin"; return 1; }
  rm -f "$twin" 2>/dev/null || true
  [ -e "$twin" ] || removed=1
  chflags nouchg "$twin" 2>/dev/null || true
  rm -f "$twin"
  [ "$removed" = 0 ]
}

# A previous pending-close record that is a regular file the clear cannot remove
# (its user-immutable flag, set before the run) is decidable at entry too: on an
# unleased slot, the nested close of either record shape takes no lease and the
# return-pending marker keeps its bytes, or stays absent. Once the flag is
# cleared the same teardown closes.
assert_nested_unremovable_pending_close_refused_at_entry() {  # <plain|enclosing> <absent|present>
  local shape=$1 pending=$2 case_dir rc=0 record label="nested-pending-close-immutable-$1-$2"
  nested_fixture "$label" "$shape" mine landed
  case_dir=$NESTED_CASE
  held_plain_get_slot "$case_dir" "$NESTED_SLOT"
  nested_place_leftovers "$case_dir"
  [ "$pending" = present ] || rm -f "$case_dir/state/task-x1.teardown-return-pending"
  record=$case_dir/state/task-x1.backlog-close
  chflags uchg "$record"
  nested_snapshot "$case_dir" "$case_dir/snapshot.before"
  nested_run "$case_dir" || rc=$?
  chflags nouchg "$record"
  assert_nested_refused_untouched "$case_dir" "$rc" "$label" "pending-close record could not be removed at $record"
  assert_absent "$case_dir/lease.log" "$label: the refused close took a lease"
  jq -e '.worktrees[0].leased == false' "$case_dir/pool/treehouse-state.json" >/dev/null \
    || fail "$label: the refused close left the slot leased"
  rc=0
  nested_run "$case_dir" || rc=$?
  expect_code 0 "$rc" "$label: the retry after the flag is cleared must close: $(tail -3 "$case_dir/stderr")"
  assert_nested_closed "$case_dir" "$label"
}

assert_nested_unremovable_pending_close_case() {  # <plain|enclosing> <absent|present>
  if ! pending_close_immutable_supported "$TMP_ROOT"; then
    pass "an unremovable pending-close record refuses a $1 nested close before any lease or marker write (skipped: this host cannot make an unremovable file with chflags uchg)"
    return 0
  fi
  assert_nested_unremovable_pending_close_refused_at_entry "$1" "$2"
  pass "an unremovable pending-close record refuses a $1 nested close before any lease or marker write, with the return-pending marker $2, and the retry closes"
}

test_nested_pending_close_immutable_refuses_at_entry_plain_marker_absent() {
  assert_nested_unremovable_pending_close_case plain absent
}

test_nested_pending_close_immutable_refuses_at_entry_plain_marker_present() {
  assert_nested_unremovable_pending_close_case plain present
}

test_nested_pending_close_immutable_refuses_at_entry_enclosing_marker_absent() {
  assert_nested_unremovable_pending_close_case enclosing absent
}

test_nested_pending_close_immutable_refuses_at_entry_enclosing_marker_present() {
  assert_nested_unremovable_pending_close_case enclosing present
}

# A pending-close record that is read-only but removable (mode 0444 in a
# writable state directory) is not refused: the entry check asks whether the
# clear can remove it, not whether it can be written.
test_nested_read_only_pending_close_still_closes() {
  local shape case_dir rc label
  for shape in plain enclosing; do
    label="nested-pending-close-read-only-$shape"
    nested_fixture "$label" "$shape" mine landed
    case_dir=$NESTED_CASE
    held_plain_get_slot "$case_dir" "$NESTED_SLOT"
    nested_place_leftovers "$case_dir"
    chmod 444 "$case_dir/state/task-x1.backlog-close"
    rc=0
    nested_run "$case_dir" || rc=$?
    expect_code 0 "$rc" "$label: a removable read-only record must not refuse: $(tail -3 "$case_dir/stderr")"
    assert_nested_closed "$case_dir" "$label"
  done
  pass "a read-only but removable pending-close record lets a plain and a prior-shape nested close finish"
}

# The same entry refusal holds off the nested route: a ship whose copy is the
# pool slot itself, with no backlog transition, takes no lease and writes no
# return-pending marker when its previous pending-close record is a directory or
# a file it cannot remove, and closes once the record is fixed.
test_pool_slot_root_unremovable_pending_close_refuses_before_lease() {
  local form case_dir slot record rc forms=directory
  ! pending_close_immutable_supported "$TMP_ROOT" || forms="directory immutable"
  for form in $forms; do
    make_lease_modeling_pool_case "pool-root-pending-close-$form" ''
    case_dir=$POOL_CASE
    slot=$POOL_SLOT
    record=$case_dir/state/task-x1.backlog-close
    if [ "$form" = directory ]; then
      mkdir "$record"
    else
      printf 'id=task-x1\ndata=%s\nspawn_gen=teardown-test-task-x1\ncleanup_incomplete=0\n' "$case_dir/data" > "$record"
      chflags uchg "$record"
    fi
    rc=0
    FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    [ "$form" = directory ] || chflags nouchg "$record"
    expect_code 1 "$rc" "pool-root-$form: the teardown must refuse: $(cat "$case_dir/stderr")"
    assert_grep 'previous pending backlog close for task-x1 could not be cleared' "$case_dir/stderr" "pool-root-$form: the refusal did not name the previous pending-close record"
    ! grep -q '^lease [^-]' "$case_dir/treehouse.log" 2>/dev/null || fail "pool-root-$form: the refused close took a lease"
    jq -e '.worktrees[0].leased == false' "$case_dir/pool/treehouse-state.json" >/dev/null \
      || fail "pool-root-$form: the refused close left the slot leased"
    assert_absent "$case_dir/state/task-x1.teardown-return-pending" "pool-root-$form: the refused close wrote a return-pending marker"
    assert_present "$case_dir/state/task-x1.meta" "pool-root-$form: the refused close removed the task record"
    assert_present "$slot/.git" "pool-root-$form: the refused close removed the slot copy"
    rm -rf "${record:?}"
    rc=0
    FM_HOME="$case_dir/primary-home" FM_POOL_CASE="$case_dir" \
      run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
    expect_code 0 "$rc" "pool-root-$form: the retry after the record is fixed must close: $(cat "$case_dir/stderr2")"
    assert_absent "$case_dir/state/task-x1.meta" "pool-root-$form: the retry kept the task record"
  done
  pass "a pool-slot-root close with an unremovable previous pending-close record ($forms) refuses before any lease or marker write, and the fixed retry closes"
}

# nested_slot_landed_tracked_file <case-dir>: the slot root gains a tracked
# tracked.txt in a commit that is on origin's main, so the slot stays landed.
nested_slot_landed_tracked_file() {  # <case-dir>
  local case_dir=$1
  printf 'tracked\n' > "$NESTED_SLOT/tracked.txt"
  git -C "$NESTED_SLOT" add tracked.txt
  git -C "$NESTED_SLOT" -c user.email=t@t -c user.name=t commit -qm "tracked file"
  git -C "$NESTED_SLOT" push -q origin HEAD:main
  git -C "$case_dir/project" fetch -q origin
}

# nested_self_clearing_lock_treehouse <case-dir> <dirty|clean>: a Treehouse
# stand-in whose first return of any path fails with Git's index.lock signature
# while the lock clears on its own; when dirty it first appends new bytes to a
# tracked file of the slot root, as a process finishing in the slot would. A
# later return records whether those bytes are still there in late-at-return,
# then resets the slot with Git, as the provider's forced return does, and logs
# the return. The slot root must hold a landed tracked.txt
# (nested_slot_landed_tracked_file).
nested_self_clearing_lock_treehouse() {  # <case-dir> <dirty|clean>
  local case_dir=$1 mode=$2
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = return ] || exit 0
wt=\${@: -1}
count=\$(cat "$case_dir/return-attempts" 2>/dev/null || echo 0)
count=\$((count + 1))
printf '%s\n' "\$count" > "$case_dir/return-attempts"
if [ "\$count" = 1 ]; then
  if [ "$mode" = dirty ] && [ "\$wt" = "$NESTED_SLOT" ]; then
    printf 'late unlanded bytes\n' >> "$NESTED_SLOT/tracked.txt"
  fi
  echo "fatal: Unable to create '\$wt/.git/index.lock': File exists." >&2
  exit 128
fi
if [ "\$wt" = "$NESTED_SLOT" ]; then
  if grep -qs 'late unlanded bytes' "$NESTED_SLOT/tracked.txt"; then echo present; else echo absent; fi > "$case_dir/late-at-return"
  git -C "$NESTED_SLOT" reset -q --hard
fi
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
}

# A return that fails on an index lock that then clears on its own is retried,
# but a lock means a process was writing in the slot: work that appeared while it
# held the lock must be proved before the slot is returned. Dirty: new bytes in a
# tracked file of the slot root refuse the return, so the provider never resets
# them, and the record and claim stay. Clean: the retry returns the slot once.
test_nested_self_clearing_lock_retry_reproves_the_slot() {
  local shape mode case_dir rc label tracked
  for shape in plain enclosing; do
    for mode in dirty clean; do
      label="nested-self-clearing-lock-$mode-$shape"
      nested_fixture "$label" "$shape" mine landed
      case_dir=$NESTED_CASE
      nested_slot_landed_tracked_file "$case_dir"
      tracked=tracked.txt
      nested_self_clearing_lock_treehouse "$case_dir" "$mode"
      rc=0
      FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 nested_run "$case_dir" || rc=$?
      if [ "$mode" = dirty ]; then
        expect_code 1 "$rc" "$label: the retry must refuse the slot's new unproved work: $(tail -3 "$case_dir/stderr")"
        ! grep -qxF "return --force $NESTED_SLOT" "$case_dir/treehouse.log" 2>/dev/null \
          || fail "$label: the slot was returned with new unproved work"
        grep -qF 'late unlanded bytes' "$NESTED_SLOT/$tracked" || fail "$label: the slot's new work was lost"
        assert_present "$case_dir/state/task-x1.meta" "$label: the task record was retired"
        assert_present "$case_dir/pool/1/.fm-slot-owner" "$label: the slot claim was dropped"
      else
        expect_code 0 "$rc" "$label: a clean self-clearing lock must let the return finish: $(tail -3 "$case_dir/stderr")"
        assert_nested_closed "$case_dir" "$label"
      fi
    done
  done
  pass "a self-clearing index-lock retry re-proves the slot: new unproved work refuses the return and is kept, a clean slot is returned once, for a plain and a prior-shape record"
}

# The busy-state retirement refuses a record whose busy generation is stale
# (bin/fm-busy-event.sh retire), and that is decidable at entry: the refusal
# must come before the endpoint close and every removal. Matching generations
# close.
test_nested_stale_busy_generation_refuses_at_entry() {
  local shape gen case_dir rc label
  for shape in plain enclosing; do
    for gen in stale matching; do
      label="nested-busy-gen-$gen-$shape"
      nested_fixture "$label" "$shape" mine landed
      case_dir=$NESTED_CASE
      printf 'busy_gen=old-1\n' >> "$case_dir/state/task-x1.meta"
      if [ "$gen" = stale ]; then printf 'new-2\n' > "$case_dir/state/task-x1.busy-gen"; else printf 'old-1\n' > "$case_dir/state/task-x1.busy-gen"; fi
      nested_snapshot "$case_dir" "$case_dir/snapshot.before"
      rc=0
      nested_run "$case_dir" || rc=$?
      if [ "$gen" = stale ]; then
        assert_nested_refused_untouched "$case_dir" "$rc" "$label" "stale busy-state gen for task-x1"
        assert_absent "$case_dir/endpoint.log" "$label: the refusal closed the endpoint"
      else
        expect_code 0 "$rc" "$label: matching busy generations must close: $(tail -3 "$case_dir/stderr")"
        assert_nested_closed "$case_dir" "$label"
      fi
    done
  done
  pass "a stale busy generation refuses a plain and a prior-shape nested close before the endpoint close and any removal; matching generations close"
}

# The shared Supabase stack is identified from the project's
# supabase/config.toml before Docker cleanup; a project_id that cannot be read
# is decidable at entry and must refuse before any lease, marker or record
# change. A valid project_id closes.
test_nested_invalid_supabase_config_refuses_at_entry() {
  local shape config case_dir rc label
  for shape in plain enclosing; do
    for config in invalid valid; do
      label="nested-supabase-$config-$shape"
      nested_fixture "$label" "$shape" mine landed
      case_dir=$NESTED_CASE
      held_plain_get_slot "$case_dir" "$NESTED_SLOT"
      nested_place_leftovers "$case_dir"
      mkdir -p "$case_dir/project/supabase"
      if [ "$config" = invalid ]; then
        printf 'project_id = ""\n' > "$case_dir/project/supabase/config.toml"
      else
        printf 'project_id = "vernant"\n' > "$case_dir/project/supabase/config.toml"
      fi
      nested_snapshot "$case_dir" "$case_dir/snapshot.before"
      rc=0
      nested_run "$case_dir" || rc=$?
      if [ "$config" = invalid ]; then
        assert_nested_refused_untouched "$case_dir" "$rc" "$label" "cannot identify the shared Supabase stack for task-x1"
        assert_absent "$case_dir/lease.log" "$label: the refused close took a lease"
      else
        expect_code 0 "$rc" "$label: a valid Supabase project_id must close: $(tail -3 "$case_dir/stderr")"
        assert_nested_closed "$case_dir" "$label"
      fi
    done
  done
  pass "an unreadable Supabase project_id refuses a plain and a prior-shape nested close before any lease, marker or record change; a valid one closes"
}

# The return-pending record is written at the reservation; a path it cannot be
# written to (a directory there) is decidable at entry and must refuse before the
# lease and before any file is moved into that directory. Once it is removed the
# same teardown closes.
test_nested_unwritable_return_pending_path_refuses_at_entry() {
  local shape case_dir rc label
  for shape in plain enclosing; do
    label="nested-return-pending-directory-$shape"
    nested_fixture "$label" "$shape" mine landed
    case_dir=$NESTED_CASE
    held_plain_get_slot "$case_dir" "$NESTED_SLOT"
    mkdir "$case_dir/state/task-x1.teardown-return-pending"
    nested_snapshot "$case_dir" "$case_dir/snapshot.before"
    rc=0
    nested_run "$case_dir" || rc=$?
    assert_nested_refused_untouched "$case_dir" "$rc" "$label" "return-pending record"
    assert_absent "$case_dir/lease.log" "$label: the refused close took a lease"
    rmdir "$case_dir/state/task-x1.teardown-return-pending"
    rc=0
    nested_run "$case_dir" || rc=$?
    expect_code 0 "$rc" "$label: the retry after the directory is removed must close: $(tail -3 "$case_dir/stderr")"
    assert_nested_closed "$case_dir" "$label"
  done
  pass "a return-pending path that is a directory refuses a plain and a prior-shape nested close before any lease or write, and the retry closes"
}

# The removability check of the previous pending-close record writes and removes
# nothing: a record whose delete is denied by an access-control entry refuses
# with the state directory unchanged, whether or not a file already sits at a
# name such a check could use; once the entry is removed the close finishes.
test_nested_delete_denied_pending_close_refuses_without_writing() {
  local shape occupant case_dir rc label record
  if [ "$(uname -s)" != Darwin ] || [ "$(id -u)" = 0 ]; then
    pass "a delete-denied pending-close record refuses without writing (skipped: needs macOS access-control entries and a non-root user)"
    return 0
  fi
  for shape in plain enclosing; do
    for occupant in absent present; do
      label="nested-pending-close-acl-$occupant-$shape"
      nested_fixture "$label" "$shape" mine landed
      case_dir=$NESTED_CASE
      held_plain_get_slot "$case_dir" "$NESTED_SLOT"
      nested_place_leftovers "$case_dir"
      record=$case_dir/state/task-x1.backlog-close
      [ "$occupant" = absent ] || printf 'sentinel bytes\n' > "$case_dir/state/.task-x1.backlog-close.removal-probe"
      chmod +a "$(id -un) deny delete" "$record"
      nested_snapshot "$case_dir" "$case_dir/snapshot.before"
      rc=0
      nested_run "$case_dir" || rc=$?
      chmod -N "$record"
      assert_nested_refused_untouched "$case_dir" "$rc" "$label" "pending-close record could not be removed at $record"
      assert_absent "$case_dir/lease.log" "$label: the refused close took a lease"
      rm -f "$case_dir/state/.task-x1.backlog-close.removal-probe"
      rc=0
      nested_run "$case_dir" || rc=$?
      expect_code 0 "$rc" "$label: the retry after the entry is removed must close: $(tail -3 "$case_dir/stderr")"
      assert_nested_closed "$case_dir" "$label"
    done
  done
  pass "a delete-denied pending-close record refuses a plain and a prior-shape nested close with the state unchanged, and the retry closes"
}

# A forced drop that refuses at entry must not create or replace the captain's
# drop record: with the previous pending-close record unremovable, data/<id>/
# captain-drop.md stays absent, or keeps its earlier bytes. An authorized drop
# that closes still retains the words (test_gate_409_recorded_case_tears_down).
test_nested_forced_entry_refusal_keeps_the_drop_record() {
  local shape prior case_dir rc label record
  if ! pending_close_immutable_supported "$TMP_ROOT"; then
    pass "a forced entry refusal keeps the drop record (skipped: this host cannot make an unremovable file with chflags uchg)"
    return 0
  fi
  for shape in plain enclosing; do
    for prior in absent present; do
      label="nested-forced-refusal-drop-record-$prior-$shape"
      nested_fixture "$label" "$shape" mine landed
      case_dir=$NESTED_CASE
      nested_place_leftovers "$case_dir"
      if [ "$prior" = present ]; then
        mkdir -p "$case_dir/data/task-x1"
        printf 'earlier words\n' > "$case_dir/data/task-x1/captain-drop.md"
      fi
      record=$case_dir/state/task-x1.backlog-close
      chflags uchg "$record"
      nested_snapshot "$case_dir" "$case_dir/snapshot.before"
      rc=0
      nested_run "$case_dir" --force || rc=$?
      chflags nouchg "$record"
      assert_nested_refused_untouched "$case_dir" "$rc" "$label" "pending-close record could not be removed at $record"
      if [ "$prior" = present ]; then
        assert_equals 'earlier words' "$(cat "$case_dir/data/task-x1/captain-drop.md")" "$label: the refusal replaced the drop record"
      else
        assert_absent "$case_dir/data/task-x1/captain-drop.md" "$label: the refusal created a drop record"
      fi
    done
  done
  pass "a forced plain or prior-shape nested close that refuses at entry neither creates nor replaces the captain's drop record"
}

# The removability check needs no hard links: where linking the record fails
# (a filesystem without hard links, or a Linux protected_hardlinks refusal), a
# record rm -f can remove still lets the close finish.
test_nested_pending_close_check_needs_no_hard_link() {
  local shape case_dir rc label
  for shape in plain enclosing; do
    label="nested-pending-close-no-hard-link-$shape"
    nested_fixture "$label" "$shape" mine landed
    case_dir=$NESTED_CASE
    nested_place_leftovers "$case_dir"
    cat > "$case_dir/fakebin/ln" <<'SH'
#!/usr/bin/env bash
case " $* " in *" -s "*) exec /bin/ln "$@" ;; esac
echo "ln: hard links are not supported here" >&2
exit 1
SH
    chmod +x "$case_dir/fakebin/ln"
    rc=0
    nested_run "$case_dir" || rc=$?
    expect_code 0 "$rc" "$label: a removable record must not refuse where hard links fail: $(tail -3 "$case_dir/stderr")"
    assert_nested_closed "$case_dir" "$label"
  done
  pass "a removable pending-close record lets a plain and a prior-shape nested close finish where hard links fail"
}

# The entry preflight covers the records later steps remove or replace: each of
# these fixed conditions refuses before any lease, endpoint close, removal or
# drop-record write, for both record shapes, and once only that condition is
# repaired the same teardown closes. busy-state-directory and
# merge-notified-directory and turn-ended-directory put a directory where
# cleanup removes a file;
# immutable-meta and immutable-return-pending make that record undeletable;
# forced runs the immutable return-pending case with the drop words, whose
# record must stay absent.
nested_preflight_case() {  # <plain|enclosing> <cause>
  local shape=$1 cause=$2 case_dir rc=0 label="nested-preflight-$2-$1" path fragment force=
  nested_fixture "$label" "$shape" mine landed
  case_dir=$NESTED_CASE
  held_plain_get_slot "$case_dir" "$NESTED_SLOT"
  nested_place_leftovers "$case_dir"
  case "$cause" in
    busy-state-directory)
      printf 'busy_gen=g1\n' >> "$case_dir/state/task-x1.meta"
      printf 'g1\n' > "$case_dir/state/task-x1.busy-gen"
      path=$case_dir/state/task-x1.busy-state; mkdir "$path"; fragment="busy-state record at $path is a directory"
      ;;
    merge-notified-directory)
      path=$case_dir/state/task-x1.pr-poll-merge-notified; mkdir "$path"; fragment="merge-notified record at $path is not a regular file"
      ;;
    turn-ended-directory)
      path=$case_dir/state/task-x1.turn-ended; mkdir "$path"; fragment="runtime record at $path is a directory"
      ;;
    immutable-meta)
      path=$case_dir/state/task-x1.meta; fragment="record could not be removed"
      ;;
    immutable-return-pending|forced)
      path=$case_dir/state/task-x1.teardown-return-pending; fragment="return-pending record path $path cannot take"
      ;;
  esac
  [ "$cause" != forced ] || force=--force
  case "$cause" in immutable-*|forced) chflags uchg "$path" ;; esac
  nested_snapshot "$case_dir" "$case_dir/snapshot.before"
  nested_run "$case_dir" $force || rc=$?
  case "$cause" in immutable-*|forced) chflags nouchg "$path" ;; esac
  assert_nested_refused_untouched "$case_dir" "$rc" "$label" "$fragment"
  assert_absent "$case_dir/lease.log" "$label: the refused close took a lease"
  assert_absent "$case_dir/endpoint.log" "$label: the refused close closed the endpoint"
  assert_absent "$case_dir/data/task-x1/captain-drop.md" "$label: the refused close wrote the drop record"
  case "$cause" in
    busy-state-directory|merge-notified-directory|turn-ended-directory) rmdir "$path" ;;
  esac
  rc=0
  nested_run "$case_dir" $force || rc=$?
  expect_code 0 "$rc" "$label: the retry after the condition is repaired must close: $(tail -3 "$case_dir/stderr")"
  assert_nested_closed "$case_dir" "$label"
}

test_nested_entry_preflight_refuses_before_any_mutation() {
  local shape cause causes="busy-state-directory merge-notified-directory turn-ended-directory"
  pending_close_immutable_supported "$TMP_ROOT" && causes="$causes immutable-meta immutable-return-pending forced"
  for shape in plain enclosing; do
    for cause in $causes; do
      nested_preflight_case "$shape" "$cause"
    done
  done
  pass "the entry preflight refuses a plain and a prior-shape nested close before any mutation ($causes), and each repaired retry closes"
}

# A tracked hook file in a clean, landed slot is not slot work: when a return
# fails on an index lock that clears on its own, the retry's reproof must not
# count teardown's own handling of that hook, so the close finishes and returns
# the slot once. A late change to the tracked hook made while the lock was held
# is new work and refuses the return, keeping the change.
test_nested_lock_retry_ignores_its_own_tracked_hook() {
  local shape mode case_dir rc label hook=.opencode/plugins/fm-turn-end.js
  for shape in plain enclosing; do
    for mode in clean late-hook-change; do
      label="nested-lock-retry-hook-$mode-$shape"
      nested_fixture "$label" "$shape" mine landed
      case_dir=$NESTED_CASE
      mkdir -p "$NESTED_SLOT/${hook%/*}"
      printf 'tracked hook\n' > "$NESTED_SLOT/$hook"
      git -C "$NESTED_SLOT" add "$hook"
      git -C "$NESTED_SLOT" -c user.email=t@t -c user.name=t commit -qm "tracked hook"
      git -C "$NESTED_SLOT" push -q origin HEAD:main
      git -C "$case_dir/project" fetch -q origin
      cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = return ] || exit 0
wt=\${@: -1}
count=\$(cat "$case_dir/return-attempts" 2>/dev/null || echo 0)
count=\$((count + 1))
printf '%s\n' "\$count" > "$case_dir/return-attempts"
if [ "\$count" = 1 ]; then
  [ "$mode" != late-hook-change ] || [ "\$wt" != "$NESTED_SLOT" ] || printf 'late hook change\n' >> "$NESTED_SLOT/$hook"
  echo "fatal: Unable to create '\$wt/.git/index.lock': File exists." >&2
  exit 128
fi
[ "\$wt" != "$NESTED_SLOT" ] || git -C "$NESTED_SLOT" reset -q --hard
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
      chmod +x "$case_dir/fakebin/treehouse"
      rc=0
      FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 nested_run "$case_dir" || rc=$?
      if [ "$mode" = clean ]; then
        expect_code 0 "$rc" "$label: a clean slot with a tracked hook must close on the retry: $(tail -3 "$case_dir/stderr")"
        assert_nested_closed "$case_dir" "$label"
      else
        expect_code 1 "$rc" "$label: a late change to the tracked hook must refuse the return: $(tail -3 "$case_dir/stderr")"
        ! grep -qxF "return --force $NESTED_SLOT" "$case_dir/treehouse.log" 2>/dev/null || fail "$label: the slot was returned"
        grep -qF 'late hook change' "$NESTED_SLOT/$hook" || fail "$label: the late hook change was lost"
        assert_present "$case_dir/state/task-x1.meta" "$label: the task record was retired"
      fi
    done
  done
  pass "a lock retry closes a clean slot with a tracked hook and refuses a late change to it, for a plain and a prior-shape record"
}

teardown_test_cases=(
test_plain_nested_copy_in_own_slot_is_removed_and_slot_returned
test_plain_nested_copy_in_own_slot_is_removed_with_force_and_drop_file
test_nested_entry_refusals_change_nothing
test_nested_pending_close_directory_refuses_at_entry_plain
test_nested_pending_close_directory_refuses_at_entry_enclosing
test_nested_pending_close_dangling_link_refuses_at_entry_plain
test_nested_pending_close_dangling_link_refuses_at_entry_enclosing
test_nested_pending_close_immutable_refuses_at_entry_plain_marker_absent
test_nested_pending_close_immutable_refuses_at_entry_plain_marker_present
test_nested_pending_close_immutable_refuses_at_entry_enclosing_marker_absent
test_nested_pending_close_immutable_refuses_at_entry_enclosing_marker_present
test_nested_read_only_pending_close_still_closes
test_pool_slot_root_unremovable_pending_close_refuses_before_lease
test_nested_self_clearing_lock_retry_reproves_the_slot
test_nested_stale_busy_generation_refuses_at_entry
test_nested_invalid_supabase_config_refuses_at_entry
test_nested_unwritable_return_pending_path_refuses_at_entry
test_nested_delete_denied_pending_close_refuses_without_writing
test_nested_forced_entry_refusal_keeps_the_drop_record
test_nested_pending_close_check_needs_no_hard_link
test_nested_entry_preflight_refuses_before_any_mutation
test_nested_lock_retry_ignores_its_own_tracked_hook
)

set -e
fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
