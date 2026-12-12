#!/usr/bin/env bash
# Teardown preservation-bundle admission, storage, and restore-memo tests (split from tests/fm-teardown.test.sh).
set -u

# shellcheck source=tests/fm-teardown-bundle-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-bundle-helpers.sh"

# The kept-copy route follows teardown_landed's own mechanics (bin/fm-teardown.sh
# header, "Recorded bundle preservation"): an unlanded commit held by a recorded
# verified bundle and filed with the captain's call is the one unlanded state it
# accepts; a custody ref alone is not (tests/fm-teardown-cleanup.test.sh).
test_the_kept_copy_route_accepts_a_recorded_verified_bundle_for_unlanded_commits() {
  local rc bundle
  make_retained_case retained-bundle enclosing
  printf 'recoverable work\n' > "$FOREIGN_COPY/work.txt"
  git -C "$FOREIGN_COPY" add work.txt
  git -C "$FOREIGN_COPY" -c user.email=t@t -c user.name=t commit -qm 'unpublished work'
  bundle=$FOREIGN_CASE/bundles/work.bundle
  record_preservation_bundle "$FOREIGN_CASE" "$FOREIGN_COPY" "$bundle" --all || fail 'cannot create the bundle fixture'
  held_snapshot "$FOREIGN_CASE" "$FOREIGN_COPY"
  run_foreign_teardown rc FM_STUB_CLOSEOUT=retained
  expect_code 0 "$rc" "retained-bundle: a recorded verified bundle must let the kept route close: $(cat "$FOREIGN_CASE/stderr")"
  assert_equals "1 1" "$(retained_call_count) $(retained_tar_count)" "retained-bundle: the driver was not asked exactly once"
  assert_present "$(retained_record_path)" "retained-bundle: no retained record was written"
  assert_equals "only here" "$(cat "$FOREIGN_CASE/data/task-x1/nested-copy-preserved/$(printf '%s' "$FOREIGN_COPY" | shasum -a 256 | awk '{print $1}')/files/notes/unique.dat")" "retained-bundle: the selected ignored file is not in the preserve"
  assert_present "$FOREIGN_COPY/.git" "retained-bundle: the copy was removed"
  assert_grep "$bundle" "$FOREIGN_CASE/stderr" "retained-bundle: the bundle was not reported"
  pass "the kept-copy route closes around a copy whose unlanded commits a recorded verified bundle holds, as the header's mechanics allow"
}

# A nested task copy is not its enclosing task's reserved pool slot.
# Empty slot fields also occur on retries whose earlier cleanup wrote a marker.
# The slot's claim names another task, so an authorized drop retires this
# task's record and leaves the nested copy, as it does for a record that names
# the slot as prior_worktree=: nothing in that task's slot is administered.
test_empty_recorded_slot_nested_drop() {
  local case_dir slot copy head slot_head bundle rc
  make_bundle_copy_case empty-recorded-slot-nested-drop
  case_dir=$NESTED_CASE
  slot=$NESTED_SLOT
  copy=$NESTED_COPY
  head=$(git -C "$copy" rev-parse HEAD)
  slot_head=$(git -C "$slot" rev-parse HEAD)
  bundle=$BUNDLE_PATH
  write_meta "$case_dir" no-mistakes ship "$copy"
  printf 'slot=\n' >> "$case_dir/state/task-x1.meta"
  printf 'spawn_gen=teardown-test-task-x1\nslot=\n' > "$case_dir/state/task-x1.teardown-return-pending"
  printf 'task=other\nhome=%s\n' "$case_dir/home" > "${slot%/*}/.fm-slot-owner"
  printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"other"}]}\n' "$slot" \
    > "$case_dir/pool/treehouse-state.json"
  fm_write_meta "$case_dir/state/other.meta" "worktree=$slot" 'kind=ship'
  cp "$case_dir/state/other.meta" "$case_dir/other.before"
  cp "$case_dir/state/task-x1.meta" "$case_dir/task.before"
  cp "$case_dir/state/task-x1.teardown-return-pending" "$case_dir/pending.before"
  cp "${slot%/*}/.fm-slot-owner" "$case_dir/owner.before"
  cp "$case_dir/pool/treehouse-state.json" "$case_dir/lease.before"
  printf 'other task bytes\n' > "$slot/other.txt"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
case "\${1:-}" in pool-dir|status) exit 0 ;; esac
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
[ "\$*" = 'return --force $copy' ] || exit 1
exec git -C '$case_dir/project' worktree remove --force '$copy'
SH
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" --force > "$case_dir/no-drop.stdout" 2> "$case_dir/no-drop.stderr" || rc=$?
  expect_code 1 "$rc" 'empty recorded slot must not waive owner drop-file authorization'
  assert_grep 'requires --drop-file' "$case_dir/no-drop.stderr" 'missing owner authorization did not refuse'
  assert_no_grep 'REFUSED: reserved pool slot  lost its durable lease; retaining the task record and contents' \
    "$case_dir/no-drop.stderr" 'unauthorized empty-slot copy reached reserved-slot return'
  cmp -s "$case_dir/task.before" "$case_dir/state/task-x1.meta" || fail 'unauthorized drop changed task metadata'
  cmp -s "$case_dir/pending.before" "$case_dir/state/task-x1.teardown-return-pending" || fail 'unauthorized drop changed pending metadata'
  assert_present "$copy/.git" 'unauthorized drop removed the nested copy'
  assert_absent "$case_dir/treehouse.log" 'unauthorized drop reached the provider'

  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "empty recorded slot authorized nested drop refused: $(cat "$case_dir/stderr")"
  assert_no_grep 'REFUSED: reserved pool slot  lost its durable lease; retaining the task record and contents' \
    "$case_dir/stderr" 'empty slot entered reserved-slot return'
  assert_present "$copy/.git" 'authorized drop removed the nested copy in another task'"'"'s claimed slot'
  assert_equals "$head" "$(git -C "$copy" rev-parse HEAD)" 'authorized drop changed the nested copy HEAD'
  assert_absent "$case_dir/state/task-x1.meta" 'authorized drop retained task metadata'
  assert_absent "$case_dir/state/task-x1.teardown-return-pending" 'authorized drop retained pending metadata'
  cmp -s "$case_dir/other.before" "$case_dir/state/other.meta" || fail 'nested drop changed the enclosing owner record'
  cmp -s "$case_dir/owner.before" "${slot%/*}/.fm-slot-owner" || fail 'nested drop changed the enclosing claim'
  cmp -s "$case_dir/lease.before" "$case_dir/pool/treehouse-state.json" || fail 'nested drop changed the enclosing lease'
  assert_equals 'other task bytes' "$(cat "$slot/other.txt")" 'nested drop removed enclosing task bytes'
  assert_equals "$slot_head" "$(git -C "$slot" rev-parse HEAD)" 'nested drop changed enclosing task HEAD'
  if [ -s "$case_dir/treehouse.log" ]; then
    ! grep -q '^return' "$case_dir/treehouse.log" || fail 'nested drop returned a copy through the provider'
  fi
  cmp -s "$FM_TEST_DROP_WORDS" "$case_dir/data/task-x1/captain-drop.md" || fail 'owner drop words were not retained'
  git init -q --bare "$case_dir/restored.git"
  git -C "$case_dir/restored.git" fetch -q "$bundle" 'refs/heads/*:refs/heads/*' || fail 'verified bundle cannot restore commits'
  assert_equals 'recoverable work' "$(git -C "$case_dir/restored.git" show "$head:work.txt")" 'bundle lost the removed commit contents'
  pass 'empty recorded slot retires only the owner-authorized record, keeps the nested copy in the other task'"'"'s slot, and preserves its bundled commits and enclosing owner'
}

test_recorded_slot_lost_lease_still_refuses() {
  local case_dir slot rc=0
  make_nested_slot_case recorded-slot-lost-lease enclosing .claude/worktrees/x
  case_dir=$NESTED_CASE
  slot=$NESTED_SLOT
  printf 'slot=%s\n' "$slot" >> "$case_dir/state/task-x1.meta"
  printf 'spawn_gen=teardown-test-task-x1\nslot=%s\n' "$slot" > "$case_dir/state/task-x1.teardown-return-pending"
  cp "$case_dir/state/task-x1.meta" "$case_dir/task.before"
  cp "${slot%/*}/.fm-slot-owner" "$case_dir/owner.before"
  # Lose a real lease after reservation but before the final return check.
  cat > "$case_dir/fakebin/tmux" <<SH
$(fake_tmux_head "$case_dir")
if [ "\${1:-}" = kill-window ]; then
  printf '{"worktrees":[{"name":"1","path":"%s","leased":false}]}\n' '$slot' > '$case_dir/pool/treehouse-state.json'
fi
exit 0
SH
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'a real reserved slot that loses its lease must refuse'
  assert_grep "REFUSED: reserved pool slot $slot lost its durable lease; retaining the task record and contents" \
    "$case_dir/stderr" 'lost-lease refusal did not name the real slot'
  cmp -s "$case_dir/task.before" "$case_dir/state/task-x1.meta" || fail 'lost-lease refusal removed task metadata'
  cmp -s "$case_dir/owner.before" "${slot%/*}/.fm-slot-owner" || fail 'lost-lease refusal changed the claim'
  assert_present "$NESTED_COPY/.git" 'lost-lease refusal removed the nested copy'
  assert_present "$slot/.git" 'lost-lease refusal removed the real slot'
  assert_grep "slot=$slot" "$case_dir/state/task-x1.teardown-return-pending" 'lost-lease refusal lost its pending return'
  assert_absent "$case_dir/treehouse.log" 'lost-lease refusal returned the slot'
  pass 'a real recorded slot whose reserved lease is lost still refuses with its slot named'
}

# Same landed recorded-slot fixture as the lost-lease case, without the fault.
# Provider state records the observable release; it never touches a live pool.
test_recorded_slot_intact_lease_completes() {
  local case_dir slot rc=0
  make_nested_slot_case recorded-slot-intact-lease enclosing .claude/worktrees/x
  case_dir=$NESTED_CASE
  slot=$NESTED_SLOT
  printf 'slot=%s\n' "$slot" >> "$case_dir/state/task-x1.meta"
  printf 'spawn_gen=teardown-test-task-x1\nslot=%s\n' "$slot" > "$case_dir/state/task-x1.teardown-return-pending"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
case "\${1:-}" in pool-dir|status) exit 0 ;; esac
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
[ "\$*" = 'return --force $slot' ] || exit 1
printf '{"worktrees":[{"name":"1","path":"%s","leased":false}]}\n' '$slot' > '$case_dir/pool/treehouse-state.json'
SH
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "a real reserved slot with its lease intact must complete: $(cat "$case_dir/stderr")"
  assert_no_grep 'REFUSED:' "$case_dir/stderr" 'intact-lease completion printed a refusal'
  assert_equals "return --force $slot" "$(cat "$case_dir/treehouse.log")" 'intact lease did not return exactly the owned slot'
  assert_absent "$NESTED_COPY" 'intact-lease completion retained the nested copy'
  assert_absent "$case_dir/state/task-x1.meta" 'intact-lease completion retained task metadata'
  assert_absent "$case_dir/state/task-x1.teardown-return-pending" 'intact-lease completion retained pending metadata'
  assert_absent "${slot%/*}/.fm-slot-owner" 'intact-lease completion retained the task claim'
  assert_present "$slot/.git" 'intact-lease completion removed the reusable pool slot'
  assert_equals false "$(jq -r '.worktrees[0].leased' "$case_dir/pool/treehouse-state.json")" 'intact-lease completion retained the lease'
  pass 'a real recorded slot with an intact lease completes and releases only its owned slot'
}

test_verified_bundle_preserves_unlanded_copy() {
  local case_dir rc head digest mode second restored stored
  for mode in single multiple; do
    make_bundle_copy_case "bundle-$mode"
    case_dir=$NESTED_CASE
    head=$(git -C "$NESTED_COPY" rev-parse HEAD)
    second=
    if [ "$mode" = multiple ]; then
      second=$(git -C "$NESTED_COPY" commit-tree 'HEAD^{tree}' -p origin/main -m 'independent unpublished tip')
      git -C "$NESTED_SLOT" reset --hard -q "$second"
      record_preservation_bundle "$case_dir" "$NESTED_COPY" "$BUNDLE_PATH" --all || fail 'cannot bundle both tips'
    fi
    digest=$(shasum -a 256 "$BUNDLE_PATH" | awk '{print $1}')
    rc=0
    (umask 022; FM_HOME="$case_dir/home" run_teardown "$case_dir") > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "bundle-$mode: verified preservation must allow ordinary teardown: $(cat "$case_dir/stderr")"
    assert_absent "$NESTED_COPY" "bundle-$mode: preserved copy was not removed"
    assert_absent "$case_dir/state/task-x1.meta" "bundle-$mode: task was not retired"
    assert_grep "$BUNDLE_PATH" "$case_dir/stderr" 'bundle path not reported'
    assert_grep "$digest" "$case_dir/stderr" 'bundle digest not reported'
    assert_grep "$head" "$case_dir/stderr" 'preserved tip not reported'
    [ -z "$second" ] || assert_grep "$second" "$case_dir/stderr" 'second preserved tip not reported'
    restored="$case_dir/restored.git"
    git init -q --bare "$restored"
    stored="$case_dir/data/task-x1/preserved-bundles/$(cut -f2 "$case_dir/data/task-x1/preservation-bundles.tsv").bundle"
    assert_grep "$stored" "$case_dir/stderr" 'stored recovery path not reported'
    assert_equals "$digest" "$(shasum -a 256 "$stored" | awk '{print $1}')" 'stored bundle digest changed'
    assert_equals 600 "$(teardown_test_file_mode "$stored")" "bundle-$mode: the stored bundle is readable by other users"
    rm "$BUNDLE_PATH"
    git -C "$restored" bundle unbundle "$stored" >/dev/null || fail 'stored bundle cannot restore commits after source deletion'
    assert_equals 'recoverable work' "$(git -C "$restored" show "$head:work.txt")" 'preserved work cannot be recovered'
    [ -z "$second" ] || git -C "$restored" cat-file -e "$second^{commit}" || fail 'second tip cannot be recovered'
  done
  pass 'ordinary teardown removes a copy with one or two unpublished tips preserved in a verified recorded bundle'
}

# The recorded gate-409 case held its commits in a verified recorded bundle:
# the nested copy's commit, and in the second mode an independent tip at the
# slot root's HEAD. A record with no prior_worktree= line finishes exactly as
# the prior shape does on the identical fixture.
test_plain_nested_bundle_held_commits_match_the_prior_shape() {
  local mode shape case_dir rc second obs_enclosing obs_plain
  for mode in single multiple; do
    for shape in enclosing plain; do
      nested_fixture "bundle-pair-$mode-$shape" "$shape" mine landed
      case_dir=$NESTED_CASE
      printf 'recoverable work\n' > "$NESTED_COPY/work.txt"
      git -C "$NESTED_COPY" add work.txt
      git -C "$NESTED_COPY" commit -qm 'unpublished work'
      BUNDLE_PATH="$case_dir/bundles/work.bundle"
      if [ "$mode" = multiple ]; then
        second=$(git -C "$NESTED_COPY" commit-tree 'HEAD^{tree}' -p origin/main -m 'independent unpublished tip')
        git -C "$NESTED_SLOT" reset --hard -q "$second"
      fi
      record_preservation_bundle "$case_dir" "$NESTED_COPY" "$BUNDLE_PATH" --all || fail 'cannot create bundle fixture'
      rc=0
      nested_run "$case_dir" || rc=$?
      expect_code 0 "$rc" "bundle-pair-$mode-$shape: verified preservation must allow teardown: $(cat "$case_dir/stderr")"
      assert_nested_closed "$case_dir" "bundle-pair-$mode-$shape"
      if [ "$shape" = plain ]; then obs_plain=$(nested_observe "$case_dir" "$rc"); else obs_enclosing=$(nested_observe "$case_dir" "$rc"); fi
    done
    assert_equals "$obs_enclosing" "$obs_plain" "bundle-pair-$mode: the plain shape must equal the prior shape"
  done
  pass 'a plain nested record whose commits a verified recorded bundle holds finishes as the prior shape does'
}

test_invalid_preservation_bundle_refuses() {
  local shape case_dir rc reason refusal record second digest first size stock_bash_path
  for shape in missing-tip missing-slot-tip recorded-tip verify thin truncated hash no-record symlink malformed two-lines empty-field blank-tips; do
    stock_bash_path=
    refusal='REFUSED: the ship deliverable is not landed'
    make_bundle_copy_case "bundle-invalid-$shape"
    case_dir=$NESTED_CASE
    record="$case_dir/data/task-x1/preservation-bundles.tsv"
    case "$shape" in
      missing-tip)
        git -C "$NESTED_COPY" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'missing unpublished tip'
        second=$(git -C "$NESTED_COPY" rev-parse HEAD)
        reason="bundle does not list unlanded tip $second"
        ;;
      missing-slot-tip)
        second=$(git -C "$NESTED_COPY" commit-tree 'HEAD^{tree}' -p origin/main -m 'missing unpublished slot tip')
        git -C "$NESTED_SLOT" reset --hard -q "$second"
        reason="bundle does not list unlanded tip $second"
        refusal="REFUSED: returning pool slot $NESTED_SLOT would sweep away task task-x1's claimed pool slot $NESTED_SLOT, whose HEAD $second is neither landed nor held in custody under refs/fm/custody/task-x1/"
        ;;
      recorded-tip)
        digest=$(shasum -a 256 "$BUNDLE_PATH" | awk '{print $1}')
        printf '%s\t%s\t%s\n' "$BUNDLE_PATH" "$digest" "$(git -C "$NESTED_COPY" rev-parse origin/main)" > "$record"
        reason='record does not list unlanded tip'
        ;;
      verify)
        printf 'not a bundle\n' > "$BUNDLE_PATH"
        digest=$(shasum -a 256 "$BUNDLE_PATH" | awk '{print $1}')
        printf '%s\t%s\t%s\n' "$BUNDLE_PATH" "$digest" "$(git -C "$NESTED_COPY" rev-parse HEAD)" > "$record"
        reason='git bundle verify failed'
        ;;
      thin)
        first=$(git -C "$NESTED_COPY" rev-parse HEAD)
        printf 'later work\n' > "$NESTED_COPY/later.txt"
        git -C "$NESTED_COPY" add later.txt
        git -C "$NESTED_COPY" -c user.email=t@t -c user.name=t commit -qm 'later unpublished work'
        record_preservation_bundle "$case_dir" "$NESTED_COPY" "$BUNDLE_PATH.thin" "$first..fm/task-x1-v2" \
          || fail 'cannot create thin bundle fixture'
        git -C "$NESTED_COPY" bundle verify "$BUNDLE_PATH.thin" >/dev/null 2>&1 \
          || fail 'thin bundle fixture must pass verify inside its own copy'
        reason='bundle cannot be restored in an isolated repository'
        ;;
      truncated)
        size=$(wc -c < "$BUNDLE_PATH")
        head -c $((size - 16)) "$BUNDLE_PATH" > "$BUNDLE_PATH.cut"
        mv "$BUNDLE_PATH.cut" "$BUNDLE_PATH"
        digest=$(shasum -a 256 "$BUNDLE_PATH" | awk '{print $1}')
        printf '%s\t%s\t%s\n' "$BUNDLE_PATH" "$digest" "$(git bundle list-heads "$BUNDLE_PATH" | awk '{print $1}' | LC_ALL=C sort -u | paste -sd ' ' -)" > "$record"
        reason='bundle cannot be restored in an isolated repository'
        ;;
      hash)
        printf 'changed\n' >> "$BUNDLE_PATH"
        reason='sha256 does not match record'
        ;;
      no-record)
        rm "$record"
        reason='missing preservation record'
        ;;
      empty-field)
        printf '%s\t\t%s\n' "$BUNDLE_PATH" "$(git -C "$NESTED_COPY" rev-parse HEAD)" > "$record"
        reason='malformed preservation record in'
        ;;
      blank-tips)
        printf '%s\t%s\t \n' "$BUNDLE_PATH" "$(shasum -a 256 "$BUNDLE_PATH" | awk '{print $1}')" > "$record"
        reason='(no commit tips)'
        stock_bash_path="/bin:$PATH"
        ;;
      symlink)
        ln -s "$BUNDLE_PATH" "$case_dir/bundle-link"
        digest=$(shasum -a 256 "$BUNDLE_PATH" | awk '{print $1}')
        printf '%s\t%s\t%s\n' "$case_dir/bundle-link" "$digest" "$(git -C "$NESTED_COPY" rev-parse HEAD)" > "$record"
        reason='bundle is not a regular nonsymlink file'
        ;;
      malformed)
        printf 'missing fields\n' >> "$record"
        reason='exactly one line required'
        ;;
      two-lines)
        cp "$record" "$record.copy"
        cat "$record.copy" >> "$record"
        rm "$record.copy"
        reason='exactly one line required'
        ;;
    esac
    rc=0
    FM_HOME="$case_dir/home" FM_TEARDOWN_TEST_PATH="${stock_bash_path:-$PATH}" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "bundle-$shape: invalid preservation must refuse"
    assert_grep "$refusal" "$case_dir/stderr" "bundle-$shape: original refusal changed: $(cat "$case_dir/stderr")"
    assert_grep "$reason" "$case_dir/stderr" "bundle-$shape: missing predicate not named"
    assert_grep 'Create a self-contained external bundle' "$case_dir/stderr" "bundle-$shape: supported completing step missing"
    assert_present "$NESTED_COPY/.git" "bundle-$shape: copy was removed"
    assert_present "$case_dir/state/task-x1.meta" "bundle-$shape: task record was removed"
    assert_absent "$case_dir/treehouse.log" "bundle-$shape: pool slot was returned"
  done
  pass 'incomplete, unverifiable, changed, unrecorded, unsafe-path and malformed bundle records retain the original refusal'
}

# Source placement is irrelevant after admission; stored bytes must survive.
test_bundle_storage_inside_removal_root_refuses() {
  local shape case_dir rc target
  for shape in copy slot scratch state-cache; do
    make_bundle_copy_case "bundle-storage-$shape"
    case_dir=$NESTED_CASE
    case "$shape" in
      copy) target="$NESTED_COPY/.claude/preserved" ;;
      slot) target="$NESTED_SLOT/.claude/preserved" ;;
      scratch)
        target="$case_dir/tasktmp"
        printf 'tasktmp=%s\n' "$target" >> "$case_dir/state/task-x1.meta"
        ;;
      state-cache) target="$case_dir/state/.nm-read-cache-task-x1" ;;
    esac
    mkdir -p "$target"
    ln -s "$target" "$case_dir/data/task-x1/preserved-bundles"
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "bundle-storage-$shape: stored bytes would be removed"
    assert_grep 'bundle is inside task' "$case_dir/stderr" 'stored removal root not named'
    assert_present "$NESTED_COPY/.git" 'unsafe storage removed the copy'
    assert_present "$BUNDLE_PATH" 'unsafe storage removed the source'
    assert_present "$case_dir/state/task-x1.meta" 'unsafe storage removed task record'
    assert_absent "$case_dir/treehouse.log" 'unsafe storage returned slot'
  done
  pass 'stored bundles refuse aliases into only the actual cleanup removal roots'
}

test_bundle_storage_failure_keeps_copy() {
  local shape case_dir rc
  for shape in copy-error changed-bytes; do
    make_bundle_copy_case "bundle-store-$shape"
    case_dir=$NESTED_CASE
    cat > "$case_dir/fakebin/cp" <<SH
#!/usr/bin/env bash
case "\${2:-}" in
  */preserved-bundles/.bundle.*)
    [ '$shape' != copy-error ] || exit 1
    /bin/cp "\$@" || exit 1
    printf 'damaged stored bytes\\n' >> "\$2"
    exit 0 ;;
esac
exec /bin/cp "\$@"
SH
    chmod +x "$case_dir/fakebin/cp"
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "bundle-store-$shape: failed storage must refuse"
    assert_present "$NESTED_COPY/.git" 'storage failure removed the copy'
    assert_equals 'recoverable work' "$(cat "$NESTED_COPY/work.txt")" 'storage failure lost bytes'
    assert_present "$case_dir/state/task-x1.meta" 'storage failure removed task record'
    assert_absent "$case_dir/treehouse.log" 'storage failure returned slot'
    case "$shape" in
      copy-error) assert_grep 'bundle cannot be copied into task data' "$case_dir/stderr" 'copy error not named' ;;
      changed-bytes) assert_grep 'stored bundle sha256 does not match record' "$case_dir/stderr" 'stored digest mismatch not named' ;;
    esac
  done
  pass 'failed copying or mismatched stored bytes retain the copy and commits'
}

# Admission copies the bundle into task data once; every later proof of the
# same teardown reuses the stored copy at its fixed path after a digest check.
test_bundle_admission_stores_once() {
  local case_dir rc proofs
  make_bundle_copy_case bundle-store-once
  case_dir=$NESTED_CASE
  : > "$case_dir/stored-copies.log"
  cat > "$case_dir/fakebin/cp" <<SH
#!/usr/bin/env bash
case "\${2:-}" in
  */preserved-bundles/.bundle.*) printf '%s\\n' "\$2" >> '$case_dir/stored-copies.log' ;;
esac
exec /bin/cp "\$@"
SH
  chmod +x "$case_dir/fakebin/cp"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "bundle-store-once: verified preservation must allow ordinary teardown: $(cat "$case_dir/stderr")"
  proofs=$(grep -c '^teardown: preserved unlanded commits in bundle ' "$case_dir/stderr")
  [ "$proofs" -ge 2 ] || fail "bundle-store-once: the fixture ran $proofs bundle proofs, fewer than two"
  assert_equals 1 "$(wc -l < "$case_dir/stored-copies.log" | tr -d ' ')" 'bundle-store-once: a later proof copied the bundle again'
  pass 'one teardown copies a preservation bundle into task data once and reuses it for later proofs'
}

# A bundle stored again after the entry preflight is staged in the private run
# directory and published 0600, as the first store is, under the usual umask
# 022 and whatever the source bundle's own mode (default, 0400, 0755). The endpoint close stand-in drops the stored copy so a later proof
# of the same teardown must store it again from the source.
test_bundle_stored_after_entry_is_owner_only() {
  local case_dir rc stored mode
  for mode in default 400 755; do
  make_bundle_copy_case "bundle-store-after-entry-$mode"
  case_dir=$NESTED_CASE
  [ "$mode" = default ] || chmod "$mode" "$BUNDLE_PATH"
  : > "$case_dir/run-dir-stages.log"
  cat > "$case_dir/fakebin/tmux" <<SH
$(fake_tmux_head "$case_dir")
case "\${1:-}" in kill-*) rm -f '$case_dir/data/task-x1/preserved-bundles/'*.bundle ;; esac
exit 0
SH
  cat > "$case_dir/fakebin/cp" <<SH
#!/usr/bin/env bash
case "\${2:-}" in
  */.teardown-run.*/bundle-*) printf '%s\\n' "\$2" >> '$case_dir/run-dir-stages.log' ;;
esac
exec /bin/cp "\$@"
SH
  chmod +x "$case_dir/fakebin/tmux" "$case_dir/fakebin/cp"
  rc=0
  (umask 022; FM_HOME="$case_dir/home" run_teardown "$case_dir") > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "bundle-store-after-entry: verified preservation must allow ordinary teardown: $(cat "$case_dir/stderr")"
  [ -s "$case_dir/run-dir-stages.log" ] || fail "bundle-store-after-entry: no proof after the entry preflight stored the bundle again"
  stored="$case_dir/data/task-x1/preserved-bundles/$(cut -f2 "$case_dir/data/task-x1/preservation-bundles.tsv").bundle"
  assert_present "$stored" "bundle-store-after-entry: the stored bundle is missing"
  assert_equals 600 "$(teardown_test_file_mode "$stored")" "bundle-store-after-entry-$mode: the stored bundle is not exactly owner read-write"
  done
  pass 'a bundle stored again after the entry preflight is published 0600 whatever the source bundle mode'
}

test_bundle_sources_and_durable_home_locations() {
  local shape case_dir rc stored head restored
  for shape in source-copy source-pool source-state source-scratch home-worktree home-pool; do
    make_bundle_copy_case "bundle-location-$shape"
    case_dir=$NESTED_CASE
    head=$(git -C "$NESTED_COPY" rev-parse HEAD)
    case "$shape" in
      source-copy) BUNDLE_PATH="$NESTED_COPY/.claude/source.bundle" ;;
      source-pool) BUNDLE_PATH="$case_dir/pool/source.bundle" ;;
      source-state) BUNDLE_PATH="$case_dir/state/.nm-read-cache-task-x1/source.bundle" ;;
      source-scratch)
        printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
        BUNDLE_PATH="$case_dir/tasktmp/source.bundle"
        ;;
      home-worktree|home-pool)
        if [ "$shape" = home-worktree ]; then
          stored="$case_dir/project/.claude/home-data"
        else
          stored="$case_dir/pool/home-data"
        fi
        mkdir -p "$stored"
        ln -s "$stored" "$case_dir/data/task-x1/preserved-bundles"
        ;;
    esac
    record_preservation_bundle "$case_dir" "$NESTED_COPY" "$BUNDLE_PATH" --all || fail 'cannot create source fixture'
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "bundle-location-$shape: safe storage must allow cleanup: $(cat "$case_dir/stderr")"
    assert_absent "$NESTED_COPY" 'copy not removed'
    stored="$case_dir/data/task-x1/preserved-bundles/$(cut -f2 "$case_dir/data/task-x1/preservation-bundles.tsv").bundle"
    rm -f "$BUNDLE_PATH"
    restored="$case_dir/restored.git"
    git init -q --bare "$restored"
    git -C "$restored" fetch -q "$stored" "$head:refs/heads/recovered" || fail 'stored copy cannot restore after source removal'
    assert_equals 'recoverable work' "$(git -C "$restored" show "$head:work.txt")" 'restored commit lost bytes'
  done
  pass 'temporary sources and durable homes inside other worktrees or pool folders retain recoverable commits'
}

# A bundle whose pack passes bundle verify and a connectivity-only fsck can still
# hold a commit that no strict reader accepts (here: author and committer are not
# valid idents). Such a bundle does not preserve the work, so the isolated
# restore must run fsck --strict and refuse, keeping the copy, bundle and record.
test_bundle_with_malformed_commit_refuses() {
  local case_dir rc record tree parent bad
  make_bundle_copy_case bundle-malformed-commit
  case_dir=$NESTED_CASE
  record="$case_dir/data/task-x1/preservation-bundles.tsv"
  tree=$(git -C "$NESTED_COPY" rev-parse 'HEAD^{tree}')
  parent=$(git -C "$NESTED_COPY" rev-parse origin/main)
  bad=$(printf 'tree %s\nparent %s\nauthor not an ident\ncommitter not an ident\n\nmalformed commit\n' "$tree" "$parent" \
    | git -C "$NESTED_COPY" hash-object -t commit -w --literally --stdin) || fail 'cannot create malformed commit fixture'
  git -C "$NESTED_COPY" update-ref HEAD "$bad" || fail 'cannot point the copy at the malformed commit'
  record_preservation_bundle "$case_dir" "$NESTED_COPY" "$BUNDLE_PATH" --all || fail 'cannot bundle the malformed commit'
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'bundle-malformed-commit: a bundle holding a malformed commit must refuse'
  assert_present "$NESTED_COPY/.git" 'bundle-malformed-commit: copy was removed'
  assert_present "$BUNDLE_PATH" 'bundle-malformed-commit: the preservation bundle was deleted'
  assert_present "$record" 'bundle-malformed-commit: the preservation record was deleted'
  assert_present "$case_dir/state/task-x1.meta" 'bundle-malformed-commit: task record was removed'
  assert_absent "$case_dir/treehouse.log" 'bundle-malformed-commit: pool slot was returned'
  assert_grep 'REFUSED: the ship deliverable is not landed' "$case_dir/stderr" 'bundle-malformed-commit: original refusal changed'
  assert_grep 'bundle cannot be restored in an isolated repository' "$case_dir/stderr" 'bundle-malformed-commit: restore refusal not named'
  pass 'a bundle that holds a structurally invalid commit never counts as preservation'
}

make_sibling_unpushed_work() {  # <case-dir>
  local case_dir=$1
  git -C "$case_dir/project" worktree add -q -b fm/sibling "$case_dir/sibling" main
  printf 'sibling in flight\n' > "$case_dir/sibling/sibling.txt"
  git -C "$case_dir/sibling" add sibling.txt
  git -C "$case_dir/sibling" -c user.email=t@t -c user.name=t commit -qm 'sibling unpublished work'
  SIBLING_HEAD=$(git -C "$case_dir/sibling" rev-parse HEAD)
}

test_bundle_ignores_branches_other_worktrees_hold() {
  local case_dir rc
  make_bundle_copy_case bundle-sibling
  case_dir=$NESTED_CASE
  make_sibling_unpushed_work "$case_dir"
  git -C "$case_dir/project" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'project clone local commit'
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "bundle-sibling: another worktree's unpushed branch must not block this copy: $(cat "$case_dir/stderr")"
  assert_absent "$NESTED_COPY" 'bundle-sibling: preserved copy was not removed'
  assert_absent "$case_dir/state/task-x1.meta" 'bundle-sibling: task was not retired'
  assert_equals "$SIBLING_HEAD" "$(git -C "$case_dir/sibling" rev-parse HEAD)" 'bundle-sibling: sibling worktree lost its commit'
  assert_present "$case_dir/sibling/sibling.txt" 'bundle-sibling: sibling worktree was disturbed'
  pass 'a branch another worktree has checked out never has to be in this copy'"'"'s bundle'
}

test_bundle_covers_a_removed_copys_branch_without_other_worktrees() {
  local case_dir rc
  make_bundle_copy_case bundle-gone
  case_dir=$NESTED_CASE
  make_sibling_unpushed_work "$case_dir"
  git -C "$case_dir/project" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'project clone local commit'
  git -C "$case_dir/project" worktree remove --force "$NESTED_COPY"
  assert_absent "$NESTED_COPY" 'bundle-gone: setup did not remove the nested copy'
  mkdir -p "$case_dir/project/.claude/durable-task-data"
  ln -s "$case_dir/project/.claude/durable-task-data" "$case_dir/data/task-x1/preserved-bundles"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "bundle-gone: a removed copy's branch held by its bundle must finish: $(cat "$case_dir/stderr")"
  assert_grep "$BUNDLE_PATH" "$case_dir/stderr" 'bundle-gone: bundle path not reported'
  assert_grep "return --force $NESTED_SLOT" "$case_dir/treehouse.log" 'bundle-gone: the slot was not returned'
  assert_absent "$case_dir/state/task-x1.meta" 'bundle-gone: task was not retired'
  pass 'a removed copy'"'"'s branch is judged by its own bundle, not by the project clone or sibling worktrees'
}

test_bundle_survives_a_stale_registered_worktree() {
  local case_dir rc
  make_bundle_copy_case bundle-stale
  case_dir=$NESTED_CASE
  git -C "$case_dir/project" worktree add -q -b fm/stale "$case_dir/stale" main
  rm -rf "$case_dir/stale"
  git -C "$case_dir/project" worktree list --porcelain | grep -q '^prunable' \
    || fail 'bundle-stale: setup left no stale registered worktree'
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "bundle-stale: a deleted but still registered worktree must not block a valid bundle: $(cat "$case_dir/stderr")"
  assert_absent "$NESTED_COPY" 'bundle-stale: preserved copy was not removed'
  assert_absent "$case_dir/state/task-x1.meta" 'bundle-stale: task was not retired'
  pass 'a deleted but still registered worktree does not block a valid recorded bundle'
}

test_bundle_ignores_unrelated_unheld_tip() {
  local case_dir rc stale_head
  make_bundle_copy_case bundle-unheld-tip
  case_dir=$NESTED_CASE
  stale_head=$(git -C "$NESTED_COPY" commit-tree 'HEAD^{tree}' -p origin/main -m 'unrelated unpublished work')
  git -C "$NESTED_COPY" update-ref refs/heads/fm/unrelated "$stale_head"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "unrelated unheld branches survive this teardown: $(cat "$case_dir/stderr")"
  assert_absent "$NESTED_COPY" 'bundle-unheld-tip: preserved copy was not removed'
  assert_equals "$stale_head" "$(git -C "$case_dir/project" rev-parse refs/heads/fm/unrelated)" 'unrelated branch was deleted or moved'
  assert_equals 'recoverable work' "$(git -C "$case_dir/project" show "$stale_head:work.txt")" 'unrelated branch lost bytes'
  pass 'unrelated unheld branches need not be bundled because teardown leaves their refs and bytes intact'
}

# Counts the isolated-restore fetches teardown makes: each one reads the
# recorded bundle by path into a scratch repository.
install_restore_fetch_counter() {  # <case-dir>
  local case_dir=$1
  : > "$case_dir/restore-fetches"
  cat > "$case_dir/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" fetch --quiet "*".bundle "*) printf 'fetch\n' >> "$case_dir/restore-fetches" ;;
esac
exec "\${REAL_GIT_FOR_TEST:?}" "\$@"
SH
  chmod +x "$case_dir/fakebin/git"
}

test_bundle_restore_runs_once_per_unchanged_proof() {
  local case_dir rc proofs
  make_bundle_copy_case bundle-memo
  case_dir=$NESTED_CASE
  install_restore_fetch_counter "$case_dir"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "bundle-memo: a verified bundle must allow ordinary teardown: $(cat "$case_dir/stderr")"
  proofs=$(grep -c 'preserved unlanded commits in bundle' "$case_dir/stderr" || true)
  [ "$proofs" -ge 2 ] || fail "bundle-memo: fixture made only $proofs proof; it cannot show a repeated proof"
  assert_equals 1 "$(wc -l < "$case_dir/restore-fetches" | tr -d ' ')" 'bundle-memo: repeated proofs of one bundle restored it more than once'
  pass 'repeated proofs of one unchanged bundle run the isolated restore once'
}

test_bundle_restore_memo_misses_a_changed_record_or_bundle() {
  local shape case_dir rc head tips size
  for shape in recorded-tips bundle-bytes; do
    make_bundle_copy_case "bundle-memo-$shape"
    case_dir=$NESTED_CASE
    install_restore_fetch_counter "$case_dir"
    head=$(git -C "$NESTED_COPY" rev-parse HEAD)
    case "$shape" in
      recorded-tips)
        cat > "$case_dir/fakebin/tmux" <<SH
$(fake_tmux_head "$case_dir")
case "\${1:-}" in kill-*) printf '%s\t%s\t%s\n' '$BUNDLE_PATH' "\$(shasum -a 256 '$BUNDLE_PATH' | awk '{print \$1}')" '$head' > '$case_dir/data/task-x1/preservation-bundles.tsv' ;; esac
exit 0
SH
        ;;
      bundle-bytes)
        size=$(wc -c < "$BUNDLE_PATH")
        tips=$(git bundle list-heads "$BUNDLE_PATH" | awk '{print $1}' | LC_ALL=C sort -u | paste -sd ' ' -)
        cat > "$case_dir/fakebin/tmux" <<SH
$(fake_tmux_head "$case_dir")
case "\${1:-}" in kill-*)
  head -c $((size - 16)) '$BUNDLE_PATH' > '$BUNDLE_PATH.cut' && mv '$BUNDLE_PATH.cut' '$BUNDLE_PATH'
  printf '%s\t%s\t%s\n' '$BUNDLE_PATH' "\$(shasum -a 256 '$BUNDLE_PATH' | awk '{print \$1}')" '$tips' > '$case_dir/data/task-x1/preservation-bundles.tsv' ;;
esac
exit 0
SH
        ;;
    esac
    rc=0
    FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    assert_equals 2 "$(wc -l < "$case_dir/restore-fetches" | tr -d ' ')" "bundle-memo-$shape: a changed proof reused the remembered restore"
    case "$shape" in
      recorded-tips)
        expect_code 0 "$rc" "bundle-memo-$shape: a narrower valid record must still allow teardown: $(cat "$case_dir/stderr")"
        ;;
      bundle-bytes)
        expect_code 1 "$rc" "bundle-memo-$shape: a truncated bundle must refuse at the final proof"
        assert_grep 'bundle cannot be restored in an isolated repository' "$case_dir/stderr" "bundle-memo-$shape: the truncated bundle was not refused"
        assert_present "$NESTED_COPY/.git" "bundle-memo-$shape: copy was removed"
        assert_present "$case_dir/state/task-x1.meta" "bundle-memo-$shape: task record was removed"
        ;;
    esac
  done
  pass 'a changed recorded tip set or changed bundle bytes is proved again, not taken from the remembered restore'
}

test_bundle_restore_memo_is_keyed_by_object_format() {
  local case_dir sha1_copy sha256_copy bundle digest tips rc=0
  case_dir=$(make_case bundle-memo-format)
  sha1_copy="$case_dir/sha1-repo"
  sha256_copy="$case_dir/sha256-repo"
  git init -q "$sha1_copy"
  git init -q --object-format=sha256 "$sha256_copy" 2>/dev/null || {
    echo "skip: this git cannot create sha256 repositories"
    return 0
  }
  git -C "$sha1_copy" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'sha1 work'
  bundle="$case_dir/bundles/format.bundle"
  mkdir -p "${bundle%/*}"
  git -C "$sha1_copy" bundle create "$bundle" --all 2>/dev/null || fail 'cannot create the sha1 bundle'
  digest=$(shasum -a 256 "$bundle" | awk '{print $1}')
  tips=$(git bundle list-heads "$bundle" | awk '{print $1}' | LC_ALL=C sort -u | paste -sd ' ' -)
  install_restore_fetch_counter "$case_dir"
  PATH="$case_dir/fakebin:$PATH" bash -c '
    . "$1/bin/fm-teardown-nested-lib.sh"
    teardown_bundle_restorable "$2" "$3" "$4" "$5" || exit 11
    teardown_bundle_restorable "$2" "$3" "$4" "$5" || exit 12
    if teardown_bundle_restorable "$6" "$3" "$4" "$5"; then exit 13; fi
  ' _ "$ROOT" "$sha1_copy" "$bundle" "$digest" "$tips" "$sha256_copy" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "bundle-memo-format: restore memo harness failed: $(cat "$case_dir/stderr")"
  assert_equals 2 "$(wc -l < "$case_dir/restore-fetches" | tr -d ' ')" 'bundle-memo-format: the same bundle in another object format reused the remembered restore'
  pass 'the remembered restore is keyed by object format as well as bundle digest and tips'
}

# The same valid bundle accepted by an attended teardown must never authorize
# automatic cleanup, including an old merge notification for a different head.
test_unattended_teardown_refuses_bundle_only_copy() {
  local case_dir rc shape old now out
  for shape in idle-reap branch away quiet; do
    make_bundle_copy_case "bundle-unattended-$shape"
    case_dir=$NESTED_CASE
    rc=0
    case "$shape" in
      idle-reap)
        # The reaper parks a captain-held row before any teardown, so release
        # the call to reach the teardown refusal itself.
        tasks-axi unhold task-x1 --file "$case_dir/data/backlog.md" >/dev/null || fail 'cannot release the fixture hold'
        now=$(date +%s)
        old=$((now - 7200))
        append_pr_meta_url "$case_dir"
        printf 'harness=claude\n' >> "$case_dir/state/task-x1.meta"
        printf 'done [at=%s]: committed\n' "$old" > "$case_dir/state/task-x1.status"
        printf 'g1.1.1\n' > "$case_dir/state/task-x1.busy-gen"
        printf 'v1 gen=g1.1.1 seq=1 state=idle source=claude-hook event=Stop ts=%s\n' "$now" \
          > "$case_dir/state/task-x1.busy-state"
        printf 'fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\nexample/repo\n7\n' \
          > "$case_dir/state/task-x1.pr-poll-merge-notified"
        chmod 0600 "$case_dir/state/task-x1.pr-poll-merge-notified"
        fm_touch_epoch "$old" "$case_dir/state/task-x1.pr-poll-merge-notified"
        out=$(FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/code-root" \
          FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
          FM_CONFIG_OVERRIDE="$case_dir/config" NM_HOME="$case_dir/nm" \
          FM_IDLE_REAP_TEARDOWN_BIN="$TEARDOWN" PATH="$case_dir/fakebin:$PATH" \
          bash "$ROOT/bin/fm-idle-session-reap.sh" reap 2>&1) || rc=$?
        expect_code 0 "$rc" "idle sweep must report its refusal: $out"
        [[ "$out" == *$'teardown-refused\ttask-x1\t'* ]] \
          || fail "idle sweep did not attempt and refuse bundle-only cleanup: $out"
        assert_grep 'REFUSED: the ship deliverable is not landed' \
          "$case_dir/state/.idle-reap/task-x1.refused" 'idle refusal changed'
        ;;
      branch)
        FM_HOME="$case_dir/home" FM_SUPERVISION_ACTOR=branch run_teardown "$case_dir" \
          > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        ;;
      away|quiet)
        printf '%s\n' "$shape" > "$case_dir/state/.afk"
        FM_HOME="$case_dir/home" run_teardown "$case_dir" \
          > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
        ;;
    esac
    if [ "$shape" != idle-reap ]; then
      expect_code 1 "$rc" "$shape unattended teardown must refuse bundle-only cleanup"
      assert_grep 'recorded bundles require attended teardown' "$case_dir/stderr" 'missing attended-only reason'
      assert_grep 'REFUSED: the ship deliverable is not landed' "$case_dir/stderr" 'original refusal changed'
    fi
    assert_present "$NESTED_COPY/work.txt" "$shape: copy was removed"
    assert_present "$case_dir/state/task-x1.meta" "$shape: task record was removed"
    assert_present "$BUNDLE_PATH" "$shape: preservation bundle was removed"
    assert_absent "$case_dir/treehouse.log" "$shape: pool slot was returned"
  done
  pass 'idle reap, supervision branch and away or quiet cleanup refuse a copy held only by a bundle'
}

test_bundle_close_note_is_not_removal_authority() {
  local case_dir rc
  make_bundle_copy_case bundle-note-only
  case_dir=$NESTED_CASE
  seed_backlog_in_flight "$case_dir"
  tasks-axi 'done' task-x1 --note "preserved in bundle $BUNDLE_PATH, not landed" \
    --file "$case_dir/data/backlog.md" >/dev/null || fail 'cannot record the bookkeeping note'
  rm "$case_dir/data/task-x1/preservation-bundles.tsv"
  rc=0
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'the close note alone must not allow removal'
  assert_grep 'missing preservation record' "$case_dir/stderr" 'the note substituted for preservation proof'
  assert_grep 'REFUSED: the ship deliverable is not landed' "$case_dir/stderr" 'original refusal changed'
  assert_present "$NESTED_COPY/work.txt" 'the close note authorized copy removal'
  assert_present "$case_dir/state/task-x1.meta" 'the close note authorized record removal'
  assert_absent "$case_dir/treehouse.log" 'the close note authorized a pool return'
  pass 'a preserved-in-bundle close note is bookkeeping only, never removal authority'
}

teardown_test_cases=(
test_empty_recorded_slot_nested_drop
test_recorded_slot_lost_lease_still_refuses
test_recorded_slot_intact_lease_completes
test_the_kept_copy_route_accepts_a_recorded_verified_bundle_for_unlanded_commits
test_verified_bundle_preserves_unlanded_copy
test_plain_nested_bundle_held_commits_match_the_prior_shape
test_invalid_preservation_bundle_refuses
test_bundle_storage_inside_removal_root_refuses
test_bundle_storage_failure_keeps_copy
test_bundle_admission_stores_once
test_bundle_stored_after_entry_is_owner_only
test_bundle_sources_and_durable_home_locations
test_bundle_with_malformed_commit_refuses
test_bundle_ignores_branches_other_worktrees_hold
test_bundle_covers_a_removed_copys_branch_without_other_worktrees
test_bundle_survives_a_stale_registered_worktree
test_bundle_ignores_unrelated_unheld_tip
test_bundle_restore_runs_once_per_unchanged_proof
test_bundle_restore_memo_misses_a_changed_record_or_bundle
test_bundle_restore_memo_is_keyed_by_object_format
test_unattended_teardown_refuses_bundle_only_copy
test_bundle_close_note_is_not_removal_authority
)

fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
