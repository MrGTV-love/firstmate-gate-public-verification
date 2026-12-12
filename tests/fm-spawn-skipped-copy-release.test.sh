#!/usr/bin/env bash
# Regression tests for fm-spawn's end-of-spawn release of pool copies skipped for this task's own target.
# Shares tests/fm-spawn-pool-helpers.sh with tests/fm-spawn-pool-base-freshen.test.sh.
# Usage: bash tests/fm-spawn-skipped-copy-release.test.sh [test_function_name ...]
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-skipped-copy-release)
# Every spawn in this file runs with its detached home-summary refresh stubbed (tests/fixtures.sh fm_test_spawn_script).
export FM_TEST_STUB_SUMMARY_REFRESH=1
# shellcheck source=tests/fm-spawn-pool-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-spawn-pool-helpers.sh"

brief_with_base() { # <id> <base> [<intent>]
  fm_test_spawn_brief "$HOME_DIR" "$1" ${3:+"$3"}
  printf '\n# Setup\nYou are in a disposable git worktree of project, at a detached HEAD on a clean copy of its base branch.\nBase branch: %s\n' "$2" >> "$HOME_DIR/data/$1/brief.md"
  fm_test_contract_brief "$HOME_DIR/data/$1/brief.md"
}

# --- a copy skipped only for this task's own target is released when the spawn ends --------------------------
# The pool is a stateful fake treehouse (tests/fixtures.sh fm_test_pool_treehouse) over scratch copies, so each case reads
# which copies are still leased, to whom, and which `treehouse return` calls were made. Skipped copies sit at origin/main;
# the task's base branch feature/hub starts at the first commit, so a copy at origin/main is not a fast-forward to it and one
# at the first commit is. Every copy at origin/main is a commit origin/main keeps, so none of them holds work.

# make_target_skip_world <name> <id> <skipped-at-main> <usable-at-first>: the copies in the order the pane enters them.
# Sets SKIP_SLOTS, TH_STATE and SKIP_LOG (the fake treehouse's call log).
make_target_skip_world() {
  local name=$1 id=$2 skipped=$3 usable=$4 rec n slot
  rec=$(make_case "$name" "$id")
  read_case_record "$rec"
  git -C "$PROJECT_DIR" fetch --quiet origin
  git -C "$PROJECT_DIR" remote set-head origin "$DEFAULT_BRANCH" >/dev/null
  git -C "$CASE_DIR/publisher" checkout --quiet -b feature/hub "$INITIAL_SHA"
  printf 'only on feature/hub\n' > "$CASE_DIR/publisher/feature-only.txt"
  git -C "$CASE_DIR/publisher" add feature-only.txt
  git -C "$CASE_DIR/publisher" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm feature
  git -C "$CASE_DIR/publisher" push --quiet origin feature/hub
  brief_with_base "$id" feature/hub
  SKIP_SLOTS=()
  for ((n = 1; n <= skipped + usable; n++)); do
    if [ "$n" = 1 ]; then slot=$POOL_DIR; else slot="$CASE_DIR/pool$n"; git -C "$PROJECT_DIR" worktree add --quiet --detach "$slot" "$INITIAL_SHA"; fi
    [ "$n" -gt "$skipped" ] || git -C "$slot" checkout --quiet --detach "origin/$DEFAULT_BRANCH"
    SKIP_SLOTS+=("$slot")
  done
  make_skip_transport
  TH_STATE="$CASE_DIR/pool.json"
  fm_test_pool_treehouse "$FAKEBIN_DIR" "$TH_STATE" "$SKIP_LOG"
  for slot in "${SKIP_SLOTS[@]}"; do fm_test_pool_row "$TH_STATE" "$slot" || fail "a copy could not be added to the fake pool"; done
}

target_returns_of() { grep -c "^return $(cd "$1" && pwd -P) " "$SKIP_LOG" || true; }

assert_target_released() { # <slot> <id> <label>: not leased any more, and returned once, by path, under this task's holder
  local real
  real=$(cd "$1" && pwd -P)
  [ -z "$(fm_test_pool_holder "$TH_STATE" "$1")" ] || fail "$3: the copy is still leased to $(fm_test_pool_holder "$TH_STATE" "$1")"
  [ "$(target_returns_of "$1")" = 1 ] || fail "$3: the copy was not returned exactly once"$'\n'"$(cat "$SKIP_LOG")"
  assert_grep "return $real --if-lease-holder firstmate-skipped:$2" "$SKIP_LOG" "$3: the return did not name the copy and this task's holder"
}

assert_target_leased() { # <slot> <id> <label>
  [ "$(fm_test_pool_holder "$TH_STATE" "$1")" = "firstmate-skipped:$2" ] || fail "$3: the copy is no longer leased to firstmate-skipped:$2"
  [ "$(target_returns_of "$1")" = 0 ] || fail "$3: the copy was returned"
  assert_grep "$(cd "$1" && pwd -P)" "$HOME_DIR/data/$2/skipped-copies.tsv" "$3: its record row is gone"
}

test_a_failed_spawn_releases_the_copies_it_skipped_for_its_own_target() {
  local id out status slot
  id='pool-target-skip-fails'
  make_target_skip_world target-fails "$id" 3 0

  out=$(FM_FAKE_LAUNCH_LOG="$CASE_DIR/launch.log" run_spawn_skipping "$id" --mode direct-PR --yolo off --base-branch feature/hub)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn launched although every copy was skipped"$'\n'"$out"
  assert_no_launch "$CASE_DIR/launch.log"
  assert_contains "$out" "(not_fast_forward)" "the copies were not skipped for their own target"
  [ "$(grep -c '^lease --path' "$SKIP_LOG")" = 3 ] || fail "the three copies were not leased as skipped"$'\n'"$(cat "$SKIP_LOG")"
  for slot in "${SKIP_SLOTS[@]}"; do assert_target_released "$slot" "$id" "failed spawn"; done
  ! grep -Eq -- '--force|--all' "$SKIP_LOG" || fail "a return was forced or run for the whole pool"
  [ ! -s "$HOME_DIR/data/$id/skipped-copies.tsv" ] || fail "released rows were kept: $(cat "$HOME_DIR/data/$id/skipped-copies.tsv")"
  [ "$(awk -F'\t' '$2 == "intent"' "$HOME_DIR/data/$id/skipped-copies-released.tsv" | wc -l | tr -d ' ')" = 3 ] &&
    [ "$(awk -F'\t' '$2 == "released"' "$HOME_DIR/data/$id/skipped-copies-released.tsv" | wc -l | tr -d ' ')" = 3 ] ||
    fail "the ledger does not hold one intent and one result per release: $(cat "$HOME_DIR/data/$id/skipped-copies-released.tsv")"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "a failed spawn published task metadata"
  pass "a spawn that fails after skipping copies for its own target leaves none of them leased, each returned once by path"
}

test_a_spawn_that_succeeds_releases_the_copies_it_skipped_for_its_own_target() {
  local id out status
  id='pool-target-skip-succeeds'
  make_target_skip_world target-succeeds "$id" 2 1

  out=$(run_spawn "$id" --mode direct-PR --yolo off --base-branch feature/hub)
  status=$?
  expect_code 0 "$status" "the third copy fast-forwards to the base, so the spawn should launch"$'\n'"$out"
  assert_grep "worktree=${SKIP_SLOTS[2]}" "$HOME_DIR/state/$id.meta" "the task was not recorded on the usable copy"
  assert_target_released "${SKIP_SLOTS[0]}" "$id" "successful spawn, first copy"
  assert_target_released "${SKIP_SLOTS[1]}" "$id" "successful spawn, second copy"
  [ "$(target_returns_of "${SKIP_SLOTS[2]}")" = 0 ] || fail "the task's own copy was returned"
  [ ! -s "$HOME_DIR/data/$id/skipped-copies.tsv" ] || fail "released rows were kept"
  pass "a spawn that succeeds also returns the copies it skipped for its own target, and never the task's own copy"
}

# The population of the incident that this rule answers: 22 clean copies, none of which can fast-forward to the task's base.
test_a_failed_spawn_that_skipped_twenty_two_copies_for_its_own_target_leaves_none_leased() {
  local id out status slot count=0
  id='pool-target-skip-22-fails'
  make_target_skip_world target-22-fails "$id" 22 0

  out=$(FM_FAKE_LAUNCH_LOG="$CASE_DIR/launch.log" run_spawn_skipping "$id" --mode direct-PR --yolo off --base-branch feature/hub)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn launched although every copy was skipped"$'\n'"$out"
  assert_no_launch "$CASE_DIR/launch.log"
  [ "$(grep -c '^lease --path' "$SKIP_LOG")" = 22 ] || fail "the 22 copies were not leased as skipped"$'\n'"$(cat "$SKIP_LOG")"
  for slot in "${SKIP_SLOTS[@]}"; do
    assert_target_released "$slot" "$id" "failed spawn, 22 copies"
    count=$((count + 1))
  done
  [ "$count" = 22 ] || fail "$count copies were checked, not 22"
  [ "$(grep -c '^return ' "$SKIP_LOG")" = 22 ] || fail "22 returns were not made, one for each copy"$'\n'"$(grep '^return ' "$SKIP_LOG")"
  ! grep -Eq -- '--force|--all' "$SKIP_LOG" || fail "a return was forced or run for the whole pool"
  [ ! -s "$HOME_DIR/data/$id/skipped-copies.tsv" ] || fail "released rows were kept"
  [ "$(awk -F'\t' '$2 == "intent"' "$HOME_DIR/data/$id/skipped-copies-released.tsv" | wc -l | tr -d ' ')" = 22 ] &&
    [ "$(awk -F'\t' '$2 == "released"' "$HOME_DIR/data/$id/skipped-copies-released.tsv" | wc -l | tr -d ' ')" = 22 ] ||
    fail "the ledger does not hold one intent and one result per copy"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "a failed spawn published task metadata"
  pass "a spawn that fails after skipping 22 copies for its own target leaves none leased, each returned once by path"
}

test_a_spawn_that_succeeds_after_skipping_twenty_two_copies_returns_all_of_them() {
  local id out status slot count=0
  id='pool-target-skip-22-succeeds'
  make_target_skip_world target-22-succeeds "$id" 22 1

  out=$(run_spawn "$id" --mode direct-PR --yolo off --base-branch feature/hub)
  status=$?
  expect_code 0 "$status" "the last copy fast-forwards to the base, so the spawn should launch"$'\n'"$out"
  assert_grep "worktree=${SKIP_SLOTS[22]}" "$HOME_DIR/state/$id.meta" "the task was not recorded on the usable copy"
  for slot in "${SKIP_SLOTS[@]:0:22}"; do
    assert_target_released "$slot" "$id" "successful spawn, 22 copies"
    count=$((count + 1))
  done
  [ "$count" = 22 ] || fail "$count copies were checked, not 22"
  [ "$(target_returns_of "${SKIP_SLOTS[22]}")" = 0 ] || fail "the task's own copy was returned"
  [ ! -s "$HOME_DIR/data/$id/skipped-copies.tsv" ] || fail "released rows were kept"
  pass "a spawn that succeeds after skipping 22 copies for its own target returns all of them and never the task's own copy"
}

test_a_skipped_copy_that_fails_a_proof_stays_leased_and_recorded_when_its_neighbours_are_released() {
  local id out status
  id='pool-target-skip-mixed'
  make_target_skip_world target-mixed "$id" 3 1
  # Copy 1 is dirty (a reason that is not about the target), copy 2 is a clean copy at origin/main, copy 3 holds a commit no
  # branch keeps (skipped for the target, but its proof fails).
  printf 'keep this local work\n' > "${SKIP_SLOTS[0]}/uncommitted.txt"
  printf 'only here\n' > "${SKIP_SLOTS[2]}/only-here.txt"
  git -C "${SKIP_SLOTS[2]}" add only-here.txt
  git -C "${SKIP_SLOTS[2]}" -c user.name=T -c user.email=t@example.invalid commit -qm 'only here'

  out=$(run_spawn "$id" --mode direct-PR --yolo off --base-branch feature/hub)
  status=$?
  expect_code 0 "$status" "the fourth copy fast-forwards to the base, so the spawn should launch"$'\n'"$out"
  assert_contains "$out" "(dirty_tree)" "the dirty copy was not skipped for its own reason"
  assert_target_leased "${SKIP_SLOTS[0]}" "$id" "dirty copy"
  assert_target_released "${SKIP_SLOTS[1]}" "$id" "clean copy at origin's tip"
  assert_target_leased "${SKIP_SLOTS[2]}" "$id" "copy with an unlanded commit"
  assert_contains "$out" "holds a commit that origin/$DEFAULT_BRANCH does not have" "the refusal did not name the unlanded commit"
  [ "$(wc -l < "$HOME_DIR/data/$id/skipped-copies.tsv" | tr -d ' ')" = 2 ] || fail "the record should keep exactly the two copies still leased"
  grep -q 'only here' "${SKIP_SLOTS[2]}/only-here.txt" && [ -f "${SKIP_SLOTS[0]}/uncommitted.txt" ] || fail "work in a copy that stayed leased was lost"
  pass "a dirty copy and a copy with an unlanded commit stay leased and recorded while a clean neighbour is released"
}

test_a_spawn_returns_no_copy_whose_intent_cannot_be_recorded() {
  local id out status slot
  if [ "$(id -u)" = 0 ]; then echo "skip - a read-only file does not stop root"; return 0; fi
  id='pool-target-skip-ledger'
  make_target_skip_world target-ledger "$id" 2 0
  # The ledger cannot take a line (a read-only file), so no intent can be appended: the spawn still fails for its own reason,
  # and returns nothing.
  mkdir -p "$HOME_DIR/data/$id"
  : > "$HOME_DIR/data/$id/skipped-copies-released.tsv"
  chmod 444 "$HOME_DIR/data/$id/skipped-copies-released.tsv"

  out=$(FM_FAKE_LAUNCH_LOG="$CASE_DIR/launch.log" run_spawn_skipping "$id" --mode direct-PR --yolo off --base-branch feature/hub)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn launched although every copy was skipped"$'\n'"$out"
  for slot in "${SKIP_SLOTS[@]}"; do assert_target_leased "$slot" "$id" "unrecorded intent"; done
  assert_contains "$out" "its intent to return it could not be appended to the audit" "the refusal did not say why"
  pass "a spawn whose ledger cannot take an intent returns no copy, and leaves each one leased and recorded"
}

test_a_copy_whose_lease_is_not_exactly_this_tasks_is_never_returned_by_the_spawn() {
  local id out status
  id='pool-target-skip-other-holder'
  make_target_skip_world target-other-holder "$id" 1 1

  out=$(FM_TEST_LEASE_AS=recovered-holder run_spawn "$id" --mode direct-PR --yolo off --base-branch feature/hub)
  status=$?
  expect_code 0 "$status" "the second copy fast-forwards to the base, so the spawn should launch"$'\n'"$out"
  [ "$(fm_test_pool_holder "$TH_STATE" "${SKIP_SLOTS[0]}")" = recovered-holder ] || fail "a lease that is not this task's was changed"
  [ "$(target_returns_of "${SKIP_SLOTS[0]}")" = 0 ] || fail "a copy whose pool holder is not firstmate-skipped:$id was returned"
  assert_contains "$out" "not this task's to release" "the other holder was not explained"
  pass "a copy the pool shows under another holder is never returned by the spawn"
}

test_a_copy_that_changes_during_the_move_is_not_released_by_the_end_of_the_spawn() {
  local id out status real_git
  id='pool-target-skip-changed'
  make_target_skip_world target-changed "$id" 1 1
  real_git=$(command -v git)
  # The second copy fast-forwards, and is changed under the move: it is held and refused, no skip-and-continue copy, so
  # nothing may return it; the first copy, skipped for the task's own target before, is still returned.
  cat > "$FAKEBIN_DIR/git" <<SH
#!/usr/bin/env bash
case "\$*" in *' merge --ff-only'*) printf 'late edit\n' >> '${SKIP_SLOTS[1]}/README.md' ;; esac
exec '$real_git' "\$@"
SH
  chmod +x "$FAKEBIN_DIR/git"
  out=$(FM_FAKE_LAUNCH_LOG="$CASE_DIR/launch.log" run_spawn "$id" --mode direct-PR --yolo off --base-branch feature/hub)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn launched on a copy that changed during the move"$'\n'"$out"
  assert_no_launch "$CASE_DIR/launch.log"
  assert_target_released "${SKIP_SLOTS[0]}" "$id" "the copy skipped for the target"
  assert_target_leased "${SKIP_SLOTS[1]}" "$id" "the copy held after a doubt"
  grep -q 'late edit' "${SKIP_SLOTS[1]}/README.md" || fail "the late edit is gone"
  pass "a copy held and refused after a doubt stays leased while a copy skipped for the target is returned"
}

test_a_copy_skipped_for_another_reason_stays_leased_even_when_it_is_clean_by_the_end() {
  local id out status
  id='pool-target-skip-reason-gate'
  make_target_skip_world target-reason-gate "$id" 1 1
  # The first copy is skipped as dirty_tree, a reason that is not about the task's target. Its work is removed when the
  # second get is typed, so by the end of the spawn every proof of the release would hold: only the reason keeps it leased.
  printf 'keep this local work\n' > "${SKIP_SLOTS[0]}/uncommitted.txt"
  # shellcheck disable=SC2016 # The hook is evaluated by the fake get, which expands $n there.
  out=$(FM_TEST_AT_GET='[ "$n" != 2 ] || rm -f "'"${SKIP_SLOTS[0]}"'/uncommitted.txt"' run_spawn "$id" --mode direct-PR --yolo off --base-branch feature/hub)
  status=$?
  expect_code 0 "$status" "the second copy fast-forwards to the base, so the spawn should launch"$'\n'"$out"
  assert_contains "$out" "(dirty_tree)" "the first copy was not skipped as dirty"
  [ ! -e "${SKIP_SLOTS[0]}/uncommitted.txt" ] || fail "the first copy's work was not removed before the spawn ended"
  [ -z "$(git -C "${SKIP_SLOTS[0]}" status --porcelain)" ] || fail "the first copy is not clean at the end of the spawn"
  assert_target_leased "${SKIP_SLOTS[0]}" "$id" "a clean copy skipped as dirty_tree"
  pass "only the task's own target releases a copy: one skipped as dirty stays leased even when it is clean again"
}

test_an_interrupted_spawn_releases_the_copies_it_skipped_for_its_own_target() {
  local id slot pid waited=0 n
  id='pool-target-skip-interrupted'
  make_target_skip_world target-interrupted "$id" 2 0
  # Real time: the spawn polls for a third copy that never comes. Its own process group is interrupted once both copies are
  # leased, as a terminal's interrupt would reach it; the end of the spawn then runs the release.
  set -m
  # shellcheck disable=SC2016 # The hook is evaluated by the fake get, which expands $n there.
  (FM_TEST_AT_GET='[ "$n" != 3 ] || sleep 60' run_spawn "$id" --mode direct-PR --yolo off --base-branch feature/hub > "$CASE_DIR/spawn.out" 2>&1 </dev/null) &
  pid=$!
  set +m
  n=0
  while [ "$(cat "$HOME_DIR/data/$id/skipped-copies.tsv" 2>/dev/null | wc -l | tr -d ' ')" != 2 ] && [ "$n" -lt 600 ]; do sleep 0.1; n=$((n + 1)); done
  [ "$(cat "$HOME_DIR/data/$id/skipped-copies.tsv" 2>/dev/null | wc -l | tr -d ' ')" = 2 ] || { kill -KILL -- "-$pid" 2>/dev/null; fail "the spawn never recorded both skipped copies"$'\n'"$(cat "$CASE_DIR/spawn.out")"; }
  kill -TERM -- "-$pid"
  # The whole group must be gone: the wrapper subshell ends at once, the spawn only after its end-of-spawn release.
  while kill -0 -- "-$pid" 2>/dev/null && [ "$waited" -lt 600 ]; do sleep 0.1; waited=$((waited + 1)); done
  ! kill -0 -- "-$pid" 2>/dev/null || { kill -KILL -- "-$pid" 2>/dev/null; fail "the interrupted spawn did not end"; }
  wait "$pid" 2>/dev/null || true
  for slot in "${SKIP_SLOTS[@]}"; do assert_target_released "$slot" "$id" "interrupted spawn"; done
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "an interrupted spawn published task metadata"
  pass "a spawn ended by a signal returns the copies it skipped for its own target"
}


ALL_TESTS=(
  test_a_failed_spawn_releases_the_copies_it_skipped_for_its_own_target
  test_a_spawn_that_succeeds_releases_the_copies_it_skipped_for_its_own_target
  test_a_failed_spawn_that_skipped_twenty_two_copies_for_its_own_target_leaves_none_leased
  test_a_spawn_that_succeeds_after_skipping_twenty_two_copies_returns_all_of_them
  test_a_skipped_copy_that_fails_a_proof_stays_leased_and_recorded_when_its_neighbours_are_released
  test_a_spawn_returns_no_copy_whose_intent_cannot_be_recorded
  test_a_copy_whose_lease_is_not_exactly_this_tasks_is_never_returned_by_the_spawn
  test_a_copy_that_changes_during_the_move_is_not_released_by_the_end_of_the_spawn
  test_a_copy_skipped_for_another_reason_stays_leased_even_when_it_is_clean_by_the_end
  test_an_interrupted_spawn_releases_the_copies_it_skipped_for_its_own_target
)
if [ "$#" -gt 0 ]; then
  fm_test_run_cases -- "$@"
else
  fm_test_run_cases "${ALL_TESTS[@]}" --
fi

echo "# all fm-spawn-skipped-copy-release tests passed"
