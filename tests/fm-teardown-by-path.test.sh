#!/usr/bin/env bash
# Record-less teardown --copy tests (fm-teardown-by-path).
set -u

# shellcheck source=tests/fm-teardown-by-path-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-by-path-helpers.sh"

test_by_path_removes_a_landed_record_less_copy() {
  local shape case_dir rc head
  for shape in project slot; do
    make_by_path_case "by-path-landed-$shape" "$shape"
    case_dir=$BP_CASE
    head=$(git -C "$BP_COPY" rev-parse HEAD)
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "by-path-landed-$shape: a landed record-less copy must be removed: $(cat "$case_dir/stderr")"
    assert_absent "$BP_COPY" "by-path-landed-$shape: the copy is still on disk"
    by_path_registered "$BP_CLONE" "$BP_COPY" && fail "by-path-landed-$shape: the copy is still registered"
    assert_present "$BP_CLONE/.git" "by-path-landed-$shape: the enclosing clone was touched"
    assert_equals "$head" "$(git -C "$case_dir/project" rev-parse main)" "by-path-landed-$shape: main moved"
    assert_grep 'removed record-less copy' "$case_dir/stderr" "by-path-landed-$shape: no removal line"
    assert_absent "$case_dir/treehouse.log" "by-path-landed-$shape: a slot return was attempted"
    assert_equals "-C $BP_CLONE worktree remove $BP_COPY" "$(cat "$case_dir/git-remove.log")" \
      "by-path-landed-$shape: git worktree remove did not run exactly once for the exact copy in its clone"
    assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" "by-path-landed-$shape: not exactly one audit record"
    assert_equals "$(printf '%s\t%s\t%s' "$BP_COPY" "$head" landed)" "$(cut -f4-6 "$case_dir/data/record-less-copy-removals.log")" \
      "by-path-landed-$shape: the audit record does not name the copy, HEAD and proof"
    assert_equals "$BP_CLONE" "$(cut -f3 "$case_dir/data/record-less-copy-removals.log")" "by-path-landed-$shape: the audit record does not name the clone"
    assert_absent "$case_dir/data/backlog.md" "by-path-landed-$shape: a landed copy touched the backlog"
  done
  pass 'teardown --copy removes a landed record-less nested copy, in a project clone or a pool slot, with one audit record and no slot return'
}
# The captain's land-or-drop call gates the bundle route exactly as it does an
# ordinary teardown, but any open captain-held row naming the bundle and every
# recorded tip is the call, because a record-less copy has no row of its own.
test_by_path_removes_a_bundle_held_copy_only_when_the_captains_call_is_filed() {
  local case_dir rc command head tips tip stored
  make_by_path_case by-path-bundle
  case_dir=$BP_CASE
  by_path_commit "$BP_COPY"
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  head=$BP_HEAD
  # A second unpublished tip the bundle also records, so a call naming only some of the recorded tips can be told apart.
  git -C "$BP_COPY" update-ref refs/heads/fm/second "$(git -C "$BP_COPY" commit-tree 'HEAD^{tree}' -p origin/main -m 'second unpublished tip')"
  by_path_record_bundle "$case_dir" "$BP_COPY" rec-1 "$case_dir/bundles/work.bundle" --all || fail 'cannot create the bundle fixture'
  tips=$(cut -f3 "$case_dir/data/rec-1/preservation-bundles.tsv")
  [ "$(printf '%s\n' "$tips" | wc -w | tr -d ' ')" -ge 2 ] || fail "by-path-bundle: the fixture does not record at least two tips: $tips"
  by_path_seed_backlog "$case_dir"
  # An open captain-held row that names the bundle but only one recorded tip is not the call.
  run_captain_hold "$case_dir" hold partial-call --owner captain --title 'partial call' --repo project \
    --reason "Land or drop work: preserved in bundle $case_dir/bundles/work.bundle, recorded tip ${tips%% *}." >/dev/null \
    || fail 'cannot file the partial call'
  rc=0
  run_by_path "$case_dir" "$BP_COPY" --record-id rec-1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-bundle: a row naming only one recorded tip must not count as the call: $(cat "$case_dir/stderr")"
  assert_grep 'bundle preservation unavailable' "$case_dir/stderr" 'by-path-bundle: the partial row did not refuse on the bundle route'
  by_path_assert_untouched "$case_dir" by-path-bundle-partial
  cp "$case_dir/data/backlog.md" "$case_dir/backlog.before"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" --record-id rec-1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-bundle: a verified bundle with no captain's call must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'bundle preservation unavailable' "$case_dir/stderr" 'by-path-bundle: the refusal does not name the bundle route'
  assert_grep 'is not removed' "$case_dir/stderr" 'by-path-bundle: no named reason'
  by_path_assert_untouched "$case_dir" by-path-bundle-red
  cmp -s "$case_dir/backlog.before" "$case_dir/data/backlog.md" || fail 'by-path-bundle: the refused run changed the backlog'
  command=$(sed -n 's/^File the land-or-drop call as its row, then run the same teardown --copy command again: //p' "$case_dir/stderr")
  [ -n "$command" ] || fail "by-path-bundle: no hold command was printed: $(cat "$case_dir/stderr")"
  [[ "$command" == 'bin/fm-captain-hold.sh hold rec-1 --title '* ]] || fail "by-path-bundle: the command holds the wrong row: $command"
  (
    cd "$ROOT"
    FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
      FM_CONFIG_OVERRIDE="$case_dir/config" PATH="$case_dir/fakebin:$PATH" eval "$command"
  ) > "$case_dir/hold.out" 2>&1 || fail "by-path-bundle: the printed command failed: $command: $(cat "$case_dir/hold.out")"
  decoded_backlog "$case_dir" > "$case_dir/backlog.decoded" || fail 'by-path-bundle: cannot decode the hold reason'
  for tip in $tips; do
    assert_grep "$tip" "$case_dir/backlog.decoded" "by-path-bundle: the call does not name recorded tip $tip"
  done
  rc=0
  run_by_path "$case_dir" "$BP_COPY" --record-id rec-1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-bundle: the filed call must let the run pass: $(cat "$case_dir/stderr")"
  assert_absent "$BP_COPY" 'by-path-bundle: the bundle-held copy was not removed'
  by_path_registered "$BP_CLONE" "$BP_COPY" && fail 'by-path-bundle: the removed copy is still registered'
  assert_equals "-C $BP_CLONE worktree remove $BP_COPY" "$(cat "$case_dir/git-remove.log")" 'by-path-bundle: git worktree remove did not run exactly once for the exact copy'
  assert_grep "land-or-drop call for bundle $case_dir/bundles/work.bundle is held on task rec-1" "$case_dir/stderr" 'by-path-bundle: the call was not named'
  stored="$case_dir/data/rec-1/preserved-bundles/$(cut -f2 "$case_dir/data/rec-1/preservation-bundles.tsv").bundle"
  assert_present "$stored" 'by-path-bundle: the bundle was not stored in data'
  git -C "$case_dir/project" fetch -q "$stored" "$head:refs/heads/recovered" || fail 'by-path-bundle: the stored bundle does not restore the copy'
  assert_equals "$head" "$(git -C "$case_dir/project" rev-parse refs/heads/recovered)" 'by-path-bundle: the restored tip differs'
  assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" 'by-path-bundle: not exactly one audit record'
  assert_equals rec-1 "$(cut -f2 "$case_dir/data/record-less-copy-removals.log")" 'by-path-bundle: the audit record lost the record id'
  assert_equals "$(printf '%s\t%s' "$head" "bundle $stored")" "$(cut -f5-6 "$case_dir/data/record-less-copy-removals.log")" 'by-path-bundle: the audit record does not name the HEAD and proof'
  assert_equals 1 "$(printf '%s\n' "$(tasks-axi show rec-1 --full --file "$case_dir/data/backlog.md")" | grep -Ec '^  hold_kind: *captain$')" \
    'by-path-bundle: the captain call did not stay open and held'
  pass 'teardown --copy removes a bundle-held copy only once an open captain-held row names the bundle and every tip'
}
test_by_path_default_record_id_is_derived_from_the_path_and_printed_in_a_refusal() {
  local case_dir rc id expected
  make_by_path_case by-path-default-id
  case_dir=$BP_CASE
  by_path_commit "$BP_COPY"
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  expected="copy-$(printf '%s' "$BP_COPY" | shasum -a 256 | cut -c1-16)"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-default-id: an unlanded copy with no bundle must refuse: $(cat "$case_dir/stderr")"
  assert_grep "$case_dir/data/$expected/preservation-bundles.tsv" "$case_dir/stderr" 'by-path-default-id: the refusal does not name the derived record'
  id=$(sed -n 's|.* in '"$case_dir"'/data/\(copy-[0-9a-f]*\)/preservation-bundles.tsv.*|\1|p' "$case_dir/stderr" | head -1)
  assert_equals "$expected" "$id" 'by-path-default-id: the printed id is not the one derived from the canonical path'
  assert_grep 'run the same teardown --copy command again' "$case_dir/stderr" 'by-path-default-id: the hint names ordinary teardown'
  by_path_assert_untouched "$case_dir" by-path-default-id
  pass 'the default bundle record id is derived from the canonical copy path and printed in the refusal'
}
# TR2: each refusal names its reason and leaves the copy exactly as it was, with a
# provider stand-in that would succeed.
test_by_path_refuses_unlanded_commits_with_no_verified_bundle() {
  local case_dir rc
  make_by_path_case by-path-unlanded
  case_dir=$BP_CASE
  by_path_commit "$BP_COPY"
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-unlanded: unlanded commits with no bundle must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'rule=copy-landed' "$case_dir/stderr" 'by-path-unlanded: the refusal does not name the landing rule'
  assert_grep 'is not proved landed' "$case_dir/stderr" 'by-path-unlanded: no named reason'
  assert_grep 'missing preservation record' "$case_dir/stderr" 'by-path-unlanded: the bundle route was not tried'
  by_path_assert_untouched "$case_dir" by-path-unlanded
  assert_present "$BP_COPY/work.txt" 'by-path-unlanded: the unlanded work was lost'
  pass 'teardown --copy refuses unlanded commits that no verified bundle holds'
}
test_by_path_refuses_a_dirty_or_untracked_tree() {
  local case_dir rc shape
  for shape in tracked untracked ignored; do
    make_by_path_case "by-path-dirty-$shape"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    case "$shape" in
      tracked)
        # The tracked file is committed and pushed, so the only thing that holds the copy is the edit.
        printf 'base\n' > "$BP_COPY/tracked.txt"
        git -C "$BP_COPY" add tracked.txt
        git -C "$BP_COPY" commit -qm 'tracked file'
        git -C "$BP_COPY" push -q origin fm/stray
        git -C "$case_dir/project" fetch -q origin
        BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
        printf 'edited\n' >> "$BP_COPY/tracked.txt"
        ;;
      untracked) printf 'new\n' > "$BP_COPY/untracked.txt" ;;
      ignored)
        printf 'secret.txt\n' >> "$(git -C "$BP_COPY" rev-parse --path-format=absolute --git-path info/exclude)"
        printf 'only here\n' > "$BP_COPY/secret.txt"
        ;;
    esac
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-dirty-$shape: the copy must refuse: $(cat "$case_dir/stderr")"
    case "$shape" in
      ignored) assert_grep 'rule=copy-ignored-files' "$case_dir/stderr" "by-path-dirty-$shape: no named rule"
               assert_grep 'secret.txt' "$case_dir/stderr" "by-path-dirty-$shape: the refusal does not name the file" ;;
      *) assert_grep 'uncommitted or untracked-unignored changes' "$case_dir/stderr" "by-path-dirty-$shape: no named reason" ;;
    esac
    by_path_assert_untouched "$case_dir" "by-path-dirty-$shape"
  done
  pass 'teardown --copy refuses tracked edits, untracked files and ignored files that exist nowhere else'
}
test_by_path_refuses_a_copy_a_process_holds() {
  local case_dir rc shape pid
  for shape in cwd open-file; do
    make_by_path_case "by-path-process-$shape"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    if [ "$shape" = cwd ]; then
      teardown_fixture_start "$BP_COPY" KILL sleep 300
      pid=$TEARDOWN_FIXTURE_PID
      by_path_wait_holder "$pid" "$BP_COPY"
    else
      # The copy's own .git file is no change to the tree, so only the open handle holds the copy.
      # shellcheck disable=SC2016 # The child bash expands its own "$1".
      teardown_fixture_start "$case_dir" KILL bash -c 'exec 3< "$1"; exec sleep 300' bash "$BP_COPY/.git"
      pid=$TEARDOWN_FIXTURE_PID
      by_path_wait_holder "$pid" "$BP_COPY/.git"
    fi
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-process-$shape: a held copy must refuse: $(cat "$case_dir/stderr")"
    assert_grep "is in use: process $pid " "$case_dir/stderr" "by-path-process-$shape: the refusal does not name the process"
    by_path_assert_untouched "$case_dir" "by-path-process-$shape"
    kill -0 "$pid" 2>/dev/null || fail "by-path-process-$shape: the run signalled the holder"
    teardown_fixture_stop "$pid"
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "by-path-process-$shape: the copy must go once the process is gone: $(cat "$case_dir/stderr")"
    assert_absent "$BP_COPY" "by-path-process-$shape: the idle copy was not removed"
  done
  pass 'teardown --copy refuses a copy that is a process'"'"'s cwd or holds an open file, never signals it, and removes the copy once it is idle'
}
test_by_path_refuses_a_path_that_is_not_a_registered_nested_worktree() {
  local case_dir rc label target
  make_by_path_case by-path-outside
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  mkdir -p "$case_dir/elsewhere" "$BP_CLONE/.claude/worktrees/plain-dir"
  git init -q "$case_dir/other-project"
  git -C "$case_dir/other-project" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  mkdir -p "$case_dir/other-project/.claude/worktrees"
  git -C "$case_dir/other-project" worktree add -q -b other "$case_dir/other-project/.claude/worktrees/foreign"
  for label in clone elsewhere unregistered-dir other-home-project outside-the-clone; do
    case "$label" in
      clone) target=$BP_CLONE ;;
      elsewhere) target=$case_dir/elsewhere ;;
      unregistered-dir) target=$BP_CLONE/.claude/worktrees/plain-dir ;;
      other-home-project) target=$case_dir/other-project/.claude/worktrees/foreign ;;
      outside-the-clone) target=$case_dir/wt ;;
    esac
    rc=0
    run_by_path "$case_dir" "$target" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-outside-$label: must refuse: $(cat "$case_dir/stderr")"
    assert_grep 'is not a worktree registered strictly inside a project clone of this home' "$case_dir/stderr" "by-path-outside-$label: no named reason"
    assert_present "$target" "by-path-outside-$label: the path was touched"
  done
  by_path_assert_untouched "$case_dir" by-path-outside
  assert_present "$case_dir/other-project/.claude/worktrees/foreign" 'by-path-outside: another project'"'"'s copy was touched'
  rc=0
  run_by_path "$case_dir" "relative/path" > /dev/null 2> "$case_dir/stderr" || rc=$?
  expect_code 2 "$rc" 'by-path-outside: a relative path is an invalid request'
  ln -s "$BP_COPY" "$case_dir/link-to-copy"
  rc=0
  run_by_path "$case_dir" "$case_dir/link-to-copy" > /dev/null 2> "$case_dir/stderr" || rc=$?
  expect_code 2 "$rc" 'by-path-outside: a symbolic link is an invalid request'
  assert_grep 'is a symbolic link' "$case_dir/stderr" 'by-path-outside: no named reason for a link'
  by_path_assert_untouched "$case_dir" by-path-outside-final
  pass 'teardown --copy refuses a slot or clone itself, an unregistered directory, another project'"'"'s copy, a copy outside the clone, a relative path and a link'
}
test_by_path_refuses_a_path_a_live_record_names() {
  local case_dir rc field
  for field in worktree prior_worktree home; do
    make_by_path_case "by-path-record-$field"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    fm_write_meta "$case_dir/state/task-x1.meta" \
      "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" "$field=$BP_COPY" \
      "project=$case_dir/project" "kind=ship" "mode=no-mistakes" "spawn_gen=by-path-test"
    cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-record-$field: a live record must keep the copy out of this mode: $(cat "$case_dir/stderr")"
    assert_grep 'rule=active-record-owner' "$case_dir/stderr" "by-path-record-$field: no named rule"
    assert_grep "task task-x1's active record names it as its $field" "$case_dir/stderr" "by-path-record-$field: no named reason"
    cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" || fail "by-path-record-$field: the record changed"
    by_path_assert_untouched "$case_dir" "by-path-record-$field"
  done
  make_by_path_case by-path-record-id
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  fm_write_meta "$case_dir/state/task-x1.meta" "window=firstmate:fm-task-x1" "kind=ship" "spawn_gen=by-path-test"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" --record-id task-x1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 2 "$rc" 'by-path-record-id: a live task id must not serve as a bundle record id'
  assert_grep 'names a live task record' "$case_dir/stderr" 'by-path-record-id: no named reason'
  by_path_assert_untouched "$case_dir" by-path-record-id
  pass 'teardown --copy refuses a copy a live task record names, and a record id that is a live task'
}
test_by_path_refuses_a_slot_claimed_by_another_live_task_and_passes_a_stale_claim() {
  local case_dir rc
  make_by_path_case by-path-claim slot
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  printf 'task=other-task\nhome=%s\n' "$BP_HOME" > "$case_dir/pool/1/.fm-slot-owner"
  fm_write_meta "$case_dir/state/other-task.meta" "window=firstmate:fm-other-task" "kind=ship" "spawn_gen=by-path-test"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-claim: a slot claimed by a live task must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'is claimed by task other-task, whose record is live' "$case_dir/stderr" 'by-path-claim: no named reason'
  by_path_assert_untouched "$case_dir" by-path-claim
  printf 'garbage with no task line\n' > "$case_dir/pool/1/.fm-slot-owner"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'by-path-claim: an unreadable claim must refuse'
  assert_grep 'cannot be read, so who the slot belongs to is unknown' "$case_dir/stderr" 'by-path-claim: no named reason for an unreadable claim'
  by_path_assert_untouched "$case_dir" by-path-claim-unreadable
  printf 'task=gone-task\nhome=%s\n' "$BP_HOME" > "$case_dir/pool/1/.fm-slot-owner"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-claim: a stale claim names no live task and must not block: $(cat "$case_dir/stderr")"
  assert_absent "$BP_COPY" 'by-path-claim: the copy was not removed'
  assert_present "$case_dir/pool/1/.fm-slot-owner" 'by-path-claim: the slot claim was dropped'
  pass 'teardown --copy refuses a pool slot claimed by a live task or by an unreadable claim, and removes the copy under a stale claim without touching it'
}
test_by_path_refuses_a_bundle_that_fails_verification() {
  local case_dir rc shape
  for shape in changed-bytes missing-tip; do
    make_by_path_case "by-path-badbundle-$shape"
    case_dir=$BP_CASE
    by_path_commit "$BP_COPY"
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    by_path_record_bundle "$case_dir" "$BP_COPY" rec-1 "$case_dir/bundles/work.bundle" --all || fail 'cannot create the bundle fixture'
    by_path_seed_backlog "$case_dir"
    run_captain_hold "$case_dir" hold rec-1 --owner captain --title 'bundle call' --repo project \
      --reason "Land or drop the unlanded commits of rec-1: preserved in bundle $case_dir/bundles/work.bundle, recorded tips $(cut -f3 "$case_dir/data/rec-1/preservation-bundles.tsv")." >/dev/null \
      || fail 'cannot file the captain call'
    case "$shape" in
      changed-bytes) printf 'x' >> "$case_dir/bundles/work.bundle" ;;
      missing-tip)
        printf 'more work\n' > "$BP_COPY/more.txt"
        git -C "$BP_COPY" add more.txt
        git -C "$BP_COPY" commit -qm 'a commit the bundle never saw'
        BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
        ;;
    esac
    rc=0
    run_by_path "$case_dir" "$BP_COPY" --record-id rec-1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-badbundle-$shape: a bundle that fails verification must refuse: $(cat "$case_dir/stderr")"
    case "$shape" in
      changed-bytes) assert_grep 'sha256 does not match record' "$case_dir/stderr" "by-path-badbundle-$shape: no named reason" ;;
      missing-tip) assert_grep 'bundle does not list unlanded tip' "$case_dir/stderr" "by-path-badbundle-$shape: no named reason" ;;
    esac
    by_path_assert_untouched "$case_dir" "by-path-badbundle-$shape"
  done
  pass 'teardown --copy refuses a recorded bundle whose bytes changed or that lacks a tip the copy holds'
}
test_by_path_takes_no_force() {
  local case_dir rc flag
  make_by_path_case by-path-force
  case_dir=$BP_CASE
  by_path_commit "$BP_COPY"
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  printf 'words\n' > "$case_dir/words.txt"
  for flag in --force --legacy-record '--drop-file '"$case_dir/words.txt"; do
    rc=0
    # shellcheck disable=SC2086 # The flag and its operand are separate words.
    run_by_path "$case_dir" "$BP_COPY" $flag > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 2 "$rc" "by-path-force: $flag is an invalid request here: $(cat "$case_dir/stderr")"
    assert_grep "teardown --copy takes no ${flag%% *}" "$case_dir/stderr" "by-path-force: $flag has no named reason"
    by_path_assert_untouched "$case_dir" "by-path-force$flag"
  done
  rc=0
  run_by_path "$case_dir" "$BP_COPY" --no-such-flag > /dev/null 2> "$case_dir/stderr" || rc=$?
  expect_code 2 "$rc" 'by-path-force: an unknown flag is an invalid request'
  rc=0
  FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/code-root" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" PATH="$case_dir/fakebin:$PATH" "$TEARDOWN" --copy > /dev/null 2> "$case_dir/stderr" || rc=$?
  expect_code 2 "$rc" 'by-path-force: --copy with no path is an invalid request'
  by_path_assert_untouched "$case_dir" by-path-force-final
  pass 'teardown --copy takes no --force, --drop-file or --legacy-record and refuses them by name before reading anything'
}
test_by_path_refuses_a_copy_holding_another_worktree_or_a_foreign_lock() {
  local case_dir rc
  make_by_path_case by-path-inner
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  mkdir -p "$BP_COPY/.claude/worktrees"
  git -C "$case_dir/project" worktree add -q -b fm/inner "$BP_COPY/.claude/worktrees/inner" main
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-inner: a copy holding another worktree must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'holds registered worktree' "$case_dir/stderr" 'by-path-inner: no named reason'
  by_path_assert_untouched "$case_dir" by-path-inner
  assert_present "$BP_COPY/.claude/worktrees/inner" 'by-path-inner: the inner worktree was removed'
  git -C "$case_dir/project" worktree remove "$BP_COPY/.claude/worktrees/inner"
  git -C "$BP_CLONE" worktree lock --reason 'held by hand' "$BP_COPY"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-inner: a copy locked by something other than Vernant must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'rule=creation-lock-owner' "$case_dir/stderr" 'by-path-inner: no named lock rule'
  by_path_assert_untouched "$case_dir" by-path-lock
  pass 'teardown --copy refuses a copy that holds another registered worktree or carries a lock that is not Vernant'"'"'s'
}
# TR3: a rerun converges, says what it found, and removes nothing it did not prove.
test_by_path_rerun_after_a_crash_converges() {
  local case_dir rc head
  make_by_path_case by-path-rerun
  case_dir=$BP_CASE
  head=$(git -C "$BP_COPY" rev-parse HEAD)
  BP_HEAD=$head
  # A removal that fails after the audit record was written: the copy is still there.
  cat > "$case_dir/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in *" worktree remove "*) echo 'fatal: simulated crash during removal' >&2; exit 1 ;; esac
exec "$REAL_GIT_FOR_TEST" "\$@"
SH
  chmod +x "$case_dir/fakebin/git"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-rerun: the failed removal must refuse: $(cat "$case_dir/stderr")"
  assert_present "$BP_COPY" 'by-path-rerun: the copy went despite the failed removal'
  assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" 'by-path-rerun: the audit record was not written before the removal'
  by_path_git_logging "$case_dir"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-rerun: the rerun must converge: $(cat "$case_dir/stderr")"
  assert_absent "$BP_COPY" 'by-path-rerun: the rerun did not remove the copy'
  assert_equals "-C $BP_CLONE worktree remove $BP_COPY" "$(cat "$case_dir/git-remove.log")" 'by-path-rerun: the rerun did not remove the exact copy exactly once'
  assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" 'by-path-rerun: the rerun wrote a second audit record'
  assert_grep 'audit record for this copy and HEAD is already in' "$case_dir/stderr" 'by-path-rerun: the rerun did not say it found the audit record'
  # The copy is gone and nothing registers it: the audit record says what happened.
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-rerun: a rerun of a finished removal must say so: $(cat "$case_dir/stderr")"
  assert_grep 'is already gone, and this run removed nothing' "$case_dir/stderr" 'by-path-rerun: no finished-removal message'
  assert_grep "for HEAD $head" "$case_dir/stderr" 'by-path-rerun: the message does not name the audited HEAD'
  assert_present "$BP_CLONE/.git" 'by-path-rerun: the clone was touched'
  # A gone path no audit record names is refused, not reported as done.
  rc=0
  run_by_path "$case_dir" "$BP_CLONE/.claude/worktrees/never-existed" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'by-path-rerun: a path that never existed must refuse'
  assert_grep 'no audit record' "$case_dir/stderr" 'by-path-rerun: no named reason for an unknown missing path'
  # A directory removed behind git's back leaves a stale registration: never pruned here.
  git -C "$case_dir/project" worktree add -q -b fm/stale "$BP_CLONE/.claude/worktrees/stale" main
  rm -rf "$BP_CLONE/.claude/worktrees/stale"
  rc=0
  run_by_path "$case_dir" "$BP_CLONE/.claude/worktrees/stale" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'by-path-rerun: a stale registration must refuse'
  assert_grep 'worktree prune' "$case_dir/stderr" 'by-path-rerun: the stale registration refusal does not name the repair'
  git -C "$BP_CLONE" worktree list --porcelain | grep -Fq "stale" || fail 'by-path-rerun: the stale registration was pruned'
  pass 'a teardown --copy rerun converges after a crash, never prunes, and says what it found for a copy already gone'
}
test_by_path_two_simultaneous_runs_on_one_copy_let_one_proceed() {
  local case_dir rc pid i
  make_by_path_case by-path-twice
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  # The first run stalls in its process scan, holding the lock on the path.
  cat > "$case_dir/fakebin/lsof" <<SH
#!/usr/bin/env bash
if [ ! -e "$case_dir/lsof-ran" ]; then
  : > "$case_dir/lsof-ran"
  while [ ! -e "$case_dir/lsof-release" ]; do sleep 0.05; done
fi
exec "$REAL_LSOF_FOR_TEST" "\$@"
SH
  chmod +x "$case_dir/fakebin/lsof"
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/first.out" 2> "$case_dir/first.err" &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- test -e "$case_dir/lsof-ran" || { kill "$pid" 2>/dev/null; fail 'by-path-twice: the first run never reached its process scan'; }
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/second.out" 2> "$case_dir/second.err" || rc=$?
  expect_code 1 "$rc" "by-path-twice: the second run must refuse: $(cat "$case_dir/second.err")"
  assert_grep 'another teardown --copy run holds' "$case_dir/second.err" 'by-path-twice: no named reason'
  assert_present "$BP_COPY" 'by-path-twice: the refused second run removed the copy'
  assert_absent "$case_dir/data/record-less-copy-removals.log" 'by-path-twice: the refused second run wrote an audit record'
  : > "$case_dir/lsof-release"
  rc=0
  wait "$pid" || rc=$?
  expect_code 0 "$rc" "by-path-twice: the first run must finish: $(cat "$case_dir/first.err")"
  assert_absent "$BP_COPY" 'by-path-twice: the first run did not remove the copy'
  assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" 'by-path-twice: not exactly one audit record'
  pass 'two simultaneous teardown --copy runs on one copy: one proceeds, the other refuses and changes nothing'
}
# TR4: the by-path entry never changes what an ordinary teardown does for a task id.
test_by_path_entry_leaves_ordinary_teardown_of_a_missing_record_unchanged() {
  local case_dir rc
  make_by_path_case by-path-ordinary
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  rc=0
  FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/code-root" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" PATH="$case_dir/fakebin:$PATH" "$TEARDOWN" no-such-task > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-ordinary: an id with no record still refuses: $(cat "$case_dir/stderr")"
  assert_grep 'error: teardown refused:' "$case_dir/stderr" 'by-path-ordinary: the old record error changed'
  assert_grep 'task record' "$case_dir/stderr" 'by-path-ordinary: the old record error no longer names the record'
  by_path_assert_untouched "$case_dir" by-path-ordinary
  pass 'an ordinary teardown of an id with no record still refuses with the old record error'
}
# A copy in a clone whose own HEAD holds an unpublished commit: only the copy's tips need the
# bundle, because the clone is neither returned nor swept.
test_by_path_bundle_covers_the_copy_not_the_clones_own_head() {
  local case_dir rc
  make_by_path_case by-path-clone-head
  case_dir=$BP_CASE
  git -C "$case_dir/project" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'unpublished work on the clone itself'
  by_path_commit "$BP_COPY"
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  by_path_record_bundle "$case_dir" "$BP_COPY" rec-1 "$case_dir/bundles/work.bundle" HEAD || fail 'cannot create the bundle fixture'
  by_path_seed_backlog "$case_dir"
  run_captain_hold "$case_dir" hold rec-1 --owner captain --title 'bundle call' --repo project \
    --reason "Land or drop the unlanded commits of rec-1: preserved in bundle $case_dir/bundles/work.bundle, recorded tips $(cut -f3 "$case_dir/data/rec-1/preservation-bundles.tsv")." >/dev/null \
    || fail 'cannot file the captain call'
  rc=0
  run_by_path "$case_dir" "$BP_COPY" --record-id rec-1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-clone-head: the clone's own unpublished HEAD must not be required in the bundle: $(cat "$case_dir/stderr")"
  assert_absent "$BP_COPY" 'by-path-clone-head: the copy was not removed'
  assert_equals "$(git -C "$case_dir/project" rev-parse HEAD)" "$(git -C "$BP_CLONE" rev-parse HEAD)" 'by-path-clone-head: the clone moved'
  pass 'teardown --copy needs a bundle for the copy'"'"'s own tips only, not for the HEAD of the clone that registers it'
}
test_by_path_releases_a_vernant_locked_copy_through_the_closeout_driver() {
  local shape case_dir rc
  for shape in project slot; do
    make_by_path_case "by-path-vernant-$shape" "$shape"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    by_path_vernant_driver "$case_dir"
    dead_launcher_pid
    by_path_locked "$case_dir" "$FOREIGN_DEAD_PID"
    rc=0
    FM_TEARDOWN_VERNANT_PYTHON="$case_dir/vernant-python" run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "by-path-vernant-$shape: a landed copy whose launcher is dead goes through the driver: $(cat "$case_dir/stderr")"
    assert_absent "$BP_COPY" "by-path-vernant-$shape: the locked copy was not removed"
    by_path_registered "$BP_CLONE" "$BP_COPY" && fail "by-path-vernant-$shape: the copy is still registered"
    assert_equals 1 "$(wc -l < "$case_dir/closeout.log" | tr -d ' ')" "by-path-vernant-$shape: the driver did not run exactly once"
    assert_equals "$BP_CLONE|--cleanup-worktree $BP_COPY --execute-cleanup" "$(cat "$case_dir/closeout.log")" "by-path-vernant-$shape: the driver ran with other arguments or from another directory"
    assert_present "$case_dir/closeout-plan.log" "by-path-vernant-$shape: the driver was not asked for its plan first"
    assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" "by-path-vernant-$shape: not exactly one audit record"
    assert_absent "$case_dir/treehouse.log" "by-path-vernant-$shape: a slot return was attempted"
  done
  pass 'teardown --copy hands a Vernant-locked copy to the closeout driver once, plan first, from its clone, and removes it'
}
test_by_path_leaves_a_vernant_locked_copy_with_a_live_launcher_or_a_refused_plan() {
  local shape case_dir rc pid
  for shape in live-launcher refused-plan no-driver; do
    make_by_path_case "by-path-vernant-$shape"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    by_path_vernant_driver "$case_dir"
    if [ "$shape" = live-launcher ]; then
      teardown_fixture_start "$case_dir" KILL sleep 300
      pid=$TEARDOWN_FIXTURE_PID
      sleep 1
      by_path_locked "$case_dir" "$pid"
    else
      dead_launcher_pid
      by_path_locked "$case_dir" "$FOREIGN_DEAD_PID"
    fi
    [ "$shape" != no-driver ] || rm -rf "$BP_CLONE/scripts"
    rc=0
    FM_STUB_PLAN=$([ "$shape" = refused-plan ] && echo refuse || echo ok) \
      FM_TEARDOWN_VERNANT_PYTHON="$case_dir/vernant-python" run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-vernant-$shape: must refuse: $(cat "$case_dir/stderr")"
    case "$shape" in
      live-launcher) assert_grep 'rule=lock-launcher-owner' "$case_dir/stderr" "by-path-vernant-$shape: no named rule"
                     kill -0 "$pid" 2>/dev/null || fail "by-path-vernant-$shape: the run signalled the launcher" ;;
      refused-plan) assert_grep "closeout driver would not release it" "$case_dir/stderr" "by-path-vernant-$shape: no named reason" ;;
      no-driver) assert_grep 'is not available, so it cannot be released' "$case_dir/stderr" "by-path-vernant-$shape: no named reason" ;;
    esac
    by_path_assert_untouched "$case_dir" "by-path-vernant-$shape"
    assert_absent "$case_dir/closeout.log" "by-path-vernant-$shape: the driver executed a release"
    git -C "$case_dir/project" worktree list --porcelain | grep -A4 -F "worktree $BP_COPY" | grep -q '^locked' \
      || fail "by-path-vernant-$shape: the copy is no longer locked"
  done
  pass 'teardown --copy leaves a Vernant-locked copy untouched when its launcher is live, the driver refuses its plan or the driver is missing'
}
# Only a proven absence counts as a launcher gone: a ps that was refused, failed or said something
# other than "no such process" about a live launcher leaves the Vernant-locked copy where it is, and
# the same copy with a launcher ps proves absent is still released. A refused ps is never settled by a
# table read made under the same restriction (refused-hidden: the launcher is alive but the table the
# confined reader sees leaves it out), because such a table is only part of the table.
test_by_path_keeps_a_copy_whose_launcher_ps_cannot_prove_gone_and_releases_one_it_proves_gone() {
  local shape case_dir rc pid
  for shape in refused refused-hidden error diagnostic absent; do
    make_by_path_case "by-path-launcher-ps-$shape"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    by_path_vernant_driver "$case_dir"
    if [ "$shape" = absent ]; then
      dead_launcher_pid
      pid=$FOREIGN_DEAD_PID
    else
      teardown_fixture_start "$case_dir" KILL sleep 300
      pid=$TEARDOWN_FIXTURE_PID
    fi
    by_path_fake_launcher_ps "$case_dir" "$pid" "${shape%-hidden}"
    if [ "$shape" = refused-hidden ]; then
      by_path_serve_partial_table "$case_dir"
      by_path_assert_partial_table "$case_dir" "$pid" "by-path-launcher-ps-$shape"
    fi
    by_path_locked "$case_dir" "$pid"
    rc=0
    FM_TEARDOWN_VERNANT_PYTHON="$case_dir/vernant-python" run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$shape" = absent ]; then
      expect_code 0 "$rc" "by-path-launcher-ps-$shape: a launcher ps proves absent must not keep the copy: $(cat "$case_dir/stderr")"
      assert_absent "$BP_COPY" "by-path-launcher-ps-$shape: the copy was not removed"
      assert_equals 1 "$(wc -l < "$case_dir/closeout.log" | tr -d ' ')" "by-path-launcher-ps-$shape: the driver did not run exactly once"
    else
      expect_code 1 "$rc" "by-path-launcher-ps-$shape: a live launcher ps cannot prove gone must keep the copy: $(cat "$case_dir/stderr")"
      assert_grep 'rule=lock-launcher-owner' "$case_dir/stderr" "by-path-launcher-ps-$shape: no named rule"
      assert_grep "ps could not show that it is gone, so the copy is kept: run this teardown again where ps can answer for pid $pid; end that process only after you confirm pid $pid is the launcher named by the lock (a pid can be reused)" "$case_dir/stderr" "by-path-launcher-ps-$shape: the refusal does not name the next step"
      kill -0 "$pid" 2>/dev/null || fail "by-path-launcher-ps-$shape: the launcher is gone"
      by_path_assert_untouched "$case_dir" "by-path-launcher-ps-$shape"
      assert_absent "$case_dir/closeout.log" "by-path-launcher-ps-$shape: the driver executed a release"
      git -C "$case_dir/project" worktree list --porcelain | grep -A4 -F "worktree $BP_COPY" | grep -q '^locked' \
        || fail "by-path-launcher-ps-$shape: the copy is no longer locked"
    fi
  done
  pass 'teardown --copy keeps a Vernant-locked copy when ps cannot prove its launcher gone, even when a confined table read cannot see it, and releases it when ps proves the launcher absent'
}
# A pool slot's owner claim names a task id. A by-path run is no task, but its bundle record id is
# operator-chosen, so a claim that names that very id is no proof the slot is this run's: the id is
# resolved against the live task records of every local home, and only a claim with no live record
# is stale.
test_by_path_resolves_a_slot_claim_naming_the_record_id_in_every_local_home() {
  local shape case_dir rc mate
  for shape in live-record-in-another-home no-record; do
    make_by_path_case "by-path-claim-id-$shape" slot
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    mate=$case_dir/mate-home
    mkdir -p "$mate/state" "$mate/data" "$BP_HOME/data"
    printf -- '- mate-x - fixture scope (home: %s; scope: fixture; projects: project; added 2026-11-25)\n' "$mate" > "$BP_HOME/data/secondmates.md"
    printf 'task=shared-id\nhome=%s\n' "$mate" > "$case_dir/pool/1/.fm-slot-owner"
    if [ "$shape" = live-record-in-another-home ]; then
      fm_write_meta "$mate/state/shared-id.meta" "window=firstmate:fm-shared-id" "kind=ship" "spawn_gen=by-path-test"
    fi
    rc=0
    run_by_path "$case_dir" "$BP_COPY" --record-id shared-id > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$shape" = live-record-in-another-home ]; then
      expect_code 1 "$rc" "by-path-claim-id-$shape: a claim naming a live task of another home must refuse: $(cat "$case_dir/stderr")"
      assert_grep 'is claimed by task shared-id, whose record is live' "$case_dir/stderr" "by-path-claim-id-$shape: no named reason"
      by_path_assert_untouched "$case_dir" "by-path-claim-id-$shape"
    else
      expect_code 0 "$rc" "by-path-claim-id-$shape: a claim naming no live task is stale and must not block: $(cat "$case_dir/stderr")"
      assert_absent "$BP_COPY" "by-path-claim-id-$shape: the copy was not removed"
      assert_present "$case_dir/pool/1/.fm-slot-owner" "by-path-claim-id-$shape: the slot claim was dropped"
    fi
  done
  pass 'teardown --copy resolves a slot claim that names its own record id against the live records of every local home, and passes it only when no home holds one'
}
# A registration list that cannot be read is not an empty one: a present copy is refused for it.
test_by_path_refuses_a_present_copy_when_a_registration_list_cannot_be_read() {
  local case_dir rc
  make_by_path_case by-path-unreadable-list-present
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  by_path_git_unreadable_list "$case_dir"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-unreadable-list-present: a present copy whose clone list cannot be read must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'could not be read' "$case_dir/stderr" 'by-path-unreadable-list-present: the refusal does not say the list could not be read'
  by_path_assert_untouched "$case_dir" by-path-unreadable-list-present
  by_path_git_logging "$case_dir"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-unreadable-list-present: with a readable list the same copy goes: $(cat "$case_dir/stderr")"
  assert_absent "$BP_COPY" 'by-path-unreadable-list-present: the copy was not removed'
  pass 'teardown --copy refuses a present copy when a clone registration list cannot be read, and removes it when the list reads'
}
# A gone copy with an audit line is reported done only when every registration list could be read: a
# list that cannot be read may hide a clone that still registers it.
test_by_path_refuses_a_gone_copy_when_a_registration_list_cannot_be_read() {
  local case_dir rc
  make_by_path_case by-path-unreadable-list-gone
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-unreadable-list-gone: the removal that leaves the audit line must succeed: $(cat "$case_dir/stderr")"
  assert_absent "$BP_COPY" 'by-path-unreadable-list-gone: the copy was not removed'
  assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" 'by-path-unreadable-list-gone: not exactly one audit record'
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-unreadable-list-gone: with readable lists a finished removal is reported: $(cat "$case_dir/stderr")"
  assert_grep 'is already gone, and this run removed nothing' "$case_dir/stderr" 'by-path-unreadable-list-gone: no finished-removal message with readable lists'
  by_path_git_unreadable_list "$case_dir"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "by-path-unreadable-list-gone: a gone copy must not be reported done while a list cannot be read: $(cat "$case_dir/stderr")"
  assert_grep 'could not be read' "$case_dir/stderr" 'by-path-unreadable-list-gone: the refusal does not say the list could not be read'
  if grep -Fq 'already gone' "$case_dir/stderr"; then fail 'by-path-unreadable-list-gone: a gone copy was reported done'; fi
  assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" 'by-path-unreadable-list-gone: the refused rerun changed the audit record'
  pass 'teardown --copy does not report a gone copy done while a clone registration list cannot be read'
}
# git leaves out a registration it cannot read and still exits 0, so a list that comes back short is
# not proof that no clone registers a gone copy. The registration folder, one registration's folder
# and its gitdir file are each made unreadable with a real permission bit (git itself is not
# replaced): the gone copy is refused as "could not be read", never reported done, and the stale
# registration is left as it was. With every part readable the same fixture refuses for the stale
# registration and names the repair, which shows the unreadable part is what changed the answer.
test_by_path_does_not_report_a_gone_copy_done_while_a_registration_cannot_be_read() {
  local shape case_dir rc store entry obstacle mode
  [ "$(id -u)" != 0 ] || { pass 'skipped as root: a permission bit does not stop root'; return 0; }
  for shape in store-folder entry-folder gitdir-file; do
    make_by_path_case "by-path-store-$shape"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "by-path-store-$shape: the removal that leaves the audit line must succeed: $(cat "$case_dir/stderr")"
    assert_absent "$BP_COPY" "by-path-store-$shape: the copy was not removed"
    # The same path registered again and then removed behind git's back: a stale registration, for a
    # path the audit record names.
    git -C "$case_dir/project" worktree add -q -b "fm/stale-$shape" "$BP_COPY" main
    rm -rf "$BP_COPY"
    store=$BP_CLONE/.git/worktrees
    entry=
    for obstacle in "$store"/*; do
      [ "$(cat "$obstacle/gitdir" 2>/dev/null)" = "$BP_COPY/.git" ] && entry=${obstacle##*/}
    done
    [ -n "$entry" ] || fail "by-path-store-$shape: the stale registration is not in the fixture"
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-store-$shape: with every part readable the stale registration must refuse: $(cat "$case_dir/stderr")"
    assert_grep 'worktree prune' "$case_dir/stderr" "by-path-store-$shape: the readable control does not name the repair"
    case "$shape" in
      store-folder) obstacle=$store; mode=755 ;;
      entry-folder) obstacle=$store/$entry; mode=755 ;;
      gitdir-file) obstacle=$store/$entry/gitdir; mode=644 ;;
    esac
    chmod 000 "$obstacle"
    if [ "$shape" = gitdir-file ]; then
      if cat "$obstacle" >/dev/null 2>&1; then chmod "$mode" "$obstacle"; fail "by-path-store-$shape: the fixture does not make the gitdir file unreadable"; fi
    elif ls -A "$obstacle" >/dev/null 2>&1; then
      chmod "$mode" "$obstacle"; fail "by-path-store-$shape: the fixture does not make the folder unreadable"
    fi
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    chmod "$mode" "$obstacle"
    expect_code 1 "$rc" "by-path-store-$shape: a gone copy must not be reported done while a registration cannot be read: $(cat "$case_dir/stderr")"
    assert_grep 'could not be read' "$case_dir/stderr" "by-path-store-$shape: the refusal does not say the registration could not be read"
    if grep -Fq 'already gone' "$case_dir/stderr"; then fail "by-path-store-$shape: a gone copy was reported done"; fi
    git -C "$BP_CLONE" worktree list --porcelain | grep -Fqx "worktree $BP_COPY" || fail "by-path-store-$shape: the stale registration was pruned"
    assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" "by-path-store-$shape: the refused run changed the audit record"
    assert_equals 1 "$(wc -l < "$case_dir/git-remove.log" | tr -d ' ')" "by-path-store-$shape: the refused run called git worktree remove"
  done
  # A present copy whose registration cannot be read is refused for that, not for being unregistered.
  make_by_path_case by-path-store-present
  case_dir=$BP_CASE
  BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
  store=$BP_CLONE/.git/worktrees
  chmod 000 "$store"
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  chmod 755 "$store"
  expect_code 1 "$rc" "by-path-store-present: a present copy whose registration cannot be read must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'could not be read' "$case_dir/stderr" 'by-path-store-present: the refusal does not say the registration could not be read'
  by_path_assert_untouched "$case_dir" by-path-store-present
  rc=0
  run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "by-path-store-present: with the registration readable the same copy goes: $(cat "$case_dir/stderr")"
  assert_absent "$BP_COPY" 'by-path-store-present: the copy was not removed'
  pass 'teardown --copy treats a registration folder, registration or gitdir file it cannot read as a list it cannot read'
}

teardown_test_cases=(
test_by_path_removes_a_landed_record_less_copy
test_by_path_removes_a_bundle_held_copy_only_when_the_captains_call_is_filed
test_by_path_default_record_id_is_derived_from_the_path_and_printed_in_a_refusal
test_by_path_refuses_unlanded_commits_with_no_verified_bundle
test_by_path_refuses_a_dirty_or_untracked_tree
test_by_path_refuses_a_copy_a_process_holds
test_by_path_refuses_a_path_that_is_not_a_registered_nested_worktree
test_by_path_refuses_a_path_a_live_record_names
test_by_path_refuses_a_slot_claimed_by_another_live_task_and_passes_a_stale_claim
test_by_path_refuses_a_bundle_that_fails_verification
test_by_path_takes_no_force
test_by_path_refuses_a_copy_holding_another_worktree_or_a_foreign_lock
test_by_path_rerun_after_a_crash_converges
test_by_path_two_simultaneous_runs_on_one_copy_let_one_proceed
test_by_path_entry_leaves_ordinary_teardown_of_a_missing_record_unchanged
test_by_path_bundle_covers_the_copy_not_the_clones_own_head
test_by_path_releases_a_vernant_locked_copy_through_the_closeout_driver
test_by_path_leaves_a_vernant_locked_copy_with_a_live_launcher_or_a_refused_plan
test_by_path_keeps_a_copy_whose_launcher_ps_cannot_prove_gone_and_releases_one_it_proves_gone
test_by_path_resolves_a_slot_claim_naming_the_record_id_in_every_local_home
test_by_path_refuses_a_present_copy_when_a_registration_list_cannot_be_read
test_by_path_refuses_a_gone_copy_when_a_registration_list_cannot_be_read
test_by_path_does_not_report_a_gone_copy_done_while_a_registration_cannot_be_read
)
fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
