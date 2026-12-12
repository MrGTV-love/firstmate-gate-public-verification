#!/usr/bin/env bash
# Regression tests for bin/fm-release-skipped-copies.sh and the proofs of bin/fm-skipped-copy-lib.sh: the supported release
# of the pool copies a failed spawn left leased as firstmate-skipped:<task> with no task record.
#
# Every case runs the real command against a scratch pool: real git copies, real processes and open files, and a fake
# treehouse whose pool state the test reads back (tests/fixtures.sh fm_test_pool_treehouse). One case drives the real
# treehouse binary on a scratch TREEHOUSE_ROOT. Nothing here touches a real pool, a real lease or any real copy.
# Usage: bash tests/fm-release-skipped-copies.test.sh [test_function_name ...]
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-release-skipped-copies)
# The branch a return resets to is read from the user's treehouse config when no treehouse.toml exists: never the real one.
export HOME="$TMP_ROOT/home"
mkdir -p "$HOME"
GIT_ID=(-c user.name='Firstmate Tests' -c user.email='tests@example.invalid')
HOLDER_PIDS=()
reap_holders() {
  local pid
  for pid in ${HOLDER_PIDS[@]+"${HOLDER_PIDS[@]}"}; do kill "$pid" 2>/dev/null; done
  fm_test_cleanup
}
trap reap_holders EXIT

# make_world <name>: a project with origin/main one commit ahead of the first commit, a fake pool, and an empty fm home.
# Sets W (the world), PROJECT, FIRST (the first commit), TIP (origin/main), HOME_DIR, STATE_FILE, LOG, RECORD and AUDIT.
make_world() {
  local name=$1 publisher
  W="$TMP_ROOT/$name"
  PROJECT="$W/project"
  publisher="$W/publisher"
  HOME_DIR="$W/home"
  AUDIT="$HOME_DIR/data/t1/skipped-copies-released.tsv"
  STATE_FILE="$W/pool.json"
  LOG="$W/treehouse.log"
  mkdir -p "$HOME_DIR/data"
  git init --quiet -b main "$PROJECT"
  printf 'base\n' > "$PROJECT/README.md"
  git -C "$PROJECT" add README.md
  git -C "$PROJECT" "${GIT_ID[@]}" commit -qm first
  FIRST=$(git -C "$PROJECT" rev-parse HEAD)
  git clone --quiet --bare "$PROJECT" "$W/origin.git"
  git -C "$PROJECT" remote add origin "file://$W/origin.git"
  git clone --quiet "file://$W/origin.git" "$publisher"
  printf 'advanced\n' > "$publisher/advanced-main.txt"
  git -C "$publisher" add advanced-main.txt
  git -C "$publisher" "${GIT_ID[@]}" commit -qm advance-main
  git -C "$publisher" push --quiet origin main
  git -C "$PROJECT" fetch --quiet origin
  git -C "$PROJECT" remote set-head origin main >/dev/null
  TIP=$(git -C "$PROJECT" rev-parse origin/main)
  fm_test_pool_treehouse "$W/fakebin" "$STATE_FILE" "$LOG"
  mkdir -p "$W/pool"
}

# add_copy <n> [<commit>] [<holder>]: pool copy <n>, detached at <commit> (default origin/main), leased to <holder> (default
# firstmate-skipped:t1; "-" for none) in the fake pool. Prints its real path.
add_copy() {
  local n=$1 commit=${2:-$TIP} holder=${3:-firstmate-skipped:t1} dir="$W/pool/$1/project"
  mkdir -p "$W/pool/$n"
  git -C "$PROJECT" worktree add --quiet --detach "$dir" "$commit"
  [ "$holder" != - ] || holder=
  fm_test_pool_row "$STATE_FILE" "$dir" "$holder" || fail "the copy could not be added to the fake pool"
  (cd "$dir" && pwd -P)
}

# record_row <copy> [<reason>] [<holder>]: a row of the task's skipped-copies.tsv, in the format bin/fm-spawn.sh writes.
record_row() {
  mkdir -p "$HOME_DIR/data/t1"
  printf '%s\t%s\t%s\t%s\n' "$1" "${2:-not_fast_forward}" "${3:-firstmate-skipped:t1}" 1795128073 >> "$HOME_DIR/data/t1/skipped-copies.tsv"
}

# run_release [<arg>...]: the command, with the fake pool first on PATH and this home. Sets OUT (both streams) and RC.
run_release() {
  RC=0
  OUT=$(FM_HOME="$HOME_DIR" PATH="$W/fakebin:$PATH" bash "$ROOT/bin/fm-release-skipped-copies.sh" "${@:-t1}" 2>&1 </dev/null) || RC=$?
}

returns_of() { grep -c "^return $1 " "$LOG" || true; }

# release_with_sync <mode>: calls fm_skipped_copy_release in a shell where fm_skipped_copy_audit_sync (the step that forces the
# ledger and its directory to disk) is replaced by a stand-in. The stand-in logs each call (the ledger's last event and how
# many rows the record still holds at that moment), then fails (fail), fails only after a written result line
# (fail-after-released), succeeds and then kills its own shell as a crash would (kill-after-sync), or succeeds (ok).
# Sets OUT and RC.
release_with_sync() {
  local mode=$1
  RC=0
  # shellcheck disable=SC2016 # The single-quoted bash -c program expands its own positional arguments.
  OUT=$(PATH="$W/fakebin:$PATH" SYNC_MODE="$mode" SYNC_LOG="$W/sync.log" SYNC_RECORD="$HOME_DIR/data/t1/skipped-copies.tsv" bash -c '
    set -u
    . "$1/bin/fm-timeout-lib.sh"
    . "$1/bin/fm-task-copy-lib.sh"
    . "$1/bin/fm-slot-provision-lib.sh"
    . "$1/bin/fm-skipped-copy-lib.sh"
    fm_skipped_copy_audit_sync() {
      local last
      last=$(tail -1 "$1" 2>/dev/null | cut -f2)
      printf "sync last=%s rows=%s\n" "$last" "$(grep -c . "$SYNC_RECORD" 2>/dev/null || echo 0)" >> "$SYNC_LOG"
      case "$SYNC_MODE" in
        fail) return 1 ;;
        fail-after-released) [ "$last" != released ] || return 1 ;;
        kill-after-sync) kill -KILL "$$" ;;
      esac
      return 0
    }
    fm_skipped_copy_release t1 "$2" "$3" "$4" 2>&1
  ' _ "$ROOT" "$HOME_DIR/data/t1/skipped-copies.tsv" "$AUDIT" "$PROJECT" 2>&1) || RC=$?
}

# audit_events <event> [<copy>]: how many lines of the ledger carry that event (for that copy, when one is named).
audit_events() { [ -f "$AUDIT" ] || { echo 0; return 0; }; awk -F'\t' -v e="$1" -v c="${2:-}" '$2 == e && (c == "" || $3 == c) { n++ } END { print n + 0 }' "$AUDIT"; }

# release_killed_at <window> [<arg>...]: the command, stopped by SIGKILL by the fake pool at the start or the end of its
# first return (window before or after), so the process dies in exactly that window. Sets OUT and RC.
release_killed_at() {
  local window=$1
  shift
  # shellcheck disable=SC2016 # The hook is evaluated by the fake pool, which expands it there.
  local hook='kill -KILL "$(cat "$FM_TEST_PIDFILE")"' envname=FM_TEST_AFTER_RETURN
  # Before the return the fake pool must stop too, or it would still free the copy after its caller was killed.
  [ "$window" != before ] || { envname=FM_TEST_BEFORE_RETURN; hook="$hook; exit 9"; }
  RC=0
  # shellcheck disable=SC2016 # The single-quoted bash -c program expands its own positional arguments.
  OUT=$(env "$envname=$hook" FM_TEST_PIDFILE="$W/release.pid" FM_HOME="$HOME_DIR" PATH="$W/fakebin:$PATH" \
    bash -c 'echo $$ > "$FM_TEST_PIDFILE"; exec bash "$1" "${@:2}"' _ "$ROOT/bin/fm-release-skipped-copies.sh" "${@:-t1}" 2>&1 </dev/null) || RC=$?
}

assert_leased() { # <copy> <label>
  [ "$(fm_test_pool_holder "$STATE_FILE" "$1")" = firstmate-skipped:t1 ] || fail "$2: the copy is no longer leased to firstmate-skipped:t1"
}

assert_released() { # <copy> <label>
  [ -z "$(fm_test_pool_holder "$STATE_FILE" "$1")" ] || fail "$2: the copy is still leased to $(fm_test_pool_holder "$STATE_FILE" "$1")"
  [ "$(returns_of "$1")" = 1 ] || fail "$2: the copy was not returned exactly once"$'\n'"$(cat "$LOG")"
}

record_rows() { cat "$HOME_DIR/data/t1/skipped-copies.tsv" 2>/dev/null || true; }

test_every_proof_holding_releases_each_copy_exactly_once() {
  local a b c
  make_world all-proofs-hold
  a=$(add_copy 1)
  b=$(add_copy 2 "$FIRST")
  c=$(add_copy 3)
  record_row "$a"; record_row "$b"; record_row "$c" head_not_target

  run_release
  expect_code 0 "$RC" "every proof holds, so the command should succeed"$'\n'"$OUT"
  assert_released "$a" copy-a
  assert_released "$b" copy-b
  assert_released "$c" copy-c
  assert_grep "return $a --if-lease-holder firstmate-skipped:t1" "$LOG" "the return did not name the copy and the holder"
  ! grep -Eq -- '--force|--all' "$LOG" || fail "a return was forced or run for the whole pool"$'\n'"$(cat "$LOG")"
  [ ! -s "$HOME_DIR/data/t1/skipped-copies.tsv" ] || fail "released rows were kept: $(record_rows)"
  [ "$(audit_events released)" = 3 ] && [ "$(audit_events intent)" = 3 ] || fail "the ledger does not hold one intent and one result per release: $(cat "$AUDIT")"
  [ "$(wc -l < "$AUDIT" | tr -d ' ')" = 6 ] || fail "the ledger holds lines that are not an intent or a release: $(cat "$AUDIT")"
  assert_grep "intent	$a	firstmate-skipped:t1	not_fast_forward	$TIP	refs/remotes/origin/main" "$AUDIT" \
    "the intent line did not carry the copy, holder, reason, HEAD and the ref that holds it"
  assert_grep "released	$a	firstmate-skipped:t1	not_fast_forward	$TIP	refs/remotes/origin/main" "$AUDIT" \
    "the result line did not carry the copy, holder, reason, HEAD and the ref that holds it"
  [ "$(awk -F'\t' -v c="$a" '$3 == c { print $2 }' "$AUDIT" | paste -sd, -)" = intent,released ] || fail "the intent is not before the result for $a"
  assert_contains "$OUT" "released 3, rows left in the record 0" "the summary did not say what happened"
  pass "a copy whose every proof holds is returned once, by path and holder, never forced, with an intent line before and a result line after"
}

test_a_rerun_after_a_partial_run_releases_only_the_remainder() {
  local a b c
  make_world rerun
  a=$(add_copy 1)
  b=$(add_copy 2)
  c=$(add_copy 3)
  record_row "$a"; record_row "$b"; record_row "$c"
  printf 'unsaved\n' > "$b/notes.txt"

  run_release
  expect_code 1 "$RC" "one copy fails a proof, so the exit status should say a copy stays leased"$'\n'"$OUT"
  assert_released "$a" copy-a
  assert_released "$c" copy-c
  assert_leased "$b" copy-b
  [ "$(returns_of "$b")" = 0 ] || fail "the dirty copy was returned"
  assert_contains "$OUT" "$b" "the refusal did not name the copy"
  assert_contains "$OUT" "not clean" "the refusal did not say why"
  [ "$(record_rows | wc -l | tr -d ' ')" = 1 ] && assert_grep "$b" "$HOME_DIR/data/t1/skipped-copies.tsv" "the left row is not the dirty copy's"

  rm "$b/notes.txt"
  run_release
  expect_code 0 "$RC" "once the copy is clean the rerun should finish"$'\n'"$OUT"
  assert_released "$b" copy-b
  [ "$(returns_of "$a")" = 1 ] && [ "$(returns_of "$c")" = 1 ] || fail "the rerun returned a copy that was already released"
  [ "$(audit_events released)" = 3 ] && [ "$(audit_events intent)" = 3 ] || fail "the ledger does not hold one intent and one result per release: $(cat "$AUDIT")"
  pass "a rerun after a partial run releases only what is left"
}

# One copy per way a proof can fail: the copy stays leased, nothing is returned, the row stays and the message says why.
run_refusal_case() { # <name> <expected-message>; the case function has already prepared COPY
  local name=$1 message=$2
  run_release
  expect_code 1 "$RC" "$name: a copy that fails a proof should keep the exit status at 1"$'\n'"$OUT"
  assert_leased "$COPY" "$name"
  [ "$(returns_of "$COPY")" = 0 ] || fail "$name: the copy was returned"
  assert_contains "$OUT" "$message" "$name: the refusal did not say why"
  assert_grep "$COPY" "$HOME_DIR/data/t1/skipped-copies.tsv" "$name: the row was dropped"
  [ ! -e "$HOME_DIR/data/t1/skipped-copies-released.tsv" ] || fail "$name: an audit line was written for a copy that was not released"
}

test_a_copy_failing_a_proof_stays_leased_and_recorded() {
  local pid holder_name
  # An untracked file is work.
  make_world untracked
  COPY=$(add_copy 1); record_row "$COPY"
  printf 'mine\n' > "$COPY/untracked.txt"
  run_refusal_case untracked "not clean"

  # A commit no branch holds: the return would unhook it.
  make_world unlanded
  COPY=$(add_copy 1); record_row "$COPY"
  printf 'only here\n' > "$COPY/only-here.txt"
  git -C "$COPY" add only-here.txt
  git -C "$COPY" "${GIT_ID[@]}" commit -qm 'only here'
  run_refusal_case unlanded "holds a commit that origin/main does not have"

  # A commit only a branch of the copy's own repository holds is not held by the remote-tracking ref: the lease stays.
  make_world local-branch-only
  printf 'local only\n' > "$PROJECT/local-only.txt"
  git -C "$PROJECT" add local-only.txt
  git -C "$PROJECT" "${GIT_ID[@]}" commit -qm 'local only'
  COPY=$(add_copy 1 "$(git -C "$PROJECT" rev-parse main)"); record_row "$COPY"
  git -C "$PROJECT" merge-base --is-ancestor "$(git -C "$COPY" rev-parse HEAD)" main || fail "the fixture's copy is not held by the local main"
  ! git -C "$PROJECT" merge-base --is-ancestor "$(git -C "$COPY" rev-parse HEAD)" origin/main || fail "the fixture's copy is held by origin/main"
  run_refusal_case local-branch-only "holds a commit that origin/main does not have"

  # No remote-tracking ref of the branch a return resets to: nothing proves the HEAD is held anywhere but here.
  make_world no-remote-ref
  COPY=$(add_copy 1); record_row "$COPY"
  git -C "$PROJECT" update-ref -d refs/remotes/origin/main
  run_refusal_case no-remote-ref "origin/main does not exist in it"

  # The pool lists a process in it.
  make_world pool-process
  COPY=$(add_copy 1 "$TIP" firstmate-skipped:t1); record_row "$COPY"
  jq --arg p "$COPY" 'map(if .path == $p then .processes = [{pid: 1}] else . end)' "$STATE_FILE" > "$STATE_FILE.new" && mv "$STATE_FILE.new" "$STATE_FILE"
  run_refusal_case pool-process "process(es) are running inside it"

  # A real process whose working directory is the copy.
  make_world cwd
  COPY=$(add_copy 1); record_row "$COPY"
  (cd "$COPY" && exec sleep 600) &
  pid=$!
  HOLDER_PIDS+=("$pid")
  sleep 1
  run_refusal_case working-directory "working directory"
  kill "$pid" 2>/dev/null

  # A real process that only holds a file of the copy open, its own directory elsewhere.
  make_world open-handle
  COPY=$(add_copy 1); record_row "$COPY"
  (cd / && exec sleep 600 3< "$COPY/README.md") &
  pid=$!
  HOLDER_PIDS+=("$pid")
  sleep 1
  run_refusal_case open-handle "has a file open inside it"
  kill "$pid" 2>/dev/null

  # An ignored file where the branch a return resets to tracks a path (the copy is at the first commit; origin/main tracks it).
  make_world ignored
  COPY=$(add_copy 1 "$FIRST"); record_row "$COPY"
  git -C "$COPY" rev-parse --git-path info/exclude >/dev/null
  printf 'advanced-main.txt\n' >> "$(cd "$COPY" && git rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'mine\n' > "$COPY/advanced-main.txt"
  run_refusal_case ignored-collision "ignored files sit where the branch a return resets it to"

  # A tracked edit hidden by an index flag.
  make_world hidden
  COPY=$(add_copy 1); record_row "$COPY"
  git -C "$COPY" update-index --assume-unchanged README.md
  printf 'hidden edit\n' >> "$COPY/README.md"
  run_refusal_case hidden-edit "hidden by an index flag"
  holder_name=$(fm_test_pool_holder "$STATE_FILE" "$COPY")
  [ "$holder_name" = firstmate-skipped:t1 ] || fail "the hidden-edit copy lost its lease"
  pass "a dirty, unlanded, local-branch-only, busy, open, ignored-collision or hidden-edit copy stays leased and recorded, with the reason named"
}

test_a_row_whose_lease_is_no_longer_this_tasks_is_never_released() {
  local mine other gone
  make_world holders
  mine=$(add_copy 1)
  other=$(add_copy 2 "$TIP" someone-else)
  gone=$(add_copy 3 "$TIP" -)
  record_row "$mine"; record_row "$other"; record_row "$gone"
  # A passed-over copy: its row names the holder the pool showed, not this task's.
  record_row "$W/pool/9/project" "already carries another holder's lease" someone-else

  run_release
  expect_code 0 "$RC" "rows that are not this task's lease are dropped or left, never released"$'\n'"$OUT"
  assert_released "$mine" mine
  [ "$(fm_test_pool_holder "$STATE_FILE" "$other")" = someone-else ] || fail "another holder's lease was changed"
  [ "$(returns_of "$other")" = 0 ] || fail "a copy leased to another holder was returned"
  [ "$(returns_of "$gone")" = 0 ] || fail "a copy that is not leased was returned"
  assert_contains "$OUT" "now leased to 'someone-else'" "the other holder was not named"
  assert_contains "$OUT" "no longer leased to firstmate-skipped:t1" "the already released copy was not noticed"
  assert_grep "$W/pool/9/project" "$HOME_DIR/data/t1/skipped-copies.tsv" "the row of another holder was dropped"
  assert_contains "$OUT" "names holder 'someone-else', not this task's firstmate-skipped:t1" "the row of another holder was not explained"
  pass "a copy another holder now has, one nobody has, and a row naming another holder are never released"
}

test_a_crash_between_the_return_and_the_row_drop_converges() {
  local copy
  make_world crash
  copy=$(add_copy 1)
  record_row "$copy"
  # The first run returned the copy and died before it dropped the row: the pool already shows it free.
  jq --arg p "$copy" 'map(if .path == $p then .status = "available" | .lease_holder = "" | .lease_id = "" else . end)' "$STATE_FILE" > "$STATE_FILE.new" && mv "$STATE_FILE.new" "$STATE_FILE"

  run_release
  expect_code 0 "$RC" "the copy is already free, so the rerun should converge"$'\n'"$OUT"
  [ "$(returns_of "$copy")" = 0 ] || fail "a copy that was already free was returned a second time"
  [ ! -s "$HOME_DIR/data/t1/skipped-copies.tsv" ] || fail "the row of the already released copy was kept"
  pass "a crash between the return and the row drop is repaired by the next run without a second return"
}

test_a_path_that_is_not_a_listed_pool_copy_is_refused() {
  local outside real
  make_world unlisted
  real=$(add_copy 1)
  outside="$W/not-a-pool-copy"
  mkdir -p "$outside"
  git -C "$PROJECT" worktree add --quiet --detach "$W/unlisted-copy" "$TIP"
  record_row "$W/pool/gone/project"
  record_row "$W/unlisted-copy"
  record_row "$outside"
  record_row "$real"

  run_release
  expect_code 1 "$RC" "three paths are not pool copies, so the exit status should say copies stay leased"$'\n'"$OUT"
  assert_released "$real" the-listed-copy
  assert_contains "$OUT" "cannot be resolved to a real pool copy" "the missing path was not refused"
  assert_contains "$OUT" "is not a slot of the pool" "the unlisted copy was not refused"
  [ "$(grep -c '^return ' "$LOG")" = 1 ] || fail "something other than the listed pool copy was returned"$'\n'"$(cat "$LOG")"
  [ "$(record_rows | wc -l | tr -d ' ')" = 3 ] || fail "a refused row was dropped: $(record_rows)"
  pass "a path that cannot be resolved, or that the pool does not list, is never released and stays recorded"
}

test_an_unusable_record_or_pool_listing_releases_nothing() {
  local copy
  make_world no-record
  run_release
  expect_code 2 "$RC" "no record, nothing to release"$'\n'"$OUT"
  assert_contains "$OUT" "there is no record of skipped copies" "the missing record was not named"

  make_world linked-record
  copy=$(add_copy 1)
  mkdir -p "$HOME_DIR/data/t1"
  record_row "$copy"
  mv "$HOME_DIR/data/t1/skipped-copies.tsv" "$W/real-record.tsv"
  ln -s "$W/real-record.tsv" "$HOME_DIR/data/t1/skipped-copies.tsv"
  run_release
  expect_code 2 "$RC" "a record that is a link is not a record"$'\n'"$OUT"
  assert_leased "$copy" linked-record

  make_world unreadable-record
  copy=$(add_copy 1)
  record_row "$copy"
  chmod 000 "$HOME_DIR/data/t1/skipped-copies.tsv"
  run_release
  chmod 600 "$HOME_DIR/data/t1/skipped-copies.tsv"
  expect_code 2 "$RC" "a record that cannot be read is no record: the command must not report success"$'\n'"$OUT"
  assert_contains "$OUT" "not a regular, readable file" "the unreadable record was not named"
  assert_leased "$copy" unreadable-record
  [ "$(grep -c '^return ' "$LOG")" = 0 ] || fail "a copy was returned although its record could not be read"

  make_world unreadable-pool
  copy=$(add_copy 1)
  record_row "$copy"
  printf 'not json\n' > "$STATE_FILE"
  run_release
  expect_code 1 "$RC" "an unreadable pool listing keeps every lease"$'\n'"$OUT"
  [ "$(grep -c '^return ' "$LOG")" = 0 ] || fail "a copy was returned although the pool could not be read"
  assert_contains "$OUT" "pool listing" "the unreadable pool was not named"

  make_world bad-task
  run_release '../t1'
  expect_code 2 "$RC" "a task id with a path in it is refused"$'\n'"$OUT"
  pass "a missing or linked record, an unreadable pool listing and a bad task id release nothing"
}

test_a_return_the_provider_refuses_keeps_the_lease_and_the_row() {
  local copy
  make_world return-fails
  copy=$(add_copy 1)
  record_row "$copy"
  RC=0
  OUT=$(FM_TEST_RETURN_RC=1 FM_HOME="$HOME_DIR" PATH="$W/fakebin:$PATH" bash "$ROOT/bin/fm-release-skipped-copies.sh" t1 2>&1 </dev/null) || RC=$?
  expect_code 1 "$RC" "a refused return should leave a copy leased"$'\n'"$OUT"
  assert_leased "$copy" return-fails
  assert_grep "$copy" "$HOME_DIR/data/t1/skipped-copies.tsv" "the row was dropped although the return failed"
  assert_contains "$OUT" "could not release the lease" "the failed return was not reported"
  [ "$(audit_events released)" = 0 ] || fail "a result line was written for a return that failed: $(cat "$AUDIT")"
  [ "$(audit_events intent "$copy")" = 1 ] || fail "the intent of the failed return is not the only line: $(cat "$AUDIT")"
  # The provider answers again: the rerun ends the first intent from the pool state (still held), then returns the copy.
  run_release
  expect_code 0 "$RC" "the provider works again, so the rerun should release the copy"$'\n'"$OUT"
  [ -z "$(fm_test_pool_holder "$STATE_FILE" "$copy")" ] && [ "$(returns_of "$copy")" = 2 ] || fail "the copy is not free after its second return call"$'\n'"$(cat "$LOG")"
  [ "$(awk -F'\t' '{ print $2 }' "$AUDIT" | paste -sd, -)" = intent,recovered-held,intent,released ] || fail "the ledger does not read intent, recovered-held, intent, released: $(cat "$AUDIT")"
  pass "a return the provider refuses leaves the lease, the row and an open intent, and the rerun ends it and releases the copy"
}

# F1: no lease is returned without a durable line that names it, and a release the ledger cannot record is never lost.
test_a_return_is_never_made_when_its_intent_cannot_be_recorded() {
  local copy
  make_world intent-fails
  copy=$(add_copy 1)
  record_row "$copy"
  # A ledger that is a directory cannot be read as one.
  mkdir -p "$AUDIT"
  run_release
  expect_code 1 "$RC" "the ledger is a directory, so the copy stays and the exit status says so"$'\n'"$OUT"
  assert_leased "$copy" ledger-directory
  [ "$(returns_of "$copy")" = 0 ] || fail "the copy was returned although its ledger is a directory"
  assert_contains "$OUT" "cannot be read as a ledger" "the refusal did not say why"
  rmdir "$AUDIT"
  # A ledger that cannot take a line (here a read-only file, as a full or unwritable disk would give) records no intent.
  if [ "$(id -u)" != 0 ]; then
    : > "$AUDIT"
    chmod 444 "$AUDIT"
    run_release
    expect_code 1 "$RC" "the intent cannot be written, so the copy stays and the exit status says so"$'\n'"$OUT"
    assert_leased "$copy" intent-fails
    [ "$(returns_of "$copy")" = 0 ] || fail "the copy was returned although its intent was not recorded"
    assert_contains "$OUT" "its intent to return it could not be appended to the audit" "the refusal did not say why"
    assert_grep "$copy" "$HOME_DIR/data/t1/skipped-copies.tsv" "the row was dropped"
    chmod 644 "$AUDIT"
  fi
  run_release
  expect_code 0 "$RC" "with the ledger writable the copy is released"$'\n'"$OUT"
  assert_released "$copy" intent-fails
  [ "$(audit_events released "$copy")" = 1 ] || fail "the release is not in the ledger: $(cat "$AUDIT")"
  pass "a copy whose intent cannot be written is not returned, and is released once the ledger can take it"
}

test_a_result_that_cannot_be_recorded_keeps_the_row_until_the_ledger_is_completed() {
  local copy rc=0
  if [ "$(id -u)" = 0 ]; then echo "skip - a read-only file does not stop root"; return 0; fi
  make_world result-fails
  copy=$(add_copy 1)
  record_row "$copy"
  # The return takes effect, and the fake pool then makes the ledger unwritable: the result line cannot be appended.
  RC=0
  OUT=$(FM_TEST_AFTER_RETURN="chmod 444 '$AUDIT'" FM_HOME="$HOME_DIR" PATH="$W/fakebin:$PATH" bash "$ROOT/bin/fm-release-skipped-copies.sh" t1 2>&1 </dev/null) || RC=$?
  expect_code 1 "$RC" "the result is not recorded, so the exit status says the row stays"$'\n'"$OUT"
  assert_contains "$OUT" "could not append its result to the audit" "the lost result was not reported"
  [ -z "$(fm_test_pool_holder "$STATE_FILE" "$copy")" ] && [ "$(returns_of "$copy")" = 1 ] || fail "the copy was not returned exactly once"
  assert_grep "$copy" "$HOME_DIR/data/t1/skipped-copies.tsv" "the row was dropped although the ledger has no result"
  [ "$(awk -F'\t' '{ print $2 }' "$AUDIT" | paste -sd, -)" = intent ] || fail "the ledger is not just the open intent: $(cat "$AUDIT")"

  # A ledger that cannot be read cannot be shown to hold no open intent: the row stays, and nothing is returned again.
  chmod 000 "$AUDIT"
  run_release
  expect_code 1 "$RC" "an unreadable ledger keeps the row"$'\n'"$OUT"
  assert_grep "$copy" "$HOME_DIR/data/t1/skipped-copies.tsv" "the row was dropped while the ledger could not be read"

  chmod 644 "$AUDIT"
  run_release
  expect_code 0 "$RC" "with the ledger writable the rerun completes it"$'\n'"$OUT"
  [ "$(returns_of "$copy")" = 1 ] || fail "the copy was returned a second time"
  [ "$(awk -F'\t' '{ print $2 }' "$AUDIT" | paste -sd, -)" = intent,recovered-released ] || fail "the ledger does not read intent, recovered-released: $(cat "$AUDIT")"
  [ ! -s "$HOME_DIR/data/t1/skipped-copies.tsv" ] || fail "the row was kept after the audit was completed: $(record_rows)"
  rc=$(grep -c "$copy" "$AUDIT" || true)
  [ "$rc" = 2 ] || fail "the ledger does not name the copy in each of its lines"
  pass "a release whose result cannot be written keeps its row, and the next run records recovered-released before it drops the row"
}

test_a_crash_between_the_return_and_its_result_leaves_a_recoverable_ledger() {
  local copy
  make_world crash-after-return
  copy=$(add_copy 1)
  record_row "$copy"
  release_killed_at after
  [ "$RC" != 0 ] || fail "the command was not stopped"$'\n'"$OUT"
  [ -z "$(fm_test_pool_holder "$STATE_FILE" "$copy")" ] || fail "the pool still holds the copy: the stop was not after the return"
  [ "$(awk -F'\t' '{ print $2 }' "$AUDIT" | paste -sd, -)" = intent ] || fail "the stopped run did not leave exactly its intent: $(cat "$AUDIT")"
  assert_grep "$copy" "$HOME_DIR/data/t1/skipped-copies.tsv" "the stopped run dropped the row"

  run_release
  expect_code 0 "$RC" "the rerun should complete the ledger"$'\n'"$OUT"
  [ "$(returns_of "$copy")" = 1 ] || fail "the rerun returned the copy again"
  [ "$(awk -F'\t' '{ print $2 }' "$AUDIT" | paste -sd, -)" = intent,recovered-released ] || fail "the ledger does not read intent, recovered-released: $(cat "$AUDIT")"
  [ ! -s "$HOME_DIR/data/t1/skipped-copies.tsv" ] || fail "the row was kept: $(record_rows)"
  run_release
  expect_code 2 "$RC" "a third run finds no record left to release"$'\n'"$OUT"
  [ "$(wc -l < "$AUDIT" | tr -d ' ')" = 2 ] || fail "a run with nothing left changed the ledger: $(cat "$AUDIT")"
  pass "a run killed between the return and its result leaves an intent that the next run ends from the pool, with no second return"
}

test_a_crash_after_the_intent_and_before_the_return_is_released_by_the_rerun() {
  local copy
  make_world crash-before-return
  copy=$(add_copy 1)
  record_row "$copy"
  release_killed_at before
  [ "$RC" != 0 ] || fail "the command was not stopped"$'\n'"$OUT"
  assert_leased "$copy" crash-before-return
  [ "$(returns_of "$copy")" = 1 ] || fail "the stop was not inside the return"
  [ "$(awk -F'\t' '{ print $2 }' "$AUDIT" | paste -sd, -)" = intent ] || fail "the stopped run did not leave exactly its intent: $(cat "$AUDIT")"

  run_release
  expect_code 0 "$RC" "the rerun should end the intent and release the copy"$'\n'"$OUT"
  [ -z "$(fm_test_pool_holder "$STATE_FILE" "$copy")" ] || fail "the copy is still leased"
  [ "$(awk -F'\t' '{ print $2 }' "$AUDIT" | paste -sd, -)" = intent,recovered-held,intent,released ] || fail "the ledger does not read intent, recovered-held, intent, released: $(cat "$AUDIT")"
  [ ! -s "$HOME_DIR/data/t1/skipped-copies.tsv" ] || fail "the row was kept: $(record_rows)"
  pass "a run killed after its intent and before the return leaves the lease, and the rerun ends the intent as recovered-held and releases the copy"
}

# F2: a result line that is visible in the ledger but was never confirmed on disk is forced to disk before its row is dropped.
test_a_visible_result_is_forced_to_disk_before_its_row_is_dropped() {
  local copy
  make_world visible-result
  copy=$(add_copy 1)
  record_row "$copy"
  # The state a failed fsync leaves: the copy is back in the pool, the ledger shows intent and result, the row is still recorded.
  jq --arg p "$copy" 'map(if .path == $p then .status = "available" | .lease_holder = "" | .lease_id = "" else . end)' "$STATE_FILE" > "$STATE_FILE.new" && mv "$STATE_FILE.new" "$STATE_FILE"
  printf '1795128100\tintent\t%s\tfirstmate-skipped:t1\tnot_fast_forward\t%s\trefs/remotes/origin/main\n' "$copy" "$TIP" > "$AUDIT"
  printf '1795128101\treleased\t%s\tfirstmate-skipped:t1\tnot_fast_forward\t%s\trefs/remotes/origin/main\n' "$copy" "$TIP" >> "$AUDIT"

  release_with_sync fail
  expect_code 1 "$RC" "the ledger cannot be forced to disk, so the row must stay"$'\n'"$OUT"
  assert_grep "$copy" "$HOME_DIR/data/t1/skipped-copies.tsv" "the row was dropped although the ledger was never confirmed on disk"
  [ -s "$W/sync.log" ] || fail "the ledger was never forced to disk before the row was considered for dropping"

  : > "$W/sync.log"
  release_with_sync ok
  expect_code 0 "$RC" "with the ledger on disk the row is dropped"$'\n'"$OUT"
  [ ! -s "$HOME_DIR/data/t1/skipped-copies.tsv" ] || fail "the row was kept: $(record_rows)"
  assert_grep "last=released rows=1" "$W/sync.log" "the ledger was not forced to disk while the row was still recorded"
  [ "$(returns_of "$copy")" = 0 ] || fail "the copy was returned again"
  [ "$(wc -l < "$AUDIT" | tr -d ' ')" = 2 ] || fail "the ledger changed: $(cat "$AUDIT")"
  pass "a result line that is visible but unconfirmed is forced to disk before its row is dropped, and the row stays when that fails"
}

test_an_fsync_failure_after_a_written_result_is_retried_and_survives_a_crash() {
  local copy
  make_world fsync-flow
  copy=$(add_copy 1)
  record_row "$copy"

  # The result line is written, then forcing it to disk fails: the copy is back in the pool, the row stays.
  release_with_sync fail-after-released
  expect_code 1 "$RC" "the result line could not be forced to disk, so the row stays"$'\n'"$OUT"
  assert_released "$copy" fsync-fails
  assert_grep "$copy" "$HOME_DIR/data/t1/skipped-copies.tsv" "the row was dropped"
  [ "$(awk -F'\t' '{ print $2 }' "$AUDIT" | paste -sd, -)" = intent,released ] || fail "the ledger does not read intent, released: $(cat "$AUDIT")"

  # The retry still cannot force it to disk: the row still stays, and nothing is returned or written again.
  release_with_sync fail
  expect_code 1 "$RC" "the retry cannot force the ledger to disk either, so the row stays"$'\n'"$OUT"
  assert_grep "$copy" "$HOME_DIR/data/t1/skipped-copies.tsv" "the retry dropped the row"
  [ "$(returns_of "$copy")" = 1 ] || fail "the retry returned the copy again"

  # A crash right after the ledger reached the disk, before the row was dropped: the row is still there.
  release_with_sync kill-after-sync
  [ "$RC" != 0 ] || fail "the release was not stopped"$'\n'"$OUT"
  assert_grep "$copy" "$HOME_DIR/data/t1/skipped-copies.tsv" "the row was dropped by a run that died first"

  release_with_sync ok
  expect_code 0 "$RC" "the rerun converges"$'\n'"$OUT"
  [ ! -s "$HOME_DIR/data/t1/skipped-copies.tsv" ] || fail "the row was kept: $(record_rows)"
  [ "$(returns_of "$copy")" = 1 ] || fail "the copy was returned more than once"
  [ "$(awk -F'\t' '{ print $2 }' "$AUDIT" | paste -sd, -)" = intent,released ] || fail "the ledger changed: $(cat "$AUDIT")"
  pass "an fsync failure after a written result keeps the row through a failed retry and a crash, and the rerun converges with one return"
}

# A governed project (it ships scripts/git-stability/provision_existing_slot.py) keeps Vernant's own worktree leases and
# contention rows in the repository's common directory: a live lease or a recent contention row keeps the copy leased.
test_a_governed_projects_live_lease_or_contention_row_keeps_the_copy() {
  local copy common key holder_pid
  make_world governed
  mkdir -p "$PROJECT/scripts/git-stability"
  : > "$PROJECT/scripts/git-stability/provision_existing_slot.py"
  copy=$(add_copy 1)
  record_row "$copy"
  common=$(git -C "$copy" rev-parse --path-format=absolute --git-common-dir)
  mkdir -p "$common/vernant-worktree-leases"
  key=$(printf 'worktree:%s' "$copy" | shasum -a 256 | cut -c1-16)
  (cd / && exec sleep 600) &
  holder_pid=$!
  HOLDER_PIDS+=("$holder_pid")
  printf '{"status": "leased", "owner_pid": %s, "owner_id": "another-task"}\n' "$holder_pid" > "$common/vernant-worktree-leases/lease-$key.json"
  run_release
  expect_code 1 "$RC" "a live Vernant lease keeps the copy leased"$'\n'"$OUT"
  assert_leased "$copy" governed-lease
  assert_contains "$OUT" "a live lease is set on it" "the live lease was not named"
  kill "$holder_pid" 2>/dev/null
  rm -f "$common/vernant-worktree-leases/lease-$key.json"
  printf '{"worktree_id": "%s", "ts_iso": "%s"}\n' "$copy" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$common/vernant-worktree-leases/contention.jsonl"
  run_release
  expect_code 1 "$RC" "a recent contention row keeps the copy leased"$'\n'"$OUT"
  assert_leased "$copy" governed-contention
  rm -f "$common/vernant-worktree-leases/contention.jsonl"
  run_release
  expect_code 0 "$RC" "with the lease and the contention row gone the copy is released"$'\n'"$OUT"
  assert_released "$copy" governed-clear
  pass "a governed project's live lease or recent contention row keeps a copy leased until it clears"
}

# A caller (the spawn) may hold a pool listing it read before it leased the copy: the copy then shows as unleased. Reading that
# listing would drop the row and leave the lease behind, so the release reads the pool again.
test_a_pool_listing_kept_from_before_the_lease_is_read_again() {
  local copy rc=0 out
  make_world stale-listing
  copy=$(add_copy 1 "$TIP" -)
  record_row "$copy"
  # shellcheck disable=SC2016 # The single-quoted bash -c program expands its own positional arguments.
  out=$(PATH="$W/fakebin:$PATH" bash -c '
    set -u
    . "$1/bin/fm-timeout-lib.sh"
    . "$1/bin/fm-task-copy-lib.sh"
    . "$1/bin/fm-slot-provision-lib.sh"
    . "$1/bin/fm-skipped-copy-lib.sh"
    fm_task_copy_current_pool_listing "$2" || exit 90
    treehouse lease --path "$3" --lease-holder firstmate-skipped:t1 >/dev/null || exit 91
    fm_skipped_copy_release t1 "$4/skipped-copies.tsv" "$4/skipped-copies-released.tsv" "$2" 2>&1
  ' _ "$ROOT" "$PROJECT" "$copy" "$HOME_DIR/data/t1" 2>&1) || rc=$?
  expect_code 0 "$rc" "the copy should be released from a fresh reading of the pool"$'\n'"$out"
  assert_released "$copy" stale-listing
  [ ! -s "$HOME_DIR/data/t1/skipped-copies.tsv" ] || fail "the released row was kept"
  pass "a pool listing kept from before the lease is never what a release decides from"
}

test_the_real_treehouse_releases_a_scratch_pool_copy_by_its_holder() {
  local real root repo own other state rc=0 status_json
  real=$(command -v treehouse 2>/dev/null || true)
  if [ -z "$real" ] || ! command -v jq >/dev/null 2>&1 || ! grep -q -- '--path' < <("$real" lease --help 2>&1) ||
    ! grep -q -- '--if-lease-holder' < <("$real" return --help 2>&1) ||
    ! grep -q -- '--if-reset-ref' < <("$real" return --help 2>&1); then
    echo "skip - no treehouse with lease --path and guarded return (--if-lease-holder/--if-reset-ref) is installed"
    return 0
  fi
  make_world real-treehouse
  root="$W/th-root"
  repo="$PROJECT"
  git -C "$repo" branch -q --set-upstream-to=origin/main main 2>/dev/null || true
  own=$(cd "$repo" && TREEHOUSE_ROOT="$root" "$real" get --lease --lease-holder firstmate-skipped:t1 2>/dev/null </dev/null) || fail "no scratch copy"
  other=$(cd "$repo" && TREEHOUSE_ROOT="$root" "$real" get --lease --lease-holder someone-else 2>/dev/null </dev/null) || fail "no second scratch copy"
  own=$(cd "$own" && pwd -P)
  other=$(cd "$other" && pwd -P)
  record_row "$own"
  record_row "$other" "already carries another holder's lease" someone-else
  mkdir -p "$W/realbin"
  printf '#!/usr/bin/env bash\nexport TREEHOUSE_ROOT=%q\nexec %q "$@"\n' "$root" "$real" > "$W/realbin/treehouse"
  chmod +x "$W/realbin/treehouse"
  RC=0
  OUT=$(FM_HOME="$HOME_DIR" PATH="$W/realbin:$PATH" bash "$ROOT/bin/fm-release-skipped-copies.sh" t1 2>&1 </dev/null) || RC=$?
  expect_code 0 "$RC" "the real treehouse should release the copy"$'\n'"$OUT"
  status_json=$(cd "$repo" && TREEHOUSE_ROOT="$root" "$real" status --json </dev/null) || fail "the scratch pool cannot be listed"
  state=$(jq -r --arg p "$own" '.[] | select(.path == $p) | .status' <<<"$status_json")
  [ "$state" = available ] || fail "the real pool still holds the copy ($state): $OUT"
  [ "$(jq -r --arg p "$other" '.[] | select(.path == $p) | .lease_holder' <<<"$status_json")" = someone-else ] || fail "another holder's lease was touched"
  rc=0
  grep -Fq "$own" "$HOME_DIR/data/t1/skipped-copies.tsv" || rc=1
  [ "$rc" = 1 ] || fail "the released row was kept"
  pass "against the real treehouse on a scratch pool, the copy is returned by its holder and another holder's lease is untouched"
}

fm_test_run_cases \
  test_every_proof_holding_releases_each_copy_exactly_once \
  test_a_rerun_after_a_partial_run_releases_only_the_remainder \
  test_a_copy_failing_a_proof_stays_leased_and_recorded \
  test_a_row_whose_lease_is_no_longer_this_tasks_is_never_released \
  test_a_crash_between_the_return_and_the_row_drop_converges \
  test_a_path_that_is_not_a_listed_pool_copy_is_refused \
  test_an_unusable_record_or_pool_listing_releases_nothing \
  test_a_return_the_provider_refuses_keeps_the_lease_and_the_row \
  test_a_return_is_never_made_when_its_intent_cannot_be_recorded \
  test_a_result_that_cannot_be_recorded_keeps_the_row_until_the_ledger_is_completed \
  test_a_crash_between_the_return_and_its_result_leaves_a_recoverable_ledger \
  test_a_crash_after_the_intent_and_before_the_return_is_released_by_the_rerun \
  test_a_visible_result_is_forced_to_disk_before_its_row_is_dropped \
  test_an_fsync_failure_after_a_written_result_is_retried_and_survives_a_crash \
  test_a_governed_projects_live_lease_or_contention_row_keeps_the_copy \
  test_a_pool_listing_kept_from_before_the_lease_is_read_again \
  test_the_real_treehouse_releases_a_scratch_pool_copy_by_its_holder \
  -- "$@"
