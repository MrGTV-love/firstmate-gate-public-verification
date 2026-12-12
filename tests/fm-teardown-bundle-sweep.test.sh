#!/usr/bin/env bash
# Teardown preservation-bundle captain-call, sweep, and foreign-bundle tests (split from tests/fm-teardown.test.sh).
set -u

# shellcheck source=tests/fm-teardown-bundle-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-bundle-helpers.sh"

# The shared landed selector over the real fleet snapshot of a case's home.
bundle_case_snapshot() {  # <case-dir>
  PATH="$1/fakebin:$PATH" FM_HOME="$1/home" FM_STATE_OVERRIDE="$1/state" \
    FM_DATA_OVERRIDE="$1/data" FM_CONFIG_OVERRIDE="$1/config" \
    FM_SNAPSHOT_NOW=2026-10-30T12:00:00Z "$ROOT/bin/fm-fleet-snapshot.sh" --json
}

bundle_case_landed_ids() {  # <snapshot-json>
  (
    . "$ROOT/bin/fm-landed-lib.sh"
    printf '%s' "$1" | jq -c "$FM_LANDED_JQ_DEFS"' [.backlog.records[] | select(landed_record) | .id]'
  )
}

# A verified bundle lets the copy go, but its commits still go to the captain to
# land or drop: the row held for that call stays open and held after removal,
# never closed, marked a drop or landed.
test_bundle_kept_ship_keeps_its_row_held_for_the_captain() {
  local shape case_dir rc second tips tip shown snapshot
  for shape in local-only open-pr; do
    if [ "$shape" = local-only ]; then
      make_bundle_copy_case "bundle-row-$shape" local-only
      second=$(git -C "$NESTED_COPY" commit-tree 'HEAD^{tree}' -p origin/main -m 'independent unpublished tip')
      git -C "$NESTED_COPY" update-ref refs/heads/fm/second "$second"
      record_preservation_bundle "$NESTED_CASE" "$NESTED_COPY" "$BUNDLE_PATH" --all || fail 'cannot bundle both tips'
    else
      make_bundle_copy_case "bundle-row-$shape"
    fi
    case_dir=$NESTED_CASE
    tips=$(cut -f3 "$case_dir/data/task-x1/preservation-bundles.tsv")
    [ "$shape" != open-pr ] || append_pr_meta_url "$case_dir"
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "bundle-row-$shape: a verified bundle must allow ordinary teardown: $(cat "$case_dir/stderr")"
    assert_absent "$NESTED_COPY" "bundle-row-$shape: the preserved copy was not removed"
    assert_absent "$case_dir/state/task-x1.meta" "bundle-row-$shape: the task was not retired"
    assert_grep "land-or-drop call for bundle $BUNDLE_PATH is held on task task-x1" "$case_dir/stderr" \
      "bundle-row-$shape: teardown did not name the captain's call"
    shown=$(tasks-axi show task-x1 --full --file "$case_dir/data/backlog.md") || fail "bundle-row-$shape: cannot read the row"
    [ "$(backlog_row_state "$case_dir")" != "done" ] || fail "bundle-row-$shape: the row was closed: $shown"
    printf '%s\n' "$shown" | grep -Eq '^  hold_kind: *captain$' || fail "bundle-row-$shape: the call is no longer held: $shown"
    decoded_backlog "$case_dir" > "$case_dir/backlog.decoded" || fail "bundle-row-$shape: cannot decode the hold reason"
    for tip in $tips; do
      assert_grep "$tip" "$case_dir/backlog.decoded" "bundle-row-$shape: the held call lost recorded tip $tip"
    done
    [ "$shape" != local-only ] || [[ "$tips" == *"$second"* ]] || fail "bundle-row-$shape: the fixture does not record two tips"
    assert_grep "Deliverable of the finished work: preserved in bundle $case_dir/data/task-x1/preserved-bundles/$(cut -f2 "$case_dir/data/task-x1/preservation-bundles.tsv").bundle, not landed" \
      "$case_dir/data/backlog.md" "bundle-row-$shape: the row does not record the bundle"
    assert_no_grep 'local main' "$case_dir/data/backlog.md" "bundle-row-$shape: the row claims a local-main landing"
    assert_no_grep 'pull/7' "$case_dir/data/backlog.md" "bundle-row-$shape: the row links a PR that is not merged"
    snapshot=$(bundle_case_snapshot "$case_dir") || fail "bundle-row-$shape: fleet snapshot failed"
    printf '%s' "$snapshot" | jq -e '.backlog.records | any(.id == "task-x1" and .captain_drop == false and .hold_kind == "captain")' \
      >/dev/null || fail "bundle-row-$shape: the snapshot marks the held row a drop: $snapshot"
    assert_equals '[]' "$(bundle_case_landed_ids "$snapshot")" "bundle-row-$shape: the held row is listed as landed"
  done
  pass 'a ship kept only by a verified bundle leaves its captain-held row open, naming every tip and the bundle'
}

# The captain's answer closes the held row: still neither a drop nor a landing,
# and the opt-in ledger records the close with no landing evidence. The
# teardown itself retains the row and records no close.
test_bundle_kept_ship_records_no_landing_in_the_ledger() {
  local case_dir rc snapshot
  make_bundle_copy_case bundle-ledger local-only
  case_dir=$NESTED_CASE
  : > "$case_dir/config/fleet-ledger"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "bundle-ledger: a verified bundle must allow ordinary teardown: $(cat "$case_dir/stderr")"
  assert_equals '' "$(ledger_closed_rows "$case_dir")" 'bundle-ledger: the retained row was recorded as closed'
  printf 'Drop it; the bundle is enough.\n' > "$case_dir/answer.txt"
  run_captain_hold "$case_dir" answer task-x1 --decision-file "$case_dir/answer.txt" \
    > "$case_dir/answer.out" 2>&1 || fail "bundle-ledger: the captain's answer failed: $(cat "$case_dir/answer.out")"
  [ "$(backlog_row_state "$case_dir")" = "done" ] || fail 'bundle-ledger: the answer did not close the row'
  assert_equals '["task-x1","none",null,true]' "$(ledger_closed_rows "$case_dir")" \
    'bundle-ledger: a bundle close must not be recorded as a landing'
  snapshot=$(bundle_case_snapshot "$case_dir") || fail 'bundle-ledger: fleet snapshot failed'
  printf '%s' "$snapshot" | jq -e '.backlog.records | any(.id == "task-x1" and .state == "done" and .captain_drop == false)' \
    >/dev/null || fail "bundle-ledger: the answered row is marked a drop: $snapshot"
  assert_equals '[]' "$(bundle_case_landed_ids "$snapshot")" 'bundle-ledger: the answered row is listed as landed'
  pass 'ledger on: a bundle-kept ship is retained, and its answered close records no landing evidence'
}

# The bundle route needs the captain's call already filed. Without it teardown
# refuses, files nothing, and prints the exact command; running that command
# lets a retry pass. A row already held on another question keeps its question
# and the call is a separate held task.
test_bundle_route_requires_the_captains_call() {
  local shape case_dir rc command head tips tip id
  for shape in unheld other-question absent; do
    make_bundle_copy_case "bundle-call-$shape"
    case_dir=$NESTED_CASE
    head=$(git -C "$NESTED_COPY" rev-parse HEAD)
    tips=$(cut -f3 "$case_dir/data/task-x1/preservation-bundles.tsv")
    case "$shape" in
      unheld)
        tasks-axi unhold task-x1 --file "$case_dir/data/backlog.md" >/dev/null || fail 'cannot release the fixture hold'
        id=task-x1
        ;;
      other-question)
        run_captain_hold "$case_dir" hold task-x1 --owner captain --reason 'Merge PR 7 now?' >/dev/null \
          || fail 'cannot hold the row on another question'
        id=task-x1-bundle
        ;;
      absent)
        printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$case_dir/data/backlog.md"
        id=task-x1
        ;;
    esac
    cp "$case_dir/data/backlog.md" "$case_dir/backlog.before"
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "bundle-call-$shape: a bundle with no captain's call must refuse: $(cat "$case_dir/stderr")"
    assert_grep 'REFUSED: the ship deliverable is not landed' "$case_dir/stderr" "bundle-call-$shape: original refusal changed"
    assert_present "$NESTED_COPY/work.txt" "bundle-call-$shape: copy was removed"
    assert_present "$case_dir/state/task-x1.meta" "bundle-call-$shape: task record was removed"
    cmp -s "$case_dir/backlog.before" "$case_dir/data/backlog.md" || fail "bundle-call-$shape: teardown changed the backlog"
    command=$(sed -n -e 's/^Hold it for the captain, then retry ordinary teardown: //p' \
      -e 's/^File the land-or-drop call as its own task, then retry ordinary teardown: //p' \
      -e 's/^File the land-or-drop call as its row, then retry ordinary teardown: //p' "$case_dir/stderr")
    [ -n "$command" ] || fail "bundle-call-$shape: no hold command printed: $(cat "$case_dir/stderr")"
    if [ "$shape" = absent ]; then
      [[ "$command" == 'bin/fm-captain-hold.sh hold task-x1 --title Land\ or\ drop\ the\ bundle-preserved\ commits\ of\ task-x1 --repo project --owner captain --reason '* ]] \
        || fail "bundle-call-$shape: the command is not the single hold-with-title form: $command"
      [[ "$command" != *'&&'* && "$command" != *fm-tasks-axi.sh* ]] \
        || fail "bundle-call-$shape: the command chains another step: $command"
    else
      [[ "$command" == "bin/fm-captain-hold.sh hold $id "* ]] || fail "bundle-call-$shape: the command holds the wrong task: $command"
    fi
    (
      cd "$ROOT"
      FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
        FM_CONFIG_OVERRIDE="$case_dir/config" PATH="$case_dir/fakebin:$PATH" eval "$command"
    ) > "$case_dir/hold.out" 2>&1 || fail "bundle-call-$shape: the printed command failed: $command: $(cat "$case_dir/hold.out")"
    decoded_backlog "$case_dir" > "$case_dir/backlog.decoded" || fail "bundle-call-$shape: cannot decode the hold reason"
    assert_grep "unlanded commits of task-x1, tips $head:" "$case_dir/backlog.decoded" \
      "bundle-call-$shape: the call does not name the copy's unlanded tip"
    for tip in $tips; do
      assert_grep "$tip" "$case_dir/backlog.decoded" "bundle-call-$shape: the call does not name recorded tip $tip"
    done
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "bundle-call-$shape: the filed call must let teardown pass: $(cat "$case_dir/stderr")"
    assert_absent "$NESTED_COPY" "bundle-call-$shape: the preserved copy was not removed"
    assert_grep "is held on task $id" "$case_dir/stderr" "bundle-call-$shape: teardown did not name the call's task"
    tasks-axi show "$id" --full --file "$case_dir/data/backlog.md" | grep -Eq '^  hold_kind: *captain$' \
      || fail "bundle-call-$shape: the call $id did not stay open and held"
    tasks-axi show task-x1 --full --file "$case_dir/data/backlog.md" | grep -Eq '^  hold_kind: *captain$' \
      || fail "bundle-call-$shape: the work row did not stay held"
    [ "$shape" != absent ] || tasks-axi show task-x1 --full --file "$case_dir/data/backlog.md" | grep -Eq '^  repo: *project$' \
      || fail "bundle-call-$shape: the filed call row lost the ship's project: $(tasks-axi show task-x1 --full --file "$case_dir/data/backlog.md")"
    [ "$shape" != other-question ] || assert_grep 'Merge PR 7 now?' "$case_dir/backlog.decoded" \
      "bundle-call-$shape: the row's own question was replaced"
  done
  pass 'the bundle route refuses until the captain'"'"'s land-or-drop call is held, prints the command that files it, and passes once it is'
}

# A home whose backlog transition does not apply has no row that can hold the
# captain's call: the bundle route refuses there and prints no command that
# could not pass.
test_bundle_route_refuses_where_no_row_can_hold_the_call() {
  local shape case_dir rc
  for shape in manual orca; do
    make_bundle_copy_case "bundle-no-row-$shape"
    case_dir=$NESTED_CASE
    case "$shape" in
      manual) printf 'manual\n' > "$case_dir/config/backlog-backend" ;;
      orca) printf 'cleanup_recovery=orca\n' >> "$case_dir/state/task-x1.meta" ;;
    esac
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "bundle-no-row-$shape: the bundle route must refuse: $(cat "$case_dir/stderr")"
    assert_grep "no backlog row can hold the captain's land-or-drop call in this home" "$case_dir/stderr" \
      "bundle-no-row-$shape: the refusal does not name the missing row"
    assert_grep 'REFUSED: the ship deliverable is not landed' "$case_dir/stderr" "bundle-no-row-$shape: original refusal changed"
    assert_no_grep 'fm-captain-hold.sh hold' "$case_dir/stderr" "bundle-no-row-$shape: a hold command that cannot pass was printed"
    assert_no_grep 'fm-tasks-axi.sh add' "$case_dir/stderr" "bundle-no-row-$shape: an add command that cannot pass was printed"
    assert_present "$NESTED_COPY/work.txt" "bundle-no-row-$shape: copy was removed"
    assert_present "$case_dir/state/task-x1.meta" "bundle-no-row-$shape: task record was removed"
  done
  pass 'the bundle route refuses in a manual-backlog home and an Orca cleanup recovery, printing no command that cannot pass'
}

# Work the ordinary landing proof accepts never needs the captain's call, even
# with a preservation record present.
test_landed_work_never_needs_the_captains_call() {
  local case_dir rc
  make_bundle_copy_case bundle-landed local-only
  case_dir=$NESTED_CASE
  tasks-axi unhold task-x1 --file "$case_dir/data/backlog.md" >/dev/null || fail 'cannot release the fixture hold'
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$NESTED_COPY" rev-parse HEAD)"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "bundle-landed: landed work must pass the ordinary proof: $(cat "$case_dir/stderr")"
  assert_no_grep 'preserved unlanded commits in bundle' "$case_dir/stderr" 'bundle-landed: landed work took the bundle route'
  assert_no_grep 'fm-captain-hold.sh hold' "$case_dir/stderr" 'bundle-landed: landed work was asked for a captain call'
  assert_absent "$NESTED_COPY" 'bundle-landed: landed copy was not removed'
  [ "$(backlog_row_state "$case_dir")" = "done" ] || fail 'bundle-landed: the landed row was not closed'
  assert_grep 'local main' "$case_dir/data/backlog.md" 'bundle-landed: the landed row does not record its local-main landing'
  pass 'landed work with a preservation record passes the ordinary proof and never needs the captain'"'"'s call'
}

test_bundle_hint_needs_unlanded_tips() {
  local case_dir rc
  make_bundle_copy_case bundle-pushed
  case_dir=$NESTED_CASE
  git -C "$NESTED_COPY" push -q origin fm/task-x1-v2
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'a pushed but undelivered copy must still refuse'
  assert_grep 'copy has no unlanded tips of its own' "$case_dir/stderr" 'bundle-pushed: the bundle limit was not named'
  assert_no_grep 'Create a self-contained external bundle' "$case_dir/stderr" 'bundle-pushed: a bundle was advised for a copy with nothing unpushed'
  assert_present "$NESTED_COPY/.git" 'bundle-pushed: copy was removed'
  assert_present "$case_dir/state/task-x1.meta" 'bundle-pushed: task record was removed'
  pass 'a copy with no local-only commits is not advised to build a bundle'
}

test_bundle_needs_the_copys_own_unlanded_tip() {
  local case_dir rc side
  make_bundle_copy_case bundle-side-only
  case_dir=$NESTED_CASE
  append_pr_meta_url "$case_dir"
  git -C "$NESTED_COPY" push -q origin fm/task-x1-v2
  side=$(git -C "$NESTED_COPY" commit-tree 'HEAD^{tree}' -p origin/main -m 'unlanded side branch work')
  git -C "$NESTED_COPY" update-ref refs/heads/fm/side-only "$side"
  record_preservation_bundle "$case_dir" "$NESTED_COPY" "$BUNDLE_PATH" --all || fail 'cannot bundle the side branch'
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'a pushed copy must not take the bundle route through a side branch'
  assert_grep 'copy has no unlanded tips of its own; existing delivery proof is still required' "$case_dir/stderr" 'bundle-side-only: the delivery-proof reason was not named'
  assert_grep 'REFUSED: the ship deliverable is not landed' "$case_dir/stderr" 'bundle-side-only: the delivery refusal was waived'
  assert_no_grep 'preserved unlanded commits in bundle' "$case_dir/stderr" 'bundle-side-only: the bundle was accepted'
  assert_present "$NESTED_COPY/.git" 'bundle-side-only: copy was removed'
  assert_present "$case_dir/state/task-x1.meta" 'bundle-side-only: task record was removed'
  assert_absent "$case_dir/treehouse.log" 'bundle-side-only: pool slot was returned'
  pass 'a pushed copy whose only local-only commits sit on a side branch still needs its delivery proof'
}

test_bundle_hint_skips_a_moved_head_at_final_custody() {
  local case_dir rc slot bundle
  case_dir=$(make_case bundle-moved-head)
  mkdir -p "$case_dir/home/state" "$case_dir/pool/1"
  slot="$case_dir/pool/1/project"
  git -C "$case_dir/project" worktree move "$case_dir/wt" "$slot"
  printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"task-x1"}]}\n' "$slot" \
    > "$case_dir/pool/treehouse-state.json"
  printf 'task=task-x1\nhome=%s\n' "$case_dir/home" > "$case_dir/pool/1/.fm-slot-owner"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" \
    "worktree=$slot" "branch=fm/task-x1" "project=$case_dir/project" \
    "kind=ship" "mode=no-mistakes" "spawn_gen=teardown-test-task-x1"
  printf 'recoverable work\n' > "$slot/work.txt"
  git -C "$slot" add work.txt
  git -C "$slot" -c user.email=t@t -c user.name=t commit -qm 'unpublished work'
  bundle="$case_dir/bundles/work.bundle"
  record_preservation_bundle "$case_dir" "$slot" "$bundle" --all || fail 'cannot create bundle fixture'
  cat > "$case_dir/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" log --oneline HEAD --not --remotes "*)
    n=\$(cat "$case_dir/safety-passes" 2>/dev/null || echo 0)
    printf '%s\n' \$((n + 1)) > "$case_dir/safety-passes"
    if [ \$((n + 1)) -eq 3 ]; then
      "\${REAL_GIT_FOR_TEST:?}" -C "$slot" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'moved after admission'
    fi
    ;;
esac
exec "\${REAL_GIT_FOR_TEST:?}" "\$@"
SH
  chmod +x "$case_dir/fakebin/git"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "bundle-moved-head: a HEAD moved after admission must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'preserved unlanded commits in bundle' "$case_dir/stderr" 'bundle-moved-head: initial valid preservation was not admitted'
  assert_grep 'after its landing proof' "$case_dir/stderr" 'bundle-moved-head: the final proof did not name the moved HEAD'
  assert_no_grep 'Create a self-contained external bundle' "$case_dir/stderr" 'bundle-moved-head: a bundle was advised for a moved HEAD'
  assert_present "$slot/.git" 'bundle-moved-head: slot was removed'
  # Read-only pool queries (pool-dir, status) may run; a return must not.
  assert_no_grep 'return' "$case_dir/treehouse.log" 'bundle-moved-head: slot was returned'
  pass 'a HEAD that moves after a bundle admission refuses at final custody without advising a bundle'
}

test_bundle_is_reverified_before_copy_removal() {
  local case_dir rc
  make_bundle_copy_case bundle-recheck
  case_dir=$NESTED_CASE
  # Endpoint cleanup happens after admission but before the final safety proof.
  cat > "$case_dir/fakebin/tmux" <<SH
$(fake_tmux_head "$case_dir")
case "\${1:-}" in kill-*) printf 'changed after admission\\n' >> "$BUNDLE_PATH" ;; esac
exit 0
SH
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'changed preservation must refuse at the final proof'
  assert_grep 'preserved unlanded commits in bundle' "$case_dir/stderr" 'initial valid preservation was not admitted'
  assert_grep 'sha256 does not match record' "$case_dir/stderr" 'final proof reused stale preservation'
  assert_present "$NESTED_COPY/.git" 'changed bundle removed its copy'
  assert_present "$case_dir/state/task-x1.meta" 'changed bundle removed its task record'
  assert_absent "$case_dir/treehouse.log" 'changed bundle returned its pool slot'
  pass 'a bundle changed after admission is rejected before copy removal'
}

test_bundle_does_not_excuse_dirty_copy() {
  local case_dir rc
  make_bundle_copy_case bundle-dirty
  case_dir=$NESTED_CASE
  printf 'unsaved\n' >> "$NESTED_COPY/work.txt"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'a valid bundle must not excuse uncommitted changes'
  assert_grep 'has uncommitted changes' "$case_dir/stderr" 'dirty refusal changed'
  assert_present "$NESTED_COPY/work.txt" 'dirty copy was removed'
  assert_absent "$case_dir/treehouse.log" 'dirty copy returned its pool slot'
  pass 'a verified bundle never excuses uncommitted changes'
}

# A bundle covers only commits. A task copy or own prior copy that teardown
# removes from inside the pool slot keeps its refusal while it holds an ignored
# file no hash record preserves, as it did before bundles were accepted.
test_bundle_does_not_excuse_nested_copy_ignored_files() {
  local case_dir rc run shape nested
  for run in nested:control nested:.claude/worktrees/side nested:nested/side enclosing:control enclosing:nested/current; do
    shape=${run%%:*}
    nested=${run#*:}
    make_nested_slot_case "bundle-ignored-$shape-${nested//\//-}" "$shape" "${nested/#control/nested/control}"
    case_dir=$NESTED_CASE
    printf 'copy work\n' > "$NESTED_COPY/work.txt"
    git -C "$NESTED_COPY" add work.txt
    git -C "$NESTED_COPY" commit -qm 'unpublished copy work'
    record_preservation_bundle "$case_dir" "$NESTED_COPY" "$case_dir/bundles/work.bundle" --all \
      || fail 'cannot create bundle fixture'
    if [ "$nested" = control ]; then
      rc=0
      FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      expect_code 0 "$rc" "$run: a bundle must still admit a copy with no unique ignored file: $(cat "$case_dir/stderr")"
      assert_absent "$NESTED_COPY" "$run: bundled copy was not removed"
      continue
    fi
    printf 'unique.dat\n' >> "$(git -C "$NESTED_COPY" rev-parse --path-format=absolute --git-path info/exclude)"
    printf 'only copy\n' > "$NESTED_COPY/unique.dat"
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "$run: a bundle must not excuse a copy's unpreserved ignored file: $(cat "$case_dir/stderr")"
    assert_grep 'ignored files no hash record preserves: unique.dat' "$case_dir/stderr" "$run: ignored-file refusal missing"
    assert_equals 'only copy' "$(cat "$NESTED_COPY/unique.dat")" "$run: unpreserved ignored file lost"
    assert_present "$NESTED_COPY/.git" "$run: copy was removed"
    assert_present "$case_dir/state/task-x1.meta" "$run: task was retired"
    assert_absent "$case_dir/treehouse.log" "$run: pool slot was returned"
  done
  pass 'a verified bundle never excuses a removed copy holding unpreserved ignored files'
}

# The bundle admits the task copy, not this other copy. Anchored or landed
# commits do not preserve a swept prior copy's unique ignored bytes.
# Ordinary landed-only cleanup is a separate pre-existing rule, not this test.
test_bundle_sweep_keeps_anchored_and_landed_prior_ignored_files() {
  local case_dir prior run proof bytes rc head
  for run in anchored:unique anchored:clean landed:unique landed:clean; do
    proof=${run%%:*}
    bytes=${run#*:}
    make_nested_slot_case "bundle-sweep-$proof-$bytes" enclosing nested/current
    case_dir=$NESTED_CASE
    printf 'task work\n' > "$NESTED_COPY/work.txt"
    git -C "$NESTED_COPY" add work.txt
    git -C "$NESTED_COPY" commit -qm 'unpublished task work'
    record_preservation_bundle "$case_dir" "$NESTED_COPY" "$case_dir/bundles/work.bundle" --all \
      || fail 'cannot create bundle fixture'
    prior="$NESTED_SLOT/nested/prior"
    git -C "$case_dir/project" worktree add -q -b fm/task-x1-prior "$prior" main
    if [ "$proof" = anchored ]; then
      printf 'prior work\n' > "$prior/prior.txt"
      git -C "$prior" add prior.txt
      git -C "$prior" commit -qm 'anchored prior work outside the bundle'
      head=$(git -C "$prior" rev-parse HEAD)
      git -C "$case_dir/project" update-ref "refs/fm/custody/task-x1/$head" "$head"
    fi
    printf 'prior_worktree=%s\n' "$prior" >> "$case_dir/state/task-x1.meta"
    if [ "$bytes" = unique ]; then
      printf 'unique-anchored.dat\n' >> "$(git -C "$prior" rev-parse --path-format=absolute --git-path info/exclude)"
      printf 'only copy\n' > "$prior/unique-anchored.dat"
    fi
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$bytes" = clean ]; then
      expect_code 0 "$rc" "$run: a clean proved prior copy must not block the bundle route: $(cat "$case_dir/stderr")"
      assert_absent "$prior" "$run: clean prior copy survived"
      assert_absent "$NESTED_COPY" "$run: clean task copy survived"
      continue
    fi
    expect_code 1 "$rc" "$run: bundle admission must not discard a different copy's ignored bytes: $(cat "$case_dir/stderr")"
    assert_grep 'ignored files no hash record preserves: unique-anchored.dat' "$case_dir/stderr" "$run: ignored-file refusal missing"
    assert_equals 'only copy' "$(cat "$prior/unique-anchored.dat")" "$run: prior ignored bytes lost"
    assert_present "$prior/.git" "$run: prior copy removed before refusal"
    assert_present "$NESTED_COPY/.git" "$run: task copy removed before refusal"
    assert_present "$case_dir/state/task-x1.meta" "$run: task retired before refusal"
    assert_absent "$case_dir/treehouse.log" "$run: slot returned before refusal"
  done
  pass 'bundle admission refuses before sweeping anchored or landed prior copies with unique ignored bytes'
}

# The task's current copy is already gone, so the bundle admits its branch ref.
# A swept anchored prior's unique ignored bytes refuse before retire reaps.
test_bundle_removed_copy_sweep_refuses_before_retire() {
  local case_dir prior bytes rc head
  for bytes in unique clean; do
    make_bundle_copy_case "bundle-gone-prior-$bytes"
    case_dir=$NESTED_CASE
    prior="$NESTED_SLOT/nested/prior"
    mkdir -p "${prior%/*}"
    git -C "$case_dir/project" worktree add -q -b fm/task-x1-prior "$prior" main
    printf 'prior work\n' > "$prior/prior.txt"
    git -C "$prior" add prior.txt
    git -C "$prior" commit -qm 'anchored prior work outside the bundle'
    head=$(git -C "$prior" rev-parse HEAD)
    git -C "$case_dir/project" update-ref "refs/fm/custody/task-x1/$head" "$head"
    printf 'prior_worktree=%s\n' "$prior" >> "$case_dir/state/task-x1.meta"
    if [ "$bytes" = unique ]; then
      printf 'unique-anchored.dat\n' >> "$(git -C "$prior" rev-parse --path-format=absolute --git-path info/exclude)"
      printf 'only copy\n' > "$prior/unique-anchored.dat"
    fi
    git -C "$case_dir/project" worktree remove --force "$NESTED_COPY"
    assert_absent "$NESTED_COPY" "gone-prior-$bytes: setup did not remove the current copy"
    cat > "$case_dir/fakebin/lsof" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -d cwd "*) printf '%s\n' "\$*" >> "$case_dir/lsof-cwd.log"; exit 0 ;;
esac
exit 1
SH
    chmod +x "$case_dir/fakebin/lsof"
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$bytes" = clean ]; then
      expect_code 0 "$rc" "gone-prior-clean: a clean anchored prior must not block the bundle route: $(cat "$case_dir/stderr")"
      assert_absent "$prior" 'gone-prior-clean: clean prior copy survived'
      assert_absent "$case_dir/state/task-x1.meta" 'gone-prior-clean: task was not retired'
      assert_grep "return --force $NESTED_SLOT" "$case_dir/treehouse.log" 'gone-prior-clean: the slot was not returned'
      continue
    fi
    expect_code 1 "$rc" "gone-prior-unique: bundle admission must not discard a prior copy's ignored bytes: $(cat "$case_dir/stderr")"
    assert_grep 'ignored files no hash record preserves: unique-anchored.dat' "$case_dir/stderr" 'gone-prior-unique: ignored-file refusal missing'
    assert_equals 'only copy' "$(cat "$prior/unique-anchored.dat")" 'gone-prior-unique: prior ignored bytes lost'
    assert_present "$prior/.git" 'gone-prior-unique: prior copy removed before refusal'
    assert_present "$case_dir/state/task-x1.meta" 'gone-prior-unique: task retired before refusal'
    assert_absent "$case_dir/treehouse.log" 'gone-prior-unique: slot reserved or returned before refusal'
    assert_absent "$case_dir/lsof-cwd.log" 'gone-prior-unique: retire reaped processes before refusal'
  done
  pass 'a removed copy'"'"'s bundle-admitted branch refuses before retire while a swept prior holds unique ignored bytes'
}

# A foreign copy inside an own nested copy cannot stay held. Its bundle must
# trigger the same own-copy ignored-byte proof without changing foreign classes.
test_foreign_bundle_sweep_keeps_anchored_prior_ignored_files() {
  local case_dir prior foreign bytes rc head digest stored
  for bytes in unique clean; do
    make_nested_slot_case "foreign-bundle-sweep-$bytes" reverse nested/prior
    case_dir=$NESTED_CASE
    prior=$NESTED_COPY
    add_lsof_no_holder "$case_dir"
    printf 'anchored prior work\n' > "$prior/prior.txt"
    git -C "$prior" add prior.txt
    git -C "$prior" commit -qm 'anchored prior outside foreign bundle'
    head=$(git -C "$prior" rev-parse HEAD)
    git -C "$case_dir/project" update-ref "refs/fm/custody/task-x1/$head" "$head"
    if [ "$bytes" = unique ]; then
      printf 'unique-anchored.dat\n' >> "$(git -C "$prior" rev-parse --path-format=absolute --git-path info/exclude)"
      printf 'only copy\n' > "$prior/unique-anchored.dat"
    fi
    foreign="$prior/.claude/worktrees/foreign"
    mkdir -p "${foreign%/*}"
    git -C "$case_dir/project" worktree add -q -b fm/foreign-bundled "$foreign" main
    printf 'foreign work\n' > "$foreign/foreign.txt"
    git -C "$foreign" add foreign.txt
    git -C "$foreign" commit -qm 'foreign unlanded work'
    head=$(git -C "$foreign" rev-parse HEAD)
    record_preservation_bundle "$case_dir" "$foreign" "$case_dir/bundles/foreign.bundle" HEAD \
      || fail 'cannot create foreign bundle fixture'
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$bytes" = clean ]; then
      expect_code 0 "$rc" "foreign-$bytes: clean own and foreign copies must remain removable: $(cat "$case_dir/stderr")"
      assert_absent "$prior" 'foreign-clean: prior copy survived'
      assert_absent "$foreign" 'foreign-clean: foreign copy survived'
      digest=$(cut -f2 "$case_dir/data/task-x1/preservation-bundles.tsv")
      stored="$case_dir/data/task-x1/preserved-bundles/$digest.bundle"
      rm "$case_dir/bundles/foreign.bundle"
      git init -q --bare "$case_dir/restore.git"
      git -C "$case_dir/restore.git" fetch -q "$stored" "$head:refs/heads/recovered"
      assert_equals "$head" "$(git -C "$case_dir/restore.git" rev-parse recovered)" 'foreign-clean: exact preserved tip was not restored'
      assert_equals 'foreign work' "$(git -C "$case_dir/restore.git" show recovered:foreign.txt)" 'foreign-clean: preserved content changed'
      continue
    fi
    expect_code 1 "$rc" "foreign-$bytes: a foreign bundle must not waive own ignored bytes: $(cat "$case_dir/stderr")"
    assert_grep 'ignored files no hash record preserves: unique-anchored.dat' "$case_dir/stderr" 'foreign-unique: ignored-file refusal missing'
    assert_equals 'only copy' "$(cat "$prior/unique-anchored.dat")" 'foreign-unique: own ignored bytes lost'
    assert_present "$prior/.git" 'foreign-unique: own copy removed before refusal'
    assert_present "$foreign/.git" 'foreign-unique: foreign copy removed before refusal'
    assert_present "$NESTED_SLOT/.git" 'foreign-unique: task copy removed before refusal'
    assert_present "$case_dir/state/task-x1.meta" 'foreign-unique: task retired before refusal'
    assert_absent "$case_dir/treehouse.log" 'foreign-unique: slot returned before refusal'
  done
  pass 'foreign bundle admission refuses before sweeping anchored own ignored bytes, while clean copies remain recoverable'
}

test_foreign_bundle_preservation_keeps_other_proofs() {
  local shape rc head pid real_cp
  for shape in clean dirty ignored process; do
    make_foreign_copy_case "foreign-bundle-$shape"
    printf 'unpublished foreign bytes\n' > "$FOREIGN_COPY/work.txt"
    git -C "$FOREIGN_COPY" add work.txt
    git -C "$FOREIGN_COPY" commit -qm 'unpublished foreign work'
    head=$(git -C "$FOREIGN_COPY" rev-parse HEAD)
    record_preservation_bundle "$FOREIGN_CASE" "$FOREIGN_COPY" "$FOREIGN_CASE/bundles/foreign.bundle" --all \
      || fail 'cannot preserve foreign commits'
    pid=
    case "$shape" in
      dirty) printf 'unsaved\n' >> "$FOREIGN_COPY/work.txt" ;;
      ignored)
        printf 'unique.dat\n' >> "$(git -C "$FOREIGN_COPY" rev-parse --path-format=absolute --git-path info/exclude)"
        printf 'only copy\n' > "$FOREIGN_COPY/unique.dat"
        real_cp=$(command -v cp)
        cat > "$FOREIGN_CASE/fakebin/cp" <<SH
#!/usr/bin/env bash
case " \$* " in *nested-copy-preserved*|*/.teardown-run.*/ignored-*) exit 1 ;; esac
exec "$real_cp" "\$@"
SH
        chmod +x "$FOREIGN_CASE/fakebin/cp"
        ;;
      process)
        teardown_fixture_start "$FOREIGN_COPY" KILL sleep 300
        pid=$TEARDOWN_FIXTURE_PID
        cat > "$FOREIGN_CASE/fakebin/lsof" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -d cwd "*) if kill -0 $pid 2>/dev/null; then printf 'p%s\nfcwd\nn%s\n' $pid '$FOREIGN_COPY'; fi; exit 0 ;;
esac
exit 1
SH
        ;;
    esac
    run_foreign_teardown rc
    if [ "$shape" = clean ]; then
      expect_code 0 "$rc" "foreign bundle: ordinary removal failed: $(cat "$FOREIGN_CASE/stderr")"
      assert_absent "$FOREIGN_COPY" 'foreign bundled copy survived'
      assert_absent "$FOREIGN_CASE/closeout.log" 'unlocked foreign copy invoked the closeout driver'
      assert_grep "$head" "$FOREIGN_CASE/stderr" 'foreign preservation tip not reported'
    elif [ "$shape" = ignored ]; then
      # The held-copy rule closes the task and leaves this copy exactly as it was.
      expect_code 0 "$rc" "foreign bundle: an ignored-file copy must be held: $(cat "$FOREIGN_CASE/stderr")"
      assert_present "$FOREIGN_COPY/.git" 'held bundled copy was removed'
      assert_equals 'only copy' "$(cat "$FOREIGN_COPY/unique.dat")" 'unpreserved ignored file lost'
      assert_grep 'ignored files that exist nowhere else: unique.dat' "$FOREIGN_CASE/data/held-foreign-copies.log" \
        'held copy was not recorded for its ignored file'
      assert_no_grep 'return' "$FOREIGN_CASE/treehouse.log" 'held copy slot was returned'
      assert_absent "$FOREIGN_CASE/closeout.log" 'held copy invoked the closeout driver'
    else
      expect_code 1 "$rc" "foreign bundle must not excuse $shape"
      assert_foreign_copy_untouched "foreign-bundle-$shape"
      case "$shape" in
        dirty) assert_grep 'uncommitted' "$FOREIGN_CASE/stderr" 'dirty proof missing' ;;
        process)
          assert_grep "process $pid is running in it" "$FOREIGN_CASE/stderr" 'process proof missing'
          kill -0 "$pid" 2>/dev/null || fail 'foreign process was signalled'
          teardown_fixture_stop "$pid"
          ;;
      esac
    fi
  done
  pass 'foreign bundles permit ordinary cleanup but never excuse dirty bytes or live foreign processes, and unpreserved ignored files hold the copy'
}

teardown_test_cases=(
test_bundle_kept_ship_keeps_its_row_held_for_the_captain
test_bundle_kept_ship_records_no_landing_in_the_ledger
test_bundle_route_requires_the_captains_call
test_bundle_route_refuses_where_no_row_can_hold_the_call
test_landed_work_never_needs_the_captains_call
test_bundle_hint_needs_unlanded_tips
test_bundle_needs_the_copys_own_unlanded_tip
test_bundle_hint_skips_a_moved_head_at_final_custody
test_bundle_is_reverified_before_copy_removal
test_bundle_does_not_excuse_dirty_copy
test_bundle_does_not_excuse_nested_copy_ignored_files
test_bundle_sweep_keeps_anchored_and_landed_prior_ignored_files
test_bundle_removed_copy_sweep_refuses_before_retire
test_foreign_bundle_sweep_keeps_anchored_prior_ignored_files
test_foreign_bundle_preservation_keeps_other_proofs
)

fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
